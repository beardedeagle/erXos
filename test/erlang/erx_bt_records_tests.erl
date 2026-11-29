%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_bt_records_tests).
-moduledoc """
The Bluetooth domain's counters (erx_bt_counters) and the collector of `/proc/bt`
(erx_bt_records), on the host (docs/design-bluetooth.md, "Inspection").
""".

-include_lib("eunit/include/eunit.hrl").

-define(MAX, 16#7FFFFFFFFFFFFFFF).
-define(ADDRESS, <<16#C0, 1, 2, 3, 4, 16#5F>>).

%% ---- the counters ----

%% A link's counts survive its end: the keeper, not the process that counted, holds them,
%% and the record names the keeper.
a_links_counts_survive_its_end_test() ->
    with_keeper(fun(Keeper) ->
        counting(fun() -> [erx_bt_counters:add(dropped_frames) || _ <- [1, 2]],
                          erx_bt_counters:add(refused_pdus),
                          erx_bt_counters:add({failed_pairings, peer}) end),
        {ok, Keeper, Attrs} = erx_bt_counters:read(),
        ?assertMatch(#{dropped_frames := {ok, 2}, refused_pdus := {ok, 1}, framing_errors := {ok, 0},
                       dropped_events := {ok, 0}, failed_pairings := {ok, [{peer, 1}]}}, Attrs)
    end).

%% Each counter counts in its own slot: a failed pairing by reason, in the schema's order.
each_counter_has_its_own_slot_test() ->
    with_keeper(fun(_Keeper) ->
        Counters = [framing_errors, dropped_events, dropped_frames, refused_pdus],
        counting(fun() -> [erx_bt_counters:add(C) || {N, C} <- lists:enumerate(Counters), _ <- lists:seq(1, N)],
                          erx_bt_counters:add({failed_pairings, timeout}),
                          [erx_bt_counters:add({failed_pairings, confirm}) || _ <- [1, 2]] end),
        {ok, _, Attrs} = erx_bt_counters:read(),
        ?assertEqual(#{framing_errors => {ok, 1}, dropped_events => {ok, 2}, dropped_frames => {ok, 3},
                       refused_pdus => {ok, 4}, failed_pairings => {ok, [{confirm, 2}, {timeout, 1}]}}, Attrs)
    end).

%% With no keeper, nothing counts and nothing fails.
no_keeper_counts_nowhere_test() ->
    persistent_term:erase(erx_bt_counters),
    ?assertEqual(ok, erx_bt_counters:add(framing_errors)),
    ?assertEqual(none, erx_bt_counters:read()).

%% A counter at 2^63 - 1 reads as itself; one past it has wrapped below zero and reads as
%% at least the bound, partial, never the wrapped total.
a_counter_saturates_test() ->
    Raw = maps:from_keys(keys(), 0),
    ?assertMatch(#{framing_errors := {ok, ?MAX}}, erx_bt_counters:attrs(Raw#{framing_errors => ?MAX})),
    ?assertMatch(#{framing_errors := {partial, ?MAX}},
                 erx_bt_counters:attrs(Raw#{framing_errors => -?MAX - 1})),
    ?assertMatch(#{failed_pairings := {partial, [{dhkey, ?MAX}, {peer, 3}]}},
                 erx_bt_counters:attrs(Raw#{{failed_pairings, dhkey} => -5, {failed_pairings, peer} => 3})).

%% The array itself wraps there, and the collector's record still validates.
the_array_wraps_into_saturation_test() ->
    with_keeper(fun(_Keeper) ->
        #{counters := Array, layout := #{dropped_events := Index}} = persistent_term:get(erx_bt_counters),
        counters:put(Array, Index, ?MAX),
        erx_bt_counters:add(dropped_events),
        {ok, _, Attrs} = erx_bt_counters:read(),
        ?assertMatch(#{dropped_events := {partial, ?MAX}}, Attrs),
        ?assertMatch({ok, #{attrs := #{dropped_events := {runtime, {partial, ?MAX}}}}},
                     erx_bt_records:controller(unknown, unknown, erx_bt_counters:read()))
    end).

%% ---- the collector ----

%% Before the bring-up read anything the controller's facts are unknown, the stage is
%% bringup, and the counters and keeper are the keeper's.
controller_during_bringup_test() ->
    with_keeper(fun(Keeper) ->
        {ok, #{attrs := Attrs, children := Children}} =
            erx_bt_records:controller({ok, #{core => #{}, ready => none}}, {ok, ?ADDRESS}, erx_bt_counters:read()),
        ?assertEqual([connections, bonds], Children),
        ?assertEqual({runtime, {ok, bringup}}, maps:get(state, Attrs)),
        [?assertEqual({runtime, unknown}, maps:get(K, Attrs))
         || K <- [manufacturer, hci_version, hci_subversion, lmp_version, lmp_subversion, patch, address]],
        ?assertEqual({runtime, {ok, <<"C0:01:02:03:04:5F">>}}, maps:get(identity, Attrs)),
        ?assertEqual({runtime, {ok, erx_inspector:proc_id(Keeper)}}, maps:get(keeper, Attrs)),
        ?assertEqual({runtime, {ok, 0}}, maps:get(framing_errors, Attrs))
    end).

%% Once ready, the versions and the address the bring-up read; a controller process that
%% is not running reads unknown and one that missed its wait a timeout, its counters
%% still the keeper's.
controller_ready_and_missing_test() ->
    with_keeper(fun(_Keeper) ->
        Version = #{hci_version => 12, hci_subversion => 300, lmp_version => 12, company => 15, lmp_subversion => 7},
        %% The shape erx_bt_hci_core keeps a fact in: the bare value the command returned.
        Core = #{read_local_version => Version, read_bd_addr => ?ADDRESS},
        {ok, #{attrs := Ready}} = erx_bt_records:controller({ok, #{core => Core, ready => #{}}}, unknown,
                                                           erx_bt_counters:read()),
        ?assertMatch(#{state := {runtime, {ok, ready}}, manufacturer := {runtime, {ok, 15}},
                       lmp_subversion := {runtime, {ok, 7}}, patch := {runtime, unsupported},
                       address := {runtime, {ok, <<"C0:01:02:03:04:5F">>}}, identity := {runtime, unknown}}, Ready),
        {ok, #{attrs := Gone}} = erx_bt_records:controller(unknown, {timeout, 250}, erx_bt_counters:read()),
        ?assertMatch(#{state := {runtime, unknown}, identity := {runtime, {timeout, 250}},
                       dropped_events := {runtime, {ok, 0}}}, Gone)
    end).

%% With no counters published, every counter and the keeper are unavailable, never zero.
controller_without_keeper_test() ->
    persistent_term:erase(erx_bt_counters),
    {ok, #{attrs := Attrs}} = erx_bt_records:controller(unknown, unknown, erx_bt_counters:read()),
    [?assertEqual({runtime, {error, unavailable}}, maps:get(K, Attrs))
     || K <- [keeper, framing_errors, dropped_events, dropped_frames, refused_pdus, failed_pairings]].

%% A bond's record is its id, identity address and level; a key the store's map might
%% carry never reaches it.
a_bond_never_shows_a_key_test() ->
    Id = <<"0123456789abcdef0123456789abcdef">>,
    Record = erx_bt_records:bond(#{id => Id, address => ?ADDRESS, type => random, level => authenticated,
                                   ltk => <<0:128>>, irk => <<1:128>>}),
    ?assertMatch(#{path := [bt, bonds, Id], kind := bt_bond, id := Id}, Record),
    ?assertEqual(#{id => {runtime, {ok, Id}}, identity => {runtime, {ok, <<"C0:01:02:03:04:5F">>}},
                   level => {runtime, {ok, authenticated}}}, maps:get(attrs, Record)).

%% With no store running, the bonds are unavailable; the connections are unsupported.
bonds_and_connections_without_the_stack_test() ->
    ?assertEqual({error, unavailable}, erx_bt_records:collect([bt, bonds])),
    ?assertEqual({error, unavailable}, erx_bt_records:collect([bt, bonds, <<"00">>])),
    ?assertEqual({error, unsupported}, erx_bt_records:collect([bt, connections])),
    ?assertEqual({error, unsupported}, erx_bt_records:entries([bt, connections])).

%% ---- helpers ----

keys() ->
    {ok, #{type := {type, List}}} = erx_schema:attribute(bt, failed_pairings),
    {ok, {list, {type, Tuple}, _}} = erx_schema:type(List),
    {ok, {tuple, [{atoms, Reasons}, _]}} = erx_schema:type(Tuple),
    [framing_errors, dropped_events, dropped_frames, refused_pdus] ++ [{failed_pairings, R} || R <- Reasons].

%% Runs Case with counters kept by a process of their own, as erx_bt_sup keeps them.
with_keeper(Case) ->
    Self = self(),
    Keeper = spawn(fun() -> ok = erx_bt_counters:start(), Self ! {kept, self()}, receive stop -> ok end end),
    receive {kept, Keeper} -> ok end,
    try Case(Keeper)
    after
        Keeper ! stop,
        persistent_term:erase(erx_bt_counters)
    end.

%% Runs Count in a process that ends once it has counted, as a link does.
counting(Count) ->
    {Pid, Monitor} = spawn_monitor(Count),
    receive {'DOWN', Monitor, process, Pid, Reason} -> ?assertEqual(normal, Reason) end.
