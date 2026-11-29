%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

%% The power-cut harness's cases (docs/design-f2fs.md, "The power-cut
%% harness"): the states it makes of a phase, and the host slice's fixed
%% workloads, each run through erx_f2fs_harness with up to four unflushed
%% block writes enumerated whole. deep/0 runs the host runs' part: up to ten,
%% and the generator's workloads under the fsync_chains and general profiles
%% at the small geometry.
-module(erx_f2fs_harness_tests).

-export([deep/0]).

-include_lib("eunit/include/eunit.hrl").

-define(BLOCK, 4096).

slice() -> #{geometry => small, unflushed => 4, samples => 32, mount_samples => 1, seed => 1}.

%%% The states of a phase

%% A write whose every sector changes.
changed(A) -> {A, <<0:(?BLOCK * 8)>>, binary:copy(<<(A + 1)>>, ?BLOCK)}.

%% A write whose first sector alone changes.
first_sector(A) -> {A, <<0:(?BLOCK * 8)>>, <<(binary:copy(<<(A + 1)>>, 512))/binary, 0:((?BLOCK - 512) * 8)>>}.

states(Writes, Options) -> erx_f2fs_harness:states(Writes, maps:merge(slice(), Options)).

%% Up to two blocks, every choice of every sector; past that, each block's
%% every subset of its sectors with the others kept and with them lost, and
%% every subset of whole blocks; past the unflushed bound, none and all
%% kept, and samples. A
%% sector written with the bytes it held is no choice.
a_phase_is_enumerated_by_the_designs_three_families_test() ->
    ?assertMatch({E, []} when length(E) =:= 256, states([changed(1)], #{samples => 0})),
    ?assertMatch({E, []} when length(E) =:= 65536, states([changed(1), changed(2)], #{samples => 0})),
    %% Each of three blocks: 256 subsets with the other two kept and 256
    %% with them lost; none kept and all kept are in each block's sets.
    ?assertMatch({E, []} when length(E) =:= 3 * 512 - 4, states([changed(A) || A <- [1, 2, 3]], #{samples => 0})),
    %% Each of five blocks kept alone, lost alone, and all and none; then
    %% every subset of the five.
    Five = [first_sector(A) || A <- lists:seq(1, 5)],
    ?assertMatch({E, []} when length(E) =:= 32, states(Five, #{unflushed => 5, samples => 0})),
    ?assertEqual({[0, 31], []}, states(Five, #{unflushed => 4, samples => 0})),
    ?assertMatch({[0, 31], S} when length(S) > 0, states(Five, #{unflushed => 4, samples => 8})),
    Same = {7, <<1:(?BLOCK * 8)>>, <<1:(?BLOCK * 8)>>},
    ?assertEqual({[0], []}, states([Same], #{samples => 4})).

%% Samples draw every changed sector on its own, so a phase past every
%% family's bounds still meets states no family makes, and none is drawn
%% twice or drawn where a family has it.
samples_reach_past_the_families_test() ->
    rand:seed(exsss, {1, 2, 3}),
    Writes = [changed(A) || A <- lists:seq(1, 12)],
    {Enumerated, Sampled} = states(Writes, #{samples => 50}),
    ?assert(length(Sampled) > 40),
    ?assertEqual([], [M || M <- Sampled, lists:member(M, Enumerated)]),
    ?assertEqual(lists:usort(Sampled), lists:sort(Sampled)).

%%% The host slice's workloads

%% A file written in two blocks and part of a third, fsynced, extended past
%% a gap and overwritten in part, fsynced and synced: every cut of every
%% phase reads each block as a write put it there or as zeros, never as a
%% block another write's slot names before that write reached the medium.
no_stale_block_after_a_cut_test_() ->
    {timeout, 600, fun() -> report(no_stale_block, erx_f2fs_harness:run(slice(), stale_block_workload())) end}.

stale_block_workload() ->
    Pay = fun erx_f2fs_workload:payload/3,
    [{create, a, [<<"a">>], 8#644},
     {write, a, 0, Pay(0, 2 * ?BLOCK + 100, 1)},
     {fsync, a},
     {write, a, 4 * ?BLOCK, Pay(4 * ?BLOCK, ?BLOCK, 2)},
     {write, a, 100, Pay(100, 300, 3)},
     {fsync, a},
     {close, a},
     sync].

report(Name, #{phases := Phases, enumerated := Enumerated, sampled := Sampled}) ->
    io:format(user, "harness ~s: ~b phases, ~b states enumerated, ~b sampled~n",
              [Name, Phases, Enumerated, Sampled]).

%%% The host runs

-doc """
The host runs' part of the harness: the fixed workloads with up to ten
unflushed block writes enumerated whole, and the generator's workloads
under the fsync_chains and general profiles at the small geometry.
""".
-spec deep() -> ok.
deep() ->
    Deep = (slice())#{unflushed => 10, samples => 64, mount_samples => 2},
    report(no_stale_block, erx_f2fs_harness:run(Deep, stale_block_workload())),
    [report(io_lib:format("~s seed ~b", [Profile, Seed]),
            erx_f2fs_harness:run(Deep#{seed => Seed}, erx_f2fs_workload:generate(Seed, Profile)))
     || Profile <- [fsync_chains, general], Seed <- lists:seq(1, 4)],
    ok.
