# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require_relative '../fixtures/erlang_build'

# Runs test/erlang/erx_bt_records_tests.erl, the Bluetooth domain's counters
# (erx_bt_counters) and the collector of /proc/bt (erx_bt_records), on stock's emulator
# (ERX_ERL and ERX_ERLC). Then each seeded fault, applied to a copy of its module, must
# fail the case named for it (docs/design-bluetooth.md, "Inspection").
class ErxBtRecordsTest < Minitest::Test
  APPLICATIONS = %w[erx erx_bt erx_bt_client].freeze
  TESTS = %w[test/erlang/erx_bt_records_tests.erl].freeze
  DEADLINE_SECONDS = '300'
  COUNTERS = 'erlang/apps/erx_bt/src/erx_bt_counters.erl'
  RECORDS = 'erlang/apps/erx_bt/src/erx_bt_records.erl'

  Seed = Data.define(:fault, :file, :anchor, :replacement, :catching_case)

  SEEDS = [
    Seed.new(fault: 'a wrapped counter read as its wrapped total', file: COUNTERS,
             anchor: 'shown(N) when N < 0 -> {partial, ?MAX};', replacement: 'shown(N) when N < 0, false -> {partial, ?MAX};',
             catching_case: 'a_counter_saturates_test'),
    Seed.new(fault: 'every reason counted in one slot', file: COUNTERS,
             anchor: 'Reasons = lists:enumerate(Base + 1, reasons()),',
             replacement: 'Reasons = [{Base + 1, R} || R <- reasons()],',
             catching_case: 'each_counter_has_its_own_slot_test'),
    Seed.new(fault: 'no keeper read as zero counts', file: RECORDS,
             anchor: '{{error, unavailable}, #{Key => {error, unavailable} || Key <- Attrs, lists:member(Key, Counters)}}.',
             replacement: '{{error, unavailable}, #{Key => {ok, 0} || Key <- Attrs, lists:member(Key, Counters)}}.',
             catching_case: 'controller_without_keeper_test')
  ].freeze

  def test_records_cases_pass_under_eunit
    output, status = run_cases({})
    assert status.success?, output
  end

  def test_each_seeded_fault_fails_its_case
    SEEDS.each do |seed|
      source = File.binread(File.join(ErlangBuild::ROOT, seed.file))
      assert_equal 1, source.scan(seed.anchor).size, "seed anchor for #{seed.fault} is not unique"
      output, status = run_cases({ seed.file => source.sub(seed.anchor) { seed.replacement } })
      refute status.success?, "#{seed.fault}: the cases passed"
      assert_match(/#{Regexp.escape(seed.catching_case)}\.\.\.(?:(?!erx_bt_records_tests: ).)*?\*failed\*/m,
                   output, seed.fault)
    end
  end

  private

  def run_cases(replaced)
    Dir.mktmpdir('erx-bt-records-test') do |work|
      ErlangBuild.compile(work, applications: APPLICATIONS, tests: TESTS, replaced: replaced)
      ErlangBuild.capture_eunit('gtimeout', '-k', '10', DEADLINE_SECONDS, ENV.fetch('ERX_ERL'), '-noshell', '-pa', work,
                                '-eval', ErlangBuild.eunit_eval('[erx_bt_records_tests]'),
                                chdir: work, stdin_data: '')
    end
  end
end
