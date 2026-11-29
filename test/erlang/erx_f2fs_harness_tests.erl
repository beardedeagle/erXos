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

%% The namespace's rows: renames, links, a truncate into a partial block
%% and a raise past it, an fsync of a new file and of an old one beside an
%% overwrite, a file unlinked while open, written and fsynced as an orphan
%% the checkpoint lists (C15), then closed, which frees it before the next
%% checkpoint (C16), and an unlink no checkpoint covers (C17); then a
%% directory grown past one dentry block.
namespace_rows_after_a_cut_test_() ->
    {timeout, 600, fun() -> report(namespace, erx_f2fs_harness:run(slice(), namespace_workload(40))) end}.

namespace_workload(Names) ->
    Pay = fun erx_f2fs_workload:payload/3,
    [{mkdir, [<<"d">>], 8#755},
     {create, a, [<<"d">>, <<"a">>], 8#644},
     {write, a, 0, Pay(0, ?BLOCK + 10, 1)},
     {create, b, [<<"b">>], 8#600},
     {write, b, 0, Pay(0, 3 * ?BLOCK, 2)},
     {fsync, b},
     {link, [<<"b">>], [<<"d">>, <<"c">>]},
     {rename, [<<"d">>, <<"a">>], [<<"e">>]},
     {truncate, [<<"b">>], ?BLOCK + 7},
     {unlink, [<<"e">>]},
     {write, a, 2 * ?BLOCK, Pay(2 * ?BLOCK, 100, 3)},
     {fsync, a},
     {close, a},
     {chmod, [<<"b">>], 8#640},
     {unlink, [<<"d">>, <<"c">>]},
     {write, b, 0, Pay(0, 200, 4)},
     {truncate, [<<"b">>], 5 * ?BLOCK + 1},
     {fsync, b},
     {close, b},
     {symlink, <<"b">>, [<<"s">>]},
     {mkdir, [<<"g">>], 8#755}]
    ++ lists:append([[{create, {g, I}, [<<"g">>, name(I)], 8#644}, {close, {g, I}}] || I <- lists:seq(1, Names)])
    ++ [sync].

%% A long name, so that few fill a dentry block.
name(I) -> iolist_to_binary(io_lib:format("~3..0b-~s", [I, binary:copy(<<"n">>, 60)])).

%% A file of more than a section's blocks, fsynced, closed, unlinked and
%% synced, so that commit frees what it held; then a file of as many
%% blocks, whose writes the log places in free sections again (C1, C6).
freed_section_after_a_cut_test_() ->
    {timeout, 600, fun() -> report(freed_section, erx_f2fs_harness:run(slice_wide(), freed_section_workload())) end}.

%% The slice's settings for workloads of large phases, sampled less.
slice_wide() -> (slice())#{samples => 4}.

freed_section_workload() ->
    Pay = fun erx_f2fs_workload:payload/3,
    [{create, a, [<<"a">>], 8#644},
     {write, a, 0, Pay(0, 600 * ?BLOCK, 1)},
     {fsync, a},
     {close, a},
     {unlink, [<<"a">>]},
     sync,
     {create, b, [<<"b">>], 8#644},
     {write, b, 0, Pay(0, 600 * ?BLOCK, 2)}].

%% Four files written in turn in 64-block writes, two of them closed,
%% unlinked and synced, then a fifth file of more blocks than the volume
%% would have left had the unlinked files stayed: every write of the fifth
%% file is answered, and every cut state meets the crash rule (C1, C6);
%% nothing checks from the journal which of its blocks land where the
%% unlinked files lay. A
%% backend that keeps its walks' holds keeps the unlinked files as
%% orphans, and the fifth file's eighth write answers enospc.
unlinked_files_make_room_after_a_cut_test_() ->
    {timeout, 600, fun() -> report(unlinked_room, erx_f2fs_harness:run(slice_wide(), unlinked_room_workload())) end}.

unlinked_room_workload() ->
    Pay = fun erx_f2fs_workload:payload/3,
    Run = 64 * ?BLOCK,
    Path = fun(I) -> [<<"f", (integer_to_binary(I))/binary>>] end,
    [{create, {f, I}, Path(I), 8#644} || I <- lists:seq(1, 4)]
    ++ [{write, {f, I}, R * Run, Pay(R * Run, Run, I)} || R <- lists:seq(0, 5), I <- lists:seq(1, 4)]
    ++ lists:append([[{close, {f, I}}, {unlink, Path(I)}] || I <- [2, 4]])
    ++ [sync, {create, {f, 5}, Path(5), 8#644}]
    ++ [{write, {f, 5}, R * Run, Pay(R * Run, Run, 5)} || R <- lists:seq(0, 9)].

%% The format over a volume holding a file: every cut leaves the earlier
%% volume, no valid superblock or the empty volume, as its phase allows.
a_cut_format_test_() ->
    {timeout, 600, fun() -> report(format, erx_f2fs_harness:format(slice(), stale_block_workload())) end}.

report(Name, #{phases := Phases, enumerated := Enumerated, sampled := Sampled}) ->
    io:format(user, "harness ~s: ~b phases, ~b states enumerated, ~b sampled~n",
              [Name, Phases, Enumerated, Sampled]).

%%% The host runs

-doc """
The host runs' part of the harness: the stale-block workload with up to
ten unflushed block writes enumerated whole, and the generator's workloads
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
