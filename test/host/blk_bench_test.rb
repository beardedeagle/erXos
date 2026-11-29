# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'json'
require 'minitest/autorun'
require_relative '../../tools/lib/erx/blk_bench'

# tools/erx bench blk's pure parts (Erx::BlkBench): the boot asks for every declared cell
# on the counter; the run line passes the guest the landing profile and the declared
# sizes; every module loads into the storage node before the run line; the driver's start
# line is read whole or reported unknown; and the report judges the guest's lines through
# BenchMeasurement and derives each measured cell's throughput or rate from its samples.
class BlkBenchTest < Minitest::Test
  Bench = Erx::BlkBench
  HZ = 1_000_000

  def test_the_boot_asks_for_every_operation_at_every_size_on_the_counter
    asked = Bench.asked
    assert_equal %w[seq-read seq-write rand-read rand-write].product([1, 8, 16, 32]),
                 asked.cells.map { |_, declared| [declared.operation, declared.parameters.fetch('sectors')] }
    assert_equal 'counter', asked.clock
    assert_empty asked.pairs
  end

  def test_the_run_line_passes_the_profile_and_the_declared_sizes_to_the_storage_node
    expensive = Erx::NativeBench::LANDING_PROFILES.fetch('expensive')
    line = Bench.run_line(Bench.asked)
    assert_includes line, "erpc:call(BlkN,erx_bench_hist,run,[[{erx_blk_bench,\#{warmup=>#{expensive.warmup}," \
                          "samples=>#{expensive.samples},requests=>64,scratch=>32768,sizes=>[1,8,16,32]}}]],"
  end

  def test_the_node_is_found_first_and_every_module_loads_there_before_the_run_line
    steps = Bench.exchanges({ 'erx_bench_hist' => 'a'.b, 'erx_blk_bench' => 'b'.b }, Bench.asked)
    assert_equal 'storage-node', steps.first.name
    assert_match Bench::NODE_ANSWER, "storage@erxos\r\n"
    loads = steps.select { |step| step.name.start_with?('load-') && step.line.include?('load_binary') }
    assert_equal %w[erx_bench_hist erx_blk_bench], loads.map { |step| step.line[/\{module,([a-z_]+)\}/, 1] }
    assert(loads.all? { |step| step.line.include?('erpc:call(BlkN,code,load_binary,') })
    assert_equal 'cells', steps.last.name
  end

  def record(text) = "#12 3.456789 debug space 7: erx_blk: #{text}\r\n"

  def test_the_sd_start_line_gives_capacity_bus_width_and_clock
    serial = "noise\r\n#{record('SD card, high capacity, 1953792 sectors, 4-bit bus at 25000000 Hz')}"
    assert_equal({ 'status' => 'known', 'transport' => 'sdhci', 'capacity' => 'high', 'sectors' => 1_953_792,
                   'bus_width' => 4, 'clock_hz' => 25_000_000 }, Bench.driver(serial))
    assert_match Bench::START_LINE, record('SD card, high capacity, 1953792 sectors, 4-bit bus at 25000000 Hz')
  end

  def test_the_virtio_start_line_gives_its_version_and_capacity
    assert_equal({ 'status' => 'known', 'transport' => 'virtio_mmio', 'version' => 2, 'sectors' => 524_288 },
                 Bench.driver(record('virtio-mmio version 2, capacity 524288 sectors')))
  end

  # A line with more after it, or a number past its bound, is not the start line.
  def test_a_start_line_not_whole_or_out_of_bounds_is_unknown
    ['', record('virtio-mmio version 2, capacity 524288 sectors, and more'),
     record('SD card, high capacity, 1953792 sectors, 4-bit bus at 99999999999 Hz')].each do |serial|
      assert_equal 'unknown', Bench.driver(serial).fetch('status')
    end
  end

  def clock = Erx::BenchMeasurement.sealed("CLOCK #{JSON.generate('clock' => 'counter', 'frequency_hz' => HZ, 'increment' => 1, 'read_cost' => 1,
                                     'wait_rounding' => 1000, 'cycles_per_tick' => 'unknown', 'pairs' => [])}")

  # A BENCH line as erx_bench_hist:cell/2 builds one, every sample value ticks.
  def bench(operation, sectors, status: 'measured', value: 50, reason: nil)
    samples = status == 'measured' ? [value] * 100 : []
    per_sample = operation.start_with?('seq-') ? 64 : 1
    fields = { 'benchmark' => 'blk', 'operation' => operation,
               'conditions' => { 'load' => 'idle', 'placement' => 'runtime', 'clock' => 'counter', 'batch' => 1,
                                 'parameters' => { 'sectors' => sectors, 'requests' => per_sample, 'scratch' => 32_768 } },
               'frequency_hz' => HZ, 'status' => status, 'samples' => samples.size,
               'histogram' => samples.empty? ? [] : [[value, value, samples.size]],
               'largest' => samples.each_with_index.first(16).map { |sample, index| [index, sample] },
               'counts' => { 'lost' => 0, 'early' => 0, 'missed' => 0 }, 'raw' => samples }
    fields.merge!('min' => value, 'max' => value) unless samples.empty?
    fields['reason'] = reason if reason
    Erx::BenchMeasurement.sealed("BENCH #{JSON.generate(fields)}")
  end

  def test_the_report_gives_a_sequential_cells_throughput_and_a_random_cells_rate
    serial = [clock, bench('seq-read', 8), bench('rand-read', 1),
              bench('rand-write', 32, status: 'unsupported', reason: 'the transport moves at most 8 sectors a request')]
             .map { |line| "#{line}\r\n" }.join
    report = Bench.report(serial, context: {}, timed_out: false)
    cells = report.fetch('cells').to_h { |cell| [[cell.fetch('operation'), cell.fetch('sectors')], cell] }
    # 64 requests of 8 sectors, 256 KiB, in 50 us; one request in 50 us.
    assert_equal({ 'median_us' => 50.0, 'max_us' => 50.0, 'mib_per_second' => 5000.0 },
                 cells.fetch(['seq-read', 8]).slice('median_us', 'max_us', 'mib_per_second'))
    assert_equal 20_000.0, cells.fetch(['rand-read', 1]).fetch('iops')
    assert_equal 'unsupported', cells.fetch(['rand-write', 32]).fetch('status')
    refute cells.fetch(['rand-write', 32]).key?('iops')
    assert_equal 'not_run', cells.fetch(['seq-write', 1]).fetch('status')
    refute report.fetch('complete')
  end

  # A median of zero ticks, which the reader accepts but no request takes, gives no
  # figures rather than a division by zero.
  def test_a_zero_median_gives_no_figures
    serial = "#{clock}\r\n#{bench('rand-read', 8, value: 0)}\r\n"
    cell = Bench.report(serial, context: {}, timed_out: false).fetch('cells').find { |found| found['sectors'] == 8 && found['operation'] == 'rand-read' }
    assert_equal 'measured', cell.fetch('status')
    refute cell.key?('iops')
  end

  # A boot that timed out keeps the cells it reported and marks the rest timed out.
  def test_a_timed_out_boot_marks_its_unreported_cells_timed_out
    serial = "#{clock}\r\n#{bench('seq-read', 1)}\r\nBENCH {\"benchmark\":"
    statuses = Bench.report(serial, context: {}, timed_out: true).fetch('cells').map { |cell| cell.fetch('status') }
    assert_equal ['measured', *(['timed_out'] * (Bench.asked.cells.size - 1))], statuses
  end
end
