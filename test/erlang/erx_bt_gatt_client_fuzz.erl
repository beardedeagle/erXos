%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

%% The fuzz target of the `ble` facet's client (docs/design-bluetooth.md, "The `ble`
%% facet" and "The client"): erx_gatt:event/2, the reader of every message a handler
%% receives, and erx_gatt:answer/2, the reader of the facet's answers, both from the
%% Bluetooth domain. A round writes a term near one of the shapes they take, an event in
%% the owner's envelope, another domain's or none, with each field right or replaced, or
%% an answer of each operation, and judges the result against the rules written out here,
%% apart from erx_gatt's own code. Whatever arrives, neither makes an atom or raises, and:
%%
%% * an event is taken, unchanged, exactly when it is in the owner's envelope and of one of
%%   the five shapes with every field of its type: `connected` with a map of exactly
%%   `level`, open, encrypted or authenticated, and `bond`, none or a bond's id of 32
%%   lower-case hexadecimal digits; `mtu` at least ATT's default; `subscribed` with an
%%   atom and none, notify or indicate; `write` with two references, an atom and a binary;
%%   `disconnected`; every other message is unknown;
%% * an answer is kept exactly when it is an attach's table (atoms to a map of exactly
%%   `max`, 0 to 512, and `access`, atoms to atoms), `ok` for another operation, or a
%%   refusal with an atom; every other answer is `{error, badarg}`.
%%
%% The seed comes from make check-fuzz.

-module(erx_bt_gatt_client_fuzz).
-export([run/1]).

-include("generated/erx_abi.hrl").

-define(ROUNDS, 50000).
-define(OWNER, 5).

run([Seed]) ->
    rand:seed(exsss, {20, 26, list_to_integer(Seed)}),
    ok = erx_fuzz_warm:closure(?MODULE),
    %% Atoms the rounds use, made before they are counted.
    _ = [erx_origin, connected, mtu, subscribed, write, disconnected, level, bond, other, open, encrypted,
         authenticated, bonded, none, notify, indicate, always, rx, tx, max, access, attach, set,
         reply, ok, error, busy, gone, badarg, extra],
    Atoms = erlang:system_info(atom_count),
    [round() || _ <- lists:seq(1, ?ROUNDS)],
    Atoms =:= erlang:system_info(atom_count) orelse verdict({atoms_made, erlang:system_info(atom_count) - Atoms}),
    io:format("fuzz: ~b rounds ok, seed ~s~n", [?ROUNDS, Seed]).

round() ->
    case rand:uniform(2) of
        1 -> event_round();
        2 -> answer_round()
    end.

%% ---- events ----

event_round() ->
    {Event, Valid} = event(),
    Envelope = pick([owner, owner, owner, other, bare]),
    Message = case Envelope of
                  owner -> {erx_origin, ?OWNER, Event};
                  other -> {erx_origin, ?OWNER + 1, Event};
                  bare -> Event
              end,
    Result = try erx_gatt:event(?OWNER, Message)
             catch Class:Reason -> verdict({event_raised, Class, Reason, Message})
             end,
    case {Envelope =:= owner andalso Valid, Result} of
        {true, {ok, Event}} -> ok;
        {false, unknown} -> ok;
        _ -> verdict({event_misjudged, Message, Result})
    end.

%% An event with each field right or, at random, replaced; Valid says whether all are right.
event() ->
    Fields = case rand:uniform(6) of
                 1 -> [connected, conn(), info()];
                 2 -> [mtu, conn(), field(fun() -> ?ERX_ATT_MTU_DEFAULT - 1 + rand:uniform(600) end,
                                          [?ERX_ATT_MTU_DEFAULT - 1, 0, -1, mtu, 23.0])];
                 3 -> [subscribed, conn(), char(), field(fun() -> pick([none, notify, indicate]) end, [always, 1])];
                 4 -> [write, field(fun make_ref/0, [req]), conn(), char(),
                       field(fun() -> <<0:(rand:uniform(64) - 1)/unit:8>> end, [[1], value, <<1:1>>])];
                 5 -> [disconnected, conn()];
                 6 -> [pick([other, 1, "write"]), conn()]
             end,
    Tag = hd(Fields),
    Valid = lists:member(Tag, [connected, mtu, subscribed, write, disconnected])
            andalso lists:all(fun({V, _}) -> V end, tl(Fields)),
    {list_to_tuple([Tag | [T || {_, T} <- tl(Fields)]]), Valid}.

conn() -> field(fun make_ref/0, [conn, 1, self()]).

char() -> field(fun() -> pick([rx, tx]) end, [<<"rx">>, "rx", 1, {rx}]).

%% A connected event's map: right three times in eight, else with one thing wrong.
info() ->
    Right = #{level => pick([open, encrypted, authenticated]), bond => pick([none, bond_id()])},
    case rand:uniform(8) of
        1 -> {false, maps:remove(pick([level, bond]), Right)};
        2 -> {false, Right#{level := pick([none, bonded, 2])}};
        3 -> {false, Right#{bond := pick([bonded, <<>>, binary:part(bond_id(), 0, 31), <<(bond_id())/binary, $0>>,
                                          <<"A", (binary:part(bond_id(), 1, 31))/binary>>,
                                          <<"g", (binary:part(bond_id(), 1, 31))/binary>>])}};
        4 -> {false, Right#{extra => 1}};
        5 -> {false, info};
        _ -> {true, Right}
    end.

bond_id() ->
    << <<(lists:nth(rand:uniform(16), "0123456789abcdef"))>> || _ <- lists:seq(1, 32) >>.

%% A field: right three times in four, else one of Wrong.
field(Right, Wrong) ->
    case rand:uniform(4) of
        4 -> {false, pick(Wrong)};
        _ -> {true, Right()}
    end.

%% ---- answers ----

answer_round() ->
    Kind = pick([attach, set, notify, indicate, reply]),
    {Answer, Kept} = answer(Kind),
    Result = try erx_gatt:answer(Kind, Answer)
             catch Class:Reason -> verdict({answer_raised, Class, Reason, Kind, Answer})
             end,
    case {Kept, Result} of
        {true, Answer} -> ok;
        {false, {error, badarg}} -> ok;
        _ -> verdict({answer_misjudged, Kind, Answer, Result})
    end.

answer(Kind) ->
    case rand:uniform(5) of
        1 -> {ok, Kind =/= attach};
        2 -> Reason = pick([gone, busy, 7, "gone"]), {{error, Reason}, is_atom(Reason)};
        3 -> {Table, Valid} = table(), {{ok, Table}, Kind =:= attach andalso Valid};
        4 -> {pick([error, {ok}, {error, gone, 1}, [], <<"ok">>]), false};
        5 -> {{ok, 1}, false}
    end.

%% A table of up to four characteristics, the table right or with one entry wrong at a random
%% place, so a reader that judges only some of the entries fails.
table() ->
    Chars = lists:sublist([rx, tx, ctl, data], rand:uniform(5) - 1),
    Bad = pick([none | Chars]),
    {maps:from_list([entry(Char, Char =:= Bad) || Char <- Chars]), Bad =:= none}.

entry(Char, false) ->
    {Char, #{max => rand:uniform(513) - 1, access => access()}};
entry(Char, true) ->
    case rand:uniform(7) of
        1 -> {Char, #{max => pick([513, -1, max, 4.0]), access => #{}}};
        2 -> {Char, #{max => 4, access => maps:put(pick([write, <<"w">>]), pick([1, <<"open">>]), access())}};
        3 -> {Char, #{max => 4, access => access}};
        4 -> {Char, #{max => 4, access => #{}, extra => 1}};
        5 -> {Char, #{max => 4}};
        6 -> {Char, limits};
        7 -> {<<"rx">>, #{max => 4, access => #{}}}
    end.

%% Up to three accesses, each with a level.
access() ->
    maps:from_list(lists:sublist([{read, open}, {write, encrypted}, {notify, bonded}], rand:uniform(4) - 1)).

%% ---- helpers ----

pick(List) -> lists:nth(rand:uniform(length(List)), List).

verdict(Verdict) ->
    io:format("fuzz verdict: ~p~n", [Verdict]),
    halt(1).
