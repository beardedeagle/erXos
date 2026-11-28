# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'json'
require 'minitest/autorun'
require_relative '../../tools/fuzz/bench_line'
require_relative '../../tools/lib/erx/bench_suite'
require_relative '../../tools/lib/erx/peer_bench'

# The run's arguments (docs/design-bench.md, "The program rows on the board", "The
# judge"): a guest a harness starts with arguments reports them in its CLOCK line, and a
# boot that asked arguments is judged whole or not at all. A run whose CLOCK line reports
# other arguments, or none, has every asked cell rejected, its failures and unsupported
# cells as well as its measured ones, rather than kept as a run without its calibration.
class BenchArgumentsTest < Minitest::Test
  Fuzz = Erx::BenchLineFuzz
  Measurement = Erx::BenchMeasurement
  NAME = '0123456789abcdef0123456789abcdef'
  ASKED_WORDS = ['posix', '4', NAME].freeze
  OTHER_WORDS = ['posix', '3', NAME].freeze
  OPERATIONS = %w[wake-same-cpu erlang-timer trigger-take park-deadline].freeze

  def declared(operation)
    Erx::BenchSuite::LandingCell.new(operation: operation, load: 'idle', placement: 'same-cpu', parameters: {})
  end

  def asked(arguments)
    wake = Measurement::Wanted.new(benchmark: Fuzz::WAKE, cells: OPERATIONS.map { |operation| declared(operation) },
                                   profiles: Fuzz::PROFILES)
    Measurement::Asked.new(benchmarks: [wake], clock: 'counter', pairs: [[0, 1]], arguments: arguments)
  end

  def statuses(answer) = answer.fetch(:cells).to_h { |cell| [cell.operation, cell.status] }

  def reasons(answer) = answer.fetch(:cells).map(&:reason).uniq

  # A measured cell, a failed one whose failure does not depend on the clock (a lost
  # timer message), an unsupported one, and park-deadline left unreported.
  def result_lines
    unsupported = JSON.parse(Fuzz.unsealed_line('trigger-take', status: 'unsupported', reason: 'one CPU', samples: 0,
                                                                histogram: [], largest: [], raw: [])
                                 .delete_prefix('BENCH ')).except('min', 'max')
    [Fuzz.line('wake-same-cpu'),
     Fuzz.line('erlang-timer', frequency_hz: 1_000_000_000, status: 'failed', reason: 'a timer message did not come',
                               counts: { 'lost' => 1, 'early' => 0, 'missed' => 3 }),
     Measurement.sealed("BENCH #{JSON.generate(unsupported)}")]
  end

  def test_a_run_reporting_its_lines_arguments_is_measured
    answer = Measurement.boot([*result_lines, Fuzz.clock_line(arguments: ASKED_WORDS)], asked(ASKED_WORDS))
    assert_equal({ 'wake-same-cpu' => 'measured', 'erlang-timer' => 'failed', 'trigger-take' => 'unsupported',
                   'park-deadline' => 'not_run' }, statuses(answer))
    refute answer.fetch(:clock).key?('arguments'), 'the clock group carries no run argument'
  end

  def test_a_run_with_other_arguments_has_every_cell_rejected
    answer = Measurement.boot([*result_lines, Fuzz.clock_line(arguments: OTHER_WORDS)], asked(ASKED_WORDS))
    assert_equal(OPERATIONS.to_h { |operation| [operation, 'rejected'] }, statuses(answer))
    assert_equal ['the run reported arguments other than its line'], reasons(answer)
  end

  def test_a_run_that_reports_no_arguments_is_rejected_or_timed_out
    [result_lines, [*result_lines, Fuzz.clock_line]].each do |lines|
      answer = Measurement.boot(lines, asked(ASKED_WORDS))
      assert_equal(OPERATIONS.to_h { |operation| [operation, 'rejected'] }, statuses(answer))
      assert_equal ['the run did not report its arguments'], reasons(answer)
    end
    timed = Measurement.boot(result_lines, asked(ASKED_WORDS), timed_out: true)
    assert_equal(OPERATIONS.to_h { |operation| [operation, 'timed_out'] }, statuses(timed))
  end

  # A board entry whose end was not seen is not judged: its cells keep the reader's reason.
  def test_a_boot_whose_end_was_not_seen_stays_not_run
    answer = Measurement.boot([], asked(ASKED_WORDS), not_run: 'the end of its boot was not seen')
    assert_equal(OPERATIONS.to_h { |operation| [operation, 'not_run'] }, statuses(answer))
    assert_equal ['the end of its boot was not seen'], reasons(answer)
  end

  # A damaged CLOCK line is no report of the arguments: the run is rejected whole.
  def test_a_damaged_clock_line_costs_the_run
    damaged = Fuzz.clock_line(arguments: ASKED_WORDS).sub('"posix"', '"posiy"')
    answer = Measurement.boot([*result_lines, damaged], asked(ASKED_WORDS))
    assert_equal(OPERATIONS.to_h { |operation| [operation, 'rejected'] }, statuses(answer))
  end

  def test_a_clock_line_with_arguments_in_a_boot_that_asked_none_is_refused
    answer = Measurement.boot([Fuzz.line('wake-same-cpu'), Fuzz.clock_line(arguments: ASKED_WORDS)], asked(nil))
    assert_equal 'rejected', statuses(answer).fetch('wake-same-cpu')
    assert_equal 1, answer.fetch(:refused).grep(/field arguments is not what the boot gave its run/).size
  end

  def test_a_peer_run_is_asked_the_words_of_its_line
    assert_equal %w[posix 4], Erx::PeerBench.asked('posix', cpus: 4, clock: 'counter').arguments
    assert_equal %w[wake], Erx::PeerBench.asked('wake', cpus: 4, clock: 'counter').arguments
  end
end
