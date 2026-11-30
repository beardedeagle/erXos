# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require_relative '../fixtures/erlang_build'

# Runs test/erlang/erx_cpufreq_core_tests.erl and erx_cpufreq_vc_tests.erl, the pure
# core's rows of docs/design-frequency.md's "Verification": resolve/2, a bound's level,
# the request, step/3 over every sequence of up to eight events, verdict/2's rows and the
# readings it must not confuse, and erx_cpufreq_vc:answer/2's rows. They run on stock's
# emulator (ERX_ERL and ERX_ERLC, which make check supplies), against the sources as they
# are and against each seeded fault the design names, where the named case must fail.
class ErxCpufreqCoreTest < Minitest::Test
  APPLICATIONS = %w[erx_domain].freeze
  TESTS = %w[test/erlang/erx_cpufreq_core_tests.erl test/erlang/erx_cpufreq_vc_tests.erl].freeze
  DEADLINE_SECONDS = '600'
  CORE = 'erlang/apps/erx_domain/src/erx_cpufreq_core.erl'
  VC = 'erlang/apps/erx_domain/src/erx_cpufreq_vc.erl'

  Seed = Data.define(:fault, :module_path, :anchor, :replacement, :catching_case)

  SEEDS = [
    Seed.new(fault: 'floors applied after caps: a floor above a cap lifts the clock past it', module_path: CORE,
             anchor: 'high => Cap, low => min(Floor, Cap)}', replacement: 'high => Cap, low => Floor}',
             catching_case: 'resolve_exhaustive_test_'),
    Seed.new(fault: 'the lowest floor taken for the highest', module_path: CORE,
             anchor: 'Floor = lists:max([lowest(Levels)', replacement: 'Floor = lists:min([lowest(Levels)',
             catching_case: 'resolve_exhaustive_test_'),
    Seed.new(fault: 'the nearest level chosen for a cap', module_path: CORE,
             anchor: 'at_or_below({list, Levels}, Number) -> lists:last([Level || Level <- Levels, Level =< Number]);',
             replacement: 'at_or_below({list, Levels}, Number) -> ' \
                          'element(2, lists:min([{abs(Level - Number), Level} || Level <- Levels]));',
             catching_case: 'bound_level_test'),
    Seed.new(fault: 'the range sent to a platform that holds one level', module_path: CORE,
             anchor: 'request(service, #{low := Low}) -> {Low, Low};',
             replacement: 'request(service, #{low := Low, high := High}) -> {Low, High};',
             catching_case: 'request_test'),
    Seed.new(fault: 'the in-flight guard kept per clock', module_path: CORE,
             anchor: 'idle(#{in_flight := InFlight}) -> InFlight =:= none.',
             replacement: 'idle(#{in_flight := _InFlight}) -> true.',
             catching_case: 'step_exhaustive_test_'),
    Seed.new(fault: 'the retry sent at the failure', module_path: CORE,
             anchor: 'retry_at := Ended + ?ERX_CPUFREQ_RETRY_MS,', replacement: 'retry_at := Ended,',
             catching_case: 'step_exhaustive_test_'),
    Seed.new(fault: 'the wait taken from the constant alone', module_path: CORE,
             anchor: 'wait(Took, false, Gap) -> lists:max([?ERX_CPUFREQ_SET_GAP_MS, 9 * Took, Gap]).',
             replacement: 'wait(_Took, false, _Gap) -> ?ERX_CPUFREQ_SET_GAP_MS.',
             catching_case: 'step_exhaustive_test_'),
    Seed.new(fault: 'the request that changed in flight forgotten', module_path: CORE,
             anchor: 'acknowledged -> State#{acked := Request,',
             replacement: 'acknowledged -> State#{acked := maps:get(wanted, State),',
             catching_case: 'step_exhaustive_test_'),
    Seed.new(fault: 'the deadline removed', module_path: CORE,
             anchor: "  when Now >= Deadline ->\n", replacement: "  when Now >= Deadline, false ->\n",
             catching_case: 'step_exhaustive_test_'),
    Seed.new(fault: 'the pacing state left out of the table', module_path: CORE,
             anchor: '    resumed(Pacing, Fresh#{attempt := Next, clocks := Kept}).',
             replacement: '    _ = Pacing, Fresh#{attempt := Next, clocks := Kept}.',
             catching_case: 'step_exhaustive_test_'),
    Seed.new(fault: 'the retry times left out of the table: a restarted service retries at once', module_path: CORE,
             anchor: 'State#{retry_at := maps:get(Clock, Retries, none)}',
             replacement: 'State#{retry_at := element(1, {none, Retries})}',
             catching_case: 'rebuilt_channel_keeps_the_retry_time_test'),
    Seed.new(fault: 'nine times the deadline waited after a set its deadline ended', module_path: CORE,
             anchor: 'wait(_Took, true, Gap) -> lists:max([?ERX_CPUFREQ_SET_GAP_MS, ?ERX_CPUFREQ_RETRY_MS, Gap]);',
             replacement: 'wait(Took, true, Gap) -> lists:max([?ERX_CPUFREQ_SET_GAP_MS, 9 * Took, Gap]);',
             catching_case: 'deadline_ends_an_unanswered_set_test'),
    Seed.new(fault: 'the reading compared with the request', module_path: CORE,
             anchor: 'verdict(#{settled := Settled} = Check, #{applied := Applied})',
             replacement: 'verdict(#{request := Settled} = Check, #{applied := Applied})',
             catching_case: 'clamp_acknowledged_test'),
    Seed.new(fault: 'the transition time ignored', module_path: CORE,
             anchor: 'when SettlesAt =/= none, Taken < SettlesAt ->',
             replacement: 'when SettlesAt =/= none, Taken < SettlesAt, false ->',
             catching_case: 'reading_before_the_transition_test'),
    Seed.new(fault: 'the platform limit ignored', module_path: CORE,
             anchor: 'when Limited =/= false ->', replacement: 'when Limited =/= false, false ->',
             catching_case: 'limited_far_off_test'),
    Seed.new(fault: 'doubt about the limit treated as no limit', module_path: CORE,
             anchor: 'when Limited =/= false ->', replacement: 'when Limited =:= true ->',
             catching_case: 'limited_unknown_test'),
    Seed.new(fault: 'the delivered test applied to a platform that chooses', module_path: CORE,
             anchor: 'verdict(#{chooser := service, settled := {Level, _}}',
             replacement: 'verdict(#{settled := {Level, _}}',
             catching_case: 'platform_chooses_test'),
    Seed.new(fault: 'the retry time left to the timer alone', module_path: CORE,
             anchor: 'when RetryAt =/= none ->', replacement: 'when RetryAt =/= none, false ->',
             catching_case: 'lost_after_a_failed_set_test'),
    Seed.new(fault: 'a failed set keeps what was acknowledged: a request back to it is never sent',
             module_path: CORE,
             anchor: 'failed -> State#{acked := none, retry_at :=', replacement: 'failed -> State#{retry_at :=',
             catching_case: 'failed_set_leaves_nothing_known_test'),
    Seed.new(fault: 'an answer the seam does not name passed through: the service crashes on it',
             module_path: CORE,
             anchor: "classify({error, Reason}) when is_atom(Reason) -> {error, Reason};\n" \
                     'classify(_Malformed) -> {error, malformed}.',
             replacement: 'classify(Answer) -> Answer.',
             catching_case: 'malformed_answers_are_failures_test'),
    Seed.new(fault: 'every failure of a run told', module_path: CORE,
             anchor: 'failed -> [{failed, Result} || Failures =:= 0]', replacement: 'failed -> [{failed, Result}]',
             catching_case: 'notes_test'),
    Seed.new(fault: 'the resend of a lost setting told as a new request', module_path: CORE,
             anchor: 'acknowledged when Request =:= Last; Request =:= Lost -> [];',
             replacement: 'acknowledged when Request =:= Last -> [];',
             catching_case: 'notes_test'),
    Seed.new(fault: 'every reading of a lost setting told', module_path: CORE,
             anchor: 'lost(#{lost := true}) -> send;', replacement: 'lost(#{lost := true}) -> lost;',
             catching_case: 'lost_settings_are_told_once_a_run_test'),
    Seed.new(fault: 'the id echo dropped', module_path: VC,
             anchor: 'answer(Id, {ok, <<Id:32/little, Hz:32/little>>}) ->',
             replacement: 'answer(_Id, {ok, <<_:32/little, Hz:32/little>>}) ->',
             catching_case: 'another_clocks_answer_test'),
    Seed.new(fault: 'a rate of 0 read as a level', module_path: VC,
             anchor: "answer(Id, {ok, <<Id:32/little, 0:32/little>>}) -> unsupported;\n", replacement: '',
             catching_case: 'answer_rows_test')
  ].freeze

  def test_the_cases_pass
    output, status = run_cases({}, ErlangBuild.eunit_spec(TESTS))
    assert status.success?, output
    puts output[%r{step/3: [^\n]*}]
  end

  def test_each_seeded_fault_fails_its_case
    SEEDS.each do |seed|
      source = File.binread(File.join(ErlangBuild::ROOT, seed.module_path))
      assert_equal 1, source.scan(seed.anchor).size, "seed anchor for #{seed.fault} is not unique"
      output, status = run_cases({ seed.module_path => source.sub(seed.anchor) { seed.replacement } },
                                 ErlangBuild.eunit_spec(TESTS, seed.catching_case))
      refute status.success?, "#{seed.fault}: #{seed.catching_case} passed"
      assert_includes output, '*failed*', seed.fault
      # The case's error, so the log shows what caught the fault.
      puts "seeded fault '#{seed.fault}': #{seed.catching_case} failed: " \
           "#{output[/\*\*error:.{0,240}/m].to_s.gsub(/\s+/, ' ')}"
    end
  end

  private

  def run_cases(replaced, spec)
    Dir.mktmpdir('erx-cpufreq-core-test') do |work|
      ErlangBuild.compile(work, applications: APPLICATIONS, tests: TESTS, replaced: replaced)
      ErlangBuild.capture_eunit('gtimeout', '-k', '10', DEADLINE_SECONDS, ENV.fetch('ERX_ERL'), '-noshell',
                                '-pa', work, '-eval', ErlangBuild.eunit_eval(spec), chdir: work, stdin_data: '')
    end
  end
end
