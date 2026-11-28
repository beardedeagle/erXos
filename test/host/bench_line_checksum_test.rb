# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require 'zlib'
require_relative '../../tools/fuzz/bench_line'
require_relative '../../tools/lib/erx/bench_suite'
require_relative '../../tools/lib/erx/native_bench'

# The result lines' checksum (docs/design-bench.md, "A benchmark", "Verification"): every
# BENCH, CLOCK and WINDOW line ends with the CRC-32 of its bytes, and the host refuses a
# line whose checksum is missing or does not match before it reads a field, so a line
# damaged on its way costs its cell, and a damaged CLOCK line the boot, never a number.
# The formatters' own checksums are test/host/bench_guest_lines_test.rb's and
# test/host/erx_bench_hist_test.rb's.
class BenchLineChecksumTest < Minitest::Test
  Fuzz = Erx::BenchLineFuzz
  REFUSED = /the line's checksum does not match/
  # wake-same-cpu's forty samples: ten of 1000 and thirty of 1081, so the median is 1081.
  BUCKET = '[1081,1081,30]'
  WIDENED = '[1081,1082,30]'

  def declared(operation)
    Erx::BenchSuite::LandingCell.new(operation: operation, load: 'idle', placement: 'same-cpu', parameters: {})
  end

  # The lines judged as one boot that asked for wake-same-cpu and trigger-take.
  def boot(lines)
    wake = Erx::BenchMeasurement::Wanted.new(benchmark: Fuzz::WAKE, cells: [declared('wake-same-cpu'), declared('trigger-take')],
                                             profiles: Fuzz::PROFILES)
    asked = Erx::BenchMeasurement::Asked.new(benchmarks: [wake], clock: 'counter', pairs: [[0, 1]])
    Erx::BenchMeasurement.boot(lines, asked)
  end

  def statuses(answer) = answer.fetch(:cells).to_h { |cell| [cell.operation, cell.status] }

  # wake-same-cpu's line, whose median is the upper end of the bucket that holds it.
  def wake_line
    Fuzz.line('wake-same-cpu', histogram: [[1000, 1000, 10], [1081, 1081, 30]], min: 1000, max: 1081,
                               largest: (10...26).map { |sequence| [sequence, 1081] })
  end

  def test_a_sealed_line_ends_with_zlibs_crc32_of_its_bytes
    line = Fuzz.clock_line
    body, checksum = line.b.split(/ (?=[0-9a-f]{8}\z)/n)
    assert_equal format('%08x', Zlib.crc32(body)), checksum
    assert_equal({ 'wake-same-cpu' => 'measured', 'trigger-take' => 'measured' },
                 statuses(boot([wake_line, Fuzz.line('trigger-take'), line])))
    assert_equal 1081, Erx::BenchRecord.median(Erx::BenchMeasurement.cell(wake_line, Fuzz::ASKED).detail.fetch('histogram'))
  end

  # A digit changed on its way: without the checksum the validator reads the widened
  # bucket as a number and keeps the cell measured, its median moved to 1082.
  def test_a_changed_bucket_costs_its_cell_not_its_median
    damaged = wake_line.sub(BUCKET, WIDENED)
    refute_equal wake_line, damaged
    answer = boot([damaged, Fuzz.line('trigger-take'), Fuzz.clock_line])
    assert_equal({ 'wake-same-cpu' => 'rejected', 'trigger-take' => 'measured' }, statuses(answer))
    assert_equal 1, answer.fetch(:refused).grep(REFUSED).size
    assert_equal 1082, Erx::BenchRecord.median(Erx::BenchMeasurement.cell(Fuzz.resealed(wake_line) { |line| line.sub(BUCKET, WIDENED) },
                                                                          Fuzz::ASKED).detail.fetch('histogram'))
  end

  def test_a_changed_clock_line_costs_every_cell
    damaged = Fuzz.clock_line.sub('"wait_rounding":24', '"wait_rounding":2')
    answer = boot([wake_line, Fuzz.line('trigger-take'), damaged])
    assert_equal({ 'wake-same-cpu' => 'rejected', 'trigger-take' => 'rejected' }, statuses(answer))
    assert_match REFUSED, answer.fetch(:refused).first
    assert_raises(Erx::Error) { Erx::BenchMeasurement.clock(damaged) }
  end

  def test_a_byte_dropped_or_added_is_refused
    line = wake_line
    middle = line.bytesize / 2
    dropped = line.byteslice(0, middle) + line.byteslice(middle + 1..)
    added = line.byteslice(0, middle) + ' ' + line.byteslice(middle..)
    [dropped, added, line.byteslice(0...-Erx::BenchMeasurement::CHECKSUM_BYTES)].each do |damaged|
      assert_match REFUSED, assert_raises(Erx::Error) { Erx::BenchMeasurement.cell(damaged, Fuzz::ASKED) }.message
    end
    assert_match REFUSED, assert_raises(Erx::Error) { Erx::BenchMeasurement.window(Fuzz.window_line.chop) }.message
  end

  # A console that merges two lines into one, or splits one around another's line.
  def test_merged_and_split_lines_are_refused
    merged = boot([wake_line + Fuzz.line('trigger-take'), Fuzz.clock_line])
    assert_equal({ 'wake-same-cpu' => 'rejected', 'trigger-take' => 'rejected' }, statuses(merged))
    assert_match REFUSED, merged.fetch(:refused).first
    line = wake_line
    serial = [line.byteslice(0, 100), 'erx: bench: boot 0123', line.byteslice(100..), Fuzz.line('trigger-take'),
              Fuzz.clock_line].join("\n")
    split = boot(Erx::NativeBench.guest_lines(serial))
    assert_equal({ 'wake-same-cpu' => 'rejected', 'trigger-take' => 'measured' }, statuses(split))
    assert_match REFUSED, split.fetch(:refused).first
  end

  def test_a_line_whose_more_pieces_join_to_its_checksum_passes
    pieces = Fuzz.pieces(wake_line, piece_bytes: 64)
    assert_operator pieces.size, :>, 2
    assert_equal({ 'wake-same-cpu' => 'measured', 'trigger-take' => 'measured' },
                 statuses(boot([*pieces, Fuzz.line('trigger-take'), Fuzz.clock_line])))
  end
end
