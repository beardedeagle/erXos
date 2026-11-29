# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'json'
require 'minitest/autorun'
require_relative '../../tools/lib/erx/fs_bench'

# tools/erx bench fs's pure parts (Erx::FsBench): the boot asks for every declared cell on
# the counter; the run line passes the guest the landing profile and each cell's declared
# parameters; every module loads into the system's Erlang shell before the run line; and
# the report judges the guest's lines through BenchMeasurement and derives each measured
# cell's rate, and a file-moving cell's throughput, from its samples.
class FsBenchTest < Minitest::Test
  Bench = Erx::FsBench
  HZ = 1_000_000
  OPERATIONS = %w[seq-write seq-read append-sync append-small create-small dir-lookup dir-list].freeze

  def test_the_boot_asks_for_every_operation_on_the_counter
    asked = Bench.asked
    assert_equal OPERATIONS, asked.cells.map { |_, declared| declared.operation }
    assert_equal 'counter', asked.clock
    assert_empty asked.pairs
  end

  def test_the_run_line_passes_the_profile_and_each_cells_declared_parameters
    expensive = Erx::NativeBench::LANDING_PROFILES.fetch('expensive')
    line = Bench.run_line(Bench.asked)
    assert_includes line, "erx_bench_hist:run([{erx_fs_bench,\#{warmup=>#{expensive.warmup},samples=>#{expensive.samples}," \
                          'directory=><<"/data/erx-bench-fs">>,cells=>['
    assert_includes line, '#{operation=><<"seq-write">>,parameters=>#{bytes=>1048576,chunk=>65536}}'
    assert_includes line, '#{operation=><<"dir-list">>,parameters=>#{entries=>2001}}'
  end

  def test_every_module_loads_into_the_shell_before_the_run_line
    steps = Bench.exchanges({ 'erx_bench_hist' => 'a'.b, 'erx_fs_bench' => 'b'.b }, Bench.asked)
    loads = steps.select { |step| step.name.start_with?('load-') && step.line.include?('load_binary') }
    assert_equal %w[erx_bench_hist erx_fs_bench], loads.map { |step| step.line[/\{module,([a-z_]+)\}/, 1] }
    refute(loads.any? { |step| step.line.include?('erpc') })
    assert_equal 'cells', steps.last.name
  end

  def clock = Erx::BenchMeasurement.sealed("CLOCK #{JSON.generate('clock' => 'counter', 'frequency_hz' => HZ, 'increment' => 1, 'read_cost' => 1,
                                     'wait_rounding' => 1000, 'cycles_per_tick' => 'unknown', 'pairs' => [])}")

  # A BENCH line as erx_bench_hist:cell/2 builds one, every sample value ticks.
  def bench(operation, parameters, status: 'measured', value: 50, reason: nil)
    samples = status == 'measured' ? [value] * 100 : []
    fields = { 'benchmark' => 'fs', 'operation' => operation,
               'conditions' => { 'load' => 'idle', 'placement' => 'runtime', 'clock' => 'counter', 'batch' => 1, 'parameters' => parameters },
               'frequency_hz' => HZ, 'status' => status, 'samples' => samples.size,
               'histogram' => samples.empty? ? [] : [[value, value, samples.size]],
               'largest' => samples.each_with_index.first(16).map { |sample, index| [index, sample] },
               'counts' => { 'lost' => 0, 'early' => 0, 'missed' => 0 }, 'raw' => samples }
    fields.merge!('min' => value, 'max' => value) unless samples.empty?
    fields['reason'] = reason if reason
    Erx::BenchMeasurement.sealed("BENCH #{JSON.generate(fields)}")
  end

  def cells(report) = report.fetch('cells').to_h { |cell| [cell.fetch('operation'), cell] }

  def test_the_report_gives_a_file_cells_throughput_and_every_cells_rate
    serial = [clock, bench('seq-read', { 'bytes' => 1 << 20, 'chunk' => 65_536 }), bench('append-sync', { 'bytes' => 4096 }),
              bench('dir-list', { 'entries' => 2001 }, status: 'failed', reason: 'a listing failed: eio')]
             .map { |line| "#{line}\r\n" }.join
    report = Bench.report(serial, context: {}, timed_out: false)
    found = cells(report)
    # One MiB in 50 us; one append in 50 us.
    assert_equal({ 'median_us' => 50.0, 'max_us' => 50.0, 'per_second' => 20_000.0, 'mib_per_second' => 20_000.0 },
                 found.fetch('seq-read').slice('median_us', 'max_us', 'per_second', 'mib_per_second'))
    assert_equal 20_000.0, found.fetch('append-sync').fetch('per_second')
    refute found.fetch('append-sync').key?('mib_per_second')
    assert_equal 'failed', found.fetch('dir-list').fetch('status')
    refute found.fetch('dir-list').key?('per_second')
    assert_equal 'not_run', found.fetch('seq-write').fetch('status')
    refute report.fetch('complete')
  end

  def test_a_zero_median_gives_no_figures
    serial = "#{clock}\r\n#{bench('append-small', { 'bytes' => 100 }, value: 0)}\r\n"
    cell = cells(Bench.report(serial, context: {}, timed_out: false)).fetch('append-small')
    assert_equal 'measured', cell.fetch('status')
    refute cell.key?('per_second')
  end

  def test_a_timed_out_boot_marks_its_unreported_cells_timed_out
    serial = "#{clock}\r\n#{bench('seq-write', { 'bytes' => 1 << 20, 'chunk' => 65_536 })}\r\nBENCH {\"benchmark\":"
    statuses = Bench.report(serial, context: {}, timed_out: true).fetch('cells').map { |cell| cell.fetch('status') }
    assert_equal ['measured', *(['timed_out'] * 6)], statuses
  end
end
