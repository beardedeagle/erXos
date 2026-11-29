%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_f2fs_workload).
-moduledoc """
The workloads every F2FS host test runs (docs/design-f2fs.md, "Testing on
the host"): generate/2 makes a list of erx_f2fs_model operations from a
seed and a profile, and cells/0 is the fixed list of cells the host slice
runs, each a geometry, a profile and its seeds.

A workload is a pure function of its seed and profile, so a failure reruns
from its seed. A workload ends at a fixed count of operations, so its bytes
are bounded the same at every geometry, and a geometry is only the volume
a cell formats. The generator steps the reference model alongside, taking
its first reply, so it writes, reads and closes only the handles the model
holds open, and reads only through those it holds readable; a backend
that disagrees has already failed at the first reply that differs. Every
written byte depends on its file offset, as fsx's do, so a block placed in
the wrong slot reads back wrong.

The profiles weight the generator:

* general: every operation over a small pool of names two deep;
* one_file: one file written, truncated and reopened, its bytes read back
  through a readable handle after every change, the method of fsx;
* node_tree: one sparse file written across the edges of its node tree,
  the inode's address array to the first direct node, the first direct
  node to the second, and the second to the first indirect node's first
  and second children;
* names: one directory of names up to 255 bytes, made, renamed and
  removed, so its dentries spill past the first level's bucket;
* fsync_chains: a few files each written and fsynced many times between
  syncs.

The design's near-full profile, which meets the cleaner, waits for the
cleaner (TODO.md); a run that answers enospc fails.
""".

-export([generate/2, cells/0, fixed/0, geometry_sectors/1, profiles/0, payload/3]).
-export_type([profile/0, geometry/0, cell/0]).

-include("generated/erx_abi.hrl").

-define(BLOCK, 4096).
-define(SECTOR, 512).
-define(MIB, (1 bsl 20)).

-doc "A generator's weighting of the operations.".
-type profile() :: general | one_file | node_tree | names | fsync_chains.
-doc """
A volume a cell formats: small, 56 MiB, the smallest erXos formats, and
data, the data partition's least.
""".
-type geometry() :: small | data.
-doc "A geometry, a profile and the seeds the cell runs.".
-type cell() :: #{geometry := geometry(), profile := profile(), seeds := [pos_integer()]}.

%% The operations a workload stops at.
-define(STEPS, 60).
%% The node tree's edges a node_tree workload writes across, in file
%% blocks: a window of WINDOW blocks from each edge's base covers it
%% whatever the inode's extra attributes and inline xattrs leave of its
%% 923 addresses. The volume answers a write past 64 blocks short, so a
%% window write starts at the base or HALF blocks into the window, and one
%% of the two volume writes spans the edge wherever it lies.
-define(WINDOW, 80).
-define(HALF, 32).
-define(INODE_SLOTS_LEAST, (?ERX_F2FS_ADDRS_PER_INODE - 70)).

%%% The cells

-doc "The cells the host slice runs, in order, each with its fixed seeds.".
-spec cells() -> [cell()].
cells() ->
    [#{geometry => small, profile => general, seeds => [1, 2, 3]},
     #{geometry => data, profile => general, seeds => [4]},
     #{geometry => small, profile => one_file, seeds => [1, 2]},
     #{geometry => small, profile => node_tree, seeds => [1]},
     #{geometry => small, profile => names, seeds => [1]},
     #{geometry => data, profile => fsync_chains, seeds => [1]}].

-doc """
The interpreter's fixed workloads, each with its label: directories made,
renamed over empty and non-empty ones and into themselves, removed and
chmodded; files written, linked, renamed over a link, appended through a
second handle, read through a handle across their unlink, truncated and
symlinked. Some operations are refused on purpose, each with the error
the model answers.
""".
-spec fixed() -> [{string(), [erx_f2fs_model:op()]}].
fixed() ->
    D = [<<"d">>], E = [<<"e">>], F = [<<"f">>], G = [<<"g">>],
    [{"directories", [{mkdir, D, 8#755}, {mkdir, E, 8#755}, {mkdir, E ++ [<<"x">>], 8#700},
                      {rename, D, E}, {rmdir, E}, {rename, E, E ++ [<<"x">>, <<"y">>]},
                      {rename, D, E ++ [<<"x">>]}, {unlink, E}, sync, {rmdir, E ++ [<<"x">>]},
                      {chmod, E, 8#711}, remount]},
     {"files", [{create, 1, F, 8#644}, {write, 1, 5, <<"hello">>}, {read, 1, 0, 20},
                {link, F, D}, {rename, F, D}, {open, 2, D, append}, {write, 2, 0, <<"!">>},
                {fsync, 2}, {link, D, G}, {unlink, D}, {read, 1, 0, 20},
                {write, 1, ?BLOCK - 2, binary:copy(<<"z">>, 9000)}, {truncate, G, 1}, {read, 2, 0, 1},
                {read, 1, 0, 4}, {close, 2}, {close, 1}, {symlink, <<"g">>, F}, {truncate, F, 0},
                {open, 3, F, read}, remount]}].

-doc "Every profile.".
-spec profiles() -> [profile()].
profiles() -> [general, one_file, node_tree, names, fsync_chains].

-doc "The sectors of a geometry's volume.".
-spec geometry_sectors(geometry()) -> pos_integer().
geometry_sectors(small) -> 56 * ?MIB div ?SECTOR;
geometry_sectors(data) -> ?ERX_MEDIUM_DATA_SECTORS_MIN.

%%% The generator

-doc "The workload of Seed under Profile.".
-spec generate(pos_integer(), profile()) -> [erx_f2fs_model:op()].
generate(Seed, Profile) ->
    State = #{rand => rand:seed_s(exsss, {Seed, Seed * 7 + 1, Seed * 13 + 2}),
              model => erx_f2fs_model:new(), open => [], readable => [], step => 1, ops => []},
    #{ops := Ops} = generated(Profile, prologue(Profile, State)),
    lists:reverse(Ops).

%% The operations every workload of Profile starts with.
prologue(one_file, State) -> emit({create, {h, 0}, [<<"f">>], 8#644}, State);
prologue(node_tree, State) -> emit({create, {h, 0}, [<<"f">>], 8#644}, State);
prologue(names, State) -> emit({mkdir, [<<"d">>], 8#755}, State);
prologue(_Profile, State) -> State.

generated(_Profile, #{step := Step} = State) when Step > ?STEPS -> State;
generated(Profile, State) ->
    {Ops, State1} = next(Profile, State),
    generated(Profile, read_back(Profile, lists:foldl(fun emit/2, State1, Ops))).

%% Op appended to the workload, stepped on the model to follow which
%% handles it holds open, and which of them it may read through.
emit(Op, #{model := Model, open := Open, readable := Readable, step := Step, ops := Ops} = State) ->
    {Model1, [Reply | _]} = erx_f2fs_model:step(Op, Model),
    {Open1, Readable1} = case {Op, Reply} of
                             {{create, H, _, _}, ok} -> {[H | Open], [H | Readable]};
                             {{open, H, _, read}, ok} -> {[H | Open], [H | Readable]};
                             {{open, H, _, read_write}, ok} -> {[H | Open], [H | Readable]};
                             {{open, H, _, _}, ok} -> {[H | Open], Readable};
                             {{close, H}, _} -> {lists:delete(H, Open), lists:delete(H, Readable)};
                             {remount, _} -> {[], []};
                             _ -> {Open, Readable}
                         end,
    State#{model := Model1, open := Open1, readable := Readable1, step := Step + 1, ops := [Op | Ops]}.

%% The next operations of Profile, a handle named by the step that opens it.
next(general, #{open := Open, step := Step} = State0) ->
    {Path, State} = path(State0),
    case uniform(20, State) of
        {1, S} -> mode(fun(M) -> {create, {h, Step}, Path, M} end, S);
        {2, S} -> pick_with([read, write, read_write, append], fun(A) -> {open, {h, Step}, Path, A} end, S);
        {3, S} when Open =:= [] -> {[sync], S};
        {3, S} -> pick_with(Open, fun(H) -> {close, H} end, S);
        {N, S} when N =< 6, Open =:= [] -> {[{mkdir, Path, 8#755}], S};
        {N, S} when N =< 6 -> write(Open, [0, 1, ?BLOCK - 3, 2 * ?BLOCK, 5000], [1, 10, ?BLOCK, 6000], S);
        {7, S} when Open =:= [] -> {[sync], S};
        {7, S} -> read(Open, [0, 3, ?BLOCK], [5, 9000], S);
        {8, S} when Open =:= [] -> {[sync], S};
        {8, S} -> pick_with(Open, fun(H) -> {fsync, H} end, S);
        {9, S} -> pick_with([0, 7, ?BLOCK + 1, 3 * ?BLOCK], fun(Size) -> {truncate, Path, Size} end, S);
        {10, S} -> mode(fun(M) -> {chmod, Path, M} end, S);
        {11, S} -> {[{mkdir, Path, 8#755}], S};
        {12, S} -> {[{rmdir, Path}], S};
        {13, S} -> {[{unlink, Path}], S};
        {N, S0} when N =< 16 -> {To, S} = path(S0), {[{rename, Path, To}], S};
        {17, S0} -> {To, S} = path(S0), {[{link, Path, To}], S};
        {18, S} -> pick_with([<<"a">>, <<"b/c">>], fun(T) -> {symlink, T, Path} end, S);
        {19, S} -> {[sync], S};
        {20, S} -> pick_with([remount, sync, sync], fun(Op) -> Op end, S)
    end;
next(one_file, #{open := Open, step := Step} = State) ->
    F = [<<"f">>],
    {Ops, S1} = case {Open, uniform(10, State)} of
                    {[], {_, S}} -> {[{open, {h, Step}, F, read_write}], S};
                    {_, {N, S}} when N =< 4 ->
                        write(Open, [0, 1, ?BLOCK - 1, ?BLOCK, 3 * ?BLOCK + 7, 9000], [1, 100, ?BLOCK, 7000], S);
                    {_, {5, S}} -> pick_with([0, 1, ?BLOCK, 2 * ?BLOCK + 5, 5000], fun(Sz) -> {truncate, F, Sz} end, S);
                    {_, {6, S}} -> pick_with(Open, fun(H) -> {fsync, H} end, S);
                    {_, {7, S}} -> pick_with(Open, fun(H) -> {close, H} end, S);
                    {_, {8, S}} -> {[{open, {h, Step}, F, append}], S};
                    {_, {9, S}} -> {[sync], S};
                    {_, {10, S}} -> {[remount], S}
                end,
    {Ops, S1};
next(node_tree, #{open := Open, step := Step} = State) ->
    Edges = [?INODE_SLOTS_LEAST + K * ?ERX_F2FS_ADDRS_PER_BLOCK || K <- lists:seq(0, 3)],
    {Edge, S0} = pick(Edges, State),
    {Into, S1} = uniform(?WINDOW, S0),
    At = (Edge + Into - 1) * ?BLOCK,
    case {Open, uniform(8, S1)} of
        {[], {_, S}} -> {[{open, {h, Step}, [<<"f">>], read_write}], S};
        {_, {N, S}} when N =< 3 ->
            %% A write across the window from its base or its middle, so
            %% it crosses the edge.
            {Start, S2} = pick([Edge, Edge + ?HALF], S),
            {Tag, S3} = uniform(255, S2),
            From = Start * ?BLOCK - 3,
            pick_with(Open, fun(H) -> {write, H, From, payload(From, (Edge + ?WINDOW - Start) * ?BLOCK, Tag)} end, S3);
        {_, {4, S4}} ->
            {Tag, S} = uniform(255, S4),
            pick_with(Open, fun(H) -> {write, H, At - 5, payload(At - 5, 13, Tag)} end, S);
        {_, {5, S}} -> {[{truncate, [<<"f">>], At}], S};
        {_, {6, S}} -> pick_with(Open, fun(H) -> {read, H, Edge * ?BLOCK, ?WINDOW * ?BLOCK} end, S);
        {_, {7, S}} -> pick_with([sync, remount], fun(Op) -> Op end, S);
        {_, {8, S}} -> pick_with(Open, fun(H) -> {fsync, H} end, S)
    end;
next(names, State) ->
    {Name, S0} = long_name(State),
    {Other, S1} = long_name(S0),
    D = [<<"d">>],
    case uniform(8, S1) of
        {N, S} when N =< 3 -> {[{mkdir, D ++ [Name], 8#755}], S};
        {4, S} -> {[{symlink, Other, D ++ [Name]}], S};
        {5, S} -> {[{rename, D ++ [Name], D ++ [Other]}], S};
        {6, S} -> {[{rmdir, D ++ [Name]}], S};
        {7, S} -> {[{unlink, D ++ [Name]}], S};
        {8, S} -> pick_with([sync, remount], fun(Op) -> Op end, S)
    end;
next(fsync_chains, #{open := Open, step := Step} = State) ->
    {Name, S0} = pick([<<"a">>, <<"b">>, <<"c">>], State),
    case {Open, uniform(6, S0)} of
        {_, {1, S}} -> {[{create, {h, Step}, [Name], 8#644}], S};
        {[], {_, S}} -> {[{open, {h, Step}, [Name], read_write}], S};
        {_, {N, S}} when N =< 3 -> write(Open, [0, ?BLOCK - 1, 2 * ?BLOCK], [1, ?BLOCK + 2], S);
        {_, {N, S}} when N =< 5 -> pick_with(Open, fun(H) -> {fsync, H} end, S);
        {_, {6, S}} -> pick_with([sync, remount], fun(Op) -> Op end, S)
    end.

%% A one_file workload reads the whole file back after every operation
%% through a readable handle the model holds, when it holds one.
read_back(one_file, #{readable := [H | _]} = State) -> emit({read, H, 0, 64 * ?BLOCK}, State);
read_back(_Profile, State) -> State.

-doc """
Size bytes written at Offset: each 8-byte word of the file holds its own
offset in words, mixed with Tag, so no two blocks of a write read alike.
""".
-spec payload(non_neg_integer(), non_neg_integer(), non_neg_integer()) -> binary().
payload(Offset, Size, Tag) ->
    First = Offset div 8,
    Words = << <<(W bxor (Tag bsl 56)):64>> || W <- lists:seq(First, (Offset + Size - 1) div 8) >>,
    binary:part(Words, Offset rem 8, Size).

write(Open, Offsets, Sizes, S0) ->
    {H, S1} = pick(Open, S0),
    {Offset, S2} = pick(Offsets, S1),
    {Size, S3} = pick(Sizes, S2),
    {Tag, S} = uniform(255, S3),
    {[{write, H, Offset, payload(Offset, Size, Tag)}], S}.

read(Open, Offsets, Counts, S0) ->
    {H, S1} = pick(Open, S0),
    {Offset, S2} = pick(Offsets, S1),
    {Count, S} = pick(Counts, S2),
    {[{read, H, Offset, Count}], S}.

mode(Make, S0) ->
    {Bits, S} = uniform(8#77, S0),
    {[Make(8#700 bor Bits)], S}.

%% A path over a pool of three names, one or two deep.
path(S0) ->
    {Depth, S1} = uniform(2, S0),
    lists:foldl(fun(_, {Path, S}) ->
                        {Name, S2} = pick([<<"a">>, <<"b">>, <<"c">>], S),
                        {Path ++ [Name], S2}
                end, {[], S1}, lists:seq(1, Depth)).

%% A name of 1 to 255 bytes from a pool of a few dozen, so the names
%% workload meets names it made before.
long_name(S0) ->
    {Index, S1} = uniform(40, S0),
    {Length, S} = pick([1, 9, 64, 200, 254, 255], S1),
    Stem = integer_to_binary(Index),
    {binary:part(binary:copy(<<Stem/binary, "-">>, Length), 0, Length), S}.

pick_with(List, Make, S0) ->
    {Item, S} = pick(List, S0),
    {[Make(Item)], S}.

pick(List, S0) ->
    {N, S} = uniform(length(List), S0),
    {lists:nth(N, List), S}.

uniform(N, #{rand := Rand} = State) ->
    {X, Rand1} = rand:uniform_s(N, Rand),
    {X, State#{rand := Rand1}}.
