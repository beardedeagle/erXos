# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'digest'
require 'json'
require_relative 'abi'
require_relative 'boot_file'
require_relative 'boot_partition'
require_relative 'build_kind'
require_relative 'erlang_apps'
require_relative 'error'
require_relative 'fiasco'
require_relative 'kernel_words'
require_relative 'native_bench'
require_relative 'oracle'
require_relative 'output_directory'
require_relative 'production_image'
require_relative 'runner'
require_relative 'runtime'
require_relative 'blk_bench'
require_relative 'peer_bench'
require_relative 'posix_bench'

module Erx
  # The system set (docs/design-bench.md, "The system set"): a benchmark that needs the
  # development system, blk first, runs on the board from the boot set of a development
  # test image that carries, under GUEST_PATH, its guests, its plan (erx_bench_plan,
  # generated here from the benchmark's declaration) and erx_bench_boot, which the set's
  # command line starts (START_WORDS). Nothing is typed at the console: the image names
  # its boot from the entry's command line and writes the same naming, BENCH and CLOCK
  # lines a bench root's boot writes, so the walk, the console and the log's reader take
  # the set unchanged.
  #
  # The image is test code and is built only through ProductionImage's test entry point,
  # which marks its archive ERX_PACK_TEST_CODE; the kernel refuses such an archive in any
  # build but a development one. check_set refuses a set handed to a board run whose
  # kernel8.img does not carry both marks, before anything is served.
  module SystemBench
    GUEST_PATH = '/test/bench'
    STARTER = 'erx_bench_boot'
    PLAN = 'erx_bench_plan'
    START_WORDS = ['-pa', GUEST_PATH, '-run', STARTER, 'main'].freeze
    # A typed set's image only names its boot; the walk types the run at root's command
    # shell (docs/design-bench.md, "The program rows on the board").
    TYPED_START_WORDS = ['-pa', GUEST_PATH, '-run', STARTER, 'announce'].freeze
    # The typed benchmarks this tree builds: rate joins when erx_peer_bench runs it, and
    # erl and erl-rate when bench/erx_erl_bench.erl exists; steps already knows all four.
    TYPED = %w[posix].freeze
    # A step a typed entry's walk types: line, ending with a carriage return, once it has
    # read the banner after names, the session's command shell's or the Erlang shell's.
    Step = Data.define(:after, :line)
    STEP_BANNERS = %i[session erlang].freeze
    RUN_LINE_BYTES = 70
    BOOT_NAME = /\A[0-9a-f]{32}\z/
    REFUSED = 'a system set runs test code, which only a development test image carries'
    # A benchmark the system set runs: the module that owns its cells (asked, arguments,
    # its driver prefix and its deadline), its guests under bench/ in load order, and the
    # node they run at.
    Declared = Data.define(:owner, :guests, :node)
    ERLC_DEADLINE = 120

    module_function

    def declared?(name) = declarations.key?(name)

    def declared(name) = declarations.fetch(name) { raise Error, "bench: #{name} is not a system benchmark" }

    def declarations = { BlkBench::BENCHMARK => Declared.new(owner: BlkBench, guests: BlkBench::MODULES, node: BlkBench::NODE_NAME) }.freeze

    def typed?(name) = TYPED.include?(name)

    # The words a typed entry's run is given, the QEMU boot's (PeerBench.arguments) with
    # the entry's name last: the one source of the line typed and of what the judge holds
    # the run's CLOCK line to.
    def typed_arguments(name, cpus:, boot_name:)
      raise Error, "bench: #{boot_name.inspect} is not a boot's name" unless BOOT_NAME.match?(boot_name.to_s)

      case name
      in 'posix' | 'rate' then [*PeerBench.arguments(name, cpus: cpus), boot_name]
      in 'erl' | 'erl-rate' then [name, boot_name]
      else raise Error, "bench: #{name} is not a typed benchmark"
      end
    end

    # What a typed entry of name asks of its boot: the run's cells and its words.
    def typed_asked(name, cpus:, boot_name:)
      PeerBench.asked(name, cpus: cpus, clock: 'counter')
               .with(arguments: typed_arguments(name, cpus: cpus, boot_name: boot_name))
    end

    # A typed entry's steps, a pure function of the benchmark, the board's CPU count and
    # the queue's own name for the entry, never bytes read from the board.
    def steps(name, cpus:, boot_name:)
      words = typed_arguments(name, cpus: cpus, boot_name: boot_name)
      lines = if name.start_with?('erl')
                [[:session, 'erl'], [:erlang, "erx_erl_bench:main(#{JSON.generate(words)})."]]
              else
                [[:session, [PosixBench::PROGRAM, *words].join(' ')]]
              end
      lines.map do |after, text|
        raise Error, "bench: #{name}'s run line is longer than #{RUN_LINE_BYTES} bytes" if text.bytesize > RUN_LINE_BYTES

        Step.new(after: after, line: "#{text}\r")
      end.freeze
    end

    # What a system set of name asks of its boots.
    def asked(name) = declared(name).owner.asked

    # The guest's deadline the plan carries, which the walk's end deadline adds its margin to.
    def deadline_seconds(name) = declared(name).owner::ERPC_SECONDS

    # The start words as the set's kernel command line carries them.
    def start_words(words = START_WORDS) = words.map { |word| "#{NativeBench::NAME_WORD}#{word}" }.freeze

    # erx_bench_plan's source for name at what asked asks: one function that returns the
    # plan's data, ASCII and generated, never checked in.
    def plan_source(name, asked: asked(name))
      declared = declared(name)
      owner = declared.owner
      <<~ERLANG
        %% SPDX-License-Identifier: BSD-2-Clause
        %% Generated by tools/lib/erx/system_bench.rb from the #{name} benchmark's declaration
        %% (docs/design-bench.md, "The system set"). Do not edit.
        -module(#{PLAN}).
        -export([plan/0]).

        -spec plan() -> map().
        plan() ->
            \#{guests => [#{declared.guests.join(', ')}],
              node => '#{declared.node}',
              arguments => [{#{declared.guests.last}, #{owner.arguments(asked)}}],
              log_filter => <<"#{owner::START_QUERY}">>,
              deadline_ms => #{owner::ERPC_SECONDS * 1000}}.
      ERLANG
    end

    # Raises unless the set in directory boots a development test image: its kernel8.img's
    # archive carries ERX_PACK_DEVELOPMENT and ERX_PACK_TEST_CODE.
    def check_set(directory, codec:)
      header = BootFile.archive_header(codec: codec, path: File.join(directory, BootPartition::KERNEL))
      marks = codec.member('pack_flags', 'development') | codec.member('pack_flags', 'test_code')
      raise Error, "bench: #{directory}: #{REFUSED}" unless header.fetch('flags').allbits?(marks)
    end

    # The system set of a benchmark for a board's platform, laid out under
    # NativeBench::BoardSets::DIRECTORY as a bench set is: the development test image with
    # the benchmark's code added, and the development set's files with the bench words
    # (KernelWords.bench) and the start words on its line. Answers Laid: the bench set's
    # facts (NativeBench::BoardSets::Laid, whose root flags are none) and the SHA-256 of
    # each module the image carries under GUEST_PATH, by name.
    Laid = Data.define(:set, :image, :deadline_seconds, :root_flags, :image_beams)

    class Sets
      def initialize(root:, platform:, runner: Runner.new(owner_root: root, log_dir: File.join(root, 'build/logs')),
                     compiler: ENV.fetch('ERX_CLANG', ''), linker: ENV.fetch('ERX_LLD', ''), kernel_words: [],
                     start_words: SystemBench.start_words)
        raise Error, "bench: #{platform.name} boots no boot partition" unless BootPartition.boot_partition_medium?(platform)

        @root = File.expand_path(root)
        @platform = platform
        @runner = runner
        @compiler = compiler
        @linker = linker
        @words = [*KernelWords.bench(kernel_words), *start_words].freeze
      end

      def call(name, jobs: 4)
        fiasco = Fiasco.new(root: @root, runner: @runner, compiler: @compiler)
        fiasco.build_for(@platform, jobs: jobs)
        build = File.join(@root, 'build', "system-bench-#{@platform.name}-#{name}")
        image = image(fiasco, name, build)
        directory = OutputDirectory.fresh(root: @root, path: File.join(@root, NativeBench::BoardSets::DIRECTORY, name))
        set = BootPartition.lay_out_set(root: @root, runner: @runner, platform: @platform, build_kind: BuildKind::DEVELOPMENT,
                                        bootable: image.single, directory: directory, compiler: @compiler, linker: @linker,
                                        kernel_words: @words)
        Laid.new(set: set, image: image, deadline_seconds: SystemBench.deadline_seconds(name), root_flags: nil,
                 image_beams: Dir.glob(File.join(build, 'code', '*.beam')).sort
                                 .to_h { |beam| [File.basename(beam, '.beam'), Digest::SHA256.file(beam).hexdigest] })
      end

      private

      # The development test image with the starter, the plan and the guests added to the
      # system release under GUEST_PATH, each a system file with a compiled receipt.
      def image(fiasco, name, build)
        code = OutputDirectory.prepare(root: @root, path: ProductionImage.clear_directory(root: @root, path: File.join(build, 'code')))
        plan = File.join(code, "#{PLAN}.erl")
        File.write(plan, SystemBench.plan_source(name))
        sources = [*[STARTER, *SystemBench.declared(name).guests].map { |module_name| File.join(@root, 'bench', "#{module_name}.erl") }, plan]
        codec = ABI::Codec.new(ABI::Generator.plan(root: @root).schema)
        added = entries(code, sources, codec)
        machine = ProductionImage::Machine.development(@platform)
        ProductionImage.new(root: @root, runner: @runner, compiler: @compiler, linker: @linker, machine: machine, fiasco: fiasco)
                       .build_test_image(directory: ProductionImage.clear_directory(root: @root, path: File.join(build, 'image')),
                                         added: added)
      end

      def entries(code, sources, codec)
        entries = sources.map { |source| entry(compile(code, source), source, codec) }
        ProductionImage::Added.new(entries: entries.map(&:first), inputs: entries.flat_map(&:last), imports: {})
      end

      def entry(beam, source, codec)
        receipt = "#{beam.delete_suffix('.beam')}.receipt.json"
        File.write(receipt, JSON.pretty_generate('version' => 1, 'kind' => 'compiled', 'artifact' => reference(beam),
                                                 'sources' => [reference(source)]))
        name = File.basename(beam, '.beam')
        [{ 'path' => "system#{GUEST_PATH}/#{name}.beam", 'kind' => codec.member('entry_kind', 'file'),
           'flags' => codec.member('entry_flags', 'system'), 'id' => "system-bench-#{name.tr('_', '-')}", 'artifact' => beam,
           'receipt' => receipt }, [beam, source, receipt]]
      end

      # source's beam, compiled into directory by the stock oracle's erlc with the flags
      # of erXos's own applications.
      def compile(directory, source)
        erlc = File.join(File.dirname(Oracle.new(root: @root, runner: @runner).erl_path(Runtime::HOST_OTP_FLAVOUR)), 'erlc')
        name = File.basename(source, '.erl')
        @runner.run([erlc, *ErlangApps::FLAGS, '-o', directory, source], name: "erlc-system-bench-#{name}",
                                                                          deadline: ERLC_DEADLINE, chdir: @root,
                                                                          env: Oracle::CLEAN_ERLANG_ENV)
        File.join(directory, "#{name}.beam")
      end

      def reference(path) = { 'path' => path.delete_prefix("#{@root}/"), 'sha256' => Digest::SHA256.file(path).hexdigest }
    end

    # A typed set: the posix image of docs/design-bench.md, "How erXos runs the program",
    # built through PosixBench for the board's platform with erx_bench_boot added under
    # GUEST_PATH, laid out as a system set is, its line starting only announce/0. One set
    # serves every typed benchmark; the walk types the one it runs. accel (a key of
    # PeerBench::DEADLINE_FACTORS) is the one fact behind both run deadlines: the one the
    # program is compiled with and the laid set's, which the walk holds the run to. The
    # board's walk runs native; the QEMU stand-in's runs under TCG.
    class TypedSets < Sets
      def initialize(**options) = super(**options, start_words: SystemBench.start_words(TYPED_START_WORDS))

      def call(name, accel:)
        raise Error, "bench: #{name} is not a typed benchmark" unless SystemBench.typed?(name)

        build = File.join(@root, 'build', "typed-bench-#{@platform.name}")
        code = OutputDirectory.prepare(root: @root, path: ProductionImage.clear_directory(root: @root, path: File.join(build, 'code')))
        built = PosixBench.build(root: @root, runner: @runner, compiler: @compiler, linker: @linker, platform: @platform,
                                 accel: accel, added: added_entries(code))
        directory = OutputDirectory.fresh(root: @root, path: File.join(@root, NativeBench::BoardSets::DIRECTORY, 'typed'))
        set = BootPartition.lay_out_set(root: @root, runner: @runner, platform: @platform, build_kind: BuildKind::DEVELOPMENT,
                                        bootable: built.fetch(:built).single, directory: directory, compiler: @compiler,
                                        linker: @linker, kernel_words: @words)
        Laid.new(set: set, image: built.fetch(:built), deadline_seconds: PeerBench.run_deadline(accel), root_flags: nil,
                 image_beams: { STARTER => Digest::SHA256.file(File.join(code, "#{STARTER}.beam")).hexdigest })
      end

      private

      # The image's added entry: STARTER compiled into code.
      def added_entries(code)
        entries(code, [File.join(@root, 'bench', "#{STARTER}.erl")], ABI::Codec.new(ABI::Generator.plan(root: @root).schema))
      end
    end
  end
end
