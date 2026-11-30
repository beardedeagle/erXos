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
  CORE = 'erlang/apps/erx_domain/src/erx_cpufreq_core.erl'
  KEEPER = 'erlang/apps/erx_domain/src/erx_cpufreq_keeper.erl'

  Seed = Data.define(:fault, :path, :anchor, :replacement, :catching_case)

  SEEDS = [
    Seed.new(fault: 'no floor of the service own: the first set names the lowest level', path: SERVICE,
             anchor: 'bounds := [{floor, Sustained, service}]}', replacement: 'bounds := []}',
             catching_case: 'first_set_is_the_sustained_level_test'),
    Seed.new(fault: 'a timer kept on a standing clock', path: SERVICE,
             anchor: '        [] -> State#{timer := none};',
             replacement: '        [] -> State#{timer := erlang:start_timer(60000, self(), tick)};',
             catching_case: 'standing_clock_test'),
    Seed.new(fault: 'the settled controls taken from the request: a set at every reading', path: SERVICE,
             anchor: 'Clock#{settled := Controls, settles_at := none,',
             replacement: 'Clock#{settled := {1500, 1500}, settles_at := none,',
             catching_case: 'clamp_is_settled_test'),
    Seed.new(fault: 'the pacing state not read from the keeper: a restarted service sets at once', path: SERVICE,
             anchor: '[{_, Pacing}] -> erx_cpufreq_core:rebuild(Config, Pacing);',
             replacement: '[{_, _Pacing}] -> erx_cpufreq_core:new(Config);',
             catching_case: 'restart_owes_the_wait_test'),
    Seed.new(fault: 'the deadline left untimed: an unanswered set is never sent again', path: SERVICE,
             anchor: 'Deadline <- [erx_cpufreq_core:next_deadline(Channel)], Deadline =/= infinity] of',
             replacement: 'Deadline <- [erx_cpufreq_core:next_deadline(Channel)], Deadline =/= infinity, false] of',
             catching_case: 'never_answers_test_'),
    Seed.new(fault: 'a reading taken before every clock is described', path: SERVICE,
             anchor: 'handle_info({cpufreq_reading, Name}, #{phase := running, clocks := Clocks} = State)',
             replacement: 'handle_info({cpufreq_reading, Name}, #{clocks := Clocks} = State)',
             catching_case: 'before_the_description_test'),
    Seed.new(fault: 'an answer the seam does not name passed through to the service', path: CORE,
             anchor: "classify({error, Reason}) when is_atom(Reason) -> {error, Reason};\n" \
                     'classify(_Malformed) -> {error, malformed}.',
             replacement: 'classify(Answer) -> Answer.',
             catching_case: 'malformed_answer_test'),
    Seed.new(fault: 'the retry times not read from the keeper: a restarted service retries at once', path: SERVICE,
             anchor: 'erx_cpufreq_core:rebuild(Config, Pacing)',
             replacement: 'erx_cpufreq_core:rebuild(Config, Pacing#{retries := #{}})',
             catching_case: 'restart_keeps_the_retry_time_test_'),
    Seed.new(fault: 'the pacing written before the step: a set in flight is not kept', path: SERVICE,
             anchor: 'erx_cpufreq_core:pacing(Channel)',
             replacement: 'erx_cpufreq_core:pacing(maps:get(Key, Channels))',
             catching_case: 'restart_with_a_set_in_flight_test_'),
    Seed.new(fault: 'the keeper gives the table to any caller', path: KEEPER,
             anchor: 'case whereis(erx_cpufreq) =:= Pid of', replacement: 'case is_pid(Pid) of',
             catching_case: 'refused_take_test'),
    Seed.new(fault: 'a call the keeper does not know ends it', path: KEEPER,
             anchor: 'handle_call(_Unknown, _From, State) ->',
             replacement: 'handle_call(never_sent, _From, State) ->',
             catching_case: 'stray_request_test'),
    Seed.new(fault: 'a call the service does not know crashes it', path: SERVICE,
             anchor: 'handle_call(_Unknown, _From, State) ->',
             replacement: 'handle_call(never_sent, _From, State) ->',
             catching_case: 'stray_request_test'),
    Seed.new(fault: 'a channel per clock: two clocks sharing one are set at once', path: SERVICE,
             anchor: 'channel(#{description := #{channel := Key}}) -> Key.',
             replacement: 'channel(#{handle := #{name := Key}}) -> Key.',
             catching_case: 'two_clocks_on_one_channel_test'),
    Seed.new(fault: 'a set duration held wrapped in ok: its collector shows it as an error', path: SERVICE,
             anchor: 'duration(Ms) -> Ms * 1000000.', replacement: 'duration(Ms) -> {ok, Ms * 1000000}.',
             catching_case: 'the_answer_is_the_records_test')
  ].freeze

  def test_the_cases_pass
    output, status = run_cases({}, ErlangBuild.eunit_spec(TESTS))
    assert status.success?, output
  end

  def test_each_seeded_fault_fails_its_case
    SEEDS.each do |seed|
      source = File.binread(File.join(ErlangBuild::ROOT, seed.path))
      assert_equal 1, source.scan(seed.anchor).size, "seed anchor for #{seed.fault} is not unique"
      output, status = run_cases({ seed.path => source.sub(seed.anchor) { seed.replacement } },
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
