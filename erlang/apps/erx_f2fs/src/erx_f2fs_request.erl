%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_f2fs_request).
-moduledoc """
Each request of the read-only volume as steps over erx_f2fs_core
(docs/design-f2fs.md, "The interface" and "Read-only mounts"), pure: the
steps a request takes, the answer each gives and every errno but those of
the medium. The volume process, erx_f2fs_volume, does the effects: it
runs each step through its need loop over the window and its cache,
answers a failed check its errno and a refused read eio, and logs it.

A request's first move is start/2's. A move is {reply, Reply}, the
request's answer; {then, Step}, a step to run; or {failed, Nid, Failure},
a rule that node Nid's step broke, which the volume answers its errno,
eintegrity for a check of the medium (erx_f2fs_volume:errno/1).
A step is a function of the volume and the metadata cache that answers
a move or {need, Needs}, after which the volume reads those blocks into
the cache, each as the kind it is needed as, and runs it again from the
start. Each step reads one inode and
what lies under it, so the blocks it pins in the cache while it runs are
those of one node's operation and the summary blocks of the segments its
data blocks lie in.

A node is its inode's nid and i_generation (erx_f2fs_core:node_ref/0), and a
request reaches the inode a node or a handle names only through
erx_f2fs_core:presented/3, which answers a node whose file was freed and
whose nid another inode took estale. A qid's path is the nid in its low
32 bits and the inode's i_generation in its high 32; its version is the
low 32 bits of the file's data_version, which getattr answers whole,
each read from the request's reader(), which the volume builds with
reader/2 from the volume and its files' versions (erx_f2fs_volume). A qid
answered after a change, a make's and that of a make with O_TRUNC, is read
from the reader the change left, so it carries the version the change
drew. Every mutation of a read-only volume answers erofs, an open for
writing or truncation among them, and a directory opened for writing
eisdir; a symlink is never opened, as the server follows none (eloop),
and a device, FIFO or socket answers enotsup.

A read-write volume's requests read its view (erx_f2fs_core:view/1), a
volume map with the state's dirty nodes, and on it a regular file opens
for writing, a write is the first step of "Operations", answering the move
{write, Ino, Blocks, Size, Reply}: at most ?WRITE_BLOCKS whole blocks in file
order, each {Block, Bytes} merged over the old block's bytes below the
file's size and zeros at and past it, the size once they are set (or, for
a truncate's rewrite, {setattr, Changes}, the setattr's changes, the size
among them) and the write's answer, naming the bytes they take, so a write may be short. The
volume claims the blocks, sets them in their slots and writes them
(erx_f2fs_volume). An fsync answers the move checkpoint. A make of a
regular file, a directory, a symlink or a hard link, an unlink, a rename
and a setattr are checked
here in erx_f2fs_core's order, the errno each refusal answers included, and
answer the move {change, Change, Answer}: the volume makes Change on its
state (erx_f2fs_core:change/4) and goes on with move Answer of its result,
so an answer that reads the volume reads it as the change left it.

A truncate, by an open or a make with O_TRUNC or by a setattr of the size,
is the moves of "Operations": {and_then, First, Next}, First a write move
that rewrites the block holding the new size with zeros past it and makes
the setattr's changes, the size among them, or a setattr change of them
when no slot holds that block, and Next {steps, Change, Then}, which the volume makes again while
it answers more, here the prune of the slots and nodes past the size, then
goes on with move Then. A setattr that lowers the size sets its mode and
times in First too, so a checkpoint between the moves holds the tree
after it whole, never the new size with the old attributes. A step that raises a size over bytes it does not
write, a setattr of a larger size or a write that starts past the block
holding the size, first truncates the file to its old size, so an
extension reads zeros whatever lay past the old size. A write past the
largest file answers efbig. A write or a size set on a Linux inline file
converts it to blocks in its first write move, which writes its block 0
("Directories"). An open or a file make with O_APPEND answers
a handle that appends: each write through it starts at the size its first
step reads ("Operations"). A make of a symlink is one change, its target
inline; a make of a hard link to a node is one change that raises its
links, refused for a directory (eperm) and for a node with no link left
(enoent), as erx_ramfs_core's are. An
open for writing needs the owner's permission bits for its access (eacces),
and a handle answers only the access it was opened for (ebadf). A make or
a rename into a removed directory answers enoent.

A readdir's entry offset is the position past the entry's first slot,
where the next call resumes ("Directories"); "." is listed with the
directory's own qid and ".." as its slot names it. A readdir calls the
core's readdir from the position it was given, and again from the next
position, until the entries reach the request's maximum or the
directory's end, a step each, then reads each entry's inode for its qid,
a step each. Its core calls are bounded by what the directory claims to
hold. A core step takes a dentry block, or a run of empty slots that ends
at a dentry block, at a child node, at the end of a node or the inode's
array, or is one of the inode's five node ids of 0. So a directory of D
dentry blocks and N nodes, its inode among them, takes at most 2D + 2N + 4
steps, one more when a call starts inside a run, and its i_blocks B
counts all of them ([F 42]): at most 2B + 5 steps. Each core call but the
last takes eight, so the listing takes at most (2B + 5) div 8 + 1 calls,
and a request past that, with B no more than the volume's user blocks,
fails {dir, blocks}. A directory that names one block in every slot thus
costs a request about a quarter of a core call per block it claims, not
one per slot.
""".

-export([reader/2, start/2, handle_node/1, largest_handle/0]).
-export_type([request/0, reader/0, node_ref/0, handle/0, step/0, move/0, failure/0]).

-include("generated/erx_abi.hrl").

-define(BLOCK_SIZE, (1 bsl ?ERX_F2FS_LOG_BLOCK_SIZE)).
%% getattr's blocks count 512-byte units, as stat's st_blocks does.
-define(STAT_BLOCK, 512).
%% The blocks one write takes at most, so a step needs at most one free section.
-define(WRITE_BLOCKS, 64).
-define(NAME_MAX, ?ERX_F2FS_NAME_LEN_MAX).
%% The owner's w bit of a mode, which adding or removing a name needs.
-define(OWNER_WRITE, 8#200).
%% The mode Linux gives every symlink.
-define(LINK_MODE, 8#777).
%% erx_ramfs_core's longest symlink target, Linux's PATH_MAX less its NUL.
-define(PATH_MAX, 4095).
-define(GETATTR_VALID, (?ERX_P9_GETATTR_MASK_MODE bor ?ERX_P9_GETATTR_MASK_NLINK
                        bor ?ERX_P9_GETATTR_MASK_UID bor ?ERX_P9_GETATTR_MASK_GID
                        bor ?ERX_P9_GETATTR_MASK_ATIME bor ?ERX_P9_GETATTR_MASK_MTIME
                        bor ?ERX_P9_GETATTR_MASK_CTIME bor ?ERX_P9_GETATTR_MASK_INO
                        bor ?ERX_P9_GETATTR_MASK_SIZE bor ?ERX_P9_GETATTR_MASK_BLOCKS
                        bor ?ERX_P9_GETATTR_MASK_GEN bor ?ERX_P9_GETATTR_MASK_DATA_VERSION)).

-doc """
A request: the root, or one of erx_fs's callbacks on a node or a handle.
""".
-type request() :: root | {walk, node_ref(), binary()} | {getattr, node_ref()}
                 | {open, node_ref(), non_neg_integer()}
                 | {read, handle(), non_neg_integer(), pos_integer()}
                 | {readdir, handle(), non_neg_integer(), pos_integer()}
                 | {readlink, node_ref()} | statfs | {fsync, handle()}
                 | {write | make | setattr | unlink | rename, term()}.
-doc """
A node a request names: the inode's nid and generation, which every
request resolves through erx_f2fs_core:presented/3, so a node whose file
was freed answers estale even once another file holds its nid.
""".
-type node_ref() :: erx_f2fs_core:node_ref().
-doc """
An open node's handle: its node, the access it was opened for and whether
it appends, built only by an open or a file make here. A read through a
handle not opened for reading, and a write through one not opened for
writing, answer ebadf, as erx_ramfs_core's do; a handle whose file was
freed answers estale, as its node does.
""".
-opaque handle() :: {node_ref(), read | write | read_write, Append :: boolean()}.
-doc "A check of the medium a step broke: the core's, or a readdir past its bound.".
-type failure() :: erx_f2fs_core:failure() | {dir, blocks | parent}.
-doc """
What a request reads: the volume as it stands, a read-write volume's
view of its state (erx_f2fs_core:view/1) or the mounted volume, and its
files' versions, a function from a file's nid to its data_version. Built
only by reader/2 and read only by volume/1 and version/2.
""".
-opaque reader() :: {erx_f2fs_core:volume(), fun((non_neg_integer()) -> non_neg_integer())}.
-doc "What a request does next.".
-type move() :: {reply, term()} | {then, step()} | {failed, non_neg_integer(), failure()} |
                checkpoint | {change, erx_f2fs_core:change(), fun((term()) -> move())} |
                {write, non_neg_integer(), [{non_neg_integer(), binary()}],
                 non_neg_integer() | {setattr, erx_f2fs_core:setattr_changes()}, term()} |
                {and_then, move(), move()} | {steps, erx_f2fs_core:change(), move()}.
-doc "One step of a request, over the volume and its metadata cache.".
-type step() :: fun((reader(), erx_f2fs_core:blocks()) ->
                        move() | {need, [erx_f2fs_core:need()]}).

-doc "The reader of Volume whose files' versions VersionOf answers by nid.".
-spec reader(erx_f2fs_core:volume(), fun((non_neg_integer()) -> non_neg_integer())) -> reader().
reader(Volume, VersionOf) -> {Volume, VersionOf}.

volume({Volume, _VersionOf}) -> Volume.

version({_Volume, VersionOf}, Nid) -> VersionOf(Nid).

-doc "Request's first move on Reader.".
-spec start(request(), reader()) -> move().
start(root, Start) ->
    #{superblock := #{root_ino := Root}} = volume(Start),
    {then, step(Root, fun(Inode, Reader, _) -> {reply, {ok, erx_f2fs_core:file_ref(Inode), qid(Inode, Reader)}} end)};
start({walk, Dir, Name}, _Reader) ->
    case name(Name) of
        ok -> {then, presented(Dir, fun(Inode, Reader, Blocks) -> walk(Inode, Name, Reader, Blocks) end)};
        Refused -> {reply, Refused}
    end;
start({getattr, Node}, _Reader) ->
    {then, presented(Node, fun(Inode, Reader, _) -> {reply, {ok, attr(Inode, Reader)}} end)};
start({open, Node, Flags}, Start) ->
    Writable = writable(volume(Start)),
    {then, presented(Node, fun(Inode, Reader, Blocks) -> open_moves(Inode, Flags, Writable, Reader, Blocks) end)};
start({read, Handle, Offset, Count}, _Reader) ->
    maybe
        {ok, Node} ?= opened_for(Handle, read),
        {then, presented(Node, fun(Inode, Reader, Blocks) ->
                                       maybe
                                           ok ?= readable(kind(Inode)),
                                           {ok, Bytes} ?= erx_f2fs_core:read(volume(Reader), Inode, Offset, Count, Blocks),
                                           {reply, {ok, Bytes}}
                                       end
                               end)}
    end;
start({readdir, Handle, Position, Max}, _Reader) ->
    maybe
        {ok, Node} ?= opened_for(Handle, read),
        {then, core_call(Node, Position, Max, [], 1)}
    end;
start({readlink, Node}, _Reader) ->
    {then, presented(Node, fun(Inode, Reader, Blocks) ->
                                   maybe
                                       ok ?= of_kind(Inode, symlink, einval),
                                       {ok, Target} ?= erx_f2fs_core:symlink(volume(Reader), Inode, Blocks),
                                       {reply, {ok, Target}}
                                   end
                           end)};
start(statfs, Reader) ->
    {reply, {ok, statfs(volume(Reader))}};
start({fsync, _Handle}, Reader) ->
    case writable(volume(Reader)) of
        true -> checkpoint;
        false -> {reply, ok}
    end;
start({Mutation, Arguments}, Start)
  when Mutation =:= write; Mutation =:= make; Mutation =:= setattr; Mutation =:= unlink;
       Mutation =:= rename ->
    case writable(volume(Start)) of
        true -> mutation(Mutation, Arguments);
        false -> {reply, {error, erofs}}
    end.

%% A mutation's first move on a read-write volume.
mutation(write, {Handle, Offset, Bytes}) ->
    maybe
        {ok, Node} ?= opened_for(Handle, write),
        {then, write_step(Node, at(Handle, Offset), Bytes, false)}
    end;
mutation(make, {Dir, Name, What}) ->
    case {made(What), name(Name)} of
        {{error, _} = Refused, _} -> {reply, Refused};
        {_, {error, _} = Refused} -> {reply, Refused};
        {Made, ok} -> {then, presented(Dir, fun(D, Reader, Blocks) -> make(D, Name, Made, Reader, Blocks) end)}
    end;
mutation(unlink, {Dir, Name, Kind}) ->
    case {unlink_kind(Kind), name(Name)} of
        {{error, _} = Refused, _} -> {reply, Refused};
        {_, {error, _} = Refused} -> {reply, Refused};
        {ok, ok} -> {then, presented(Dir, fun(D, Reader, Blocks) -> unlink(D, Name, Kind, Reader, Blocks) end)}
    end;
mutation(rename, {Dir, Name, NewDir, NewName}) ->
    case {name(Name), name(NewName)} of
        {ok, ok} -> {then, presented(Dir, fun(D, Reader, Blocks) ->
                                                  rename(D, Name, NewDir, NewName, Reader, Blocks)
                                          end)};
        {{error, _} = Refused, _} -> {reply, Refused};
        {_, Refused} -> {reply, Refused}
    end;
mutation(setattr, {Target, Changes}) ->
    case Target of
        {open, {Node, Access, Append}} when (Access =:= read orelse Access =:= write orelse
                                             Access =:= read_write) andalso is_boolean(Append) ->
            {then, presented(Node, fun(I, Reader, Blocks) -> setattr(I, Changes, {open, Access}, Reader, Blocks) end)};
        {node, Node} ->
            {then, presented(Node, fun(I, Reader, Blocks) -> setattr(I, Changes, node, Reader, Blocks) end)};
        _ ->
            {reply, {error, einval}}
    end;
mutation(_Mutation, _Malformed) ->
    {reply, {error, einval}}.

%% Handle's node, for the volume's release of the hold its open placed.
-doc false.
-spec handle_node(handle()) -> node_ref().
handle_node({Node, _Access, _Append}) -> Node.

%% The largest handle, which only sizes a grant's reserve (erx_f2fs:largest_node/0).
-doc false.
-spec largest_handle() -> handle().
largest_handle() -> {erx_f2fs_core:largest_ref(), read_write, false}.

%% A step that reads node Nid's inode, a nid the medium names, and goes on
%% with Then over it; the core's failure, the inode's or one Then meets, is
%% node Nid's.
step(Nid, Then) -> resolved(Nid, fun(Reader, Blocks) -> erx_f2fs_core:inode(volume(Reader), Nid, Blocks) end, Then).

%% A step that reads the inode of Node, a node a request names, and goes on
%% with Then over it, or answers estale when Node's file was freed and
%% another inode took its nid (erx_f2fs_core:presented/3).
presented(Node, Then) ->
    resolved(erx_f2fs_core:ref_nid(Node), fun(Reader, Blocks) -> presented_inode(Reader, Node, Blocks) end, Then).

%% The inode Node names as the core reads it, or the move that answers
%% estale, which resolved/3 passes on as it passes a need.
presented_inode(Reader, Node, Blocks) ->
    case erx_f2fs_core:presented(volume(Reader), Node, Blocks) of
        stale -> {reply, {error, estale}};
        Read -> Read
    end.

%% The step that runs Read for an inode and Then over it; a failure of
%% either is node Nid's.
resolved(Nid, Read, Then) ->
    fun(Reader, Blocks) ->
            Move = maybe
                       {ok, Inode} ?= Read(Reader, Blocks),
                       Then(Inode, Reader, Blocks)
                   end,
            case Move of
                {error, Failure} -> {failed, Nid, Failure};
                _ -> Move
            end
    end.

%% A walk's name: one a directory can hold, never "." or "..", which the
%% grammar refuses before any walk reaches a tree.
name(Name) when Name =:= <<>>; Name =:= <<".">>; Name =:= <<"..">> -> {error, einval};
name(Name) when byte_size(Name) > ?NAME_MAX -> {error, enametoolong};
name(Name) ->
    case binary:match(Name, [<<"/">>, <<0>>]) of
        nomatch -> ok;
        _ -> {error, einval}
    end.

%% Name in directory Dir, then the child's inode, a step of its own. The
%% owner's x bit on Dir decides the search, by erx_fs:search_permitted/1,
%% the rule erx_ramfs_core's walks follow too.
walk(#{i_mode := Mode} = Dir, Name, Reader, Blocks) ->
    maybe
        ok ?= of_kind(Dir, directory, enotdir),
        ok ?= searchable(Mode),
        {ok, #{ino := Child}} ?= erx_f2fs_core:lookup(volume(Reader), Dir, Name, Blocks),
        {then, step(Child, fun(Inode, Walked, _) -> {reply, {ok, erx_f2fs_core:file_ref(Inode), qid(Inode, Walked)}} end)}
    else
        {ok, none} -> {reply, {error, enoent}};
        Other -> Other
    end.

%% An open's moves: its answer, after the truncate O_TRUNC asks for.
open_moves(Inode, Flags, Writable, Reader, Blocks) ->
    case opened(Inode, Flags, Writable) of
        {ok, _Handle} = Opened when Flags band ?ERX_P9_O_TRUNC =/= 0 ->
            truncated(Inode, #{size => 0}, {reply, Opened}, Reader, Blocks);
        Answer ->
            {reply, Answer}
    end.

%% An open's handle, the inode's node and the access it was opened for. The
%% owner's permission bits decide every open by erx_fs:open_permitted/3,
%% the rule erx_ramfs_core's opens follow too. An open for writing or
%% truncation is refused first with eisdir on a directory, then with erofs
%% on a read-only volume, before that rule. A handle opened with O_APPEND
%% appends.
opened(Inode, Flags, Writable) -> opened(Inode, kind(Inode), Flags, Writable).

opened(_Inode, _Kind, Flags, _Writable) when Flags band ?ERX_P9_O_ACCMODE =:= ?ERX_P9_O_ACCMODE ->
    {error, einval};
opened(_Inode, Kind, _Flags, _Writable) when Kind =:= device; Kind =:= other -> {error, enotsup};
opened(_Inode, symlink, _Flags, _Writable) -> {error, eloop};
opened(#{i_mode := Mode} = Inode, Kind, Flags, Writable) ->
    Access = access(Flags),
    Truncate = Flags band ?ERX_P9_O_TRUNC =/= 0,
    Writes = Access =/= read orelse Truncate,
    case {Writes, Kind, Writable, erx_fs:open_permitted(Mode, Access, Truncate)} of
        {true, directory, _, _} -> {error, eisdir};
        {true, _, false, _} -> {error, erofs};
        {_, _, _, {error, eacces} = Refused} -> Refused;
        {_, _, _, ok} -> {ok, handle(Inode, Flags)}
    end.

%% The handle an open or a file make with Flags answers for Inode.
handle(Inode, Flags) -> {erx_f2fs_core:file_ref(Inode), access(Flags), Flags band ?ERX_P9_O_APPEND =/= 0}.

%% The access an open's flags ask for.
access(Flags) ->
    case Flags band ?ERX_P9_O_ACCMODE of
        0 -> read;
        ?ERX_P9_O_WRONLY -> write;
        ?ERX_P9_O_RDWR -> read_write
    end.

%% Handle's node, when it was opened for Need, else ebadf.
opened_for({Node, Access, Append}, Need) when (Access =:= Need orelse Access =:= read_write) andalso
                                              is_boolean(Append) ->
    {ok, Node};
opened_for(_Handle, _Need) -> {reply, {error, ebadf}}.

%% Where a write through Handle starts: the file's end, which its first
%% step reads, through a handle that appends, else Offset.
at({_Node, _Access, true}, _Offset) -> 'end';
at({_Node, _Access, false}, Offset) -> Offset.

%% Whether Volume is a read-write volume's view, which holds its dirty
%% nodes (erx_f2fs_core:view/1).
writable(Volume) -> is_map_key(dirty, Volume).

%%% write

%% A write's step over Node; Raised once the file was truncated to its
%% old size for a write that starts past the block holding it.
write_step(Node, Offset, Bytes, Raised) ->
    presented(Node, fun(Inode, Reader, Blocks) -> write(Inode, Offset, Bytes, Raised, Reader, Blocks) end).

%% The first step of a write of Bytes at Offset to Inode: the blocks it
%% covers, at most ?WRITE_BLOCKS of them, merged with the old bytes of a
%% partial first or last block it keeps, each slot checked. An
%% append's offset 'end' is the size as this step reads it. A write that
%% starts past the block holding the size truncates the file to its old
%% size first. An inline file's size lies in block 0, so a write into it
%% covers block 0, which converts it (erx_f2fs_core:write/6), or truncates
%% it first, which converts it in the same way.
write(#{i_size := Size} = Inode, 'end', Bytes, Raised, Reader, Blocks) ->
    write(Inode, Size, Bytes, Raised, Reader, Blocks);
write(_Inode, Offset, <<>>, _Raised, _Reader, _Blocks) ->
    {reply, {ok, 0, Offset}};
write(#{i_size := Size, footer := #{ino := Ino}} = Inode, Offset, Bytes0, Raised, Reader, Blocks) ->
    First = Offset div ?BLOCK_SIZE,
    Bytes = binary:part(Bytes0, 0, min(byte_size(Bytes0), (First + ?WRITE_BLOCKS) * ?BLOCK_SIZE - Offset)),
    End = Offset + byte_size(Bytes),
    Last = (End - 1) div ?BLOCK_SIZE,
    maybe
        ok ?= readable(kind(Inode)),
        ok ?= fits(End, Inode),
        false ?= not Raised andalso First > Size div ?BLOCK_SIZE andalso
                     truncated(Inode, #{size => Size}, {then, write_step(erx_f2fs_core:file_ref(Inode), Offset, Bytes0, true)},
                               Reader, Blocks),
        ok ?= mapped(Reader, Inode, lists:seq(First, Last), Blocks),
        Lead = Offset - First * ?BLOCK_SIZE,
        Trail = (Last + 1) * ?BLOCK_SIZE - End,
        {ok, Head} ?= kept(Reader, Inode, First * ?BLOCK_SIZE, Lead, Blocks),
        {ok, Tail} ?= kept(Reader, Inode, End, Trail, Blocks),
        Merged = <<Head/binary, Bytes/binary, Tail/binary>>,
        {write, Ino, [{Block, binary:part(Merged, (Block - First) * ?BLOCK_SIZE, ?BLOCK_SIZE)}
                 || Block <- lists:seq(First, Last)],
         max(Size, End), {ok, byte_size(Bytes), Offset}}
    end.

%% ok when a file of Inode's reaches End bytes, else efbig.
fits(End, Inode) ->
    case End =< erx_f2fs_core:max_size(Inode) of
        true -> ok;
        false -> {reply, {error, efbig}}
    end.

%% ok when each of Range's slots passes the core's checks; a slot no node
%% holds yet has its nodes made by the write (erx_f2fs_core:write/6). An
%% inline file has no slot: the write that covers its block 0 converts it.
mapped(_Reader, #{inline_data := _}, _Range, _Blocks) ->
    ok;
mapped(_Reader, _Inode, [], _Blocks) ->
    ok;
mapped(Reader, Inode, [Block | Range], Blocks) ->
    case erx_f2fs_core:slot(volume(Reader), Inode, Block, Blocks) of
        {ok, _Slot} -> mapped(Reader, Inode, Range, Blocks);
        Other -> Other
    end.

%%% truncate and setattr

%% The moves of a truncate of regular file Inode by setattr Changes, which
%% hold the size, then Next (docs/design-f2fs.md, "Operations"): its first
%% sets the size and Changes' other attributes and, when the size falls
%% inside a block a slot holds, rewrites that block with zeros from the
%% size on, as a write does; the steps after it free the slots and nodes
%% past the size, at most 64 nodes a step. The first move is the one that
%% changes the size, mode or times, so whatever checkpoint falls between
%% the moves holds every attribute Changes sets or none of them.
truncated(#{footer := #{ino := Ino}} = Inode, #{size := Size} = Changes, Next, Reader, Blocks) ->
    maybe
        {ok, First} ?= sized(Inode, Changes, Reader, Blocks),
        {and_then, First, {steps, {prune, Ino, (Size + ?BLOCK_SIZE - 1) div ?BLOCK_SIZE}, Next}}
    end.

%% A truncate's first move: the block holding the size rewritten with its
%% bytes below the size and zeros past it, Changes made with it, when
%% rewrites/5 says so; else a setattr of Changes alone.
sized(#{footer := #{ino := Ino}} = Inode, #{size := Size} = Changes, Reader, Blocks) ->
    Block = Size div ?BLOCK_SIZE,
    Kept = Size rem ?BLOCK_SIZE,
    maybe
        true ?= rewrites(Inode, Block, Kept, Reader, Blocks),
        {ok, Old} ?= kept(Reader, Inode, Block * ?BLOCK_SIZE, Kept, Blocks),
        Zeroed = <<Old/binary, 0:((?BLOCK_SIZE - Kept) * 8)>>,
        {ok, {write, Ino, [{Block, Zeroed}], {setattr, Changes}, ok}}
    else
        false -> {ok, {change, {setattr, Ino, Changes}, fun(ok) -> {reply, ok} end}};
        Other -> Other
    end.

%% Whether a truncate to Kept bytes into block Block rewrites that block:
%% never at a block's start, where no byte of it stays, an inline file's
%% size 0 included, which the setattr converts with no block; always for
%% an inline file otherwise, whose size lies in block 0 and which that
%% write converts to blocks (docs/design-f2fs.md, "Directories"); else
%% when a slot holds the block.
rewrites(_Inode, _Block, 0, _Reader, _Blocks) ->
    false;
rewrites(#{inline_data := _}, _Block, _Kept, _Reader, _Blocks) ->
    true;
rewrites(Inode, Block, _Kept, Reader, Blocks) ->
    case erx_f2fs_core:slot(volume(Reader), Inode, Block, Blocks) of
        {ok, {_Nid, _Index, Address}} -> Address =/= ?ERX_F2FS_NULL_ADDR;
        {ok, _Hole} -> false;
        Other -> Other
    end.

%% A setattr of Changes on Inode, reached through Via, checked by the rule
%% erx_ramfs_core's setattrs follow too (erx_fs:setattr_permitted/5), then
%% the times F2FS can hold; a size below the old one truncates the file,
%% whose first move sets the other attributes with the size, and one above
%% it truncates the file to its old size and then raises it with the other
%% attributes, so the bytes it adds read as zeros; either way the move that
%% sets the new size sets the mode and times given. The raise's truncate to
%% the old size stamps mtime and ctime in its own first move.
setattr(#{i_mode := Mode, i_size := Old, footer := #{ino := Ino}} = Inode, Changes, Via, Reader, Blocks) ->
    maybe
        ok ?= refused(erx_fs:setattr_permitted(Changes, setattr_kind(kind(Inode)), Mode, Via,
                                               erx_f2fs_core:max_size(Inode))),
        ok ?= refused(times(Changes)),
        Rest = maps:with([mode, atime, mtime], Changes),
        Done = fun(More) -> {change, {setattr, Ino, maps:merge(Rest, More)}, fun(ok) -> {reply, ok} end} end,
        case Changes of
            #{size := Size} when Size < Old -> truncated(Inode, Rest#{size => Size}, {reply, ok}, Reader, Blocks);
            #{size := Size} when Size > Old -> truncated(Inode, #{size => Old}, Done(#{size => Size}), Reader, Blocks);
            #{size := Size} -> Done(#{size => Size});
            #{} -> Done(#{})
        end
    end.

refused(ok) -> ok;
refused({error, _} = Refused) -> {reply, Refused}.

setattr_kind(regular) -> file;
setattr_kind(directory) -> directory;
setattr_kind(_Kind) -> other.

%% ok when each time Changes sets fits an inode's seconds and nanoseconds.
times(Changes) ->
    case [T || Field <- [atime, mtime], #{Field := T} <- [Changes], T =/= now,
               not (T >= 0 andalso T div 1000000000 < 1 bsl 64)] of
        [] -> ok;
        _ -> {error, einval}
    end.

%% The Length old bytes of Inode's file from offset From, inside one
%% block, that a write or a truncate keeps, those at and past the size as
%% zeros. The core reads only the blocks a range covers, and none for an
%% empty range or one at or past the size, so an edge the write covers
%% whole costs no read.
kept(Reader, Inode, From, Length, Blocks) ->
    maybe
        {ok, Bytes} ?= erx_f2fs_core:read(volume(Reader), Inode, From, Length, Blocks),
        {ok, <<Bytes/binary, 0:((Length - byte_size(Bytes)) * 8)>>}
    end.

%% ok for a file a read reads; a directory's handle answers eisdir.
readable(regular) -> ok;
readable(directory) -> {reply, {error, eisdir}};
readable(_Kind) -> {reply, {error, einval}}.

%% ok when a directory of Mode may be searched, else the answer eacces.
searchable(Mode) ->
    case erx_fs:search_permitted(Mode) of
        ok -> ok;
        Refused -> {reply, Refused}
    end.

%% ok when Inode is of Kind, else the answer Errno.
of_kind(Inode, Kind, Errno) ->
    case kind(Inode) of
        Kind -> ok;
        _ -> {reply, {error, Errno}}
    end.

%%% The namespace

%% What a make makes: a regular file and the access its handle opens, or a
%% directory, a symlink to its target or a hard link to a node. A device
%% node answers eperm, as erx_ramfs's make does; a symlink's empty target
%% enoent and one holding a zero byte einval, as erx_ramfs_core's do, and
%% one too long for the inline area the core's enametoolong.
made({file, _Mode, Flags}) when Flags band ?ERX_P9_O_ACCMODE =:= ?ERX_P9_O_ACCMODE -> {error, einval};
made({file, Mode, Flags}) -> {file, Mode, Flags};
made({directory, Mode, _Owner}) -> {directory, Mode};
made({node, _Mode, _Major, _Minor}) -> {error, eperm};
made({symlink, <<>>}) -> {error, enoent};
made({symlink, Target}) when byte_size(Target) > ?PATH_MAX -> {error, enametoolong};
made({symlink, Target}) when is_binary(Target) ->
    case binary:match(Target, <<0>>) of
        nomatch -> {symlink, Target};
        _ -> {error, einval}
    end;
made({link, Node}) -> {link, Node};
made(_What) -> {error, einval}.

%% A make in directory Dir, checked in erx_ramfs_core's order: the
%% directory, its search bit, the name, then a new name's w bit; a file
%% make of a name a regular file holds opens it, unless O_EXCL, truncating
%% or appending as an open of it does.
make(#{i_mode := Mode, footer := #{ino := Dir}} = D, Name, Made, Reader, Blocks) ->
    maybe
        ok ?= of_kind(D, directory, enotdir),
        ok ?= searchable(Mode),
        ok ?= not_removed(D),
        {ok, Found} ?= erx_f2fs_core:lookup(volume(Reader), D, Name, Blocks),
        case Found of
            none ->
                maybe
                    ok ?= changeable(Mode),
                    created(Dir, Name, Made)
                end;
            #{ino := Ino} ->
                existing(Ino, Made)
        end
    end.

%% ok unless directory Dir was removed and is an orphan of no link, which
%% takes no new name (enoent), as erx_ramfs_core's removed directory does.
not_removed(#{i_links := 0}) -> {reply, {error, enoent}};
not_removed(#{}) -> ok.

created(Dir, Name, {file, Mode, Flags}) ->
    %% A new file is empty, so O_TRUNC asks nothing of it.
    {change, {create, Dir, Name, regular, Mode},
     fun({made, _Nid, Inode}) ->
             read_after(fun(Reader) -> {ok, erx_f2fs_core:file_ref(Inode), qid(Inode, Reader), handle(Inode, Flags)} end)
     end};
created(Dir, Name, {directory, Mode}) ->
    {change, {create, Dir, Name, directory, Mode},
     fun({made, _Nid, Inode}) -> read_after(fun(Reader) -> {ok, erx_f2fs_core:file_ref(Inode), qid(Inode, Reader)} end) end};
created(Dir, Name, {symlink, Target}) ->
    {change, {create, Dir, Name, {symlink, Target}, ?LINK_MODE},
     fun({made, _Nid, Inode}) -> read_after(fun(Reader) -> {ok, erx_f2fs_core:file_ref(Inode), qid(Inode, Reader)} end) end};
created(Dir, Name, {link, Node}) ->
    {then, presented(Node, fun(Inode, _Reader, _Blocks) ->
                                   maybe
                                       ok ?= linkable(Inode),
                                       {change, {link, Dir, Name, erx_f2fs_core:ref_nid(Node)},
                                        fun(ok) -> read_after(fun(Reader) -> {ok, Node, qid(Inode, Reader)} end) end}
                                   end
                           end)}.

%% The move that answers Answer(Reader), Reader the volume as the change
%% before it left it, so a qid carries the version that change drew.
read_after(Answer) -> {then, fun(Reader, _Blocks) -> {reply, Answer(Reader)} end}.

%% A hard link is to a node that is not a directory (eperm) and still has
%% a name (enoent), as erx_ramfs_core's and Linux's link answer.
linkable(Inode) ->
    case {kind(Inode), Inode} of
        {directory, _} -> {reply, {error, eperm}};
        {_, #{i_links := 0}} -> {reply, {error, enoent}};
        _ -> ok
    end.

existing(_Ino, {file, _Mode, Flags}) when Flags band ?ERX_P9_O_EXCL =/= 0 ->
    {reply, {error, eexist}};
existing(Ino, {file, _Mode, Flags}) ->
    {then, step(Ino, fun(Inode, Reader, Blocks) ->
                             case kind(Inode) =/= directory andalso opened(Inode, Flags, true) of
                                 false ->
                                     {reply, {error, eisdir}};
                                 {ok, Handle} when Flags band ?ERX_P9_O_TRUNC =/= 0 ->
                                     Answer = read_after(fun(Truncated) ->
                                                                 {ok, erx_f2fs_core:file_ref(Inode), qid(Inode, Truncated), Handle}
                                                         end),
                                     truncated(Inode, #{size => 0}, Answer, Reader, Blocks);
                                 {ok, Handle} ->
                                     {reply, {ok, erx_f2fs_core:file_ref(Inode), qid(Inode, Reader), Handle}};
                                 Refused ->
                                     {reply, Refused}
                             end
                     end)};
existing(_Ino, _DirectorySymlinkOrLink) ->
    {reply, {error, eexist}}.

unlink_kind(Kind) when Kind =:= file; Kind =:= directory -> ok;
unlink_kind({node, _Node}) -> ok;
unlink_kind(_Kind) -> {error, einval}.

%% An unlink of Name in directory D, checked in erx_ramfs_core's order. A
%% remove, {node, Node}, takes the name only while it names Node's file.
unlink(#{i_mode := Mode, footer := #{ino := Dir}} = D, Name, Kind, Reader, Blocks) ->
    maybe
        ok ?= of_kind(D, directory, enotdir),
        ok ?= searchable(Mode),
        {ok, #{ino := Ino}} ?= erx_f2fs_core:lookup(volume(Reader), D, Name, Blocks),
        {ok, Victim} ?= erx_f2fs_core:inode(volume(Reader), Ino, Blocks),
        ok ?= still_names(Kind, Victim),
        ok ?= changeable(Mode),
        ok ?= removable(Kind, kind(Victim)),
        ok ?= emptied(Victim, Reader, Blocks),
        {change, {unlink, Dir, Name}, fun(ok) -> {reply, ok} end}
    else
        {ok, none} -> {reply, {error, enoent}};
        Other -> Other
    end.

%% A remove takes the name only while it names Node's file; one naming
%% another file answers enoent, as erx_ramfs_core's does, whichever nid
%% that file has.
still_names({node, Node}, Victim) ->
    case erx_f2fs_core:file_ref(Victim) of
        Node -> ok;
        _Other -> {reply, {error, enoent}}
    end;
still_names(_Kind, _Victim) -> ok.

removable(directory, directory) -> ok;
removable(directory, _Kind) -> {reply, {error, enotdir}};
removable(file, directory) -> {reply, {error, eisdir}};
removable(_Kind, _Victim) -> ok.

%% A rename, checked in erx_ramfs_core's order, Linux's: both directories,
%% the source, a directory moved below itself (einval), a target directory
%% that holds the source (enotempty), the same node under both names (done,
%% nothing changed), then the permissions and kinds of what is removed and
%% added, the moved directory's own w bit, and a non-empty target directory.
rename(#{i_mode := Mode, footer := #{ino := Dir}} = D, Name, NewDir, NewName, Reader, Blocks) ->
    maybe
        ok ?= of_kind(D, directory, enotdir),
        ok ?= searchable(Mode),
        {ok, #{i_mode := NewMode, footer := #{ino := NewNid}} = ND} ?= presented_inode(Reader, NewDir, Blocks),
        ok ?= of_kind(ND, directory, enotdir),
        ok ?= searchable(NewMode),
        ok ?= not_removed(ND),
        {ok, #{ino := Ino}} ?= erx_f2fs_core:lookup(volume(Reader), D, Name, Blocks),
        {ok, #{i_mode := MovedMode} = Moved} ?= erx_f2fs_core:inode(volume(Reader), Ino, Blocks),
        {ok, Target} ?= erx_f2fs_core:lookup(volume(Reader), ND, NewName, Blocks),
        ok ?= not_below_itself(Ino, kind(Moved), NewNid, Reader, Blocks),
        {ok, Replaced} ?= replaced(Target, Reader, Blocks),
        ok ?= not_holding_source(Replaced, Dir, Reader, Blocks),
        false ?= same_node(Replaced, Ino) andalso {reply, ok},
        ok ?= changeable(Mode),
        ok ?= changeable(NewMode),
        ok ?= replaceable(kind(Moved), Replaced),
        ok ?= movable(kind(Moved), MovedMode, Dir, NewNid),
        ok ?= emptied(Replaced, Reader, Blocks),
        {change, {rename, Dir, Name, NewNid, NewName}, fun(ok) -> {reply, ok} end}
    else
        {ok, none} -> {reply, {error, enoent}};
        Other -> Other
    end.

%% The inode a rename's target names, or none.
replaced(none, _Reader, _Blocks) -> {ok, none};
replaced(#{ino := Ino}, Reader, Blocks) -> erx_f2fs_core:inode(volume(Reader), Ino, Blocks).

not_below_itself(Ino, directory, NewDir, Reader, Blocks) ->
    maybe
        {ok, Above} ?= ancestors(NewDir, Reader, Blocks),
        case lists:member(Ino, Above) of
            true -> {reply, {error, einval}};
            false -> ok
        end
    end;
not_below_itself(_Ino, _Kind, _NewDir, _Reader, _Blocks) ->
    ok.

not_holding_source(none, _Dir, _Reader, _Blocks) ->
    ok;
not_holding_source(#{footer := #{ino := Target}} = Replaced, Dir, Reader, Blocks) ->
    maybe
        directory ?= kind(Replaced),
        {ok, Above} ?= ancestors(Dir, Reader, Blocks),
        case lists:member(Target, Above) of
            true -> {reply, {error, enotempty}};
            false -> ok
        end
    else
        Kind when is_atom(Kind) -> ok;
        Other -> Other
    end.

same_node(none, _Ino) -> false;
same_node(#{footer := #{ino := Target}}, Ino) -> Target =:= Ino.

replaceable(_Kind, none) -> ok;
replaceable(directory, Replaced) -> of_kind(Replaced, directory, enotdir);
replaceable(_Kind, Replaced) ->
    case kind(Replaced) of
        directory -> {reply, {error, eisdir}};
        _ -> ok
    end.

%% A directory that changes parent rewrites its "..", a write to it.
movable(directory, Mode, Dir, NewDir) when Dir =/= NewDir ->
    case Mode band ?OWNER_WRITE of
        0 -> {reply, {error, eacces}};
        _ -> ok
    end;
movable(_Kind, _Mode, _Dir, _NewDir) ->
    ok.

%% Directory Nid and the directories above it, up its ".." entries to the
%% root, whose ".." names itself; a ".." that leads back to a directory
%% already passed fails {dir, parent}.
ancestors(Nid, Reader, Blocks) -> ancestors(Nid, [Nid], Reader, Blocks).

ancestors(Nid, Seen, Reader, Blocks) ->
    maybe
        {ok, Dir} ?= erx_f2fs_core:inode(volume(Reader), Nid, Blocks),
        {ok, #{ino := Parent}} ?= erx_f2fs_core:lookup(volume(Reader), Dir, <<"..">>, Blocks),
        if
            Parent =:= Nid -> {ok, Seen};
            true ->
                case lists:member(Parent, Seen) of
                    true -> {error, {dir, parent}};
                    false -> ancestors(Parent, [Parent | Seen], Reader, Blocks)
                end
        end
    else
        {ok, none} -> {error, {dir, parent}};
        Other -> Other
    end.

%% ok unless Inode is a directory holding an entry besides "." and "..",
%% which answers enotempty; read a core call at a time, within the bound
%% a readdir has.
emptied(Inode, Reader, Blocks) ->
    case Inode =/= none andalso kind(Inode) of
        directory -> emptied(Inode, 0, 1, Reader, Blocks);
        _ -> ok
    end.

emptied(Dir, Position, Call, Reader, Blocks) ->
    maybe
        ok ?= within(Call, Dir, volume(Reader)),
        {ok, {Entries, Next}} ?= erx_f2fs_core:readdir(volume(Reader), Dir, Position, Blocks),
        case {[N || #{name := N} <- Entries, N =/= <<".">>, N =/= <<"..">>], Next} of
            {[_ | _], _} -> {reply, {error, enotempty}};
            {[], done} -> ok;
            {[], _} -> emptied(Dir, Next, Call + 1, Reader, Blocks)
        end
    end.

%% ok when a name may be added to or removed from a directory of Mode: its
%% search bit and its owner's w bit, as erx_ramfs_core's changeable/1.
changeable(Mode) ->
    maybe
        ok ?= searchable(Mode),
        case Mode band ?OWNER_WRITE of
            0 -> {reply, {error, eacces}};
            _ -> ok
        end
    end.

%%% readdir

%% Call Call of the core's readdir of directory Node, from Position, after
%% calls that found Found.
core_call(Node, Position, Max, Found, Call) ->
    presented(Node, fun(Dir, Reader, Blocks) ->
                           maybe
                               ok ?= of_kind(Dir, directory, enotdir),
                               ok ?= within(Call, Dir, volume(Reader)),
                               {ok, {Entries, Next}} ?= erx_f2fs_core:readdir(volume(Reader), Dir, Position, Blocks),
                               after_call(Dir, Found ++ Entries, Next, Max, Call)
                           end
                   end).

within(Call, #{i_blocks := Held}, #{checkpoint := #{user_block_count := User}}) ->
    case Call =< (2 * min(Held, User) + 5) div 8 + 1 of
        true -> ok;
        false -> {error, {dir, blocks}}
    end.

%% After a core call: enough entries, or the directory's end, takes their
%% qids; else the core is called again from Next.
after_call(#{footer := #{ino := Nid}}, Found, Next, Max, _Call) when Next =:= done; length(Found) >= Max ->
    dirents(Nid, lists:sublist(Found, Max), []);
after_call(Dir, Found, Next, Max, Call) ->
    {then, core_call(erx_f2fs_core:file_ref(Dir), Next, Max, Found, Call + 1)}.

%% Each entry of directory Dir with its inode's qid, read a step each.
dirents(_Dir, [], Dirents) ->
    {reply, {ok, lists:reverse(Dirents)}};
dirents(Dir, [#{name := Name, ino := Ino, file_type := Type, position := At} | Entries], Dirents) ->
    Nid = case Name of
              <<".">> -> Dir;
              _ -> Ino
          end,
    {then, step(Nid, fun(Inode, Reader, _) ->
                              Dirent = {qid(Inode, Reader), At + 1, dirent_type(Type), Name},
                              dirents(Dir, Entries, [Dirent | Dirents])
                      end)}.

%%% Attributes

kind(#{i_mode := Mode}) ->
    case Mode band ?ERX_F2FS_MODE_TYPE_MASK of
        ?ERX_F2FS_MODE_REG -> regular;
        ?ERX_F2FS_MODE_DIR -> directory;
        ?ERX_F2FS_MODE_LNK -> symlink;
        Type when Type =:= ?ERX_F2FS_MODE_CHR; Type =:= ?ERX_F2FS_MODE_BLK -> device;
        _ -> other
    end.

%% A file's qid on Reader, its version the low 32 bits of the file's
%% data_version, which the reader's version function answers by nid.
qid(#{footer := #{ino := Ino}, i_generation := Generation} = Inode, Reader) ->
    Type = case kind(Inode) of
               directory -> ?ERX_P9_QTDIR;
               symlink -> ?ERX_P9_QTSYMLINK;
               _ -> 0
           end,
    {Type, version(Reader, Ino) band 16#ffffffff, Generation bsl 32 bor Ino}.

%% getattr's answer. A device's number is left out of valid: its encoding
%% in the address array is Linux's and not yet read from a source (open
%% question 7 of the F2FS facts record).
attr(#{i_mode := Mode, i_uid := Uid, i_gid := Gid, i_links := Links, i_size := Size,
       i_blocks := Blocks, i_generation := Generation, footer := #{ino := Ino}} = Inode,
     Reader) ->
    Valid = case kind(Inode) of
                device -> ?GETATTR_VALID;
                _ -> ?GETATTR_VALID bor ?ERX_P9_GETATTR_MASK_RDEV
            end,
    #{valid => Valid, qid => qid(Inode, Reader), mode => Mode, uid => Uid, gid => Gid, nlink => Links,
      rdev => 0, size => Size, blksize => ?BLOCK_SIZE,
      blocks => Blocks * (?BLOCK_SIZE div ?STAT_BLOCK),
      atime_sec => maps:get(i_atime, Inode), atime_nsec => maps:get(i_atime_nsec, Inode),
      mtime_sec => maps:get(i_mtime, Inode), mtime_nsec => maps:get(i_mtime_nsec, Inode),
      ctime_sec => maps:get(i_ctime, Inode), ctime_nsec => maps:get(i_ctime_nsec, Inode),
      btime_sec => 0, btime_nsec => 0, gen => Generation, data_version => version(Reader, Ino)}.

%% A dentry's file type ([F 59]) as a readdir entry's.
dirent_type(?ERX_F2FS_FT_REG_FILE) -> ?ERX_P9_DT_REG;
dirent_type(?ERX_F2FS_FT_DIR) -> ?ERX_P9_DT_DIR;
dirent_type(?ERX_F2FS_FT_CHRDEV) -> ?ERX_P9_DT_CHR;
dirent_type(?ERX_F2FS_FT_BLKDEV) -> ?ERX_P9_DT_BLK;
dirent_type(?ERX_F2FS_FT_FIFO) -> ?ERX_P9_DT_FIFO;
dirent_type(?ERX_F2FS_FT_SOCK) -> ?ERX_P9_DT_SOCK;
dirent_type(?ERX_F2FS_FT_SYMLINK) -> ?ERX_P9_DT_LNK;
dirent_type(_Unknown) -> ?ERX_P9_DT_UNKNOWN.

%% statfs: the volume's blocks and the free ones, and the nids that can
%% hold a node and the free ones, which the mount checked against each
%% other ([F 55]). A read-write volume's blocks are the space it offers
%% writes, counted against the view's live counts, so its free blocks run
%% out where a write answers enospc, and none are free on a volume already
%% past it; a read-only volume's are the checkpoint's user blocks, counted
%% against the checkpoint's counts.
statfs(#{superblock := Super, checkpoint := #{user_block_count := User} = Header} = Volume) ->
    {Blocks, #{valid_block_count := Valid, valid_node_count := Nodes}} =
        case writable(Volume) of
            true -> {erx_f2fs_mount:offered(Volume), maps:get(counts, Volume)};
            false -> {User, Header}
        end,
    Free = max(0, Blocks - Valid),
    Files = erx_f2fs_codec:node_capacity(Super),
    #{type => ?ERX_P9_MAGIC_F2FS, fsid => 0, bsize => ?BLOCK_SIZE, blocks => Blocks,
      bfree => Free, bavail => Free, files => Files, ffree => Files - Nodes,
      namelen => ?NAME_MAX}.
