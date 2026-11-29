# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require_relative 'boot_image'
require_relative 'bounded_file'
require_relative 'build_kind'
require_relative 'crash_frame'
require_relative 'fiasco'
require_relative 'fiasco_toolchain'
require_relative 'platform'
require_relative 'qemu'
require_relative 'runner'

module Erx
  # The stop of the machine on Fiasco (docs/design-debugger.md, "The stop"). A test
  # kernel built with one more define panics on CPU 2 of four, three seconds into
  # the boot, when every CPU has been admitted and the system runs. Its crash record
  # must name CPU 2 as the leader of a census over four CPUs. In the `stopped` run
  # each of the other three is stopped: it took the debug interrupt, published the
  # registers that interrupt found, and parked, or it answered from the wait for RCU's
  # lock that the request itself can cause (RCU_STATE). In the `lock-held` run CPU 3 takes
  # the console's printf lock just before the panic and spins with interrupts masked
  # without letting go: it never answers, the leader's bounded take of the lock fails,
  # and the report must still be printed, its first line naming CPU 3 and the lock
  # not taken. CPU 1 waits for that lock with interrupts masked, so only the check
  # of the stop word in the lock's wait can answer for it: it must be `waiting`, its
  # entry naming the lock's address, which the judge finds in the test kernel's
  # symbols. The machine then ends by a reset. In the `leader-wait` run the leader's
  # reset prints too, so its own wait for that lock must run out and say so. The
  # `spin-held` run is the leader-wait run on a spinlock of the test kernel's instead
  # (erx_test_stop_spin_lock), whose pass sleeps in wfe until an event: CPU 1 waits
  # on it, and the leader's wait on it ends only because each of its passes sets the
  # event the next one waits for. A kernel without the stop prints its panic and
  # records no CPU entries, or none at all; one whose stop waits for the lock prints
  # nothing.
  module NativeMachineStop
    MEMORY_MIB = 512
    # The most of llvm-nm's listing of a test kernel the judge reads.
    SYMBOLS_BYTES = 64 << 20
    CPUS = 4
    LEADER = 2
    # The seeded panic's message (fiasco/kernel/src/kern/app_cpu_thread.cpp).
    # The seed's message as the report prints it, its tab and escape escaped.
    REASON = 'machine stop seed on CPU 2\x09\x1B[0m'
    # The leader's wait runs out in its reset, which the end line names.
    END_LOCK_WAIT = /^erx: end lock wait at reset\r?$/n

    # One test kernel: its defines, the state each CPU must have, by number, or the
    # states one of which it must have, or nil where `stopped`, `waiting` or
    # `unanswered` is right, and the census line the report must begin with, if any.
    # A run's end: the reset's line, or for leader-wait the leader's bounded
    # wait for the printf lock CPU 3 holds, after which it parks and the
    # harness ends the guest at that line.
    # lock is the symbol of the object holding the lock that a CPU waits on where the
    # variant allows it `waiting`, and nil spares it.
    # handled is whether at least one CPU must be `stopped`, so that the request's
    # handler is shown publishing a CPU that took it.
    Variant = Data.define(:name, :defines, :states, :census_line, :end_line, :lock, :handled) do
      def initialize(end_line: CrashFrame::RESET_LINE, lock: nil, handled: false, **fields) = super
      def machine_end? = end_line == CrashFrame::RESET_LINE
    end

    LOCK_HELD_CENSUS = /^erx: kernel stop: census incomplete: unanswered( \d)* 3\b[^\n]*; console lock not taken\r?$/n
    SPIN_HELD_CENSUS = /^erx: kernel stop: census incomplete: unanswered( \d)* 3\b[^\n]*; console lock taken\r?$/n
    # The printf lock, a file-static word of kern/libc_backend_lock.cc.
    PRINTF_LOCK = '__libc_backend_printf_spinlock'
    # Rcu::_rcu, the global RCU state (kern/rcupdate.cpp), whose member _lock is a
    # spinlock. On Arm a CPU that the stop's request wakes from tickless idle takes it
    # with interrupts masked, in Context::leave_tickless_idle's Rcu::leave_idle, before
    # the request's handler runs (Kernel_thread::idle_op), so two idle CPUs the request
    # wakes at once contend for it, and the one that waits parks `waiting` on it.
    RCU_STATE = '_ZN3Rcu4_rcuE'
    # A CPU that answered the census.
    ANSWERED = %w[stopped waiting].freeze

    VARIANTS = [
      Variant.new(name: 'stopped', defines: ['-DERX_TEST_MACHINE_STOP'].freeze,
                  states: [ANSWERED, ANSWERED, 'leader', ANSWERED].freeze, census_line: nil, lock: RCU_STATE,
                  handled: true),
      Variant.new(name: 'lock-held',
                  defines: ['-DERX_TEST_MACHINE_STOP', '-DERX_TEST_MACHINE_STOP_LOCK_HELD'].freeze,
                  states: [nil, 'waiting', 'leader', 'unanswered'].freeze,
                  census_line: LOCK_HELD_CENSUS, lock: PRINTF_LOCK),
      Variant.new(name: 'leader-wait',
                  defines: ['-DERX_TEST_MACHINE_STOP', '-DERX_TEST_MACHINE_STOP_LOCK_HELD',
                            '-DERX_TEST_MACHINE_STOP_LEADER_WAIT'].freeze,
                  states: [nil, 'waiting', 'leader', 'unanswered'].freeze,
                  census_line: LOCK_HELD_CENSUS, end_line: END_LOCK_WAIT, lock: PRINTF_LOCK),
      Variant.new(name: 'spin-held',
                  defines: ['-DERX_TEST_MACHINE_STOP', '-DERX_TEST_MACHINE_STOP_SPIN_HELD',
                            '-DERX_TEST_MACHINE_STOP_LEADER_WAIT'].freeze,
                  states: [nil, 'waiting', 'leader', 'unanswered'].freeze,
                  census_line: SPIN_HELD_CENSUS, end_line: END_LOCK_WAIT, lock: 'erx_test_stop_spin_lock')
    ].freeze

    module_function

    def checkpoints(variant = VARIANTS.first)
      ending = variant.machine_end? ? [] : [{ name: 'end-lock-wait', pattern: variant.end_line, seconds: 30 }.freeze]
      [*Qemu.boot_transcript(memory_mib: MEMORY_MIB),
       { name: 'machine-stop-seed', pattern: /^erx: machine stop seed\r?\n/n, seconds: 30 }.freeze,
       *ending].freeze
    end

    # The report's first part, the text before the crash frame (docs/design-debugger.md,
    # "The stop", step 6): the census line where the variant has one, the panic's
    # message in every form, then one line for each CPU with its state.
    def text_problems(serial, variant, states)
      lines = ["erx: kernel stop: #{REASON}",
               *states.each_with_index.map { |state, cpu| "erx: kernel stop: cpu #{cpu} #{state}" }]
      problems = lines.reject { |line| serial.match?(/^#{Regexp.escape(line)}\b/n) }.map { |line| "text #{line.inspect} missing" }
      if variant.census_line
        problems << 'census line missing' unless variant.census_line.match?(serial)
      elsif serial.match?(/^erx: kernel stop: census /n)
        problems << 'a census line after a complete census'
      end
      problems
    end

    def state_problems(states, variant)
      return ["ncpus #{states.size}"] unless states.size == CPUS

      problems = states.each_with_index.filter_map do |state, cpu|
        wanted = variant.states.fetch(cpu)
        allowed = Array(wanted || %w[stopped waiting unanswered])
        "cpu #{cpu} #{state}" unless allowed.include?(state)
      end
      variant.handled && !states.include?('stopped') ? [*problems, 'no cpu stopped'] : problems
    end

    # The record's trace tail (docs/design-debugger.md, "The record's trace tail"): the
    # rings ever written share its slots equally, and each gives the newest of its records,
    # up to its share. A CPU that answered the census wrote nothing while the stop read its
    # ring, so its records are the ring's own newest, none refused: a whole share, or fewer
    # only when its ring held no more, which then start at its first record (seq 2); either
    # way with no gap. A CPU that did not answer may have lost records at either end, or all
    # of them. None is newer than the stop, and the tail is not empty: three seconds of
    # a running system switch threads on some CPU, so no record at all is a writer that
    # skipped the tail or rings nobody wrote.
    def trace_problems(record, states)
      seqs = record.fetch('trace').group_by { |entry| entry.fetch('cpu') }
                   .transform_values { |entries| entries.map { |entry| entry.fetch('seq') } }
      share = seqs.empty? ? 0 : CrashFrame::TRACE_RECORDS / seqs.size
      problems = states.each_with_index.filter_map do |state, cpu|
        held = seqs.fetch(cpu, [])
        "trace of cpu #{cpu} #{held.size} records, seq #{held.minmax.join('..')}" unless ring_tail?(held, share, answered: state != 'unanswered')
      end
      newer = record.fetch('trace').count { |entry| entry.fetch('time_ns') > record.fetch('uptime_ns') }
      problems << 'trace empty' if seqs.empty?
      newer.zero? ? problems : [*problems, "#{newer} trace records newer than the stop"]
    end

    # Whether one CPU's sequence counts, oldest first, are what its ring gives a share of
    # share: every index once, in a row, at most share of them, and for a CPU that answered,
    # a whole share or the ring's whole content from its first record.
    def ring_tail?(seqs, share, answered:)
      return seqs.size <= share unless answered

      in_a_row = seqs.each_cons(2).all? { |older, newer| newer == older + 2 }
      in_a_row && (seqs.size == share || (seqs.size < share && seqs.fetch(0, 2) == 2))
    end

    # Each CPU in states that is `waiting` where the variant allows it waits on the variant's
    # lock: its entry's aux, the lock's address, lies in that symbol's object among the test
    # kernel's symbols (kernel_symbols), the lock itself or the object it is a member of.
    def lock_problems(record, states, variant, symbols)
      return [] unless variant.lock && states.each_with_index.any? { |state, cpu| state == 'waiting' && variant.states.fetch(cpu) }
      return ["no single symbol #{variant.lock}"] unless symbols[variant.lock]

      object = symbols.fetch(variant.lock)
      entries = record.fetch('cpus', [])
      states.each_with_index.filter_map do |state, cpu|
        aux = entries.fetch(cpu, {}).fetch('aux', 0)
        next unless state == 'waiting' && variant.states.fetch(cpu) && !object.cover?(aux)

        format('cpu %<cpu>d lock 0x%<aux>x, not in %<lock>s at 0x%<address>x', cpu: cpu, aux: aux,
                                                                                lock: variant.lock, address: object.begin)
      end
    end

    # The test kernel's symbols, name => the addresses of its object, from llvm-nm's POSIX
    # listing of its ELF with symbols (fiasco.debug): one line per symbol, its name, type,
    # address and size in hex, a symbol without a size an empty object. A file-static C++ variable goes by its C name, without the internal
    # linkage's mangling _ZL<length>, and a name the listing gives twice has no address.
    def kernel_symbols(listing)
      listing.each_line.each_with_object({}) do |line, symbols|
        name, _type, value, size = line.split
        next unless value&.match?(/\A\h{1,16}\z/) && (size.nil? || size.match?(/\A\h{1,16}\z/))

        key = c_name(name)
        address = value.to_i(16)
        symbols[key] = symbols.key?(key) ? nil : address...(address + (size || '0').to_i(16))
      end
    end

    def c_name(name)
      match = /\A_ZL(\d{1,4})(.+)\z/.match(name)
      match && match[2].size == match[1].to_i ? match[2] : name
    end
    private_class_method :c_name

    # Holds one run's serial log to the stop, and each waiting CPU's lock to the test
    # kernel's symbols. Raises on the first disagreement.
    def judge(serial, variant: VARIANTS.first, symbols: {})
      result = CrashFrame.read(serial)
      raise Error, "machine stop #{variant.name}: #{CrashFrame.report(result).join(' / ')}" unless result.status == :valid

      record = result.record
      states = record.fetch('cpus', []).map { |entry| CrashFrame::STATES.fetch(entry.fetch('state')).to_s }
      problems = []
      problems << "cause #{record.fetch('cause')}" unless record.fetch('cause') == CrashFrame::CODEC.constant('crash_cause_panic')
      problems << "cpu #{record.fetch('cpu')}" unless record.fetch('cpu') == LEADER
      problems << "ncpus #{record.fetch('ncpus', 0)}" unless record.fetch('ncpus', 0) == CPUS
      problems.concat(state_problems(states, variant))
      problems.concat(trace_problems(record, states))
      problems.concat(lock_problems(record, states, variant, symbols))
      problems << "no #{variant.machine_end? ? 'reset' : 'end lock wait'}" unless variant.end_line.match?(serial)
      problems.concat(text_problems(serial, variant, states))
      raise Error, "machine stop #{variant.name}: the record's #{problems.join('; ')} disagree" unless problems.empty?

      record
    end

    class Run
      def initialize(root:, runner: Runner.new(owner_root: root, log_dir: File.join(root, 'build/logs')),
                     compiler: ENV.fetch('ERX_CLANG', ''), linker: ENV.fetch('ERX_LLD', ''), platform: Platform.development(root))
        @root = File.expand_path(root)
        @platform = platform
        @runner = runner
        @compiler = compiler
        @linker = linker
        @build = File.join(@root, 'build/native-machine-stop')
      end

      # Boots each variant's image under accel on four CPUs, on its test kernel built
      # from the tree's sources, judges its serial log and returns the records by
      # variant name. The real kernel's build must have run, or does when build is true.
      def call(accel:, jobs: 4, build: true, remote: nil, variants: VARIANTS)
        fiasco = Fiasco.new(root: @root, runner: @runner, compiler: @compiler)
        fiasco.build(jobs: jobs) if build
        variants.to_h { |variant| [variant.name, run_variant(fiasco, variant, accel: accel, jobs: jobs, remote: remote)] }
      end

      private

      def run_variant(fiasco, variant, accel:, jobs:, remote:)
        kernel = fiasco.build_test_kernel(name: "machine-stop-#{variant.name}", defines: variant.defines, jobs: jobs)
        image = BootImage.new(root: @root, runner: @runner, compiler: @compiler, linker: @linker, kernel: kernel)
                         .build(directory: File.join(@build, variant.name, 'image'))
        report = Qemu.new(root: @root, runner: @runner)
                     .run(platform: @platform, accel: accel, cpus: CPUS, remote: remote, image: image.single,
                          memory_mib: MEMORY_MIB, checkpoints: NativeMachineStop.checkpoints(variant),
                          machine_end: variant.machine_end?)
        NativeMachineStop.judge(File.binread(File.expand_path(report.fetch('serial_log'), @root)), variant: variant,
                                symbols: symbols(kernel, variant))
      end

      # The symbols of the test kernel's ELF with symbols, which its build leaves
      # beside it.
      def symbols(kernel, variant)
        nm = FiascoToolchain.new(compiler: @compiler, linker: @linker).program('nm')
        result = @runner.run([nm, '--defined-only', '--format=posix', "#{kernel}.debug"],
                             name: "machine-stop-#{variant.name}-symbols", deadline: 60)
        NativeMachineStop.kernel_symbols(BoundedFile.read(result.fetch('log'), maximum: SYMBOLS_BYTES))
      end
    end
  end
end
