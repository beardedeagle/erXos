%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_cpufreq_tests).
-moduledoc """
The hosted service's rows of docs/design-frequency.md's "Verification" and
"Costs" that need no reading of a sensor: the service and its keeper, as
erx_cpufreq:child_specs/1 gives them, run under a supervisor of this module
on a model driver, this module too, which records every call and answers
each set as the case scripts it: at once or after a delay,
with or without an applied level, a failure, `unsupported`, or never.
""".
-behaviour(erx_cpufreq).
-behaviour(supervisor).

-include_lib("eunit/include/eunit.hrl").

-export([describe/1, set/3, read/1, init/1]).

-define(MODEL, erx_cpufreq_model).
-define(ARM, #{name => <<"arm">>, cpus => 16#f, control => 3, levels => [600, 1500], sustained => 1500}).
-define(ARM2, #{name => <<"arm2">>, cpus => 16#f0, control => 4, levels => [600, 1500], sustained => 1500}).
-define(NAME, <<"arm">>).
-define(RETRY_MS, 5000).

%%% The cases.

first_set_is_the_sustained_level_test() ->
    with_service([{0, {ok, 1500}}], 5000, fun() ->
        wait_for_sets(1),
        ?assertEqual([{1500, 1500}], [{Low, High} || {set, _At, Low, High, _} <- calls()]),
        #{applied := Applied, floor := Floor, low := Low, sets := Sets} = record(),
        ?assertEqual({{1500, 1500}, 1500, 1500, 1}, {Applied, Floor, Low, Sets}),
        ?assertEqual(1, length([describe || {describe, _At} <- calls()]))
    end).

%% Costs, "a standing clock": no set, no timer, and nothing asked of the platform.
standing_clock_test() ->
    with_service([{0, {ok, 1500}}], 5000, fun() ->
        wait_for_applied({1500, 1500}),
        reading(#{applied => {1500, 1500}, delivered => 1500, limited => false}),
        [erx_cpufreq ! {cpufreq_reading, ?NAME} || _ <- lists:seq(1, 1000)],
        #{sets := Sets} = record(),
        ?assertEqual(1, Sets),
        ?assertEqual(1, length([set || {set, _, _, _, _} <- calls()])),
        ?assertMatch(#{timer := none}, sys:get_state(erx_cpufreq))
    end).

%% The platform clamps in its acknowledgement: that is the settled controls, and the
%% readings that agree with it cause nothing.
clamp_is_settled_test() ->
    with_service([{0, {ok, 1200}}], 5000, fun() ->
        wait_for_applied({1200, 1200}),
        %% Past the wait after the set, nine times its time, so a reading that disagreed
        %% with the settled controls would send a set at once.
        timer:sleep(100),
        reading(#{applied => {1200, 1200}, delivered => 1200, limited => false}),
        [erx_cpufreq ! {cpufreq_reading, ?NAME} || _ <- lists:seq(1, 1000)],
        #{applied := Applied, sets := Sets} = record(),
        ?assertEqual({{1200, 1200}, 1}, {Applied, Sets})
    end).

never_answers_test_() -> {timeout, 30, fun never_answers/0}.

never_answers() ->
    with_service([{0, never}], 50, fun() ->
        wait_for_sets(1),
        until(fun() -> maps:get(applied, record()) =:= {timeout, 50} end, 1000),
        %% A set its deadline ended waits the retry period, then is sent again.
        wait_for_sets(2, ?RETRY_MS + 1000),
        [{set, First, _, _, _}, {set, Second, _, _, _}] = [Set || {set, _, _, _, _} = Set <- calls()],
        ?assert(Second - First >= 50 + ?RETRY_MS)
    end).

failures_are_retried_a_period_apart_test_() -> {timeout, 30, fun failures_are_retried_a_period_apart/0}.

failures_are_retried_a_period_apart() ->
    with_service([{0, {error, busy}}, {0, {error, busy}}, {0, {ok, 1500}}], 5000, fun() ->
        wait_for_sets(3, 3 * ?RETRY_MS),
        Times = [At || {set, At, _, _, _} <- calls()],
        ?assertEqual(3, length(Times)),
        ?assert(lists:all(fun({A, B}) -> B - A >= ?RETRY_MS end, lists:zip(lists:droplast(Times), tl(Times)))),
        until(fun() -> maps:get(applied, record()) =:= {1500, 1500} end, 1000)
    end).

unsupported_is_final_test() ->
    with_service([{0, unsupported}], 5000, fun() ->
        wait_for_sets(1),
        until(fun() -> maps:get(applied, record()) =:= unsupported end, 1000),
        reading(#{applied => unsupported, delivered => 600, limited => false}),
        [erx_cpufreq ! {cpufreq_reading, ?NAME} || _ <- lists:seq(1, 100)],
        ?assertMatch(#{sets := 1, timer := none}, maps:merge(record(), timer_of()))
    end).

%% The service killed after a set of 100 ms: the restarted one waits nine times that
%% after it ended before it sets the clock again.
restart_owes_the_wait_test() ->
    with_service([{100, {ok, 1500}}], 5000, fun() ->
        wait_for_sets(1),
        until(fun() -> maps:get(applied, record()) =:= {1500, 1500} end, 1000),
        Acked = now_ms(),
        Old = whereis(erx_cpufreq),
        exit(Old, kill),
        until(fun() -> is_pid(whereis(erx_cpufreq)) andalso whereis(erx_cpufreq) =/= Old end, 1000),
        wait_for_sets(2, 2000),
        [_, {set, Again, _, _, _}] = [Set || {set, _, _, _, _} = Set <- calls()],
        Again - Acked >= 850 orelse error({set_again_after, Again - Acked, calls()})
    end).

%% Before every clock is described, the record shows each clock unknown and a reading
%% is dropped; the service starts its sets once the description comes.
before_the_description_test() ->
    with_service([{0, {ok, 1500}}], 5000, #{describe_delay => 300}, fun() ->
        Service = whereis(erx_cpufreq),
        ?assertMatch(#{name := ?NAME, cpus := 16#f, applied := unknown, floor := unknown, sets := 0},
                     record()),
        erx_cpufreq ! {cpufreq_reading, ?NAME},
        ?assertMatch(#{applied := unknown}, record()),
        wait_for_applied({1500, 1500}),
        ?assertEqual(Service, whereis(erx_cpufreq))
    end).

%% The service's answer is what its collector, erx_cpufreq_records, shows: before the
%% description every attribute but the CPUs and the count of sets is unknown, and once
%% a set is acknowledged every attribute passes the schema and set_duration is the
%% set's time in nanoseconds.
the_answer_is_the_records_test() ->
    with_service([{0, {ok, 1500}}], 5000, #{describe_delay => 300}, fun() ->
        Before = attrs(),
        ?assertEqual([{service, unknown}], lists:usort([V || K := V <- Before, K =/= cpus, K =/= sets])),
        wait_for_applied({1500, 1500}),
        After = attrs(),
        ?assertEqual([], [K || K := {service, {error, invalid}} <- After]),
        ?assertMatch({service, {ok, Ns}} when is_integer(Ns), maps:get(set_duration, After)),
        ?assertEqual({service, {ok, {1500, 1500}}}, maps:get(applied, After))
    end).

attrs() ->
    {ok, [#{attrs := Attrs}]} = erx_cpufreq_records:records(erx_cpufreq:clocks(1000)),
    Attrs.

%% A driver's answer the seam does not name is a failure the service survives.
malformed_answer_test() ->
    with_service([{0, {ok}}], 5000, fun() ->
        Service = whereis(erx_cpufreq),
        wait_for_applied({error, malformed}),
        ?assertEqual(Service, whereis(erx_cpufreq))
    end).

%% An acknowledgement after its set's deadline is dropped: the set stays timed out.
late_acknowledgement_test() ->
    with_service([{200, {ok, 600}}], 50, fun() ->
        wait_for_applied({timeout, 50}),
        timer:sleep(400),
        ?assertMatch(#{applied := {timeout, 50}, sets := 1}, record())
    end).

restart_keeps_the_retry_time_test_() -> {timeout, 30, fun restart_keeps_the_retry_time/0}.

%% A set failed, then the service was killed: the restarted one sets the clock no
%% sooner than the failed set's retry time.
restart_keeps_the_retry_time() ->
    with_service([{0, {error, busy}}, {0, {ok, 1500}}], 5000, fun() ->
        wait_for_applied({error, busy}),
        killed(),
        wait_for_sets(2, ?RETRY_MS + 2000),
        [{set, First, _, _, _}, {set, Second, _, _, _}] = [Set || {set, _, _, _, _} = Set <- calls()],
        Second - First >= ?RETRY_MS orelse error({set_again_after, Second - First})
    end).

restart_with_a_set_in_flight_test_() -> {timeout, 30, fun restart_with_a_set_in_flight/0}.

%% The service killed while its set is unanswered: the restarted one waits out that
%% set's deadline and the retry period after it before it sets the clock again.
restart_with_a_set_in_flight() ->
    with_service([{0, never}], 500, fun() ->
        wait_for_sets(1),
        killed(),
        wait_for_sets(2, 500 + ?RETRY_MS + 2000),
        [{set, First, _, _, _}, {set, Second, _, _, _}] = [Set || {set, _, _, _, _} = Set <- calls()],
        Second - First >= 500 + ?RETRY_MS orelse error({set_again_after, Second - First})
    end).

%% Only the process registered as erx_cpufreq takes the keeper's table.
refused_take_test() ->
    with_service([{0, {ok, 1500}}], 5000, fun() ->
        wait_for_applied({1500, 1500}),
        Self = self(),
        _ = spawn(fun() -> Self ! {taken, erx_cpufreq_keeper:take()} end),
        ?assertEqual({error, refused}, receive {taken, Taken} -> Taken after 1000 -> no_answer end),
        ?assertMatch(#{applied := {1500, 1500}}, record())
    end).

%% A call or cast the keeper or the service does not know is refused or dropped and
%% ends neither: the keeper's end ends the machine, and so do the service's crashes
%% past the domain supervisor's restart limit.
stray_request_test() ->
    with_service([{0, {ok, 1500}}], 5000, fun() ->
        wait_for_applied({1500, 1500}),
        Keeper = whereis(erx_cpufreq_keeper),
        gen_server:cast(Keeper, stray),
        ?assertEqual({error, refused}, try gen_server:call(Keeper, stray, 1000) catch exit:Why -> {exit, Why} end),
        ?assertEqual(Keeper, whereis(erx_cpufreq_keeper)),
        Service = whereis(erx_cpufreq),
        ?assertEqual({error, refused},
                     try gen_server:call(Service, stray, 1000) catch exit:Ended -> {exit, Ended} end),
        ?assertEqual(Service, whereis(erx_cpufreq)),
        ?assertMatch(#{applied := {1500, 1500}}, record())
    end).

%% Two clocks whose sets share one channel are set one at a time, the second no sooner
%% than nine times the first set's 20 ms after it ended.
two_clocks_on_one_channel_test() ->
    with_service([{20, {ok, 1500}}], 5000, #{clocks => [?ARM, ?ARM2]}, fun() ->
        wait_for_sets(2),
        [{set, First, _, _, ?NAME}, {set, Second, _, _, <<"arm2">>}] = [Set || {set, _, _, _, _} = Set <- calls()],
        Second - First >= 20 + 9 * 20 orelse error({second_set_after, Second - First}),
        until(fun() -> applied_of_each() =:= [{1500, 1500}, {1500, 1500}] end, 1000)
    end).

applied_of_each() ->
    {ok, Clocks} = erx_cpufreq:clocks(1000),
    [Applied || #{applied := Applied} <- Clocks].

%% The service killed; returns once its supervisor has started the next one.
killed() ->
    Old = whereis(erx_cpufreq),
    exit(Old, kill),
    until(fun() -> is_pid(whereis(erx_cpufreq)) andalso whereis(erx_cpufreq) =/= Old end, 1000).

%%% The model driver.

describe(_Clock) ->
    Ref = make_ref(),
    log({describe, now_ms()}),
    [{deadline, Deadline}] = ets:lookup(?MODEL, deadline),
    [{describe_delay, Delay}] = ets:lookup(?MODEL, describe_delay),
    erlang:send_after(Delay, self(), {cpufreq_described, Ref,
                                      #{levels => {list, [600, 1500]}, sustained => 1500, chooser => service,
                                        channel => model, gap_ms => 0, transition_ms => 0,
                                        deadline_ms => Deadline}}),
    Ref.

set(#{name := Name}, Low, High) ->
    Ref = make_ref(),
    log({set, now_ms(), Low, High, Name}),
    case next_answer() of
        {_Delay, never} -> ok;
        {Delay, Result} -> erlang:send_after(Delay, self(), {cpufreq_ack, Ref, Result})
    end,
    Ref.

read(_Clock) ->
    [{reading, Reading}] = ets:lookup(?MODEL, reading),
    maps:merge(#{taken => now_ms(), frequency => unsupported, available => unsupported}, Reading).

%%% Helpers.

with_service(Answers, Deadline, Case) ->
    with_service(Answers, Deadline, #{}, Case).

%% Options: the clocks (?ARM alone by default) and how long each description takes.
with_service(Answers, Deadline, Options, Case) ->
    ?MODEL = ets:new(?MODEL, [named_table, public]),
    true = ets:insert(?MODEL, [{answers, Answers}, {deadline, Deadline}, {calls, []},
                               {describe_delay, maps:get(describe_delay, Options, 0)},
                               {reading, #{applied => unknown, delivered => unknown, limited => unknown}}]),
    Args = #{driver => ?MODULE, clocks => maps:get(clocks, Options, [?ARM])},
    {ok, Sup} = supervisor:start_link(?MODULE, Args),
    unlink(Sup),
    try Case()
    after
        Ref = monitor(process, Sup),
        exit(Sup, shutdown),
        receive {'DOWN', Ref, process, Sup, _} -> ok end,
        ets:delete(?MODEL)
    end.

%% The supervisor's callback: the children as erx_domain_sup has them. Its
%% restart limit is its own, 10 in 5 s where erx_domain_sup's 5 are shared,
%% enough for every case's kills.
init(Args) ->
    {ok, {#{strategy => one_for_one, auto_shutdown => any_significant, intensity => 10, period => 5},
          erx_cpufreq:child_specs(Args)}}.

log(Call) ->
    [{calls, Calls}] = ets:lookup(?MODEL, calls),
    true = ets:insert(?MODEL, {calls, Calls ++ [Call]}).

calls() ->
    [{calls, Calls}] = ets:lookup(?MODEL, calls),
    Calls.

%% The scripted answers in order; the last one answers every later set.
next_answer() ->
    case ets:lookup(?MODEL, answers) of
        [{answers, [Last]}] -> Last;
        [{answers, [Next | Rest]}] -> true = ets:insert(?MODEL, {answers, Rest}), Next
    end.

reading(Values) ->
    true = ets:insert(?MODEL, {reading, Values}).

record() ->
    {ok, [Clock]} = erx_cpufreq:clocks(1000),
    Clock.

timer_of() ->
    #{timer := Timer} = sys:get_state(erx_cpufreq),
    #{timer => Timer}.

wait_for_sets(Count) -> wait_for_sets(Count, 1000).

wait_for_applied(Applied) -> until(fun() -> maps:get(applied, record()) =:= Applied end, 1000).

wait_for_sets(Count, Ms) ->
    until(fun() -> length([set || {set, _, _, _, _} <- calls()]) >= Count end, Ms).

until(Done, Ms) when Ms > 0 ->
    case Done() of
        true -> ok;
        false -> timer:sleep(10), until(Done, Ms - 10)
    end;
until(Done, _Ms) ->
    ?assert(Done()).

now_ms() -> erlang:monotonic_time(millisecond).
