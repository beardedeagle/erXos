# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require_relative '../fixtures/erlang_build'
require_relative '../fixtures/littlefs_nif'
require_relative '../../tools/lib/erx/data_volume'
require_relative '../../tools/lib/erx/host_os'
require_relative '../../tools/lib/erx/runner'

# The file-semantics corpus on littlefs (docs/design-f2fs.md, "Testing on the host"):
# test/erlang/erx_f2fs_littlefs_tests.erl, the interpreter's fixed workloads and the host
# slice's generated ones run through erx_f2fs_interp on erx_lfs over the littlefs NIF built
# for the host (LittlefsNif), on stock's emulator (ERX_ERL and ERX_ERLC), each geometry's
# volume as lfs-format writes it; then the seeded fault, a backend that drops a write, which
# the interpreter must report as a disagreement.
class ErxF2fsLittlefsTest < Minitest::Test
  ROOT = File.expand_path('../..', __dir__)
  BACKEND = 'test/erlang/erx_f2fs_backend_littlefs.erl'
  CORPUS = 'test/erlang/erx_f2fs_littlefs_tests.erl'
  TESTS = %w[test/erlang/erx_f2fs_listing.erl test/erlang/erx_f2fs_model.erl test/erlang/erx_f2fs_workload.erl
             test/erlang/erx_f2fs_interp.erl test/erlang/erx_f2fs_backend_littlefs.erl
             test/erlang/erx_f2fs_littlefs_tests.erl].freeze
  # The geometries erx_f2fs_workload's cells format, in sectors (erx_f2fs_workload:geometry_sectors/1).
  GEOMETRIES = { 'small' => 56 * 2048, 'data' => Erx::MediumImage.constant('data_sectors_min') }.freeze

  # erx_log's NIF is the guest's, so its module does not load here: the stub drops the line.
  LOG = 'erlang/apps/erx/src/erx_log.erl'
  LOG_STUB = <<~ERLANG
    -module(erx_log).
    -export([debug/1]).
    debug(_Message) -> ok.
  ERLANG

  Seed = Data.define(:fault, :anchor, :replacement, :caught_by)

  SEEDS = [
    Seed.new(fault: 'a backend that drops a write and answers it whole',
             anchor: '    case erx_lfs:write(Handle, Offset, binary:part(Bytes, 0, min(byte_size(Bytes), ?CHUNK)), Fs) of',
             replacement: '    case erlang:phash2(Handle) >= 0 andalso {ok, min(byte_size(Bytes), ?CHUNK), Offset} of',
             caught_by: 'corpus_agrees_with_the_model_test_')
  ].freeze

  def test_corpus_agrees_with_the_model
    output, status = eunit({})
    assert status.success?, output
  end

  SEEDS.each_with_index do |seed, index|
    define_method(:"test_seeded_fault_#{index}_fails_its_case") do
      text = File.read(File.join(ROOT, BACKEND))
      assert_equal 1, text.scan(seed.anchor).size, "the seed no longer applies: #{seed.fault}"
      output, status = eunit({ BACKEND => text.sub(seed.anchor, seed.replacement) }, only: seed.caught_by)
      refute status.success?, "#{seed.fault} passed:\n#{output}"
      assert_match(/disagreement/, output, seed.fault)
    end
  end

  private

  # Runs the corpus's tests module, or only its case named only, with the given sources
  # replaced, in a directory holding the NIF and each geometry's fresh volume; the output
  # and status.
  def eunit(replaced, only: nil)
    Dir.mktmpdir('erx-f2fs-littlefs-test') do |work|
      output, status = LittlefsNif.build(work)
      assert status.success?, output
      GEOMETRIES.each { |name, sectors| format_volume(work, name, sectors) }
      ErlangBuild.compile(work, applications: %w[erx erx_files erx_blk erx_storage], tests: TESTS, replaced: { LOG => LOG_STUB, **replaced })
      ErlangBuild.capture_eunit(Erx::HostOs.nif_search_environment(work), 'gtimeout', '-k', '10', '900',
                                ENV.fetch('ERX_ERL'), '-noshell', '-pa', work,
                                '-eval', ErlangBuild.eunit_eval(ErlangBuild.eunit_spec([CORPUS], only)),
                                chdir: work, stdin_data: '')
    end
  end

  # lfs-format's volume for a partition of sectors sectors, as lfs-NAME/data.lfs in work.
  def format_volume(work, name, sectors)
    directory = File.join(work, "lfs-#{name}")
    Dir.mkdir(directory)
    runner = Erx::Runner.new(owner_root: work, log_dir: File.join(work, 'logs'))
    Erx::DataVolume.format(root: ROOT, owner_root: work, runner: runner, directory: directory, data_sectors: sectors)
  end
end
