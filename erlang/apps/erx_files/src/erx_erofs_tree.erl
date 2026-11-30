%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_erofs_tree).
-moduledoc """
A read-only `erx_fs` tree over a mount of the EROFS decoder, `erx_erofs`
(docs/design-drives.md, "EROFS, unauthenticated"): the callbacks that serve
the `system` tree, rooted at the partition's `apps/` (erx_storage_system),
and the files of a drive's EROFS volume, rooted at the image's root
(erx_media_erofs), one module for both.

* **Nodes.** A node is an inode number the decoder answered, and every
  operation asks the decoder for the file below it (erx_erofs, `{Nid,
  Names}`), so a node holds nothing of the image and nothing is kept per
  node: a tree is a value that never changes. A walk names one entry of a
  directory and refuses `.` and `..` before the decoder is asked. An entry
  names whatever inode the image gives it, so on the `system` tree it is the
  hash-checked image, whose packer writes no entry leading out of `apps/`,
  that keeps every node below `apps/`.
* **Kinds.** A tree serves the file types new/3 names and answers `enotsup`
  for any other when it is reached: the `system` tree directories and
  regular files, all the packer writes there, and a volume symbolic links as
  well, served as links whose text readlink/2 answers and which nothing here
  follows. A link's text is the image's bytes, untrusted text that whatever
  shows it escapes.
* **Listings.** A directory's entries come from the decoder's one pass over
  its blocks (`erx_erofs:read_dir/2`): each entry's qid and dirent type are
  made from the inode number and file type its directory entry gives, and no
  entry's inode is read, so a listing of b blocks reads the directory's inode
  and its b blocks once (docs/design-storage.md, "Reading EROFS images"). An
  entry of a type the tree does not serve is listed with its entry's dirent
  type, and only a walk, getattr or open of it answers `enotsup`.
* **Identity.** A node's qid path is the tree's base, which new/3 is given,
  or'ed with 0 for the root and with its inode number plus one for any
  other node, so the root's path is the base itself and no two inodes share
  a path; path_node/2 is the inverse for a path the tree answered. A qid's
  version is 0, since the image never changes.
* **Answers.** Every answer is the decoder's: an error it gives reaches the
  client as it is. There is no writing callback, so every grant of the tree,
  an `rw` one included, refuses each writing operation with `erofs` before
  any callback (F5). A tree with no image, none/1, still roots a grant,
  which attaches, answers statfs and clunks, and answers every walk, getattr
  and open `eio`.

It runs its reads in the process that calls it, a grant's for the `system`
tree and the volume's for a drive's volume.
""".

-behaviour(erx_fs).

-include("generated/erx_abi.hrl").

-export([new/3, none/1, path_node/2, entries/2]).
-export([init/1, root/1, walk/3, getattr/2, open/3, read/4, readdir/4, readlink/2,
         statfs/1, clunk/2]).
-export_type([tree/0, kind/0]).

-record(tree, {name :: binary(), fs :: erx_erofs:fs(), top :: non_neg_integer(),
               base :: non_neg_integer(), kinds :: [kind()]}).

-doc "A file type a tree may serve, as the decoder names it.".
-type kind() :: directory | regular | symlink.
-doc "A tree over a mount, or `{none, Name}`, a tree with no image.".
-opaque tree() :: #tree{} | {none, binary()}.

-doc """
The tree named Name, which attach's Aname names, over the mount Fs, rooted at
the directory `at` names from the image's root, serving the file types `kinds`
(directories among them), its qid paths or'ed with `base`; `enotdir` when `at`
names no directory, or the decoder's error.
""".
-spec new(binary(), erx_erofs:fs(), #{at := [binary()], base := non_neg_integer(), kinds := [kind()]}) ->
          {ok, tree()} | {error, file:posix()}.
new(Name, Fs, #{at := At, base := Base, kinds := Kinds}) ->
    case erx_erofs:read_file_info(Fs, At) of
        {ok, #{type := directory, inode := Top}} ->
            {ok, #tree{name = Name, fs = Fs, top = Top, base = Base, kinds = Kinds}};
        {ok, #{}} ->
            {error, enotdir};
        {error, _} = Error ->
            Error
    end.

-doc "The tree named Name with no image.".
-spec none(binary()) -> tree().
none(Name) -> {none, Name}.

-doc "The node of a qid path the tree answered.".
-spec path_node(non_neg_integer(), tree()) -> non_neg_integer().
path_node(Base, #tree{base = Base, top = Top}) -> Top;
path_node(Path, #tree{base = Base}) -> Path - Base - 1.

-doc """
The entries of directory Dir, each its qid, its dirent type and its name, in
the image's order, as the directory's entries give them; the decoder's error.
""".
-spec entries(non_neg_integer(), tree()) -> {ok, [{erx_fs:qid(), 0..255, binary()}]} | {error, file:posix()}.
entries(Dir, #tree{fs = Fs} = Tree) ->
    case erx_erofs:read_dir(Fs, {Dir, []}) of
        {ok, Entries} -> {ok, [entry(Entry, Tree) || Entry <- Entries]};
        {error, _} = Error -> Error
    end.

entry({Name, Nid, Type}, Tree) -> {qid(Type, Nid, Tree), dirent_type(Type), Name}.

%% ---------------------------------------------------------------------------
%% The erx_fs callbacks
%% ---------------------------------------------------------------------------

-doc false.
init(Tree) ->
    {ok, Tree}.

-doc false.
-spec root(tree()) -> {ok, binary(), non_neg_integer() | none, erx_fs:qid()}.
root(#tree{name = Name, top = Top, base = Base}) -> {ok, Name, Top, {?ERX_P9_QTDIR, 0, Base}};
root({none, Name}) -> {ok, Name, none, {?ERX_P9_QTDIR, 0, 0}}.

%% The decoder would walk a directory's own `.` and `..` entries, neither of which
%% names anything below the node; the tree refuses both before any walk.
-doc false.
walk(_Dir, Name, _Tree) when Name =:= <<".">>; Name =:= <<"..">> ->
    {error, enoent};
walk(Dir, Name, Tree) ->
    case info({Dir, [Name]}, Tree) of
        {ok, #{type := Type, inode := Nid}} -> {ok, Nid, qid(Type, Nid, Tree)};
        {error, _} = Error -> Error
    end.

-doc false.
getattr(Node, Tree) ->
    case info({Node, []}, Tree) of
        {ok, Info} -> attr(Info, Tree);
        {error, _} = Error -> Error
    end.

%% A directory's open takes its listing; a file's names the file, which each read
%% reads from the image. The grant opens no fid at a link (eloop) and none for writing.
-doc false.
open(Node, _Flags, Tree) ->
    case info({Node, []}, Tree) of
        {ok, #{type := directory}} -> listed(entries(Node, Tree));
        {ok, #{type := regular}} -> {ok, {file, Node}};
        {ok, #{type := symlink}} -> {error, eloop};
        {error, _} = Error -> Error
    end.

listed({ok, Entries}) -> {ok, erx_fs_node:listing(Entries)};
listed({error, _} = Error) -> Error.

%% A handle is made only by open/3 on a mounted tree.
-doc false.
-spec read({file, non_neg_integer()} | {entries, term()}, non_neg_integer(), 1..65536, tree()) ->
          {ok, binary()} | {error, file:posix()}.
read({file, Node}, Offset, Count, #tree{fs = Fs}) ->
    case erx_erofs:pread(Fs, {Node, []}, Offset, Count) of
        eof -> {ok, <<>>};
        Answer -> Answer
    end;
read({entries, _}, _Offset, _Count, _Tree) ->
    {error, eisdir}.

-doc false.
readdir(Handle, Offset, Max, _Tree) ->
    erx_fs_node:readdir(Handle, Offset, Max).

%% A link's text, on a tree that serves links; einval for any other node, as
%% readlink(2) answers for a file that is not a link.
-doc false.
-spec readlink(non_neg_integer() | none, tree()) -> {ok, binary()} | {error, file:posix()}.
readlink(Node, #tree{fs = Fs, kinds = Kinds}) ->
    case lists:member(symlink, Kinds) of
        true -> erx_erofs:read_link(Fs, {Node, []});
        false -> {error, einval}
    end;
readlink(_Node, {none, _}) ->
    {error, eio}.

-doc false.
statfs(_Tree) ->
    erx_fs_node:statfs(?ERX_P9_MAGIC_EROFS).

-doc false.
clunk(_Handle, _Tree) ->
    ok.

%% ---------------------------------------------------------------------------
%% Nodes
%% ---------------------------------------------------------------------------

%% What the decoder answers of the file File names, of a kind the tree serves; eio
%% for a tree with no image.
-spec info(erx_erofs:file(), tree()) -> {ok, erx_erofs:info()} | {error, file:posix()}.
info(File, #tree{fs = Fs, kinds = Kinds}) ->
    case erx_erofs:read_file_info(Fs, File) of
        {ok, #{type := Type} = Info} ->
            case lists:member(Type, Kinds) of
                true -> {ok, Info};
                false -> {error, enotsup}
            end;
        {error, _} = Error ->
            Error
    end;
info(_File, {none, _}) ->
    {error, eio}.

%% The qid of inode Nid, of file type Type: the inode's (erx_erofs:info()) or a
%% directory entry's (erx_erofs:entry_type()).
qid(Type, Nid, #tree{top = Top, base = Base}) ->
    Path = case Nid of
               Top -> Base;
               _ -> Base bor (Nid + 1)
           end,
    {qid_type(Type), 0, Path}.

qid_type(directory) -> ?ERX_P9_QTDIR;
qid_type(symlink) -> ?ERX_P9_QTSYMLINK;
qid_type(regular) -> 0;
qid_type(char_device) -> 0;
qid_type(block_device) -> 0;
qid_type(fifo) -> 0;
qid_type(socket) -> 0;
qid_type(unknown) -> 0.

dirent_type(directory) -> ?ERX_P9_DT_DIR;
dirent_type(symlink) -> ?ERX_P9_DT_LNK;
dirent_type(regular) -> ?ERX_P9_DT_REG;
dirent_type(char_device) -> ?ERX_P9_DT_CHR;
dirent_type(block_device) -> ?ERX_P9_DT_BLK;
dirent_type(fifo) -> ?ERX_P9_DT_FIFO;
dirent_type(socket) -> ?ERX_P9_DT_SOCK;
dirent_type(unknown) -> ?ERX_P9_DT_UNKNOWN.

%% What getattr shows: the inode's mode, owner, links, size and time, every time the
%% image's modification time, as the format keeps no other.
attr(#{type := Type, mode := Mode, size := Size, nlink := Nlink, uid := Uid, gid := Gid,
       mtime := {Seconds, Nanoseconds}, inode := Nid}, Tree) ->
    {ok, Attr} = erx_fs_node:attr(qid(Type, Nid, Tree), kind(Type), Mode band 8#7777),
    {ok, Attr#{size := Size, nlink := Nlink, uid := Uid, gid := Gid, blocks := (Size + 511) div 512,
               atime_sec := Seconds, atime_nsec := Nanoseconds, mtime_sec := Seconds,
               mtime_nsec := Nanoseconds, ctime_sec := Seconds, ctime_nsec := Nanoseconds}}.

kind(directory) -> dir;
kind(regular) -> file;
kind(symlink) -> link.
