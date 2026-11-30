# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require_relative 'abi_emit_packed'
require_relative 'bounded_file'
require_relative 'code_watch'
require_relative 'erlang_apps'
require_relative 'error'
require_relative 'generated'
require_relative 'medium_image'
require_relative 'oracle'
require_relative 'output_directory'
require_relative 'runtime'

module Erx
  # An F2FS volume made on the host for the tests (docs/design-f2fs.md, "Formatting a
  # volume"): `f2fs` runs erx_f2fs_format's plan, the Erlang the guest runs, on the
  # host's stock OTP. The guest formats its own data partition on its first boot
  # (docs/design-storage.md, "The first boot").
  module DataVolume
    F2FS_PLAN = 'data.f2fs-plan'
    F2FS_TOOL_DIRECTORY = 'f2fs-format-tool'
    F2FS_BLOCK = 4096
    # A plan record as F2FS_EVAL writes it: the phase, the block's address in the
    # partition, big-endian, and the block.
    F2FS_RECORD = 1 + 4 + F2FS_BLOCK
    REPORT_MAX = 65_536
    # Reads the plan's arguments, runs the plan and writes its records, or prints the
    # format's refusal; any other failure prints its reason. The values reach the
    # expression as plain arguments, never as code.
    F2FS_EVAL = <<~'ERLANG'
      try
          [Path, Start, Sectors, Version, Time, Uuid] = init:get_plain_arguments(),
          Int = fun erlang:list_to_integer/1,
          Options = #{version => Int(Version), time => Int(Time),
                      uuid => binary:decode_hex(list_to_binary(Uuid))},
          case erx_f2fs_format:plan(#{start => Int(Start), sectors => Int(Sectors)}, Options) of
              {ok, Phases} ->
                  ok = file:write_file(Path, [<<Phase:8, Address:32, Block/binary>>
                                              || {Phase, Blocks} <- lists:enumerate(Phases),
                                                 {Address, Block} <- Blocks]),
                  halt(0);
              {error, Failure} ->
                  io:format(standard_error, "the F2FS format refuses: ~p~n", [Failure]),
                  halt(2)
          end
      catch
          Class:Reason -> io:format(standard_error, "~p:~p~n", [Class, Reason]), halt(3)
      end.
    ERLANG

    # A formatted F2FS volume: the partition's first sector on the medium and the
    # plan's three phases, each a list of [address, block] pairs, kept apart for a
    # writer that flushes the medium between them.
    F2fsVolume = Data.define(:start, :phases) do
      # The medium's pieces that hold the volume, by sector, for an image writer, which
      # makes the medium whole before anything reads it: each block as the last phase
      # that writes it leaves it, consecutive blocks joined.
      def pieces
        final = phases.flatten(1).to_h
        final.keys.sort.slice_when { |first, second| second != first + 1 }.to_h do |run|
          [start + (run.first * F2FS_BLOCK / MediumImage::SECTOR_BYTES), run.map { |address| final.fetch(address) }.join]
        end
      end
    end

    module_function

    # Formats an F2FS volume on the partition of sectors sectors from sector start of
    # the medium (abi/medium.txt): compiles erx_f2fs and the layouts it reads with the
    # oracle's erlc into directory, which the caller owns, runs the plan with version,
    # uuid (16 bytes) and time, and answers an F2fsVolume. Raises Error with what the
    # format refuses.
    def f2fs(root:, runner:, directory:, start:, sectors:, version:, uuid:, time:)
      erl = Oracle.new(root: root).erl_path(Runtime::HOST_OTP_FLAVOUR)
      compile = ErlangCompile.new(erlc: File.join(File.dirname(erl), 'erlc'), root: root, runner: runner)
      beams = File.join(directory, F2FS_TOOL_DIRECTORY)
      Dir.mkdir(beams)
      [File.join(Generated::OUTPUT, ABI::PackedEmitter::ERLANG_PATH), *ErlangApps.modules(root: root, application: 'erx_f2fs')]
        .each { |source| compile.call(File.join(root, source), output: beams) }
      plan = File.join(directory, F2FS_PLAN)
      arguments = [plan, start, sectors, version, time, uuid.unpack1('H*')].map(&:to_s)
      runner.run([erl, '-noshell', '-noinput', '-boot', 'no_dot_erlang', '-pa', beams, '-eval', F2FS_EVAL, '-extra', *arguments],
                 name: 'f2fs-format', deadline: 120, chdir: directory, env: Oracle::CLEAN_ERLANG_ENV)
      F2fsVolume.new(start: start, phases: f2fs_phases(File.binread(plan)))
    rescue CommandError => e
      raise Error, "the F2FS format failed:\n#{BoundedFile.read(e.result.fetch('log'), maximum: REPORT_MAX)}"
    end

    # The plan file's blocks by phase, in the order the plan gave them.
    def f2fs_phases(bytes)
      raise Error, 'the F2FS plan is not whole records' unless (bytes.bytesize % F2FS_RECORD).zero?

      records = (0...(bytes.bytesize / F2FS_RECORD)).map do |index|
        phase, address = bytes.unpack('CN', offset: index * F2FS_RECORD)
        [phase, [address, bytes.byteslice((index * F2FS_RECORD) + 5, F2FS_BLOCK)]]
      end
      records.group_by(&:first).sort.map { |_phase, pairs| pairs.map(&:last) }
    end
  end
end
