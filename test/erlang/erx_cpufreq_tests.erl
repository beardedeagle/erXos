%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_cpufreq_tests).
-moduledoc """
The hosted service's rows of docs/design-frequency.md's "Verification" and
"Costs" that need no reading of a sensor: the service, its keeper and its
supervisor run on a model driver, this module, which records every call
and answers each set as the case scripts it: at once or after a delay,
with or without an applied level, a failure, `unsupported`, or never.
""".
-behaviour(erx_cpufreq).

-include_lib("eunit/include/eunit.hrl").

-export([describe/1, set/3, read/1]).

-define(MODEL, erx_cpufreq_model).
-define(ARM, #{name => <<"arm">>, cpus => 16#f, control => 3, levels => [600, 1500], sustained => 1500}).
-define(NAME, <<"arm">>).
-define(RETRY_MS, 5000).

%%% The cases.

first_set_is_the_sustained_level_test() ->
    with_service([{0, {ok, 1500}}], 5000, fun() ->
        wait_for_sets(1),
        ?assertEqual([{1500, 1500}], [{Low, High} || {set, _At, Low, High} <- calls()]),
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
        ?assertEqual(1, length([set || {set, _, _, _} <- calls()])),
        ?assertMatch(#{timer := none}, sys:get_state(erx_cpufreq))
    end).

%% The platform clamps in its acknowledgement: that is the settled controls, and the
%% readings that agree with it cause nothing.
clamp_is_settled_test() ->
    with_service([{0, {ok, 1200}}], 5000, fun() ->
        wait_for_applied({1200, 1200}),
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
        [{set, First, _, _}, {set, Second, _, _}] = [Set || {set, _, _, _} = Set <- calls()],
        ?assert(Second - First >= 50 + ?RETRY_MS)
    end).

failures_are_retried_a_period_apart_test_() -> {timeout, 30, fun failures_are_retried_a_period_apart/0}.

failures_are_retried_a_period_apart() ->
    with_service([{0, {error, busy}}, {0, {error, busy}}, {0, {ok, 1500}}], 5000, fun() ->
        wait_for_sets(3, 3 * ?RETRY_MS),
        Times = [At || {set, At, _, _} <- calls()],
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
        [_, {set, Again, _, _}] = [Set || {set, _, _, _} = Set <- calls()],
        Again - Acked >= 850 orelse error({set_again_after, Again - Acked, calls()})
    end).

%%% The model driver.

describe(_Clock) ->
    Ref = make_ref(),
    log({describe, now_ms()}),
    [{deadline, Deadline}] = ets:lookup(?MODEL, deadline),
    self() ! {cpufreq_described, Ref,
              #{levels => {list, [600, 1500]}, sustained => 1500, chooser => service, channel => model,
                gap_ms => 0, transition_ms => 0, deadline_ms => Deadline}},
    Ref.

set(_Clock, Low, High) ->
    Ref = make_ref(),
    log({set, now_ms(), Low, High}),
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
    ?MODEL = ets:new(?MODEL, [named_table, public]),
    true = ets:insert(?MODEL, [{answers, Answers}, {deadline, Deadline}, {calls, []},
                               {reading, #{applied => unknown, delivered => unknown, limited => unknown}}]),
    {ok, Sup} = erx_cpufreq_sup:start_link(#{driver => ?MODULE, clocks => [?ARM]}),
    unlink(Sup),
    try Case()
    after
        Ref = monitor(process, Sup),
        exit(Sup, shutdown),
        receive {'DOWN', Ref, process, Sup, _} -> ok end,
        ets:delete(?MODEL)
    end.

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
    until(fun() -> length([set || {set, _, _, _} <- calls()]) >= Count end, Ms).

until(Done, Ms) when Ms > 0 ->
    case Done() of
        true -> ok;
        false -> timer:sleep(10), until(Done, Ms - 10)
    end;
until(Done, _Ms) ->
    ?assert(Done()).

now_ms() -> erlang:monotonic_time(millisecond).
