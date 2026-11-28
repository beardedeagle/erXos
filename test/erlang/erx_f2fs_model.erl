%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_f2fs_model).
-moduledoc """
The reference model of file semantics that every F2FS test compares a
reader against (docs/design-f2fs.md, "Testing on the host", "The reference
model" and "The crash rule"). It is pure and knows nothing of F2FS: a
workload's operations go through step/2, which answers the next model and
the replies the operation may give, several where POSIX allows more than
one error; listing/1 describes a tree as erx_f2fs_listing describes every
reader's; acceptable/2 gives the trees a cut may leave.

A tree is a map of inodes from the root's: a directory holds its entries,
a regular file its bytes, a symlink its target, each with its permission
bits. A link count is derived from the entries, never kept: a directory's
is two and one for each directory beneath it, any other inode's the number
of entries that name it. A handle names an inode, so a file read or written
through a handle held open across an unlink or a rename is the same file;
an inode no entry and no handle names is left out of every listing and of
the space.

Paths are lists of names from the root, and resolving one never follows a
symlink: every name but the last must be a directory. The model has no
owners or permission checks, since every workload runs as the owner of what
it makes and keeps its own read and write bits; an open of a symlink is
refused with eloop, as O_NOFOLLOW refuses it, since a workload reaches a
symlink's target by the target's own path. A size set on a symlink, which
POSIX makes only through the link, answers any of the errors a server that
never follows one may give: einval, eloop or enotsup.

Durability follows the design while every fsync takes a checkpoint and the
volume keeps no fsync records: every fsync and sync is a checkpoint, as is a remount's unmount, so an answered one makes the durable
trees D the current tree T, and no fsync states are kept. The volume also
commits checkpoints of its own, which the caller notes with committed/1
between requests and committed/2 during one, given the model as it stood
before the request, as acceptable/2 is for a cut during one. A cut leaves D's trees, when
the mount reports D's version, or the next base's: T, or the trees of the
request under way.

For space the model keeps a lower bound on the blocks its tree occupies,
space/1: one for each inode, and one for each block of a regular file's
nonzero bytes past the first, which an inode may hold itself. A directory's
size is the file system's own and the model does not predict it, so
comparable/1 leaves directories' sizes out of a listing before two are
compared.
""".

-export([new/0, step/2, committed/1, committed/2, tree/1, durable/1,
         acceptable/2, space/1, enospc_allowed/3,
         reader/1, listing/1, comparable/1]).
-export_type([model/0, tree/0, op/0, reply/0, path/0, handle/0, access/0]).

%% The block a long write is split on, for the states a checkpoint during
%% the write may commit, and the bytes the space counts in one block.
-define(BLOCK, 4096).
-define(NAME_MAX, 255).
-define(ROOT, 1).

-doc "A path: the names from the root, [] being the root.".
-type path() :: [binary()].
-type ino() :: pos_integer().
-doc "The caller's name for an open handle, chosen when it is opened.".
-type handle() :: term().
-type access() :: read | write | read_write | append.
-type inode() :: #{kind := directory, mode := 0..8#7777, entries := #{binary() => ino()}}
               | #{kind := regular, mode := 0..8#7777, bytes := binary()}
               | #{kind := symlink, mode := 0..8#7777, target := binary()}.
-opaque tree() :: #{inodes := #{ino() => inode()}, next := ino()}.
-opaque model() :: #{tree := tree(), durable := [tree()],
                     handles := #{handle() => {ino(), access()}}}.
-doc """
A workload's operation: the erx_fs requests by path and by handle, and
sync, a checkpoint, and remount, which closes every handle.
""".
-type op() :: {create, handle(), path(), Mode :: 0..8#7777}
            | {open, handle(), path(), access()}
            | {close, handle()}
            | {read, handle(), Offset :: non_neg_integer(), Count :: non_neg_integer()}
            | {write, handle(), Offset :: non_neg_integer(), binary()}
            | {fsync, handle()}
            | {truncate, path(), Size :: non_neg_integer()}
            | {chmod, path(), Mode :: 0..8#7777}
            | {mkdir, path(), Mode :: 0..8#7777}
            | {rmdir, path()}
            | {unlink, path()}
            | {rename, From :: path(), To :: path()}
            | {link, Existing :: path(), New :: path()}
            | {symlink, Target :: binary(), path()}
            | sync
            | remount.
-doc """
A reply: ok, a read's bytes, a write's count, or an error. step/2 answers
the replies an operation may give: one success, or the errors POSIX allows.
""".
-type reply() :: ok | {ok, binary()} | {ok, non_neg_integer()} | {error, atom()}.

%%% The model

-doc "The model of a fresh volume: an empty root, durable as it stands.".
-spec new() -> model().
new() ->
    Tree = #{inodes => #{?ROOT => #{kind => directory, mode => 8#755, entries => #{}}},
             next => ?ROOT + 1},
    #{tree => Tree, durable => [Tree], handles => #{}}.

-doc """
Op run on Model: the next model and the replies Op may give. An operation
that is refused changes nothing, so the next model is Model itself.
""".
-spec step(op(), model()) -> {model(), [reply()]}.
step(Op, Model) ->
    try run(Op, Model) of
        {Model1, Reply} -> {Model1, [Reply]}
    catch
        throw:{refused, Errors} -> {Model, [{error, E} || E <- Errors]}
    end.

-doc "Model after a checkpoint the volume committed between two requests.".
-spec committed(model()) -> model().
committed(#{tree := Tree} = Model) ->
    Model#{durable := [Tree]}.

-doc """
Model after a checkpoint the volume committed while Op was under way: D is
each state of progress Op may have reached (progress/2).
""".
-spec committed(model(), op()) -> model().
committed(Model, Op) ->
    Model#{durable := progress(Model, Op)}.

-doc "The current tree T.".
-spec tree(model()) -> tree().
tree(#{tree := Tree}) -> Tree.

-doc "The durable trees D: what the last committed checkpoint may hold.".
-spec durable(model()) -> [tree()].
durable(#{durable := Durable}) -> Durable.

-doc """
The trees a cut may leave by the checkpoint the mount reports: durable for
D's version; {next, none} for the next version caught after its last block
between two requests, which is T; {next, Op} for one that started while Op
was under way, which is each state of progress Op may have reached.
""".
-spec acceptable(model(), durable | {next, none | op()}) -> [tree()].
acceptable(#{durable := Durable}, durable) -> Durable;
acceptable(#{tree := Tree}, {next, none}) -> [Tree];
acceptable(Model, {next, Op}) -> progress(Model, Op).

%% The states of progress Op may have reached when a checkpoint commits
%% during it: for a write, each prefix of its bytes in file order that ends
%% on a block boundary, from none to all of them; for any other operation
%% the tree before it and, unless it is refused, the tree after it.
progress(#{tree := Tree, handles := Handles}, {write, Handle, Offset, Bytes}) ->
    case maps:find(Handle, Handles) of
        {ok, {Ino, Access}} when Access =/= read ->
            At = write_at(Tree, Ino, Access, Offset),
            Ends = [L || L <- lists:seq(1, max(byte_size(Bytes) - 1, 0)), (At + L) rem ?BLOCK =:= 0],
            [written(Tree, Ino, At, binary:part(Bytes, 0, L)) || L <- lists:usort([0, byte_size(Bytes) | Ends])];
        _ ->
            [Tree]
    end;
progress(#{tree := Tree} = Model, Op) ->
    lists:usort([Tree, tree(element(1, step(Op, Model)))]).

%%% Space

-doc """
A lower bound on the blocks Model's tree occupies: one for each inode an
entry or a handle names, and one for each block of a regular file's nonzero
bytes past the first. It holds where an inode takes a block and an inode
holds at most one block of data, as in F2FS; it is no bound for tmpfs or
for compressed files.
""".
-spec space(model()) -> non_neg_integer().
space(#{tree := #{inodes := Inodes} = Tree, handles := Handles}) ->
    Live = lists:usort(reachable(Tree) ++ [Ino || {Ino, _} <- maps:values(Handles)]),
    lists:sum([1 + data_blocks(maps:get(Ino, Inodes)) || Ino <- Live]).

data_blocks(#{kind := regular, bytes := Bytes}) ->
    max(0, length([B || <<B:?BLOCK/binary>> <= padded(Bytes), B =/= <<0:(?BLOCK * 8)>>]) - 1);
data_blocks(_) -> 0.

padded(Bytes) ->
    <<Bytes/binary, 0:(((?BLOCK - byte_size(Bytes) rem ?BLOCK) rem ?BLOCK) * 8)>>.

-doc """
Whether an enospc is acceptable from a volume of Capacity blocks with a
profile's Margin: only when the lower bound of Model, the model the
operation would leave, is within Margin of it.
""".
-spec enospc_allowed(model(), non_neg_integer(), non_neg_integer()) -> boolean().
enospc_allowed(Model, Capacity, Margin) ->
    space(Model) + Margin >= Capacity.

%%% Listings

-doc """
The reader of Tree for erx_f2fs_listing: an inode's number stands for its
inode, and a directory's size is 0, which comparable/1 leaves out.
""".
-spec reader(tree()) -> erx_f2fs_listing:reader().
reader(Tree) ->
    On = fun(Path, Then) ->
                 try Then(resolve(Tree, Path))
                 catch throw:{refused, [Error | _]} -> {error, Error}
                 end
         end,
    #{list => fun(Path) ->
                      On(Path, fun(Ino) ->
                                       #{entries := Entries} = directory(Tree, Ino),
                                       {ok, lists:sort(maps:keys(Entries))}
                               end)
              end,
      stat => fun(Path) -> On(Path, fun(Ino) -> {ok, stat(Tree, Ino)} end) end,
      sha256 => fun(Path) -> On(Path, fun(Ino) -> {ok, crypto:hash(sha256, maps:get(bytes, inode(Tree, Ino)))} end) end,
      read_link => fun(Path) -> On(Path, fun(Ino) -> {ok, maps:get(target, inode(Tree, Ino))} end) end}.

-doc "Tree's listing at depth 1, comparable/1 applied.".
-spec listing(tree()) -> erx_f2fs_listing:listing().
listing(Tree) ->
    comparable(erx_f2fs_listing:of_tree(reader(Tree))).

-doc """
Listing with every directory's size left out: the size of a directory is
the file system's own, which the model does not predict.
""".
-spec comparable(erx_f2fs_listing:listing()) -> erx_f2fs_listing:listing().
comparable(Listing) ->
    [case Attributes of
         #{kind := directory} -> {Path, maps:remove(size, Attributes)};
         _ -> Entry
     end || {Path, Attributes} = Entry <- Listing].

stat(Tree, Ino) ->
    Inode = inode(Tree, Ino),
    #{kind => maps:get(kind, Inode), mode => maps:get(mode, Inode), links => links(Tree, Ino),
      inode => Ino, size => size_of(Inode)}.

size_of(#{kind := regular, bytes := Bytes}) -> byte_size(Bytes);
size_of(#{kind := symlink, target := Target}) -> byte_size(Target);
size_of(#{kind := directory}) -> 0.

%% A directory's link count is two and one for each directory in it; any
%% other inode's is the number of entries naming it.
links(#{inodes := Inodes} = Tree, Ino) ->
    case inode(Tree, Ino) of
        #{kind := directory, entries := Entries} ->
            2 + length([C || C <- maps:values(Entries), maps:get(kind, maps:get(C, Inodes)) =:= directory]);
        _ ->
            length([I || #{kind := directory, entries := Entries} <- maps:values(Inodes),
                         I <- maps:values(Entries), I =:= Ino])
    end.

%% Every inode an entry reaches from the root, the root's included.
reachable(Tree) -> reachable(Tree, [?ROOT], []).

reachable(_Tree, [], Seen) -> Seen;
reachable(Tree, [Ino | Rest], Seen) ->
    case inode(Tree, Ino) of
        #{kind := directory, entries := Entries} ->
            reachable(Tree, maps:values(Entries) ++ Rest, [Ino | Seen]);
        _ ->
            reachable(Tree, Rest, [Ino | Seen])
    end.

%%% The operations, each refusing through refuse/1 at its first error

run({create, Handle, Path, Mode}, #{tree := Tree, handles := Handles} = Model) ->
    {Parent, Name} = absent(Tree, Path),
    {Tree1, Ino} = made(Tree, Parent, Name, #{kind => regular, mode => Mode, bytes => <<>>}),
    {Model#{tree := Tree1, handles := Handles#{Handle => {Ino, read_write}}}, ok};
run({open, Handle, Path, Access}, #{tree := Tree, handles := Handles} = Model) ->
    Ino = resolve(Tree, Path),
    case inode(Tree, Ino) of
        #{kind := symlink} -> refuse([eloop]);
        #{kind := directory} when Access =/= read -> refuse([eisdir]);
        _ -> {Model#{handles := Handles#{Handle => {Ino, Access}}}, ok}
    end;
run({close, Handle}, #{handles := Handles} = Model) ->
    _ = handle(Model, Handle),
    {Model#{handles := maps:remove(Handle, Handles)}, ok};
run({read, Handle, Offset, Count}, #{tree := Tree} = Model) ->
    case handle(Model, Handle) of
        {_Ino, write} -> refuse([ebadf]);
        {_Ino, append} -> refuse([ebadf]);
        {Ino, _} ->
            case inode(Tree, Ino) of
                #{kind := regular, bytes := Bytes} ->
                    At = min(Offset, byte_size(Bytes)),
                    {Model, {ok, binary:part(Bytes, At, min(Count, byte_size(Bytes) - At))}};
                #{kind := directory} ->
                    refuse([eisdir])
            end
    end;
run({write, Handle, Offset, Bytes}, #{tree := Tree} = Model) ->
    case handle(Model, Handle) of
        {_Ino, read} -> refuse([ebadf]);
        {Ino, Access} ->
            {Model#{tree := written(Tree, Ino, write_at(Tree, Ino, Access, Offset), Bytes)}, {ok, byte_size(Bytes)}}
    end;
run({fsync, Handle}, Model) ->
    _ = handle(Model, Handle),
    {committed(Model), ok};
run({truncate, Path, Size}, #{tree := Tree} = Model) ->
    Ino = resolve(Tree, Path),
    case inode(Tree, Ino) of
        #{kind := regular, bytes := Bytes} = Inode ->
            Bytes1 = case Size =< byte_size(Bytes) of
                         true -> binary:part(Bytes, 0, Size);
                         false -> <<Bytes/binary, 0:((Size - byte_size(Bytes)) * 8)>>
                     end,
            {Model#{tree := put(Tree, Ino, Inode#{bytes := Bytes1})}, ok};
        #{kind := directory} -> refuse([eisdir]);
        #{kind := symlink} -> refuse([einval, eloop, enotsup])
    end;
run({chmod, Path, Mode}, #{tree := Tree} = Model) ->
    Ino = resolve(Tree, Path),
    {Model#{tree := put(Tree, Ino, (inode(Tree, Ino))#{mode := Mode})}, ok};
run({mkdir, Path, Mode}, #{tree := Tree} = Model) ->
    {Parent, Name} = absent(Tree, Path),
    {Tree1, _} = made(Tree, Parent, Name, #{kind => directory, mode => Mode, entries => #{}}),
    {Model#{tree := Tree1}, ok};
run({symlink, Target, Path}, #{tree := Tree} = Model) ->
    {Parent, Name} = absent(Tree, Path),
    {Tree1, _} = made(Tree, Parent, Name, #{kind => symlink, mode => 8#777, target => Target}),
    {Model#{tree := Tree1}, ok};
run({link, Existing, Path}, #{tree := Tree} = Model) ->
    [Ino, {Parent, Name}] = each([fun() -> linkable(Tree, Existing) end, fun() -> absent(Tree, Path) end]),
    {Model#{tree := entered(Tree, Parent, Name, Ino)}, ok};
run({unlink, Path}, #{tree := Tree} = Model) ->
    {Parent, Name, Ino} = present(Tree, Path),
    case inode(Tree, Ino) of
        #{kind := directory} -> refuse([eisdir, eperm]);
        _ -> {Model#{tree := removed(Tree, Parent, Name)}, ok}
    end;
run({rmdir, Path}, #{tree := Tree} = Model) ->
    {Parent, Name, Ino} = present(Tree, Path),
    case inode(Tree, Ino) of
        #{kind := directory, entries := Entries} when map_size(Entries) > 0 -> refuse([enotempty, eexist]);
        #{kind := directory} -> {Model#{tree := removed(Tree, Parent, Name)}, ok};
        _ -> refuse([enotdir])
    end;
run({rename, From, To}, #{tree := Tree} = Model) ->
    [{Parent, Name, Ino}, {NewParent, NewName}, ok] =
        each([fun() -> present(Tree, From) end, fun() -> parent(Tree, To) end,
              fun() -> outside(Tree, From, To) end]),
    #{entries := NewEntries} = directory(Tree, NewParent),
    IsDir = maps:get(kind, inode(Tree, Ino)) =:= directory,
    case maps:find(NewName, NewEntries) of
        error ->
            {Model#{tree := entered(removed(Tree, Parent, Name), NewParent, NewName, Ino)}, ok};
        {ok, Ino} ->
            {Model, ok};
        {ok, Old} ->
            case {IsDir, inode(Tree, Old)} of
                {true, #{kind := directory, entries := E}} when map_size(E) > 0 -> refuse([enotempty, eexist]);
                {true, #{kind := directory}} -> ok;
                {true, _} -> refuse([enotdir]);
                {false, #{kind := directory, entries := E}} when map_size(E) > 0 ->
                    refuse([eisdir, enotempty, eexist]);
                {false, #{kind := directory}} -> refuse([eisdir]);
                {false, _} -> ok
            end,
            Tree1 = removed(Tree, Parent, Name),
            {Model#{tree := entered(removed(Tree1, NewParent, NewName), NewParent, NewName, Ino)}, ok}
    end;
run(sync, Model) ->
    {committed(Model), ok};
run(remount, Model) ->
    {committed(Model#{handles := #{}}), ok}.

refuse(Errors) -> throw({refused, Errors}).

%% Each check's answer, in order, or every error of the checks that refuse:
%% where an operation names two paths, POSIX leaves open which failure it
%% reports.
each(Checks) ->
    Answers = [try {ok, Check()} catch throw:{refused, Errors} -> {refused, Errors} end || Check <- Checks],
    case lists:append([Errors || {refused, Errors} <- Answers]) of
        [] -> [Answer || {ok, Answer} <- Answers];
        Errors -> refuse(lists:usort(Errors))
    end.

%% The inode Path names, for a new link to it: never a directory.
linkable(Tree, Path) ->
    Ino = resolve(Tree, Path),
    case inode(Tree, Ino) of
        #{kind := directory} -> refuse([eperm]);
        _ -> Ino
    end.

%% A directory is never renamed into a path beneath itself.
outside(Tree, From, To) ->
    case lists:prefix(From, To) andalso From =/= To of
        true ->
            case maps:get(kind, inode(Tree, resolve(Tree, From))) of
                directory -> refuse([einval]);
                _ -> ok
            end;
        false ->
            ok
    end.

handle(#{handles := Handles}, Handle) ->
    case maps:find(Handle, Handles) of
        {ok, Open} -> Open;
        error -> refuse([ebadf])
    end.

%%% Trees

inode(#{inodes := Inodes}, Ino) -> maps:get(Ino, Inodes).

put(#{inodes := Inodes} = Tree, Ino, Inode) -> Tree#{inodes := Inodes#{Ino := Inode}}.

directory(Tree, Ino) ->
    case inode(Tree, Ino) of
        #{kind := directory} = Dir -> Dir;
        _ -> refuse([enotdir])
    end.

%% The inode Path names, every name but the last a directory.
resolve(_Tree, []) -> ?ROOT;
resolve(Tree, Path) ->
    {_Parent, _Name, Ino} = present(Tree, Path),
    Ino.

%% The directory that holds Path's last name, and the name.
parent(_Tree, []) -> refuse([ebusy, einval, eexist]);
parent(Tree, Path) ->
    {Dirs, [Name]} = lists:split(length(Path) - 1, Path),
    case byte_size(Name) > ?NAME_MAX of
        true -> refuse([enametoolong]);
        false -> ok
    end,
    Parent = resolve(Tree, Dirs),
    _ = directory(Tree, Parent),
    {Parent, Name}.

present(Tree, Path) ->
    {Parent, Name} = parent(Tree, Path),
    #{entries := Entries} = directory(Tree, Parent),
    case maps:find(Name, Entries) of
        {ok, Ino} -> {Parent, Name, Ino};
        error -> refuse([enoent])
    end.

absent(Tree, Path) ->
    {Parent, Name} = parent(Tree, Path),
    #{entries := Entries} = directory(Tree, Parent),
    case is_map_key(Name, Entries) of
        true -> refuse([eexist]);
        false -> {Parent, Name}
    end.

made(#{next := Ino} = Tree, Parent, Name, Inode) ->
    #{inodes := Inodes} = Tree1 = Tree#{next := Ino + 1},
    {entered(Tree1#{inodes := Inodes#{Ino => Inode}}, Parent, Name, Ino), Ino}.

entered(Tree, Parent, Name, Ino) ->
    #{entries := Entries} = Dir = directory(Tree, Parent),
    put(Tree, Parent, Dir#{entries := Entries#{Name => Ino}}).

removed(Tree, Parent, Name) ->
    #{entries := Entries} = Dir = directory(Tree, Parent),
    put(Tree, Parent, Dir#{entries := maps:remove(Name, Entries)}).

%% Where a write through a handle of Access lands: an append at the size.
write_at(Tree, Ino, append, _Offset) -> byte_size(maps:get(bytes, inode(Tree, Ino)));
write_at(_Tree, _Ino, _Access, Offset) -> Offset.

%% Tree with Bytes written at At in regular file Ino, a gap before them
%% read as zeros; writing no bytes changes nothing, past the end included.
written(Tree, _Ino, _At, <<>>) ->
    Tree;
written(Tree, Ino, At, Bytes) ->
    #{bytes := Old} = Inode = inode(Tree, Ino),
    Padded = case At > byte_size(Old) of
                 true -> <<Old/binary, 0:((At - byte_size(Old)) * 8)>>;
                 false -> Old
             end,
    End = At + byte_size(Bytes),
    Tail = case End < byte_size(Padded) of
               true -> binary:part(Padded, End, byte_size(Padded) - End);
               false -> <<>>
           end,
    put(Tree, Ino, Inode#{bytes := <<(binary:part(Padded, 0, At))/binary, Bytes/binary, Tail/binary>>}).
