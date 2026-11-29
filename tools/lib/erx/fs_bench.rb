# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'json'
require 'time'
require_relative 'bench'
require_relative 'bench_g3'
require_relative 'bench_guest'
require_relative 'bench_measurement'
require_relative 'bench_suite'
require_relative 'error'
require_relative 'medium_boot'
require_relative 'native_bench'
require_relative 'output_directory'
require_relative 'production_image'
require_relative 'xdomain_bench'

module Erx
  # tools/erx bench fs (docs/design-f2fs.md, "Performance"): the data file system's
  # throughput, fsync latency, short appends, small-file creation and directory lookups
  # and listings through `file` at /data, the cells of the fs boot (benches/fs.rb). One run
  # boots QEMU's virt (virtio-blk on a release medium, under HVF, MediumBoot) at one CPU;
  # the harness types at the system's Erlang shell, which reaches /data, the two guests
  # (erx_bench_hist, erx_fs_bench) and their run line, and reads the lines the guest
  # prints. The file system is whichever the image mounts, so the same run measures
  # littlefs and, on the F2FS image, F2FS; the report records the file system its caller names
  # beside the run, and no baseline: the run is not compared with another.
  #
  # Everything the guest prints is untrusted: the BENCH and CLOCK lines go through
  # BenchMeasurement, and the report holds no guest text beyond what it judges.
  module FsBench
    BOOT = 'fs'
    BENCHMARK = 'fs'
    MODULES = %w[erx_bench_hist erx_fs_bench].freeze
    DIRECTORY = '/data/erx-bench-fs'
    DONE = 'erx: bench: done'
    LOAD_SECONDS = 120
    RUN_SECONDS = 1800
    MIB = 1 << 20

    module_function

    def benchmark = BenchSuite.benchmark(BENCHMARK)

    # What the boot asks of its guest: every fs cell at its landing profile, on the counter.
    def asked
      BenchMeasurement::Asked.new(benchmarks: [NativeBench.wanted(benchmark, boot: BOOT)], clock: 'counter', pairs: [])
    end

    # The map erx_fs_bench:cells/2 takes, from the declared cells and their profile: the
    # one source of every cell's operation and parameters is the declaration.
    def arguments(asked)
      wanted = asked.find(BENCHMARK)
      profile = wanted.cells.map { |cell| wanted.profiles.fetch(cell.operation) }.uniq
      raise Error, 'fs cells mix profiles' unless profile.one?

      cells = wanted.cells.map { |cell| "\#{operation=><<\"#{cell.operation}\">>,parameters=>#{parameters(cell.parameters)}}" }
      "\#{warmup=>#{profile.first.warmup},samples=>#{profile.first.samples},directory=><<\"#{DIRECTORY}\">>,cells=>[#{cells.join(',')}]}"
    end

    # A cell's parameters as an Erlang map of integers, the only value a declaration holds.
    def parameters(given)
      pairs = given.map do |key, value|
        raise Error, "fs parameter #{key.inspect} is not a plain integer" unless key.match?(/\A[a-z_]+\z/) && value.is_a?(Integer)

        "#{key}=>#{value}"
      end
      "\#{#{pairs.join(',')}}"
    end

    def run_line(asked)
      "[io:put_chars([FsL,$\\n])||FsL<-erx_bench_hist:run([{erx_fs_bench,#{arguments(asked)}}])],io:format(\"#{DONE}~n\").\r"
    end

    # Everything typed at the system's Erlang shell, each with the answer that says it was
    # handled: each module's load lines, then the run line.
    def exchanges(beams, asked)
      loads = MODULES.each_with_index.flat_map do |name, index|
        lines = BenchGuest.load_lines(beams.fetch(name), module_name: name, prefix: "Fs#{index}x")
        lines.each_with_index.map do |line, step|
          answer = step == lines.size - 1 ? BenchGuest::BEAM_DIGEST : BenchGuest::SHELL_OK
          BenchGuest::Exchange.new("load-#{name}-#{step}", line, answer, LOAD_SECONDS)
        end
      end
      [*loads, BenchGuest::Exchange.new('cells', run_line(asked), /\A#{Regexp.escape(DONE)}\r*\n\z/n, RUN_SECONDS)]
    end

    # The checkpoints from the system's command shell point on: its erl line, the Erlang
    # shell, then each exchange.
    def checkpoints(shell, steps)
      [shell.merge(type: ProductionImage::Run::ERL_LINE).freeze,
       ProductionImage::Run::ERLANG_SHELL.merge(seconds: LOAD_SECONDS, type: steps.first.line).freeze,
       *BenchGuest.answers(steps)].freeze
    end

    # A cell's figures from its raw samples: the median and the maximum in microseconds and
    # the rate at the median, and for a cell that moves a file's bytes the throughput
    # (MiB/s). A cell without samples, or whose median is zero ticks, has none.
    def figures(cell)
      raw = cell.detail['raw']
      return {} unless cell.status == 'measured' && raw.is_a?(Array) && !raw.empty?

      hz = cell.detail.fetch('frequency_hz')
      median = raw.sort[(raw.size - 1) / 2]
      return {} unless median.positive?

      seconds = median.to_r / hz
      parameters = cell.conditions.parameters
      { 'median_us' => microseconds(median, hz), 'max_us' => microseconds(raw.max, hz),
        'per_second' => (1 / seconds).to_f.round(1), **throughput(parameters, seconds) }
    end

    # The throughput (MiB/s) of a cell that moves a file's bytes in chunks, none for the rest.
    def throughput(parameters, seconds)
      return {} unless parameters.key?('chunk')

      { 'mib_per_second' => (parameters.fetch('bytes') / seconds / MIB).to_f.round(3) }
    end

    def microseconds(ticks, hz) = (ticks.to_r / hz * 1_000_000).to_f.round(1)

    # The guest's lines in a serial log, the last dropped when a timeout cut it.
    def lines(serial, timed_out:) = XdomainBench.lines(serial, timed_out: timed_out)

    # The report of one run: its context and each cell judged.
    def report(serial, context:, timed_out:)
      judged = BenchMeasurement.boot(lines(serial, timed_out: timed_out), asked, timed_out: timed_out)
      cells = judged.fetch(:cells).map do |cell|
        { 'operation' => cell.operation, 'parameters' => cell.conditions.parameters, 'status' => cell.status,
          'reason' => cell.reason, **figures(cell) }.compact
      end
      { 'benchmark' => BENCHMARK, 'context' => context, 'cells' => cells, 'refused' => judged.fetch(:refused),
        'complete' => cells.all? { |cell| %w[measured unsupported].include?(cell['status']) } }
    end

    private_class_method :microseconds, :throughput

    # One run on QEMU: the medium's boot with the checkpoints above, then its report, written
    # to build/bench/fs-<time>/result.json. The context names the host, accelerator, QEMU
    # version, the booted image's SHA-256, the compiler and ERTS's build flags
    # (BenchG3#build_record, read before the boot), the workload and the file system.
    class Run
      ACCEL = 'hvf'

      def initialize(root:, runner: Runner.new(owner_root: root, log_dir: File.join(root, 'build/logs')), file_system: 'unknown')
        @root = File.realpath(root)
        @runner = runner
        @file_system = file_system
        @bench = Bench.new(root: @root, runner: @runner)
      end

      def call(jobs: 4)
        build_record = BenchG3.new(root: @root, runner: @runner).build_record(nil)
        beams = MODULES.to_h { |name| [name, @bench.compile_beam(name: name)] }
        steps = FsBench.exchanges(beams.transform_values(&:bytes), FsBench.asked)
        booted = MediumBoot::Run.new(root: @root, runner: @runner).system_shell_boot(jobs: jobs) { |shell| FsBench.checkpoints(shell, steps) }
                          .merge(workload: beams.transform_values(&:sha256))
        serial = File.binread(File.expand_path(booted.fetch(:serial), @root))
        write(FsBench.report(serial, context: context(booted, build_record), timed_out: !booted[:timed_out].nil?))
      end

      private

      def context(booted, build_record)
        { 'host' => @bench.host_description, 'platform' => 'qemu-virt', 'accelerator' => ACCEL, 'cpus' => booted.fetch(:cpus),
          'qemu' => booted[:qemu_version], 'image_sha256' => booted[:image_sha256],
          'compiler' => build_record.fetch('compiler'), 'erts_build_flags' => build_record.fetch('flags'),
          'workload' => booted.fetch(:workload), 'file_system' => @file_system, 'baseline' => 'none', 'serial' => booted.fetch(:serial),
          'timed_out' => booted[:timed_out] }.compact
      end

      def write(report)
        stamp = "fs-#{Time.now.utc.strftime('%Y%m%dT%H%M%S')}-#{Random.bytes(4).unpack1('H*')}"
        directory = OutputDirectory.prepare(root: @root, path: File.join(@root, 'build/bench', stamp))
        path = File.join(directory, 'result.json')
        File.write(path, "#{JSON.pretty_generate(report)}\n")
        report.merge('report' => path)
      end
    end
  end
end
