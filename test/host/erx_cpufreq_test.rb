# frozen_string_literal: true

# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause

# The CPU frequency service in hosted mode on a model driver
# (docs/design-frequency.md, "Verification" and "Costs"), each case paired with
# the seeded fault it exists to catch.

require 'minitest/autorun'
require 'tmpdir'
require_relative '../fixtures/erlang_build'

class ErxCpufreqTest < Minitest::Test
  APPLICATIONS = %w[erx_domain].freeze
  TESTS = %w[test/erlang/erx_cpufreq_tests.erl].freeze
  DEADLINE_SECONDS = '300'
  SERVICE = 'erlang/apps/erx_domain/src/erx_cpufreq.erl'

  Seed = Data.define(:fault, :anchor, :replacement, :catching_case)

  SEEDS = [
    Seed.new(fault: 'no floor of the service own: the first set names the lowest level',
             anchor: 'bounds := [{floor, Sustained, service}]}', replacement: 'bounds := []}',
             catching_case: 'first_set_is_the_sustained_level_test'),
    Seed.new(fault: 'a timer kept on a standing clock',
             anchor: '        [] -> State#{timer := none};',
             replacement: '        [] -> State#{timer := erlang:start_timer(60000, self(), tick)};',
             catching_case: 'standing_clock_test'),
    Seed.new(fault: 'the settled controls taken from the request: a set at every reading',
             anchor: 'Acked#{settled := Controls,', replacement: 'Acked#{settled := Request,',
             catching_case: 'clamp_is_settled_test'),
    Seed.new(fault: 'the pacing state not read from the keeper: a restarted service sets at once',
             anchor: '[{_, Pacing}] -> erx_cpufreq_core:rebuild(Config, Pacing);',
             replacement: '[{_, _Pacing}] -> erx_cpufreq_core:new(Config);',
             catching_case: 'restart_owes_the_wait_test'),
    Seed.new(fault: 'the deadline left untimed: an unanswered set is never sent again',
             anchor: 'Deadline <- [erx_cpufreq_core:next_deadline(Channel)], Deadline =/= infinity] of',
             replacement: 'Deadline <- [erx_cpufreq_core:next_deadline(Channel)], Deadline =/= infinity, false] of',
             catching_case: 'never_answers_test_')
  ].freeze

  def test_the_cases_pass
    output, status = run_cases({}, ErlangBuild.eunit_spec(TESTS))
    assert status.success?, output
  end

  def test_each_seeded_fault_fails_its_case
    source = File.binread(File.join(ErlangBuild::ROOT, SERVICE))
    SEEDS.each do |seed|
      assert_equal 1, source.scan(seed.anchor).size, "seed anchor for #{seed.fault} is not unique"
      output, status = run_cases({ SERVICE => source.sub(seed.anchor) { seed.replacement } },
                                 ErlangBuild.eunit_spec(TESTS, seed.catching_case))
      refute status.success?, "#{seed.fault}: #{seed.catching_case} passed"
      assert_includes output, '*failed*', seed.fault
      puts "seeded fault '#{seed.fault}': #{seed.catching_case} failed: " \
           "#{output[/\*\*error:.{0,240}/m].to_s.gsub(/\s+/, ' ')}"
    end
  end

  private

  def run_cases(replaced, spec)
    Dir.mktmpdir('erx-cpufreq-test') do |work|
      ErlangBuild.compile(work, applications: APPLICATIONS, tests: TESTS, replaced: replaced)
      ErlangBuild.capture_eunit('gtimeout', '-k', '10', DEADLINE_SECONDS, ENV.fetch('ERX_ERL'), '-noshell',
                                '-pa', work, '-eval', ErlangBuild.eunit_eval(spec), chdir: work, stdin_data: '')
    end
  end
end
