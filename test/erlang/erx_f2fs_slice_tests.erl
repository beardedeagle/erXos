%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

%% The workloads part of F2FS's host slice (docs/design-f2fs.md, "Where
%% each test runs"): every cell of erx_f2fs_workload:cells/0, each seed's
%% workload run through erx_f2fs_interp on the reference model and on
%% erXos's F2FS at the cell's geometry, each trace judged against the
%% model. A failure names its cell and seed, which rerun it.

-module(erx_f2fs_slice_tests).

-include_lib("eunit/include/eunit.hrl").

cells_agree_with_the_model_test_() ->
    [{lists:flatten(io_lib:format("~p ~p seed ~p ~p", [Geometry, Profile, Seed, Backend])),
      {timeout, 300,
       fun() ->
               Cell = #{seed => Seed, profile => Profile, geometry => Geometry, backend => Backend},
               erx_f2fs_interp:agree(Cell, erx_f2fs_workload:generate(Seed, Profile))
       end}}
     || #{geometry := Geometry, profile := Profile, seeds := Seeds} <- erx_f2fs_workload:cells(),
        Seed <- Seeds,
        Backend <- [erx_f2fs_backend_model, erx_f2fs_backend_volume]].

%% Every profile makes a workload of its own from each seed, the same one
%% each time, and two seeds make two.
workloads_follow_their_seed_test() ->
    [begin
         W = erx_f2fs_workload:generate(1, Profile),
         ?assertEqual(W, erx_f2fs_workload:generate(1, Profile)),
         ?assertNotEqual(W, erx_f2fs_workload:generate(2, Profile))
     end || Profile <- erx_f2fs_workload:profiles()].

%% A reply or a listing a backend gets wrong is the run's failure, at the
%% index of its event in the trace.
a_wrong_reply_is_the_runs_failure_at_its_index_test() ->
    Cell = #{seed => none, profile => fixed, geometry => small, backend => erx_f2fs_backend_model},
    Trace = #{events := [E1, E2 | Rest]} =
        erx_f2fs_interp:run(Cell, [{create, h, [<<"f">>], 8#644}, {write, h, 0, <<"abc">>},
                                   {read, h, 0, 3}, sync]),
    ?assertEqual(ok, erx_f2fs_interp:check(Trace)),
    Wrong = Trace#{events := [E1, E2#{reply := {ok, 2}} | Rest]},
    ?assertMatch({failed, {2, {write, h, 0, _}, {reply, {ok, 2}, model, [{ok, 3}]}}},
                 erx_f2fs_interp:check(Wrong)),
    [E3, E4] = Rest,
    Listed = Trace#{events := [E1, E2, E3, E4#{current := []}]},
    ?assertMatch({failed, {4, sync, {current, [_ | _]}}}, erx_f2fs_interp:check(Listed)).

%% A version that moves on a request the model does not commit at is a
%% checkpoint the backend took of its own during that request: its durable
%% listing may be any state of the request's progress, the tree before it
%% included, and a tree outside them fails the run. A durable listing after
%% an fsync must be the model's tree.
a_checkpoint_of_the_backends_own_holds_the_requests_states_test() ->
    Cell = #{seed => none, profile => fixed, geometry => small, backend => erx_f2fs_backend_model},
    Create = {create, h, [<<"f">>], 8#644},
    Write = {write, h, 0, binary:copy(<<"w">>, 3 * 4096)},
    Trace = #{events := [E1, E2, E3]} = erx_f2fs_interp:run(Cell, [Create, Write, {fsync, h}]),
    ?assertEqual(ok, erx_f2fs_interp:check(Trace)),
    {Created, _} = erx_f2fs_model:step(Create, erx_f2fs_model:new()),
    Before = erx_f2fs_model:listing(erx_f2fs_model:tree(Created)),
    #{committed := C2} = E2,
    Moved = fun(Durable) -> Trace#{events := [E1, E2#{committed := C2 + 1, durable => Durable}, E3]} end,
    ?assertEqual(ok, erx_f2fs_interp:check(Moved(Before))),
    {Other, _} = erx_f2fs_model:step({write, h, 0, <<"x">>}, Created),
    Outside = erx_f2fs_model:listing(erx_f2fs_model:tree(Other)),
    ?assertMatch({failed, {2, {write, h, 0, _}, {durable, [_ | _]}}}, erx_f2fs_interp:check(Moved(Outside))),
    ?assertMatch({failed, {3, {fsync, h}, {durable, [_ | _]}}},
                 erx_f2fs_interp:check(Trace#{events := [E1, E2, E3#{durable := Before}]})).
