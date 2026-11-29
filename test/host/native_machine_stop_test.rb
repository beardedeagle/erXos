# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require_relative '../../tools/lib/erx/native_machine_stop'

# The native_machine_stop judge's hold on the record's trace tail (docs/design-debugger.md,
# "The record's trace tail"): each written ring gives the newest of its records up to an
# equal share, so a CPU's count follows from what its ring held, not from a fixed number.
# Each seeded tail below is what a broken writer gives, and the judge must name its CPU.
class NativeMachineStopTest < Minitest::Test
  M = Erx::NativeMachineStop
  STOPPED = %w[stopped stopped leader stopped].freeze
  UPTIME = 3_000_000_000

  # A record holding, for each CPU, the ring indices given, oldest first.
  def record(indices, time_ns: 1000)
    trace = indices.flat_map do |cpu, list|
      list.map { |index| { 'cpu' => cpu, 'seq' => 2 * index + 2, 'time_ns' => time_ns } }
    end
    { 'trace' => trace, 'uptime_ns' => UPTIME }
  end

  def test_short_and_empty_rings_give_what_they_held
    assert_empty M.trace_problems(record({ 0 => [0, 1] }), STOPPED)
    assert_empty M.trace_problems(record({ 0 => [0, 1, 2], 2 => (40..55).to_a }), STOPPED)
  end

  def test_four_full_rings_give_a_share_of_eight_each
    assert_empty M.trace_problems(record((0..3).to_h { |cpu| [cpu, (100..107).to_a] }), STOPPED)
  end

  def test_a_cpu_that_did_not_answer_may_have_lost_records
    states = %w[stopped stopped leader unanswered]
    assert_empty M.trace_problems(record({ 0 => (10..25).to_a, 3 => [12, 14] }), states)
  end

  # name => [the tail a broken writer gives, the CPU the judge must name]
  SEEDS = {
    'a share one short of a full ring' => [{ 0 => (101..107).to_a, **(1..3).to_h { |cpu| [cpu, (100..107).to_a] } }, 0],
    'a record skipped from a quiet ring' => [{ 0 => [0, 1, 3] }, 0],
    'more than a share' => [{ 0 => (0..8).to_a, 1 => (0..23).to_a }, 1]
  }.freeze

  SEEDS.each do |name, (indices, cpu)|
    define_method("test_seed_#{name.tr(' ', '_')}") do
      problems = M.trace_problems(record(indices), STOPPED)
      assert(problems.any? { |line| line.start_with?("trace of cpu #{cpu} ") }, "#{name}: #{problems}")
    end
  end

  def test_a_tail_the_writer_skipped_is_named
    assert_equal ['trace empty'], M.trace_problems(record({}), STOPPED)
  end

  # The judge's hold on a waiting CPU's lock (docs/design-debugger.md, "The record's CPU
  # entries"): its aux is the address of the lock the variant names, from llvm-nm's
  # listing, in which a file-static C++ variable carries the _ZL mangling.
  LISTING = "_ZL30__libc_backend_printf_spinlock d ffff00008004a0a8 8\n" \
            "erx_test_stop_spin_lock B ffff000080052000 8\n_ZL3abcd d ffff000080000000 8\nmain T 1000\n"
  SPIN = M::VARIANTS.find { |variant| variant.name == 'spin-held' }
  SPIN_STATES = %w[stopped waiting leader unanswered].freeze
  STOPPED_RUN = M::VARIANTS.first
  # Rcu::_rcu, the global RCU state, 0x28 bytes, whose lock is at 0x11 in it.
  RCU_LISTING = "_ZN3Rcu4_rcuE D ffff00008004a0b0 28\n#{LISTING}"

  def entries(aux)
    { 'cpus' => [0, aux, 0, 0].each_with_index.map { |word, cpu| { 'cpu' => cpu, 'aux' => word } } }
  end

  def test_the_listing_gives_each_symbol_by_its_c_name
    symbols = M.kernel_symbols(LISTING)
    assert_equal 0xffff00008004a0a8...0xffff00008004a0b0, symbols.fetch(M::PRINTF_LOCK)
    assert_equal 0xffff000080052000...0xffff000080052008, symbols.fetch('erx_test_stop_spin_lock')
    assert_equal 0xffff000080000000...0xffff000080000008, symbols.fetch('_ZL3abcd')
    assert_equal 0x1000...0x1000, symbols.fetch('main')
  end

  def test_a_waiting_cpu_on_the_variants_lock_passes
    assert_empty M.lock_problems(entries(0xffff000080052000), SPIN_STATES, SPIN, M.kernel_symbols(LISTING))
    assert_empty M.lock_problems(entries(0), STOPPED, STOPPED_RUN, {})
  end

  # The stopped run: a CPU the request wakes from tickless idle takes RCU's lock with
  # interrupts masked before the request's handler runs, so where two wake at once the
  # one that waits answers `waiting` on that lock, inside Rcu::_rcu (its Spin_lock member).
  def test_a_cpu_the_request_woke_may_answer_from_rcus_lock
    states = %w[stopped waiting leader waiting]
    assert_empty M.state_problems(states, STOPPED_RUN)
    assert_empty M.lock_problems({ 'cpus' => [0, 0xffff00008004a0c1, 0, 0xffff00008004a0b0].map { |aux| { 'aux' => aux } } },
                                 states, STOPPED_RUN, M.kernel_symbols(RCU_LISTING))
  end

  # Seeds: in the stopped run a CPU that did not answer, one waiting on another lock, and
  # one waiting just past RCU's state; a leader where another CPU should be.
  def test_the_stopped_run_refuses_an_unanswered_cpu_or_another_lock
    assert_equal ['cpu 1 unanswered'], M.state_problems(%w[stopped unanswered leader stopped], STOPPED_RUN)
    assert_equal ['cpu 3 leader'], M.state_problems(%w[stopped stopped leader leader], STOPPED_RUN)
    assert_equal ['no cpu stopped'], M.state_problems(%w[waiting waiting leader waiting], STOPPED_RUN)
    states = %w[stopped waiting leader stopped]
    [0, 0xffff00008004a0a8, 0xffff00008004a0d8].each do |aux|
      assert_equal [format('cpu 1 lock 0x%x, not in _ZN3Rcu4_rcuE at 0xffff00008004a0b0', aux)],
                   M.lock_problems(entries(aux), states, STOPPED_RUN, M.kernel_symbols(RCU_LISTING))
    end
  end

  # Seeds: the lock's address not recorded, another lock's, and a kernel without the symbol.
  def test_a_waiting_cpu_on_another_address_is_named
    symbols = M.kernel_symbols(LISTING)
    [0, 0xffff00008004a0a8].each do |aux|
      assert_equal [format('cpu 1 lock 0x%x, not in erx_test_stop_spin_lock at 0xffff000080052000', aux)],
                   M.lock_problems(entries(aux), SPIN_STATES, SPIN, symbols)
    end
    assert_equal ['no single symbol erx_test_stop_spin_lock'], M.lock_problems(entries(0), SPIN_STATES, SPIN, {})
    twice = M.kernel_symbols("_ZL23erx_test_stop_spin_lock b ffff000080060000 8\n#{LISTING}")
    assert_equal ['no single symbol erx_test_stop_spin_lock'], M.lock_problems(entries(0xffff000080052000), SPIN_STATES, SPIN, twice)
  end

  def test_a_record_newer_than_the_stop_is_named
    assert_includes M.trace_problems(record({ 0 => [0] }, time_ns: UPTIME + 1), STOPPED), '1 trace records newer than the stop'
  end
end
