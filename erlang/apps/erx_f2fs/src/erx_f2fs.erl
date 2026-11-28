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
""".
-behaviour(erx_fs).

-export([init/1, root/1, largest_node/0, walk/3, forget/2, getattr/2, open/3, read/4, readdir/4, readlink/2, statfs/1,
         clunk/2, write/4, make/4, setattr/3, unlink/4, rename/5, fsync/2, xattr/3]).

%% The tree littlefs serves, which F2FS replaces.
-define(TREE, <<"data">>).

-type node_ref() :: erx_f2fs_request:node_ref().
-type error() :: {error, file:posix()}.
-type handle() :: erx_f2fs_request:handle().

-doc false.
-spec init(pid()) -> {ok, pid()}.
init(Volume) when is_pid(Volume) -> {ok, Volume}.

%% The largest node or handle the volume answers, a handle on the largest
%% nid and generation (erx_fs:largest_node/0).
-doc false.
-spec largest_node() -> handle().
largest_node() -> erx_f2fs_request:largest_handle().

-doc false.
-spec root(pid()) -> {ok, binary(), node_ref(), erx_fs:qid()} | error().
root(Volume) ->
    case erx_f2fs_volume:call(Volume, root) of
        {ok, Root, Qid} -> {ok, ?TREE, Root, Qid};
        {error, _} = Error -> Error
    end.

-doc false.
-spec walk(node_ref(), binary(), pid()) -> {ok, node_ref(), erx_fs:qid()} | error().
walk(Dir, Name, Volume) -> erx_f2fs_volume:call(Volume, {walk, Dir, Name}).
-doc false.
-spec forget(node_ref(), pid()) -> ok.
forget(Node, Volume) -> gen_server:cast(Volume, {forget, self(), Node}).
-doc false.
-spec getattr(node_ref(), pid()) -> {ok, erx_fs:attr()} | error().
getattr(Node, Volume) -> erx_f2fs_volume:call(Volume, {getattr, Node}).
-doc false.
-spec open(node_ref(), non_neg_integer(), pid()) -> {ok, handle()} | error().
open(Node, Flags, Volume) -> erx_f2fs_volume:call(Volume, {open, Node, Flags}).
-doc false.
-spec read(handle(), non_neg_integer(), pos_integer(), pid()) -> {ok, binary()} | error().
read(Handle, Offset, Count, Volume) -> erx_f2fs_volume:call(Volume, {read, Handle, Offset, Count}).
-doc false.
-spec readdir(handle(), non_neg_integer(), pos_integer(), pid()) -> {ok, [erx_fs:dirent()]} | error().
readdir(Handle, Offset, Max, Volume) -> erx_f2fs_volume:call(Volume, {readdir, Handle, Offset, Max}).
-doc false.
-spec readlink(node_ref(), pid()) -> {ok, binary()} | error().
readlink(Node, Volume) -> erx_f2fs_volume:call(Volume, {readlink, Node}).
-doc false.
-spec statfs(pid()) -> {ok, erx_fs:statfs()} | error().
statfs(Volume) -> erx_f2fs_volume:call(Volume, statfs).
-doc false.
-spec clunk(handle(), pid()) -> ok.
clunk(Handle, Volume) -> gen_server:cast(Volume, {clunk, self(), erx_f2fs_request:handle_node(Handle)}).
-doc false.
-spec write(handle(), non_neg_integer(), binary(), pid()) ->
          {ok, non_neg_integer(), non_neg_integer()} | error().
write(Handle, Offset, Bytes, Volume) -> erx_f2fs_volume:call(Volume, {write, {Handle, Offset, Bytes}}).
-doc false.
-spec make(node_ref(), binary(), erx_fs:what(), pid()) -> error().
make(Dir, Name, What, Volume) -> erx_f2fs_volume:call(Volume, {make, {Dir, Name, What}}).
-doc false.
-spec setattr(term(), map(), pid()) -> error().
setattr(Target, Changes, Volume) -> erx_f2fs_volume:call(Volume, {setattr, {Target, Changes}}).
-doc false.
-spec unlink(node_ref(), binary(), term(), pid()) -> error().
unlink(Dir, Name, Kind, Volume) -> erx_f2fs_volume:call(Volume, {unlink, {Dir, Name, Kind}}).
-doc false.
-spec rename(node_ref(), binary(), node_ref(), binary(), pid()) -> error().
rename(Dir, Name, NewDir, NewName, Volume) ->
    erx_f2fs_volume:call(Volume, {rename, {Dir, Name, NewDir, NewName}}).
-doc false.
-spec fsync(handle(), pid()) -> ok | error().
fsync(Handle, Volume) -> erx_f2fs_volume:call(Volume, {fsync, Handle}).
-doc false.
-spec xattr(node_ref(), term(), pid()) -> {error, enotsup}.
xattr(_Node, _Op, _Volume) -> {error, enotsup}.
