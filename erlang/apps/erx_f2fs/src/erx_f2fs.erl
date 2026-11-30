%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_f2fs).
-moduledoc """
The erx_fs callback module of an F2FS volume (docs/design-f2fs.md, "The
interface"): every callback of erx_fs, each one call to the volume
process, erx_f2fs_volume, which answers it, so nothing is kept in the
grant that calls it. The tree's handle is the volume's pid; a node is an
inode's nid and generation (erx_f2fs_core:node_ref()) and a handle its node,
the access it was opened for and whether it appends (erx_f2fs_request:handle()),
so a node or a handle whose file was freed answers estale. A read-only volume answers every
mutation erofs, a read-write one those it does not offer enotsup; xattr answers enotsup here, as the design
states for every volume. forget and clunk are casts to the volume, which
releases the hold the grant placed with the node's walk or the handle's
open ("Holds"), after the grant's earlier calls.

A grant's arguments are the volume, the path of the grant's root within it
and the subtree rules the storage domain hands it (erx_storage_data:args/3,
docs/design-f2fs.md, "The layout and the mount"): a map from a facet row's `tree` to a
function of the grantee that answers the path a grant roots at, or einval.
subtree/3 applies the map and roots a grant nowhere else, and the rooted
grant carries no rules, so a volume whose arguments carry none, a drive's,
refuses every row's tree. The file system learns nothing of homes or
packages. root/1 walks the root's path from the volume's root, one name at a
time, so the walk refuses `.` and `..` as every walk does, and the grant
holds its root for its life; a root the volume lacks fails the grant's
start. A grant's tree is the volume and its root's path, or the volume's
pid alone for its root, as the volume's own tests hold it.

format/2 writes a new volume to a window before any volume process runs on
it: the storage domain's mount step formats a fresh window with it and then
starts the volume (docs/design-storage.md, "The first boot").
""".
-behaviour(erx_fs).

-export([format/2]).
-export([init/1, subtree/3, root/1, largest_node/0, walk/3, forget/2, getattr/2, open/3, read/4, readdir/4, readlink/2, statfs/1,
         clunk/2, write/4, make/4, setattr/3, unlink/4, rename/5, fsync/2, xattr/3]).

-include("generated/erx_abi.hrl").

%% The volume's one tree, at its root.
-define(TREE, <<"data">>).
-define(SECTORS_PER_BLOCK, ((1 bsl ?ERX_F2FS_LOG_BLOCK_SIZE) div ?ERX_VIRTIO_BLK_SECTOR_SIZE)).

-type node_ref() :: erx_f2fs_request:node_ref().
-type error() :: {error, file:posix()}.
-type handle() :: erx_f2fs_request:handle().
-type args() :: {pid(), binary() | none, erx_fs_grants:rules()}.
%% A grant's tree: the volume and its root's path, or the volume alone for its root.
-type fs() :: pid() | {pid(), binary()}.

-doc """
Formats Window with a new volume (docs/design-f2fs.md, "Formatting a volume"):
erx_f2fs_format:plan/2's phases for a partition of the window's length whose
first sector on the medium is Options' start, with Options' version, UUID and
time. Each phase's blocks are written in order, contiguous ones as one
request of at most the window's max_sectors, then flushed, and the next
phase starts only once that flush is answered, so the superblock's first
copy, the last write, reaches the medium only after everything it
describes. ok, the plan's refusal, or eio for a window whose info, a write
or a flush failed, which stops the format there.
""".
-spec format(pid(), #{start := non_neg_integer(), version := pos_integer(), uuid := <<_:128>>,
                      time := non_neg_integer()}) ->
          ok | {error, eio | erx_f2fs_format:failure()}.
format(Window, #{start := Start} = Options) ->
    case erx_blk_window:info(Window) of
        {ok, #{sectors := Sectors, max_sectors := Max}} when is_integer(Max), Max >= ?SECTORS_PER_BLOCK ->
            case erx_f2fs_format:plan(#{start => Start, sectors => Sectors}, maps:remove(start, Options)) of
                {ok, Phases} -> phases_written(Phases, Window, Max div ?SECTORS_PER_BLOCK);
                {error, _} = Refused -> Refused
            end;
        _Failed ->
            {error, eio}
    end.

phases_written([], _Window, _Max) ->
    ok;
phases_written([Phase | Rest], Window, Max) ->
    case runs_written(runs(lists:keysort(1, Phase), Max), Window) of
        ok -> phases_written(Rest, Window, Max);
        {error, _} -> {error, eio}
    end.

%% Each run written, stopping at the first that fails, then the flush; a
%% medium that cannot flush keeps no order, as the volume's flushes take it.
runs_written([], Window) ->
    case erx_blk_window:flush(Window) of
        {error, enotsup} -> ok;
        Flushed -> Flushed
    end;
runs_written([{First, Bytes} | Rest], Window) ->
    case erx_blk_window:write(Window, First * ?SECTORS_PER_BLOCK, Bytes) of
        ok -> runs_written(Rest, Window);
        {error, _} = Failed -> Failed
    end.

%% Sorted blocks as runs {First, Bytes} of at most Max contiguous blocks.
runs([], _Max) -> [];
runs([{First, Block} | Rest], Max) -> runs(First, 1, [Block], Rest, Max).

runs(First, Count, Run, [{Next, Block} | Rest], Max) when Next =:= First + Count, Count < Max ->
    runs(First, Count + 1, [Block | Run], Rest, Max);
runs(First, _Count, Run, Rest, Max) ->
    [{First, iolist_to_binary(lists:reverse(Run))} | runs(Rest, Max)].

%% A grant of a tree with no root of its own (root none) is refused by the guard.
-doc false.
-spec init(pid() | args()) -> {ok, fs()}.
init(Volume) when is_pid(Volume) -> {ok, Volume};
init({Volume, Root, _Rules}) when is_pid(Volume), is_binary(Root) -> {ok, {Volume, Root}}.

-doc false.
-spec subtree(args(), atom(), erx_fs_grants:grantee()) -> {ok, args()} | {error, einval}.
subtree(Args, Tree, Grantee) -> erx_fs_grants:ruled(Args, Tree, Grantee).

%% The largest node or handle the volume answers, a handle on the largest
%% nid and generation (erx_fs:largest_node/0).
-doc false.
-spec largest_node() -> handle().
largest_node() -> erx_f2fs_request:largest_handle().

-doc false.
-spec root(fs()) -> {ok, binary(), node_ref(), erx_fs:qid()} | error().
root(Fs) ->
    Volume = volume(Fs),
    case erx_f2fs_volume:call(Volume, root) of
        {ok, Top, Qid} -> rooted(Top, Qid, names(Fs), Volume);
        {error, _} = Error -> Error
    end.

%% The node the root's names walk to from the volume's root, Dir, which holds
%% nothing; each directory a walk passed is forgotten once the next walk answers.
rooted(Dir, Qid, [], _Volume) ->
    {ok, ?TREE, Dir, Qid};
rooted(Dir, _Qid, [Name | Rest], Volume) ->
    walked(erx_f2fs_volume:call(Volume, {walk, Dir, Name}), Rest, Volume).

walked({ok, Node, Qid}, [], _Volume) ->
    {ok, ?TREE, Node, Qid};
walked({ok, Dir, _Qid}, [Name | Rest], Volume) ->
    Walked = erx_f2fs_volume:call(Volume, {walk, Dir, Name}),
    ok = gen_server:cast(Volume, {forget, self(), Dir}),
    walked(Walked, Rest, Volume);
walked({error, _} = Error, _Names, _Volume) ->
    Error.

names({_Volume, Root}) -> binary:split(Root, <<"/">>, [global, trim_all]);
names(_Volume) -> [].

volume({Volume, _Root}) -> Volume;
volume(Volume) when is_pid(Volume) -> Volume.

-doc false.
-spec walk(node_ref(), binary(), fs()) -> {ok, node_ref(), erx_fs:qid()} | error().
walk(Dir, Name, Fs) -> erx_f2fs_volume:call(volume(Fs), {walk, Dir, Name}).
-doc false.
-spec forget(node_ref(), fs()) -> ok.
forget(Node, Fs) -> gen_server:cast(volume(Fs), {forget, self(), Node}).
-doc false.
-spec getattr(node_ref(), fs()) -> {ok, erx_fs:attr()} | error().
getattr(Node, Fs) -> erx_f2fs_volume:call(volume(Fs), {getattr, Node}).
-doc false.
-spec open(node_ref(), non_neg_integer(), fs()) -> {ok, handle()} | error().
open(Node, Flags, Fs) -> erx_f2fs_volume:call(volume(Fs), {open, Node, Flags}).
-doc false.
-spec read(handle(), non_neg_integer(), pos_integer(), fs()) -> {ok, binary()} | error().
read(Handle, Offset, Count, Fs) -> erx_f2fs_volume:call(volume(Fs), {read, Handle, Offset, Count}).
-doc false.
-spec readdir(handle(), non_neg_integer(), pos_integer(), fs()) -> {ok, [erx_fs:dirent()]} | error().
readdir(Handle, Offset, Max, Fs) -> erx_f2fs_volume:call(volume(Fs), {readdir, Handle, Offset, Max}).
-doc false.
-spec readlink(node_ref(), fs()) -> {ok, binary()} | error().
readlink(Node, Fs) -> erx_f2fs_volume:call(volume(Fs), {readlink, Node}).
-doc false.
-spec statfs(fs()) -> {ok, erx_fs:statfs()} | error().
statfs(Fs) -> erx_f2fs_volume:call(volume(Fs), statfs).
-doc false.
-spec clunk(handle(), fs()) -> ok.
clunk(Handle, Fs) -> gen_server:cast(volume(Fs), {clunk, self(), erx_f2fs_request:handle_node(Handle)}).
-doc false.
-spec write(handle(), non_neg_integer(), binary(), fs()) ->
          {ok, non_neg_integer(), non_neg_integer()} | error().
write(Handle, Offset, Bytes, Fs) -> erx_f2fs_volume:call(volume(Fs), {write, {Handle, Offset, Bytes}}).
-doc false.
-spec make(node_ref(), binary(), erx_fs:what(), fs()) -> error().
make(Dir, Name, What, Fs) -> erx_f2fs_volume:call(volume(Fs), {make, {Dir, Name, What}}).
-doc false.
-spec setattr(term(), map(), fs()) -> error().
setattr(Target, Attr, Fs) -> erx_f2fs_volume:call(volume(Fs), {setattr, {Target, erx_fs:setattr_changes(Attr)}}).
-doc false.
-spec unlink(node_ref(), binary(), term(), fs()) -> error().
unlink(Dir, Name, Kind, Fs) -> erx_f2fs_volume:call(volume(Fs), {unlink, {Dir, Name, Kind}}).
-doc false.
-spec rename(node_ref(), binary(), node_ref(), binary(), fs()) -> error().
rename(Dir, Name, NewDir, NewName, Fs) ->
    erx_f2fs_volume:call(volume(Fs), {rename, {Dir, Name, NewDir, NewName}}).
-doc false.
-spec fsync(handle(), fs()) -> ok | error().
fsync(Handle, Fs) -> erx_f2fs_volume:call(volume(Fs), {fsync, Handle}).
-doc false.
-spec xattr(node_ref(), term(), fs()) -> {error, enotsup}.
xattr(_Node, _Op, _Volume) -> {error, enotsup}.
