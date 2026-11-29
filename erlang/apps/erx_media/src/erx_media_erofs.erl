%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_media_erofs).
-moduledoc """
The volume module of a drive's EROFS volume (docs/design-drives.md, "EROFS,
unauthenticated"; the format table of "Volumes"): the decoder, `erx_erofs`, mounted
over the volume's block source, `erx_media_blocks`, and served from the image's root
by the tree every EROFS mount shares, `erx_erofs_tree`. Its calls run in the
volume's process (erx_media_volume), which holds the tree, so a structure the decoder
cannot decode fails that operation and anything worse ends that volume alone.

* mount/1 mounts the image the source reads, the decoder's later diagnostics going to
  the log, and answers the superblock's volume name and UUID, the drive's
  `sN_label` and `sN_serial`, each `none` when the image gives none; or the
  decoder's refusal in its own words, which `sN_mount` shows, as `erofs: compressed
  images are not supported` for an image that declares compression.
* tree/2 roots the mount's tree at the image's root, its qid paths under the volume's
  mount number (erx_media_volume, "A qid path"): a node's path within the volume is
  its inode number plus one, the root's 0, bounded by the image's length.
* request/2 answers the volume's calls on its files, each naming a node by its qid
  path: root, walk, attr, list and readlink as the tree answers them, attr with the
  tree's whole attributes, the image's mode, owner, links and time; fsync `ok`, as
  there is nothing to write; and every change `erofs`. read/4 answers a read.

A node is a directory, a regular file or a link, served as a link: readlink answers
its text and nothing here follows it, as the media interface follows no link a
medium holds ("Links and rights"). A link's text, like every name and the label, is
the medium's bytes, which whatever shows them escapes. The image never changes, so
the volume keeps no table of nodes and lets every holder go at once.
""".

-export([mount/1, tree/2, request/2, read/4, log/1]).
-export_type([identity/0]).

-include("generated/erx_abi.hrl").

%% What a drive's EROFS tree serves, links included.
-define(KINDS, [directory, regular, symlink]).

-doc "The superblock's volume name and UUID as `sN_label` and `sN_serial` show them.".
-type identity() :: #{label := binary() | none, serial := binary() | none}.

-doc """
Mounts the image Source reads: the mount and the image's identity, or the decoder's
diagnostic.
""".
-spec mount(erx_erofs:source()) -> {ok, erx_erofs:fs(), identity()} | {error, binary()}.
mount(Source) ->
    case erx_erofs:mount_source(Source, fun ?MODULE:log/1) of
        {ok, Fs} ->
            #{label := Label, uuid := Uuid} = erx_erofs:identity(Fs),
            {ok, Fs, #{label => given(Label), serial => uuid(Uuid)}};
        {error, _Posix, Diagnostic} ->
            {error, Diagnostic}
    end.

-doc """
The tree of the mount Fs from the image's root, its qid paths or'ed with Base, the
volume's mount number in place; the decoder's error when its root no longer reads.
""".
-spec tree(erx_erofs:fs(), non_neg_integer()) -> {ok, erx_erofs_tree:tree()} | {error, file:posix()}.
tree(Fs, Base) ->
    erx_erofs_tree:new(<<"media">>, Fs, #{at => [], base => Base, kinds => ?KINDS}).

-doc "The answer to a call of the volume (erx_media_volume) on the tree's files.".
-spec request(term(), erx_erofs_tree:tree()) -> term().
request({root, _Holder}, Tree) ->
    {ok, _Name, _Root, Qid} = erx_erofs_tree:root(Tree),
    named(Qid);
request({walk, Dir, Name, _Holder}, Tree) ->
    case erx_erofs_tree:walk(node(Dir, Tree), Name, Tree) of
        {ok, _Node, Qid} -> named(Qid);
        {error, _} = Refused -> Refused
    end;
request({attr, Path}, Tree) ->
    case erx_erofs_tree:getattr(node(Path, Tree), Tree) of
        {ok, Attr} -> {ok, Attr, Path};
        {error, _} = Refused -> Refused
    end;
request({list, Dir}, Tree) ->
    case erx_erofs_tree:entries(node(Dir, Tree), Tree) of
        {ok, Entries} -> {ok, [{Name, kind(Type), Path} || {{Type, _, Path}, _Dirent, Name} <- Entries]};
        {error, _} = Refused -> Refused
    end;
request({readlink, Path}, Tree) ->
    erx_erofs_tree:readlink(node(Path, Tree), Tree);
request(fsync, _Tree) ->
    ok;
request(_Change, _Tree) ->
    {error, erofs}.

-doc "At most Count bytes of the file at Path from Offset.".
-spec read(erx_media_volume:path(), non_neg_integer(), pos_integer(), erx_erofs_tree:tree()) ->
          {ok, binary()} | {error, file:posix()}.
read(Path, Offset, Count, Tree) ->
    erx_erofs_tree:read({file, node(Path, Tree)}, Offset, Count, Tree).

%% A diagnostic of a failed operation: fixed text and numbers the decoder wrote, never
%% a byte of the image.
-doc false.
-spec log(binary()) -> ok.
log(Diagnostic) ->
    logger:notice("erx_media: ~s", [Diagnostic]).

node(Path, Tree) -> erx_erofs_tree:path_node(Path, Tree).

named({Type, _Version, Path}) -> {ok, kind(Type), Path}.

kind(?ERX_P9_QTDIR) -> dir;
kind(?ERX_P9_QTSYMLINK) -> link;
kind(_Regular) -> file.

%% The volume name, none when it is empty.
given(<<>>) -> none;
given(Label) -> Label.

%% The UUID as its hexadecimal groups, 8-4-4-4-12, none when every byte is zero.
uuid(<<0:128>>) ->
    none;
uuid(<<A:4/binary, B:2/binary, C:2/binary, D:2/binary, E:6/binary>>) ->
    iolist_to_binary(lists:join($-, [binary:encode_hex(Group, lowercase) || Group <- [A, B, C, D, E]])).
