%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

%% The login service's core against docs/design-login.md's table, "A row's states",
%% for root_line, exhaustively: every state a row can be in, against every event, gives
%% the next state, the effects by kind and the answer the table names. Then the cases
%% the table's rows imply beyond one step: the bound and late answers.
-module(erx_login_core_tests).

-include_lib("eunit/include/eunit.hrl").

-define(FROM, from).

owner() -> list_to_pid("<0.4001.0>").
other() -> list_to_pid("<0.4002.0>").
facet() -> list_to_pid("<0.4100.0>").
other_facet() -> list_to_pid("<0.4101.0>").

grant() -> grant(facet(), 2).
grant(Facet, Logins) -> #{facet => Facet, grantee => 7, line => tty_line, logins => Logins}.

req(Request) -> {request, owner(), grant(), ?FROM, Request}.

%% root_line with the console's root session, domain 5.
-define(ROOT, {root_line, {ok, 5}}).

%% Each state the table names, reached by the core's own steps from an empty table.
states() -> [none, pending, logged_in].

reach(State) ->
    lists:foldl(fun(Event, T) -> element(1, erx_login_core:step(Event, T)) end,
                erx_login_core:new(), path(State)).

%% The mint is step 0, the table's first.
path(none) -> [];
path(pending) -> [req(?ROOT)];
path(logged_in) -> path(pending) ++ [{answer, {step, 0}, {ok, line}}].

requests() -> [?ROOT, {root_line, none}].

%% The design's table for a request: {next state of the owner's row, effect kinds, answer}.
expected_request(none, {root_line, {ok, _}}) -> {pending, [monitor, mint], none};
expected_request(none, {root_line, none}) -> {none, [reply], {error, unavailable}};
expected_request(State, _Request) -> {State, [reply], {error, badarg}}.

the_table_holds_for_every_state_and_request_test_() ->
    [{lists:flatten(io_lib:format("~p x ~p", [S, R])),
      fun() -> ?assertEqual(expected_request(S, R), observed(erx_login_core:step(req(R), reach(S))))
      end} || S <- states(), R <- requests()].

%% The design's table for the answer of the pending mint: {state, effects, answer}. A
%% refused mint stops nothing: the session is the console's.
the_mint_s_answer_is_as_the_table_says_test_() ->
    [{lists:flatten(io_lib:format("pending answered ~p", [A])),
      fun() -> ?assertEqual(E, observed(erx_login_core:step({answer, {step, 0}, A}, reach(pending)))) end}
     || {A, E} <- [{{ok, line}, {logged_in, [reply], {ok, line}}},
                   {{error, no_line}, {none, [log, demonitor, reply], {error, unavailable}}}]].

late_answers_and_other_ends_change_nothing_test_() ->
    [{atom_to_list(S),
      fun() ->
              T = reach(S),
              ?assertEqual({T, []}, erx_login_core:step({answer, {step, 99}, {ok, line}}, T)),
              ?assertEqual({T, []}, erx_login_core:step({down, other()}, T))
      end} || S <- states()].

the_owner_s_end_frees_every_row_test_() ->
    [{atom_to_list(S),
      fun() ->
              {T, Effects} = erx_login_core:step({down, owner()}, reach(S)),
              ?assertEqual(case S of
                               pending -> [{reply, ?FROM, {error, unavailable}}];
                               _ -> []
                           end, Effects),
              ?assertEqual(#{}, erx_login_core:rows(T)),
              ?assertEqual(0, erx_login_core:count(facet(), T))
      end} || S <- states()].

%% root_line mints the grant's line of the console's root session for the grantee, with
%% the facet, not the caller, as the opening, so the line ends with the grant.
root_line_mints_the_console_s_session_with_the_facet_as_opening_test() ->
    Facet = facet(),
    Owner = owner(),
    ?assertMatch({_T, [{monitor, Owner}, {mint, {step, 0}, tty_line, 5, 7, Facet}]},
                 erx_login_core:step(req(?ROOT), erx_login_core:new())).

%% With no console session root_line keeps no row, so the owner's next call is answered.
root_line_with_no_console_session_keeps_no_row_test() ->
    {T, [{reply, ?FROM, {error, unavailable}}]} = erx_login_core:step(req({root_line, none}), erx_login_core:new()),
    ?assertEqual(#{}, erx_login_core:rows(T)),
    ?assertMatch({_, [{monitor, _}, {mint, _, _, _, _, _}]}, erx_login_core:step(req(?ROOT), T)).

the_logins_th_row_is_taken_and_the_next_refused_test() ->
    Grant = grant(facet(), 2),
    Root = fun(Owner, T) -> erx_login_core:step({request, Owner, Grant, ?FROM, ?ROOT}, T) end,
    [A, B, C] = [list_to_pid("<0.5000.0>"), list_to_pid("<0.5001.0>"), list_to_pid("<0.5002.0>")],
    {T1, _} = Root(A, erx_login_core:new()),
    {T2, E2} = Root(B, T1),
    ?assertMatch([{monitor, _}, {mint, _, _, _, _, _}], E2),
    {T3, E3} = Root(C, T2),
    ?assertEqual([{reply, ?FROM, {error, unavailable}}], E3),
    {T4, _} = erx_login_core:step({down, A}, T3),
    {_T5, E5} = Root(C, T4),
    ?assertMatch([{monitor, _}, {mint, _, _, _, _, _}], E5).

each_grant_s_bound_is_its_own_test() ->
    {T1, _} = erx_login_core:step({request, owner(), grant(facet(), 1), ?FROM, ?ROOT}, erx_login_core:new()),
    {_T2, Effects} = erx_login_core:step({request, other(), grant(other_facet(), 1), ?FROM, ?ROOT}, T1),
    ?assertMatch([{monitor, _}, {mint, _, _, _, _, _}], Effects).

%% A row of one grant, in any state, answers every request through another grant badarg
%% and changes nothing.
a_request_through_another_grant_touches_no_row_test_() ->
    [{lists:flatten(io_lib:format("~p x ~p", [S, R])),
      fun() ->
              T = reach(S),
              ?assertEqual({T, [{reply, ?FROM, {error, badarg}}]},
                           erx_login_core:step({request, owner(), grant(other_facet(), 2), ?FROM, R}, T))
      end} || S <- states(), S =/= none, R <- requests()].

%% The row's state, the kinds of the effects and the answer, if one went back.
observed({T, Effects}) ->
    State = maps:get(owner(), erx_login_core:rows(T), none),
    Answer = case [A || {reply, ?FROM, A} <- Effects] of
                 [A] -> A;
                 [] -> none
             end,
    {State, [element(1, E) || E <- Effects], Answer}.
