%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

%% The reference model, erx_f2fs_model (docs/design-f2fs.md, "The reference
%% model" and "The crash rule"): its semantics pinned by hand-checked cases,
%% and its agreement with erXos's F2FS volume on the host, over a fresh
%% medium through erx_f2fs's callbacks, on fixed workloads and on random
%% small ones from fixed seeds. Every reply the volume gives must be one the
%% model answers, and the volume's listing must equal the model's at every
%% fsync, sync and remount and at the end.

-module(erx_f2fs_model_tests).

-include_lib("eunit/include/eunit.hrl").
-include("generated/erx_abi.hrl").

-define(BLOCK, 4096).
-define(SEEDS, 24).
-define(STEPS, 60).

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

%% The volume's side of a run: the volume, its device and the medium it
%% started on, and the volume's handle for each of the workload's.
volume_side() ->
    Medium = erx_f2fs_volume_tests:fresh(),
    {Volume, Device} = erx_f2fs_volume_tests:start_on(Medium, read_write),
    #{volume => Volume, device => Device, handles => #{}}.

%% The node Path names, walked from the root.
walked(#{volume := Volume}, Path) ->
    lists:foldl(fun(Name, {ok, Node}) ->
                        case erx_f2fs:walk(Node, Name, Volume) of
                            {ok, Child, _Qid} -> {ok, Child};
                            {error, _} = Error -> Error
                        end;
                   (_Name, Error) ->
                        Error
                end, {ok, erx_f2fs_volume_tests:root_of(Volume)}, Path).

%% Path's parent directory node and its last name.
parent(Side, Path) ->
    {Dirs, [Name]} = lists:split(length(Path) - 1, Path),
    case walked(Side, Dirs) of
        {ok, Dir} -> {ok, Dir, Name};
        Error -> Error
    end.

%% Op run on the volume: the reply and the side after it.
on_volume({create, H, Path, Mode}, #{volume := Volume, handles := Handles} = Side) ->
    maybe
        {ok, Dir, Name} ?= parent(Side, Path),
        {ok, _Node, _Qid, Handle} ?= erx_f2fs:make(Dir, Name, {file, Mode, ?ERX_P9_O_RDWR bor ?ERX_P9_O_EXCL}, Volume),
        {ok, Side#{handles := Handles#{H => Handle}}}
    else
        Error -> {Error, Side}
    end;
on_volume({open, H, Path, Access}, #{volume := Volume, handles := Handles} = Side) ->
    Flags = #{read => 0, write => ?ERX_P9_O_WRONLY, read_write => ?ERX_P9_O_RDWR,
              append => ?ERX_P9_O_WRONLY bor ?ERX_P9_O_APPEND},
    maybe
        {ok, Node} ?= walked(Side, Path),
        {ok, Handle} ?= erx_f2fs:open(Node, maps:get(Access, Flags), Volume),
        {ok, Side#{handles := Handles#{H => Handle}}}
    else
        Error -> {Error, Side}
    end;
on_volume({close, H}, #{volume := Volume, handles := Handles} = Side) ->
    {erx_f2fs:clunk(maps:get(H, Handles), Volume), Side#{handles := maps:remove(H, Handles)}};
on_volume({read, H, Offset, Count}, #{volume := Volume, handles := Handles} = Side) ->
    {erx_f2fs:read(maps:get(H, Handles), Offset, Count, Volume), Side};
on_volume({write, H, Offset, Bytes}, #{volume := Volume, handles := Handles} = Side) ->
    case erx_f2fs:write(maps:get(H, Handles), Offset, Bytes, Volume) of
        {ok, Count, _At} -> {{ok, Count}, Side};
        Error -> {Error, Side}
    end;
on_volume({fsync, H}, #{volume := Volume, handles := Handles} = Side) ->
    {erx_f2fs:fsync(maps:get(H, Handles), Volume), Side};
on_volume({truncate, Path, Size}, Side) ->
    {setattr(Side, Path, #{size => Size}), Side};
on_volume({chmod, Path, Mode}, Side) ->
    {setattr(Side, Path, #{mode => Mode}), Side};
on_volume({mkdir, Path, Mode}, Side) ->
    {made(Side, Path, {directory, Mode, self()}), Side};
on_volume({symlink, Target, Path}, Side) ->
    {made(Side, Path, {symlink, Target}), Side};
on_volume({link, Existing, Path}, Side) ->
    case walked(Side, Existing) of
        {ok, Node} -> {made(Side, Path, {link, Node}), Side};
        Error -> {Error, Side}
    end;
on_volume({unlink, Path}, Side) ->
    {unlinked(Side, Path, file), Side};
on_volume({rmdir, Path}, Side) ->
    {unlinked(Side, Path, directory), Side};
on_volume({rename, From, To}, #{volume := Volume} = Side) ->
    maybe
        {ok, Dir, Name} ?= parent(Side, From),
        {ok, NewDir, NewName} ?= parent(Side, To),
        {erx_f2fs:rename(Dir, Name, NewDir, NewName, Volume), Side}
    else
        Error -> {Error, Side}
    end;
on_volume(sync, #{volume := Volume} = Side) ->
    {ok, Handle} = erx_f2fs:open(erx_f2fs_volume_tests:root_of(Volume), 0, Volume),
    Reply = erx_f2fs:fsync(Handle, Volume),
    ok = erx_f2fs:clunk(Handle, Volume),
    {Reply, Side};
on_volume(remount, #{volume := Volume, device := Device}) ->
    Reply = erx_f2fs_volume:unmount(Volume),
    {Medium, _Journal} = gen_server:call(Device, journal),
    erx_f2fs_volume_tests:stop(Volume),
    unlink(Device),
    exit(Device, kill),
    {Volume1, Device1} = erx_f2fs_volume_tests:start_on(Medium, read_write),
    {Reply, #{volume => Volume1, device => Device1, handles => #{}}}.

setattr(#{volume := Volume} = Side, Path, Changes) ->
    case walked(Side, Path) of
        {ok, Node} -> erx_f2fs:setattr({node, Node}, Changes, Volume);
        Error -> Error
    end.

made(#{volume := Volume} = Side, Path, What) ->
    maybe
        {ok, Dir, Name} ?= parent(Side, Path),
        {ok, _Node, _Qid} ?= erx_f2fs:make(Dir, Name, What, Volume),
        ok
    end.

unlinked(#{volume := Volume} = Side, Path, Kind) ->
    case parent(Side, Path) of
        {ok, Dir, Name} -> erx_f2fs:unlink(Dir, Name, Kind, Volume);
        Error -> Error
    end.

%% The volume's listing, comparable to the model's.
volume_listing(#{volume := Volume}) ->
    erx_f2fs_model:comparable(erx_f2fs_listing:of_tree(erx_f2fs_volume_tests:volume_reader(Volume))).

%% Ops run on the model and the volume side by side from a fresh medium,
%% each next op chosen by Next from the step and the volume side's open
%% handles: every reply the volume gives is one the model answers, and the
%% volume's listing equals the model's after every op. Whenever the model
%% commits, a read-only mount of what the volume wrote lists the durable
%% tree. Label names the run in a failure.
agree(Label, Next) ->
    agree(Label, Next, erx_f2fs_model:new(), volume_side(), 1).

agree(Label, Next, Model, #{volume := Volume, device := Device} = Side, Step) ->
    case Next(Step, maps:keys(maps:get(handles, Side))) of
        done ->
            erx_f2fs_volume_tests:stop(Volume),
            unlink(Device),
            exit(Device, kill);
        Op ->
            {Model1, Replies} = erx_f2fs_model:step(Op, Model),
            {Reply, Side1} = on_volume(Op, Side),
            ?assert(lists:member(Reply, Replies), {Label, Step, Op, {volume, Reply}, {model, Replies}}),
            Where = {Label, Step, Op},
            agreed(Where, erx_f2fs_model:tree(Model1), volume_listing(Side1)),
            case erx_f2fs_model:durable(Model1) =:= erx_f2fs_model:durable(Model) of
                true -> ok;
                false -> agreed(Where, durable_tree(Model1), durable_listing(Side1))
            end,
            agree(Label, Next, Model1, Side1, Step + 1)
    end.

agreed(Where, Tree, Listing) ->
    ?assertEqual({Where, []}, {Where, erx_f2fs_listing:diff(erx_f2fs_model:listing(Tree), Listing)}).

%% The one durable tree of a model that committed between requests.
durable_tree(Model) ->
    [Tree] = erx_f2fs_model:durable(Model),
    Tree.

%% The listing of what the volume side's device holds, through a read-only
%% volume of its own.
durable_listing(#{device := Device}) ->
    {Medium, _Journal} = gen_server:call(Device, journal),
    {Volume, Reader} = erx_f2fs_volume_tests:start_on(Medium, read_only),
    Listing = volume_listing(#{volume => Volume}),
    erx_f2fs_volume_tests:stop(Volume),
    unlink(Reader),
    exit(Reader, kill),
    Listing.

%% A fixed workload as a Next.
fixed(Ops) ->
    Indexed = maps:from_list(lists:enumerate(Ops)),
    fun(Step, _Open) -> maps:get(Step, Indexed, done) end.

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
    [{Label, {timeout, 120, fun() -> agree(Label, fixed(Ops)) end}} || {Label, Ops} <- Workloads].

%% A random op over a small pool of names two deep, in the seeded stream; a
%% handle is named by the step that opens it, so a seed replays its workload.
random_op(Step, _Open) when Step > ?STEPS -> done;
random_op(Step, Open) ->
    Path = fun() -> [pick([<<"a">>, <<"b">>, <<"c">>]) || _ <- lists:seq(1, rand:uniform(2))] end,
    case rand:uniform(20) of
        1 -> {create, {h, Step}, Path(), 8#600 bor rand:uniform(8#77)};
        2 -> {open, {h, Step}, Path(), pick([read, write, read_write, append])};
        3 -> case Open of [] -> sync; _ -> {close, pick(Open)} end;
        N when N =< 6 ->
            case Open of
                [] -> {mkdir, Path(), 8#755};
                _ -> {write, pick(Open), pick([0, 1, ?BLOCK - 3, 2 * ?BLOCK, 5000]),
                      binary:copy(<<(rand:uniform(255))>>, pick([1, 10, ?BLOCK, 6000]))}
            end;
        7 -> case Open of [] -> sync; _ -> {read, pick(Open), pick([0, 3, ?BLOCK]), pick([5, 9000])} end;
        8 -> case Open of [] -> sync; _ -> {fsync, pick(Open)} end;
        9 -> {truncate, Path(), pick([0, 7, ?BLOCK + 1, 3 * ?BLOCK])};
        10 -> {chmod, Path(), 8#700 bor rand:uniform(8#77)};
        11 -> {mkdir, Path(), 8#755};
        12 -> {rmdir, Path()};
        13 -> {unlink, Path()};
        N when N =< 16 -> {rename, Path(), Path()};
        17 -> {link, Path(), Path()};
        18 -> {symlink, pick([<<"a">>, <<"b/c">>]), Path()};
        19 -> sync;
        20 -> pick([remount, sync, sync])
    end.

pick(List) -> lists:nth(rand:uniform(length(List)), List).

random_workloads_agree_with_the_volume_test_() ->
    {timeout, 600,
     fun() ->
             [begin
                  rand:seed(exsss, {Seed, Seed * 7, Seed * 13}),
                  agree({seed, Seed}, fun random_op/2)
              end || Seed <- lists:seq(1, ?SEEDS)]
     end}.
