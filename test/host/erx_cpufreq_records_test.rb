# frozen_string_literal: true

# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause

# The CPU clocks' records (test/erlang/erx_cpufreq_records_tests.erl) on stock's emulator
# (ERX_ERL and ERX_ERLC), with the frequency service's application compiled for its client
# and the shell's for the renderer /proc uses, each case paired with the seeded fault it
# exists to catch.

require 'minitest/autorun'
require 'open3'
require 'tmpdir'
require_relative '../fixtures/erlang_build'

class ErxCpufreqRecordsTest < Minitest::Test
  APPLICATIONS = %w[erx_domain erx_shell].freeze
  TESTS = %w[test/erlang/erx_cpufreq_records_tests.erl].freeze
  SUITE = 'erx_cpufreq_records_tests'
  ROOT = File.expand_path('../..', __dir__)
  RECORDS = 'erlang/apps/erx/src/erx_cpufreq_records.erl'
  INSPECTOR = 'erlang/apps/erx/src/erx_inspector.erl'
  RENDER = 'erlang/apps/erx_shell/src/erx_render.erl'

  Seed = Data.define(:fault, :path, :anchor, :replacement, :catching_case)
  SEEDS = [
    Seed.new(fault: 'a timed-out set shown as a value', path: RECORDS,
             anchor: "value({timeout, _Ms} = Status) -> Status;\n", replacement: '',
             catching_case: 'each_failed_set_is_its_status_test_'),
    Seed.new(fault: 'a runtime without the service answered as a failed one', path: RECORDS,
             anchor: "        exit:{noproc, _} -> {error, unsupported};\n", replacement: '',
             catching_case: 'a_runtime_without_the_service_is_unsupported_test'),
    Seed.new(fault: 'the CPU clocks closed to scoped callers', path: INSPECTOR,
             anchor: "scoped_machine_path([cpufreq, _Clock]) -> true;\n", replacement: '',
             catching_case: 'any_scope_reads_the_records_test'),
    Seed.new(fault: 'a list of small numbers rendered as the string they spell', path: RENDER,
             anchor: "text([Integer | _] = Integers) when is_integer(Integer) ->\n" \
                     "    iolist_to_binary(io_lib:format(\"~w\", [Integers]));\n",
             replacement: '', catching_case: 'small_levels_render_as_numbers_test')
  ].freeze

  def test_the_records_cases_pass_under_eunit
    passed, report = eunit
    assert passed, report
    assert_match(ErlangBuild::EUNIT_SUMMARY, report)
  end

  def test_the_cases_catch_each_seeded_fault
    SEEDS.each do |seed|
      source = File.read(File.join(ROOT, seed.path))
      assert_includes source, seed.anchor, seed.fault
      passed, report = eunit(replaced: { seed.path => source.sub(seed.anchor, seed.replacement) })
      refute passed, "#{seed.fault} passed:\n#{report}"
      assert_match(/#{seed.catching_case}[^\n]*\*(failed|timed out)\*/, report, "#{seed.fault}:\n#{report}")
    end
  end

  private

  # Compiles the applications and the suite, with replaced as ErlangBuild.compile takes it,
  # and answers whether the suite passed and its report.
  def eunit(replaced: {})
    Dir.mktmpdir('erx-cpufreq-records-test') do |work|
      ErlangBuild.compile(work, applications: APPLICATIONS, tests: TESTS, replaced: replaced)
      report, status = Open3.capture2e('gtimeout', '-k', '10', '120', ENV.fetch('ERX_ERL'), '-noshell',
                                       '-pa', work, '-eval', ErlangBuild.eunit_eval(SUITE),
                                       chdir: work, stdin_data: '')
      [ErlangBuild.eunit_passed?(report, status), report]
    end
  end
end
