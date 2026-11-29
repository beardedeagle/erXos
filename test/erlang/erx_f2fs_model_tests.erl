%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

%% The reference model, erx_f2fs_model (docs/design-f2fs.md, "The reference
%% model" and "The crash rule"): its semantics pinned by hand-checked cases,
%% and its agreement with erXos's F2FS volume on the host, over a fresh
%% medium through erx_f2fs_interp, on fixed workloads and on generated
%% small ones from fixed seeds. Every reply the volume gives must be one the
%% model answers, its listing must equal the model's at every sync and
%% remount and at the end, and its durable listing one of the model's
%% durable trees at every fsync, sync and remount.

-module(erx_f2fs_model_tests).

-include_lib("eunit/include/eunit.hrl").

-define(BLOCK, 4096).
-define(SEEDS, 24).

%%% Hand-checked semantics

%% Ops run in order from a fresh model, each answering one of its replies:
%% the model they leave.
run(Ops) -> run(Ops, erx_f2fs_model:new()).

run(Ops, Model) ->
    lists:foldl(fun({Op, Expected}, M) ->
                        {M1, Replies} = erx_f2fs_model:step(Op, M),
                        ?assertEqual({Op, Expected}, {Op, Replies}),
                        M1
                end, Model, Ops).

%% A path's attributes in Model's listing, its size left in for a file.
entry(Model, Path) ->
    {Path, Attributes} = lists:keyfind(Path, 1, erx_f2fs_model:listing(erx_f2fs_model:tree(Model))),
    Attributes.

paths(Tree) -> [Path || {Path, _} <- erx_f2fs_model:listing(Tree)].

writes_read_back_with_gaps_as_zeros_and_appends_at_the_end_test() ->
    M = run([{{create, h, [<<"f">>], 8#644}, [ok]},
             {{write, h, 2, <<"ab">>}, [{ok, 2}]},
             {{read, h, 0, 10}, [{ok, <<0, 0, "ab">>}]},
             {{open, g, [<<"f">>], append}, [ok]},
             {{write, g, 0, <<"cd">>}, [{ok, 2}]},
             {{read, h, 1, 4}, [{ok, <<0, "abc">>}]},
             {{read, g, 0, 1}, [{error, ebadf}]},
             {{read, h, 9, 1}, [{ok, <<>>}]},
             {{truncate, [<<"f">>], 8}, [ok]},
             {{read, h, 0, 10}, [{ok, <<0, 0, "abcd", 0, 0>>}]}]),
    ?assertMatch(#{kind := regular, size := 8, links := 1, mode := 8#644}, entry(M, [<<"f">>])).

refused_operations_answer_every_error_posix_allows_and_change_nothing_test() ->
    M = run([{{mkdir, [<<"d">>], 8#755}, [ok]},
             {{mkdir, [<<"e">>], 8#755}, [ok]},
             {{mkdir, [<<"e">>, <<"x">>], 8#755}, [ok]},
             {{create, h, [<<"f">>], 8#644}, [ok]}]),
    Refusals = [{{rename, [<<"d">>], [<<"e">>]}, [{error, enotempty}, {error, eexist}]},
                {{rmdir, [<<"e">>]}, [{error, enotempty}, {error, eexist}]},
                {{unlink, [<<"d">>]}, [{error, eisdir}, {error, eperm}]},
                {{rename, [<<"d">>], [<<"f">>]}, [{error, enotdir}]},
                {{rename, [<<"f">>], [<<"d">>]}, [{error, eisdir}]},
                {{rename, [<<"f">>], [<<"e">>]}, [{error, eisdir}, {error, enotempty}, {error, eexist}]},
                {{rename, [<<"e">>], [<<"e">>, <<"x">>, <<"y">>]}, [{error, einval}]},
                {{rmdir, [<<"f">>]}, [{error, enotdir}]},
                {{mkdir, [<<"f">>, <<"y">>], 8#755}, [{error, enotdir}]},
                {{create, h2, [<<"d">>], 8#644}, [{error, eexist}]},
                {{link, [<<"d">>], [<<"l">>]}, [{error, eperm}]},
                {{unlink, [<<"nope">>]}, [{error, enoent}]},
                {{open, g, [<<"d">>], write}, [{error, eisdir}]},
                {{mkdir, [binary:copy(<<"n">>, 256)], 8#755}, [{error, enametoolong}]}],
    run(Refusals, M),
    [?assertEqual({Op, M}, {Op, element(1, erx_f2fs_model:step(Op, M))}) || {Op, _} <- Refusals],
    %% A rename over an empty directory, a file over a file, and a name
    %% onto itself or onto another name of its inode succeed.
    M1 = run([{{rename, [<<"d">>], [<<"e">>, <<"x">>]}, [ok]},
              {{link, [<<"f">>], [<<"g">>]}, [ok]},
              {{rename, [<<"f">>], [<<"g">>]}, [ok]},
              {{rename, [<<"g">>], [<<"g">>]}, [ok]}], M),
    ?assertEqual([[], [<<"e">>], [<<"e">>, <<"x">>], [<<"f">>], [<<"g">>]],
                 paths(erx_f2fs_model:tree(M1))).

links_follow_the_entries_and_a_handle_keeps_an_unlinked_file_test() ->
    M = run([{{mkdir, [<<"d">>], 8#755}, [ok]},
             {{mkdir, [<<"d">>, <<"s">>], 8#700}, [ok]},
             {{create, h, [<<"d">>, <<"f">>], 8#600}, [ok]},
             {{write, h, 0, <<"one">>}, [{ok, 3}]},
             {{link, [<<"d">>, <<"f">>], [<<"f2">>]}, [ok]},
             {{symlink, <<"d/f">>, [<<"sym">>]}, [ok]}]),
    ?assertMatch(#{links := 3}, entry(M, [])),
    ?assertMatch(#{links := 3, kind := directory}, entry(M, [<<"d">>])),
    ?assertMatch(#{links := 2, link_class := [[<<"d">>, <<"f">>], [<<"f2">>]]}, entry(M, [<<"f2">>])),
    ?assertMatch(#{kind := symlink, size := 3, mode := 8#777, target := <<"d/f">>}, entry(M, [<<"sym">>])),
    ?assertEqual([{error, eloop}], element(2, erx_f2fs_model:step({open, g, [<<"sym">>], read}, M))),
    Spaced = erx_f2fs_model:space(M),
    M1 = run([{{unlink, [<<"d">>, <<"f">>]}, [ok]},
              {{unlink, [<<"f2">>]}, [ok]},
              {{write, h, 3, <<"two">>}, [{ok, 3}]},
              {{read, h, 0, 6}, [{ok, <<"onetwo">>}]}], M),
    ?assertEqual([[], [<<"d">>], [<<"d">>, <<"s">>], [<<"sym">>]], paths(erx_f2fs_model:tree(M1))),
    ?assertEqual(Spaced, erx_f2fs_model:space(M1)),
    M2 = run([{{close, h}, [ok]}, {{read, h, 0, 1}, [{error, ebadf}]}], M1),
    ?assertEqual(Spaced - 1, erx_f2fs_model:space(M2)).

the_space_counts_inodes_and_nonzero_blocks_past_the_first_test() ->
    M = run([{{create, h, [<<"f">>], 8#644}, [ok]},
             {{truncate, [<<"f">>], 10 * ?BLOCK}, [ok]},
             {{write, h, 3 * ?BLOCK, <<"x">>}, [{ok, 1}]},
             {{write, h, 7 * ?BLOCK + 5, <<"y">>}, [{ok, 1}]}]),
    %% The root and the file, and the second of the file's two nonzero blocks.
    ?assertEqual(3, erx_f2fs_model:space(M)),
    ?assert(erx_f2fs_model:enospc_allowed(M, 10, 7)),
    ?assertNot(erx_f2fs_model:enospc_allowed(M, 10, 6)).

durable_trees_change_only_at_a_commit_test() ->
    New = erx_f2fs_model:new(),
    Empty = erx_f2fs_model:tree(New),
    M = run([{{create, h, [<<"f">>], 8#644}, [ok]}, {{write, h, 0, <<"x">>}, [{ok, 1}]}]),
    ?assertEqual([Empty], erx_f2fs_model:acceptable(M, durable)),
    ?assertEqual([erx_f2fs_model:tree(M)], erx_f2fs_model:acceptable(M, {next, none})),
    Fsynced = run([{{fsync, h}, [ok]}], M),
    ?assertEqual([erx_f2fs_model:tree(M)], erx_f2fs_model:acceptable(Fsynced, durable)),
    %% A remount closes every handle and commits.
    Remounted = run([{{mkdir, [<<"d">>], 8#755}, [ok]}, {remount, [ok]}, {{read, h, 0, 1}, [{error, ebadf}]}],
                    Fsynced),
    ?assertEqual([[[], [<<"d">>], [<<"f">>]]], [paths(T) || T <- erx_f2fs_model:acceptable(Remounted, durable)]),
    %% A commit the volume makes between requests, and one during a rename:
    %% the tree before it and the tree after it.
    ?assertEqual([erx_f2fs_model:tree(M)], erx_f2fs_model:durable(erx_f2fs_model:committed(M))),
    During = erx_f2fs_model:committed(M, {rename, [<<"f">>], [<<"g">>]}),
    ?assertEqual([[[], [<<"f">>]], [[], [<<"g">>]]], lists:sort([paths(T) || T <- erx_f2fs_model:durable(During)])),
    ?assertEqual([erx_f2fs_model:tree(M)],
                 erx_f2fs_model:acceptable(M, {next, {rename, [<<"nope">>], [<<"g">>]}})).

a_commit_during_a_long_write_holds_each_block_prefix_test() ->
    M = run([{{create, h, [<<"f">>], 8#644}, [ok]}, {{write, h, 0, <<"old">>}, [{ok, 3}]}]),
    Bytes = binary:copy(<<"n">>, 2 * ?BLOCK),
    Op = {write, h, ?BLOCK - 1, Bytes},
    Sizes = [S || T <- erx_f2fs_model:acceptable(M, {next, Op}), {[<<"f">>], #{size := S}} <- erx_f2fs_model:listing(T)],
    %% Nothing, one byte to the first boundary, a block more, and all of it.
    ?assertEqual([3, ?BLOCK, 2 * ?BLOCK, 3 * ?BLOCK - 1], Sizes),
    %% A write of no bytes has one state, the tree as it is.
    ?assertEqual([erx_f2fs_model:tree(M)], erx_f2fs_model:acceptable(M, {next, {write, h, 9, <<>>}})).

%%% Agreement with the volume

%% Every run here goes through the interpreter, erx_f2fs_interp, on erXos's
%% F2FS at the data partition's least: every reply is one the model
%% answers, and the volume's listings at every sync and remount and at the
%% end are the model's, its durable listings the model's durable trees.
volume(Profile, Seed) ->
    #{seed => Seed, profile => Profile, geometry => data, backend => erx_f2fs_backend_volume}.

%% Directories made, renamed over empty and non-empty ones and into
%% themselves, removed and chmodded; files written, linked, renamed over a
%% link, appended through a second handle, read through a handle across
%% their unlink, truncated and symlinked. Some operations are refused on
%% purpose, each with the error the model answers.
fixed_workloads_agree_with_the_volume_test_() ->
    D = [<<"d">>], E = [<<"e">>], F = [<<"f">>], G = [<<"g">>],
    Workloads =
        [{"directories", [{mkdir, D, 8#755}, {mkdir, E, 8#755}, {mkdir, E ++ [<<"x">>], 8#700},
                          {rename, D, E}, {rmdir, E}, {rename, E, E ++ [<<"x">>, <<"y">>]},
                          {rename, D, E ++ [<<"x">>]}, {unlink, E}, sync, {rmdir, E ++ [<<"x">>]},
                          {chmod, E, 8#711}, remount]},
         {"files", [{create, 1, F, 8#644}, {write, 1, 5, <<"hello">>}, {read, 1, 0, 20},
                    {link, F, D}, {rename, F, D}, {open, 2, D, append}, {write, 2, 0, <<"!">>},
                    {fsync, 2}, {link, D, G}, {unlink, D}, {read, 1, 0, 20},
                    {write, 1, ?BLOCK - 2, binary:copy(<<"z">>, 9000)}, {truncate, G, 1}, {read, 2, 0, 1},
                    {read, 1, 0, 4}, {close, 2}, {close, 1}, {symlink, <<"g">>, F}, {truncate, F, 0},
                    {open, 3, F, read}, remount]}],
    [{Label, {timeout, 120, fun() -> erx_f2fs_interp:agree(volume(fixed, none), Ops) end}}
     || {Label, Ops} <- Workloads].

%% The general profile's workloads from fixed seeds.
random_workloads_agree_with_the_volume_test_() ->
    {timeout, 600,
     fun() ->
             [erx_f2fs_interp:agree(volume(general, Seed), erx_f2fs_workload:generate(Seed, general))
              || Seed <- lists:seq(1, ?SEEDS)]
     end}.
