%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_supervisor_tests).
-moduledoc """
EUnit cases of erXos's supervisor:restarts/1 (otp/lib/stdlib/src/supervisor.erl),
the restarts a supervisor counts within its period, which the start table shows
as a row's ends (docs/design-apps.md, "Interfaces"). This module is also the
supervisor's callback: one permanent worker, and the intensity the case gives.
test/host/erx_supervisor_test.rb loads erXos's supervisor over stock's first.
""".
-behaviour(supervisor).

-include_lib("eunit/include/eunit.hrl").

-export([init/1, worker/0]).

init({Intensity, Period}) ->
    {ok, {#{strategy => one_for_one, intensity => Intensity, period => Period},
          [#{id => worker, start => {?MODULE, worker, []}}]}}.

worker() ->
    {ok, spawn_link(fun() -> receive after infinity -> ok end end)}.

a_new_supervisor_counts_no_restart_test() ->
    Sup = start(5, 60),
    ?assertEqual(0, supervisor:restarts(Sup)),
    stop(Sup).

each_restart_within_the_period_is_counted_test() ->
    Sup = start(5, 60),
    ok = end_worker(Sup),
    ?assertEqual(1, supervisor:restarts(Sup)),
    ok = end_worker(Sup),
    ok = end_worker(Sup),
    ?assertEqual(3, supervisor:restarts(Sup)),
    stop(Sup).

%% A restart older than the period is no longer counted, as the intensity check
%% (add_restart/1) no longer counts it.
a_restart_past_the_period_is_not_counted_test_() ->
    {timeout, 10,
     fun() ->
             Sup = start(5, 1),
             ok = end_worker(Sup),
             ?assertEqual(1, supervisor:restarts(Sup)),
             ?assertEqual(ok, wait_until(fun() -> supervisor:restarts(Sup) =:= 0 end, 400)),
             stop(Sup)
     end}.

%% A restart exactly one period old is still counted, as add_restart/1 drops only
%% a restart older than Now - Period: the restart is made within one second, R, so
%% its timestamp is R, and the count is read within second R + 1.
a_restart_one_period_old_is_counted_test_() ->
    {timeout, 20,
     fun() ->
             Sup = start(5, 1),
             R = restart_within_one_second(Sup, 10),
             ?assertEqual(ok, wait_until(fun() -> erlang:monotonic_time(second) >= R + 1 end, 200)),
             Ends = supervisor:restarts(Sup),
             ?assertEqual(R + 1, erlang:monotonic_time(second)),
             ?assertEqual(1, Ends),
             stop(Sup)
     end}.

%% Ends Sup's worker until its restart begins and ends within one second, which
%% is then the restart's timestamp; a restart that spans two seconds is waited out
%% of the count first, so the one returned is the only one counted.
restart_within_one_second(Sup, Tries) when Tries > 0 ->
    Before = erlang:monotonic_time(second),
    ok = end_worker(Sup),
    case erlang:monotonic_time(second) of
        Before -> Before;
        _ ->
            ?assertEqual(ok, wait_until(fun() -> supervisor:restarts(Sup) =:= 0 end, 400)),
            restart_within_one_second(Sup, Tries - 1)
    end.

start(Intensity, Period) ->
    process_flag(trap_exit, true),
    {ok, Sup} = supervisor:start_link(?MODULE, {Intensity, Period}),
    Sup.

stop(Sup) ->
    unlink(Sup),
    exit(Sup, shutdown).

%% Kills the worker and waits until the supervisor has started its next one.
end_worker(Sup) ->
    {ok, {worker, Worker, worker, _}} = supervisor:which_child(Sup, worker),
    exit(Worker, kill),
    wait_until(fun() ->
                       case supervisor:which_child(Sup, worker) of
                           {ok, {worker, Next, worker, _}} -> is_pid(Next) andalso Next =/= Worker;
                           _ -> false
                       end
               end, 200).

wait_until(_Done, 0) -> timeout;
wait_until(Done, Left) ->
    case Done() of
        true -> ok;
        false -> receive after 10 -> wait_until(Done, Left - 1) end
    end.
