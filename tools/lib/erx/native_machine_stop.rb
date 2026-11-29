# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require_relative 'boot_image'
require_relative 'build_kind'
require_relative 'crash_frame'
require_relative 'fiasco'
require_relative 'platform'
require_relative 'qemu'
require_relative 'runner'

module Erx
  # The stop of the machine on Fiasco (docs/design-debugger.md, "The stop"). A test
  # kernel built with one more define panics on CPU 2 of four, three seconds into
  # the boot, when every CPU has been admitted and the system runs. Its crash record
  # must name CPU 2 as the leader of a census over four CPUs. In the `stopped` run
  # each of the other three is stopped: it took the debug interrupt, published the
  # registers that interrupt found, and parked. In the `lock-held` run CPU 3 takes
  # the console's printf lock just before the panic and spins with interrupts masked
  # without letting go: it never answers, the leader's bounded take of the lock fails,
  # and the report must still be printed, its first line naming CPU 3 and the lock
  # not taken. CPU 1 waits for that lock with interrupts masked, so only the check
  # of the stop word in the lock's wait can answer for it: it must be `waiting`. The
  # machine then ends by a reset. A kernel without the stop prints its panic and
  # records no CPU entries, or none at all; one whose stop waits for the lock prints
  # nothing.
  module NativeMachineStop
    MEMORY_MIB = 512
    CPUS = 4
    LEADER = 2
    # The seeded panic's message (fiasco/kernel/src/kern/app_cpu_thread.cpp).
    # The seed's message as the report prints it, its tab and escape escaped.
    REASON = 'machine stop seed on CPU 2\x09\x1B[0m'
    # The leader's wait runs out in its reset, which the end line names.
    END_LOCK_WAIT = /^erx: end lock wait at reset\r?$/n

    # One test kernel: its defines, the state each CPU must have, by number, or nil
    # where `stopped`, `waiting` or `unanswered` is right, and the census line the
    # report must begin with, if any.
    # A run's end: the reset's line, or for leader-wait the leader's bounded
    # wait for the printf lock CPU 3 holds, after which it parks and the
    # harness ends the guest at that line.
    Variant = Data.define(:name, :defines, :states, :census_line, :end_line) do
      def initialize(end_line: CrashFrame::RESET_LINE, **fields) = super
      def machine_end? = end_line == CrashFrame::RESET_LINE
    end

    LOCK_HELD_CENSUS = /^erx: kernel stop: census incomplete: unanswered( \d)* 3\b[^\n]*; console lock not taken\r?$/n

    VARIANTS = [
      Variant.new(name: 'stopped', defines: ['-DERX_TEST_MACHINE_STOP'].freeze,
                  states: %w[stopped stopped leader stopped].freeze, census_line: nil),
      Variant.new(name: 'lock-held',
                  defines: ['-DERX_TEST_MACHINE_STOP', '-DERX_TEST_MACHINE_STOP_LOCK_HELD'].freeze,
                  states: [nil, 'waiting', 'leader', 'unanswered'].freeze,
                  census_line: LOCK_HELD_CENSUS),
      Variant.new(name: 'leader-wait',
                  defines: ['-DERX_TEST_MACHINE_STOP', '-DERX_TEST_MACHINE_STOP_LOCK_HELD',
                            '-DERX_TEST_MACHINE_STOP_LEADER_WAIT'].freeze,
                  states: [nil, 'waiting', 'leader', 'unanswered'].freeze,
                  census_line: LOCK_HELD_CENSUS, end_line: END_LOCK_WAIT)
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

      states.each_with_index.filter_map do |state, cpu|
        wanted = variant.states.fetch(cpu)
        allowed = wanted ? [wanted] : %w[stopped waiting unanswered]
        "cpu #{cpu} #{state}" unless allowed.include?(state)
      end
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

    # Holds one run's serial log to the stop. Raises on the first disagreement.
    def judge(serial, variant: VARIANTS.first)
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
        NativeMachineStop.judge(File.binread(File.expand_path(report.fetch('serial_log'), @root)), variant: variant)
      end
    end
  end
end
