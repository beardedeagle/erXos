%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

%% EUnit cases that do not run to a verdict of their own, for
%% test/host/eunit_cancel_test.rb: each is cancelled rather than failed,
%% the way a case is when a process it calls crashes. The host tests'
%% EUnit judge (ErlangBuild.capture_eunit) must count each as a failure.
-module(eunit_cancel_tests).
-behaviour(gen_server).

-include_lib("eunit/include/eunit.hrl").

-export([init/1, handle_call/3, handle_cast/2]).

init([]) -> {ok, none}.

%% Only known has a clause: any other call ends the server with
%% function_clause, and the linked caller with it.
handle_call(known, _From, State) -> {reply, ok, State}.

handle_cast(_Message, State) -> {noreply, State}.

%% The test process dies with the linked server it called.
linked_server_crash_test() ->
    {ok, Server} = gen_server:start_link(?MODULE, [], []),
    gen_server:call(Server, unknown).

%% The case never runs: its setup crashes.
setup_crash_test_() ->
    {setup, fun() -> erlang:error(setup_crashed) end, fun(_) -> ok end, [?_test(ok)]}.

%% The case runs past its deadline.
timeout_test_() ->
    {timeout, 0.1, ?_test(timer:sleep(5000))}.

%% The case halts the VM with status 0, which ends the run before EUnit
%% reports: the exit status passes it, the missing summary line must not.
halting_test() ->
    erlang:halt(0).
