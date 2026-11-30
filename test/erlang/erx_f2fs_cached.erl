%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_f2fs_cached).
-moduledoc """
The F2FS tests' need loops, as erx_f2fs_volume runs them: a step of
erx_f2fs_core, erx_f2fs_plan, erx_f2fs_clean or erx_f2fs_mount:root/2 run
over a fresh metadata cache of the volume's kinds (erx_f2fs_core:kinds/1),
each {need, Needs} answered from a medium and admitted as the kind it
names; and a mount, whose own need loop runs over a map of its own, with
its root then read through such a cache.

A medium is a map from address to block, a zero block for any address it
lacks, or a function from a list of addresses to such a map. A need never
names a block the cache holds, and a loop answers within ?ROUNDS needs.
""".

-export([cache/1, answered/3, over/3, mounted/2]).

-include_lib("eunit/include/eunit.hrl").

-define(BLOCK, 4096).
%% A step reads at most a walk of 64 nodes, the NAT and summary blocks they
%% fall in, and the data under them, a need a round at worst.
-define(ROUNDS, 256).
%% A mount's walk reads one chain block a round, at most two segments of them.
-define(MOUNT_ROUNDS, 1088).
%% A share no test's blocks pass, so no trim evicts what a step was given.
-define(SHARE, (1 bsl 30)).

-doc "A fresh metadata cache of the kinds of the volume Of names: a mounted volume or a core state.".
cache(Of) -> erx_blk_cache:new(#{kinds => erx_f2fs_core:kinds(superblock(Of)), share => ?SHARE}).

superblock(#{superblock := Super}) -> Super;
superblock(State) -> superblock(erx_f2fs_core:view(State)).

-doc "Step's answer over a fresh cache of Of's kinds, each need read from Medium.".
answered(Of, Step, Medium) -> over(cache(Of), Step, Medium).

-doc "Step's answer over Cache, each need read from Medium and admitted.".
over(Cache, Step, Medium) -> over(Cache, Step, Medium, ?ROUNDS).

over(Cache, Step, Medium, Rounds) ->
    case Step(Cache) of
        {need, Needs} when Rounds > 0 ->
            Held = [Address || {Address, _Bytes, _Forms} <- erx_blk_cache:entries(Cache)],
            ?assertEqual([], [Need || {Address, _Kind} = Need <- Needs, lists:member(Address, Held)]),
            Read = read(Medium, lists:usort([Address || {Address, _Kind} <- Needs])),
            lists:foreach(fun({Address, _Kind} = Need) -> erx_blk_cache:admit(Cache, Need, maps:get(Address, Read)) end,
                          Needs),
            over(Cache, Step, Medium, Rounds - 1);
        Answer ->
            Answer
    end.

-doc """
Mount's answer, Mount a function of the blocks read so far as
erx_f2fs_mount:mount/3 takes them, each need read from Medium, with its
root read through a fresh cache: {ok, Mounted} with its root, or the
mount's or the root's need or failure.
""".
mounted(Mount, Medium) ->
    case mapped(Mount, #{}, Medium, ?MOUNT_ROUNDS) of
        {ok, Unrooted} -> answered(Unrooted, fun(Cache) -> erx_f2fs_mount:root(Unrooted, Cache) end, Medium);
        Other -> Other
    end.

mapped(Mount, Given, Medium, Rounds) ->
    case Mount(Given) of
        {need, Addresses} when Rounds > 0 ->
            ?assertEqual([], [Address || Address <- Addresses, is_map_key(Address, Given)]),
            mapped(Mount, maps:merge(Given, read(Medium, lists:usort(Addresses))), Medium, Rounds - 1);
        Answer ->
            Answer
    end.

read(Medium, Addresses) when is_function(Medium, 1) -> Medium(Addresses);
read(Medium, Addresses) -> maps:from_list([{A, maps:get(A, Medium, <<0:(?BLOCK * 8)>>)} || A <- Addresses]).
