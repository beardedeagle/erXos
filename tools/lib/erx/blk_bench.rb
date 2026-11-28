# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'json'
require 'time'
require 'securerandom'
require_relative 'bench'
require_relative 'board_log'
require_relative 'bench_g3'
require_relative 'bench_guest'
require_relative 'bench_measurement'
require_relative 'bench_suite'
require_relative 'error'
require_relative 'medium_boot'
require_relative 'native_bench'
require_relative 'output_directory'
require_relative 'production_image'
require_relative 'raspi4b_shell'
require_relative 'xdomain_bench'

module Erx
  # tools/erx bench blk (docs/design-storage.md, "Performance"): the block driver's
  # throughput and request rate through the storage domain's data window, the cells of
  # the blk boot (benches/blk.rb). On the board and on QEMU's raspi4b it runs as a system
  # set (SystemBench, docs/design-bench.md, "The system set"): a development test image
  # whose command line starts erx_bench_boot, which writes the driver's start line from
  # the kernel log, then the lines erx_bench_hist:run/1 answers at the storage domain's
  # node (one CLOCK line, then the BENCH lines BenchMeasurement.boot judges), each
  # between naming lines, and resets. Nothing is typed. On QEMU's virt, which boots a
  # release medium and has no test medium yet (TODO.md), the harness still types: at the
  # system's command shell it asks the kernel log for the driver's start line, then at
  # the system's Erlang shell it loads the two guests into the storage domain by erpc and
  # runs them there.
  #
  # Everything the guest prints is untrusted: the BENCH and CLOCK lines go through
  # BenchMeasurement, and the driver's start line is matched whole by START_LINES, each
  # number bounded, or reported unknown. The report holds no guest text.
  #
  # It boots QEMU's virt (virtio-blk on a release medium, under HVF, MediumBoot) or
  # raspi4b (the system set, the SD card on EMMC2's bus, under TCG, Raspi4bShell); a
  # board's boots are the walk's (`tools/erx bench blk --env pi4-4gb-erxos`).
  module BlkBench
    BOOT = 'blk'
    BENCHMARK = 'blk'
    MODULES = %w[erx_bench_hist erx_blk_bench].freeze
    # The shell variable that holds the storage domain's node once found.
    NODE = 'BlkN'
    # The storage domain's node, where the system set's plan runs the guests.
    NODE_NAME = 'storage@erxos'
    FIND_NODE = "#{NODE} = hd(#{Raspi4bShell::STORAGE_NODES}).\r"
    NODE_ANSWER = /\A#{ProductionImage::Run::SHELL_PROMPT}'?storage@[a-z0-9_.-]{1,64}'?\r*\n\z/n
    DONE = 'erx: bench: done'
    LOAD_SECONDS = 120
    # A cell's work under TCG on raspi4b's SD model is the slowest the harness waits for.
    ERPC_SECONDS = 3600
    RUN_SECONDS = ERPC_SECONDS + 60
    START_QUERY = 'erx_blk: '
    # The driver's start lines, each matched whole after the kernel log record's header,
    # its numbers bounded: the SD card's as the SD probe reads it (Raspi4bShell::CARD_TEXT),
    # and virtio-blk's as erx_blk_virtio's init/1 logs it ("virtio-mmio version ~b,
    # capacity ~b sectors", behind its log prefix), which nothing else here reads.
    START_TEXTS = {
      'sdhci' => Raspi4bShell::CARD_TEXT,
      'virtio_mmio' => 'erx_blk: virtio-mmio version (?<version>[0-9]{1,3}), capacity (?<sectors>[0-9]{1,15}) sectors'
    }.freeze
    # Each start line as a whole kernel log record, and the checkpoint that waits for either.
    START_LINES = START_TEXTS.transform_values { |text| Raspi4bShell.kernel_log_line(text) }.freeze
    START_LINE = Raspi4bShell.kernel_log_line("(?:#{START_TEXTS.values.join('|')})")
    SECTOR_BYTES = 512

    module_function

    def benchmark = BenchSuite.benchmark(BENCHMARK)

    # What the boot asks of its guest: every blk cell at its landing profile, on the counter.
    def asked
      BenchMeasurement::Asked.new(benchmarks: [NativeBench.wanted(benchmark, boot: BOOT)], clock: 'counter', pairs: [])
    end

    # The map erx_blk_bench:cells/2 takes, from the declared cells and their profile.
    def arguments(asked)
      wanted = asked.find(BENCHMARK)
      profile = only(wanted.cells.map { |cell| wanted.profiles.fetch(cell.operation) }, 'blk cells mix profiles')
      parameters = wanted.cells.map(&:parameters)
      requests = only(parameters.map { |given| given.fetch('requests') }.reject { |count| count == 1 }, 'blk asks two sequential lengths')
      scratch = only(parameters.map { |given| given.fetch('scratch') }, 'blk asks two scratch regions')
      sizes = parameters.map { |given| given.fetch('sectors') }.uniq
      "\#{warmup=>#{profile.warmup},samples=>#{profile.samples},requests=>#{requests},scratch=>#{scratch},sizes=>[#{sizes.join(',')}]}"
    end

    def run_line(asked)
      "[io:put_chars([BlkL,$\\n])||BlkL<-erpc:call(#{NODE},erx_bench_hist,run,[[{erx_blk_bench,#{arguments(asked)}}]]," \
        "#{ERPC_SECONDS * 1000})],io:format(\"#{DONE}~n\").\r"
    end

    # Everything typed at the system's Erlang shell, each with the answer that says it was
    # handled: the storage node's lookup, each module's load lines, then the run line.
    def exchanges(beams, asked)
      loads = MODULES.each_with_index.flat_map do |name, index|
        lines = BenchGuest.load_lines(beams.fetch(name), module_name: name, prefix: "Blk#{index}x", node: NODE)
        lines.each_with_index.map do |line, step|
          answer = step == lines.size - 1 ? BenchGuest::BEAM_DIGEST : BenchGuest::SHELL_OK
          BenchGuest::Exchange.new("load-#{name}-#{step}", line, answer, LOAD_SECONDS)
        end
      end
      [BenchGuest::Exchange.new('storage-node', FIND_NODE, NODE_ANSWER, LOAD_SECONDS), *loads,
       BenchGuest::Exchange.new('cells', run_line(asked), /\A#{Regexp.escape(DONE)}\r*\n\z/n, RUN_SECONDS)]
    end

    # A boot's details from its own bytes (BoardLog::Boot's own), as a board record holds
    # them: the driver's start line its boot logged.
    def details(own) = { 'driver' => driver(own) }

    # The checkpoints from the system's command shell point on: the kernel log query, the
    # Erlang shell, then each exchange.
    def checkpoints(shell, steps)
      start = { name: 'driver-start', pattern: START_LINE, seconds: LOAD_SECONDS, type: ProductionImage::Run::ERL_LINE }
      [shell.merge(type: Raspi4bShell.kernel_log(START_QUERY)).freeze, start.freeze,
       ProductionImage::Run::ERLANG_SHELL.merge(seconds: LOAD_SECONDS, type: steps.first.line).freeze,
       *BenchGuest.answers(steps)].freeze
    end

    # The driver's start line in a serial log, as its fields: the last one the log holds,
    # since a driver restart logs another, or unknown.
    def driver(serial)
      found = serial.b.split(/(?<=\n)/n).filter_map do |line|
        START_LINES.each_pair.lazy.filter_map { |transport, pattern| pattern.match(line)&.then { |match| [transport, match] } }.first
      end
      return { 'status' => 'unknown', 'reason' => 'the log holds no start line of the block driver' } if found.empty?

      transport, match = found.last
      fields = match.named_captures.to_h { |name, value| [name, name == 'capacity' ? value : Integer(value, 10)] }
      { 'status' => 'known', 'transport' => transport, **fields }
    end

    # A cell's figures from its raw samples: the median and the maximum in microseconds,
    # and at the median the throughput (MiB/s) of a sample's requests, or for a cell of
    # one request a sample the request rate (requests a second). A cell without samples,
    # or whose median is zero ticks, which no request takes, has none.
    def figures(cell)
      raw = cell.detail['raw']
      return {} unless cell.status == 'measured' && raw.is_a?(Array) && !raw.empty?

      hz = cell.detail.fetch('frequency_hz')
      median = raw.sort[(raw.size - 1) / 2]
      return {} unless median.positive?

      seconds = median.to_r / hz
      sectors, requests = cell.conditions.parameters.values_at('sectors', 'requests')
      { 'median_us' => microseconds(median, hz), 'max_us' => microseconds(raw.max, hz), **rate(sectors, requests, seconds) }
    end

    def microseconds(ticks, hz) = (ticks.to_r / hz * 1_000_000).to_f.round(1)

    def rate(sectors, requests, seconds)
      return { 'iops' => (1 / seconds).to_f.round(1) } if requests == 1

      { 'mib_per_second' => (sectors * requests * SECTOR_BYTES / seconds / (1 << 20)).to_f.round(3) }
    end

    # The guest's lines in a serial log, the last dropped when a timeout cut it.
    def lines(serial, timed_out:) = XdomainBench.lines(serial, timed_out: timed_out)

    # The report of one run: its context, the driver's start line and each cell judged.
    # A system set's driver line is read only between the boot's naming lines.
    def report(serial, context:, timed_out:, named: false)
      judged = BenchMeasurement.boot(lines(serial, timed_out: timed_out), asked, timed_out: timed_out)
      cells = judged.fetch(:cells).map do |cell|
        { 'operation' => cell.operation, 'sectors' => cell.conditions.parameters.fetch('sectors'),
          'requests' => cell.conditions.parameters.fetch('requests'), 'status' => cell.status, 'reason' => cell.reason,
          **figures(cell) }.compact
      end
      { 'benchmark' => BENCHMARK, 'context' => context, 'driver' => driver(named ? BoardLog.interval(serial) : serial), 'cells' => cells,
        'refused' => judged.fetch(:refused), 'complete' => cells.all? { |cell| %w[measured unsupported].include?(cell['status']) } }
    end

    def only(values, mixed) = values.uniq.then { |found| found.one? ? found.first : raise(Error, mixed) }
    private_class_method :only, :microseconds, :rate

    # One run on QEMU: the platform's boot with the checkpoints above, then its report,
    # written to build/bench/blk-<platform>-<time>/result.json. The context names the
    # host, accelerator, QEMU version, the booted image's SHA-256, the compiler and ERTS's
    # build flags (BenchG3#build_record, read before the boot), the workload and baseline.
    class Run
      PLATFORMS = { 'qemu-virt' => 'hvf', 'raspi4b' => 'tcg' }.freeze

      def initialize(root:, runner: Runner.new(owner_root: root, log_dir: File.join(root, 'build/logs')))
        @root = File.realpath(root)
        @runner = runner
        @bench = Bench.new(root: @root, runner: @runner)
      end

      def call(platform:, jobs: 4)
        accel = PLATFORMS.fetch(platform) { raise Error, "bench blk boots #{PLATFORMS.keys.join(' or ')}, not #{platform}" }
        build_record = BenchG3.new(root: @root, runner: @runner).build_record(nil)
        named = platform == 'raspi4b'
        booted = named ? system_set_boot(jobs: jobs) : typed_boot(jobs: jobs)
        serial = File.binread(File.expand_path(booted.fetch(:serial), @root))
        # The starter's deadline form ends the transcript as its done form does.
        timed_out = !booted[:timed_out].nil? || (named && !NativeBench.timed_out(serial).nil?)
        context = context(platform: platform, accel: accel, workload: booted.fetch(:workload), build_record: build_record, booted: booted)
        write(BlkBench.report(serial, context: context, timed_out: timed_out, named: named), platform)
      end

      private

      # The run's conditions: the host and machine, what the boot reported (QEMU's version,
      # the booted image's SHA-256, the serial log, the timeout that cut it), the build
      # record read before it, the SHA-256 of each module the boot ran, and the baseline.
      def context(platform:, accel:, workload:, build_record:, booted:)
        { 'host' => @bench.host_description, 'platform' => platform, 'accelerator' => accel, 'cpus' => booted.fetch(:cpus),
          'qemu' => booted[:qemu_version], 'image_sha256' => booted[:image_sha256],
          'compiler' => build_record.fetch('compiler'), 'erts_build_flags' => build_record.fetch('flags'),
          'workload' => workload, 'baseline' => 'none',
          'serial' => booted.fetch(:serial), 'timed_out' => booted[:timed_out], 'boot_name' => booted[:name],
          'command_line' => booted[:command_line] }.compact
      end

      # The system set for raspi4b, booted with a random boot name on its entry's line, as
      # the board's walk boots it.
      def system_set_boot(jobs:)
        shell = Raspi4bShell.new(root: @root, runner: @runner)
        laid = SystemBench::Sets.new(root: @root, platform: shell.platform, runner: @runner).call(BENCHMARK, jobs: jobs)
        shell.system_set_boot(laid, name: SecureRandom.hex(16), jobs: jobs).merge(workload: laid.image_beams)
      end

      def typed_boot(jobs:)
        beams = MODULES.to_h { |name| [name, @bench.compile_beam(name: name)] }
        steps = BlkBench.exchanges(beams.transform_values(&:bytes), BlkBench.asked)
        MediumBoot::Run.new(root: @root, runner: @runner).system_shell_boot(jobs: jobs) { |shell| BlkBench.checkpoints(shell, steps) }
                       .merge(workload: beams.transform_values(&:sha256))
      end

      def write(report, platform)
        directory = OutputDirectory.prepare(root: @root, path: File.join(@root, 'build/bench', "blk-#{platform}-#{Time.now.utc.strftime('%Y%m%dT%H%M%SZ')}"))
        path = File.join(directory, 'result.json')
        File.write(path, "#{JSON.pretty_generate(report)}\n")
        report.merge('report' => path)
      end
    end
  end
end
