%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_f2fs_core).
-moduledoc """
F2FS's node tree, read (docs/design-f2fs.md, "Inodes" and "Operations"):
the one lookup of a node id in the NAT, the inode and node reads behind
it, a file block's slot through the inode's address array and its direct,
indirect and double indirect nodes, and a file's bytes, holes and NEW_ADDR
slots reading as zeros; and directories, read ("Directories"): a name's
lookup over the hash levels and readdir from a position. [F n] cites fact
n of the F2FS facts record, part 1.

The NAT is resolved only here: nat/2 checks the journal the mount read and
answers it as an opaque value, and every node read goes through
node_form/4, which refuses the reserved nids, looks the nid up, the
journal's entry over its NAT block's ([F 35]), and admits the entry only
when it is used, owned by the inode the reader expects and places its node
in the main area at a block the SIT marks valid in a node log's segment.
The codec then checks the block's footer against the nid, the inode and
the node offset the reader expects, so every node of a file is read at its
one place in that file's tree. A data slot likewise names only a valid
block of a data log's segment, so no file reads a node as its data, and
a data block is read only through the slot its summary entry names, the
slot's node and its index there ([F 46]): owned/3 alone takes the entry,
a committed data log's from the pack, else its segment's SSA block, and
each slot/4, read and directory read checks the slots whose blocks it
takes there, so a slot naming another file's block, or one of its own
that another slot owns, reads nothing. A read-write state's set_slot/5
likewise clears an old block's valid bit only when the block's summary,
the state's for a segment it holds, names the slot.

Every function takes two arguments besides its own. The first is the
volume: the map erx_f2fs_mount answers, or at the mount the part of it
that holds the superblock, the checkpoint, the SIT and the NAT. The other
is the volume's metadata cache, of the kinds kinds/1 names, whose forms
are read through fetch/3; a read may decode a form and move the entry in
the cache's order, but no function here adds, replaces or removes one. Each answers {ok, Value},
{need, Needs} naming the blocks it needs next, each an address inside the
NAT, the SSA or the main area and the kind it is needed as, or {error,
Failure}. A walk to one file block reads at most one node a level,
three below the inode, and a read decodes each node it crosses once, so
its work follows the blocks it covers and the nodes they lie under,
whatever the image claims.

A directory's entries are read from its inline dentries or its dentry
blocks, which are file blocks read as any file's are. A lookup searches
only the bucket the name's hash gives at each level, and stops at the
first level whose bucket starts past the directory's end, its size and
never past the largest block a file addresses, so it reads at most two
blocks a level for at most 29 levels whatever depth and level the inode
claims ([F 58]). A readdir takes at most ?READDIR_STEPS steps a call, each
a block that holds data or a run of empty slots that one node leaves, the
span under a node id of 0 and the node ids of 0 after it in the same
indirect node among them, and answers the position the next
call starts from, which is past the one it was given; so its work follows
the blocks and nodes the directory holds, not the size it claims.

A read-write mount's state ("The volume state", "Allocation") is built
here alone, by state/2 from what the mount answers, and changed only by
allocate/3, which hands out a log's next blocks within whole sections,
set_slot/5 and set_node/5, which keep the SIT's valid maps, the
unpublished summaries and the counters, and put_node/3 and
put_dentries/3, which make a block dirty, write/6, which sets a
file's written blocks in their slots, and change/4, which makes a change
of the namespace ("Directories", "Operations"). erx_f2fs_plan places what
dirty/1 names, reads the rest through epoch/1 once and hands back the state its checkpoint commits through
committed/3, the one place sections join the free set. Reads of a
read-write volume take view/1, the volume as the state holds it: a dirty
node is read as the value the state holds and a dirty dentry block as the
slots it holds, and a data
block's owner is judged against the state's summaries, so a read sees
every change since the checkpoint and no summary a commit replaced. A
frozen volume reads frozen_view/1, the same volume with nothing to change.
""".

-export([kinds/1, forms/3, written_kind/3, nat/2, inode/3, file_ref/1, ref_nid/1, largest_ref/0, presented/3, slot/4, read/5, symlink/3, lookup/4, readdir/4]).
-export([state/2, allocate/3, set_slot/5, set_node/5, put_node/3, put_dentries/3, logs/1,
         free_sections/1, charge/1, charge_bound/0, room/2, cut_free/3, changed/1, dirty/1, epoch/1, committed/3, view/1, write/6, encode_node/2,
         change/4, scan/2, pooled/3, free_nids/1, max_size/1, hold/4, release/4, release_grant/2, walked/2, unheld_orphans/1]).
-export([closed/1, segment/3, held_node/3, value_slot/2, victim/1, put_victim/2, passed/1, pass_over/2]).
-export([frozen_view/1]).
-export_type([nat/0, node_ref/0, volume/0, slot/0, dentry/0, failure/0, blocks/0, need/0, state/0, node_value/0,
              epoch/0, change/0, setattr_changes/0]).

-include("generated/erx_abi.hrl").

-define(BLOCK_SIZE, (1 bsl ?ERX_F2FS_LOG_BLOCK_SIZE)).

-define(BLOCKS_PER_SEG, (1 bsl ?ERX_F2FS_LOG_BLOCKS_PER_SEG)).
%% The nodes the inode names, by their depth above the data: two direct,
%% two indirect and one double indirect node ([F 53]).
-define(TREE_DEPTHS, [1, 1, 2, 2, 3]).
%% A position counts the slots of the blocks before its own ([F 59]).
-define(DENTRY_SLOTS, erx_f2fs_codec:dentry_slots(?BLOCK_SIZE)).
%% The steps one readdir takes at most, each a dentry block or a run of
%% empty slots one node leaves.
-define(READDIR_STEPS, 8).
%% The free sections a step other than a cleaning step leaves beyond need, the
%% two a cleaning step may take (docs/design-f2fs.md, "The room rule").
-define(CLEANING_SECTIONS, 2).
%% A well-formed node: a nid and a generation, both non-negative integers.
-define(IS_REF(Nid, Generation), is_integer(Nid), Nid >= 0, is_integer(Generation), Generation >= 0).
%% A summary entry no block holds yet.
-define(NO_SUMMARY, #{nid => 0, version => 0, ofs_in_node => 0}).
%% The links an inode holds at most, emlink at 2^32 - 1 (docs/design-f2fs.md,
%% "The interface").
-define(LINK_MAX, 16#ffffffff).
%% The nodes one step frees at most (docs/design-f2fs.md, "Processes and ownership").
-define(FREE_NODES, 64).

%% The NAT blocks the free nid scan reads as one need (docs/design-f2fs.md,
%% "The volume state").
-define(NAT_RUN, 32).

%% The free nid pool (docs/design-f2fs.md, "The volume state"): nid_cursor
%% is the first nid of the NAT block the scan reads next, pool the free
%% nids below it, a gb_set, and pending the nids freed since the
%% checkpoint, a gb_set no step takes from, which committed/3 empties into
%% the pool. The cursor moves by whole NAT blocks. freed holds the freed
%% generations: each nid whose inode was freed in this mount and that no
%% inode has taken since, with that inode's i_generation; a node other than
%% an inode taking the nid keeps the entry. holds
%% maps {Grant, Node} to {Walked, Opens}, the holds Grant places on node
%% Node: whether its walks hold it and how many of its opens do. altered
%% is the ordset of the files whose data, size or entries the step under
%% way, a write/6 or a change/4, has altered, which put_node/3 and
%% put_dentries/3 add to as they make a block dirty; a state between steps
%% holds none. victim is the victim in progress, the section erx_f2fs_clean
%% is emptying, or none, and passed the sections it passes over, each one
%% a cleaning step failed on, until the section joins the free set
%% (docs/design-f2fs.md, "The cleaner").
-record(state, {volume, logs, free, summaries, sit_dirty, nodes, dentries, counts, orphans,
                allocated, nid_cursor = 0, pool = gb_sets:new(), pending = gb_sets:new(),
                freed = #{}, holds = #{}, altered = [], victim = none, passed = gb_sets:new()}).

-doc """
A node as a caller holds it (docs/design-f2fs.md, "The interface"): an
inode's nid and its i_generation, built only by file_ref/1 from the inode
itself and resolved only by presented/3, which answers stale once another
inode holds the nid. So a node names one file, never the next file at its
nid.
""".
-opaque node_ref() :: {non_neg_integer(), non_neg_integer()}.
-doc "The NAT journal's entries by nid, read only by this module.".
-opaque nat() :: #{non_neg_integer() => erx_f2fs_codec:nat_entry()}.
-doc """
The tables a read needs: the superblock, the checkpoint header with its
version bitmaps, the SIT (element S + 1 for main segment S) and the NAT,
and for a data block's owner the committed logs and their data
summaries from the pack, as erx_f2fs_mount answers them.
""".
-type volume() :: #{superblock := erx_f2fs_codec:superblock(),
                    checkpoint := erx_f2fs_codec:checkpoint(),
                    sit := tuple(), nat := nat(),
                    logs => [{0..5, non_neg_integer(), non_neg_integer(), 0 | 1}],
                    data_summaries => [[erx_f2fs_codec:summary()]], atom() => term()}.
-doc """
Where a file block's slot lies: the node holding it (the inode's own nid
for its address array), the slot's index there, counted after the extra
attributes, and the address the slot holds; none when no node holds it.
""".
-type slot() :: {non_neg_integer(), non_neg_integer(), non_neg_integer()} | none.
-doc """
A directory's entry: its name, inode, file type and stored hash, and its
position, the slot it starts at counted through the directory's blocks,
the block's index times 214 plus the slot, or its inline slot ([F 59]).
""".
-type dentry() :: #{name := binary(), ino := non_neg_integer(), file_type := byte(),
                    hash_code := non_neg_integer(), position := non_neg_integer()}.
-doc """
The table a read broke a rule of, and the rule, or a codec failure; or a
rule of erXos's own writer and of its callers, which says nothing
certain of what the medium holds: {nat, epoch_nid}, a node of the epoch
past the NAT; {sit, valid_bit | summary | block_addr}, a valid bit set twice or
cleared when clear, a segment with no summary or an address outside the
main area; {file, inline | unmapped}, an inline file asked for a slot or
written without its block 0, a block past the largest a file addresses;
{dir, entry}, an entry the request found gone; {mode, read_only}, a
read-write state asked of a read-only mount. erx_f2fs_volume answers each kind its errno.
""".
-type failure() :: {nat, nid | free | owner | block_addr | journal_nid | journal_duplicate | epoch_nid} |
                   {data, block_addr | owner | block_size} | {file, inline | size | type} | {dir, dot} |
                   {space, no_free_section | full} | {mode, read_only} |
                   {sit, valid_bit | summary | block_addr} | {file, unmapped} | {dir, entry} |
                   {refused, enospc | emlink | enametoolong} | {orphan, links} | {node, offset} |
                   erx_f2fs_codec:failure().
-doc "The volume's metadata cache, of the kinds kinds/1 names.".
-type blocks() :: erx_blk_cache:cache().
-doc "A block a step needs: its address and the kind it is needed as.".
-type need() :: {non_neg_integer(), erx_blk_cache:kind()}.
-type result(Value) :: {ok, Value} | {need, [need()]} | {error, failure()}.
%% A step's result, or nids when it emptied the free nid pool and needed
%% another, so that pooled/3 runs scan/2 before it runs again.
-type stepped(Value) :: result(Value) | nids.

-doc """
The NAT of a volume whose superblock is Super and whose NAT journal holds
Entries: each names a nid the NAT can hold, and names it once, so no
entry hides another ([F 35], [F 36]).
""".
-spec nat(erx_f2fs_codec:superblock(),
          [#{nid := non_neg_integer(), entry := erx_f2fs_codec:nat_entry()}]) ->
          {ok, nat()} | {error, failure()}.
nat(Super, Entries) ->
    run(fun() ->
                Nids = [Nid || #{nid := Nid} <- Entries],
                Capacity = erx_f2fs_codec:nat_capacity(Super),
                require(lists:all(fun(Nid) -> Nid < Capacity end, Nids), {nat, journal_nid}),
                require(length(lists:usort(Nids)) =:= length(Nids), {nat, journal_duplicate}),
                maps:from_list([{Nid, Entry} || #{nid := Nid, entry := Entry} <- Entries])
        end).

-doc """
The kinds of the metadata cache of a volume whose superblock is Super
(docs/design-f2fs.md, "Every fact is decoded once"): a node as
erx_f2fs_codec:node/2 makes it, a dentry block's slots, a NAT or summary
block's bytes, each kept, whose one entry a lookup reads at its offset,
and a data block's bytes, kept for the step that read it alone.
""".
-spec kinds(erx_f2fs_codec:superblock()) -> erx_blk_cache:kinds().
kinds(Super) ->
    #{node => {metadata, fun(Block) -> erx_f2fs_codec:node(Super, Block) end},
      dentry => {metadata, fun erx_f2fs_codec:dentry_block/1},
      nat => {metadata, fun(Block) -> block(nat_block, Block) end},
      summary => {metadata, fun(Block) -> block(summary_block, Block) end},
      data => {step, fun(Block) -> block(data, Block) end}}.

block(_Structure, Block) when byte_size(Block) =:= ?BLOCK_SIZE -> {ok, Block};
block(Structure, _Block) -> {error, {Structure, block_size}}.

-doc """
The forms of kind Kind of the blocks at Addresses, in order: a need of
every one Blocks lacks, or the failure of the first its decoder refused.
""".
-spec forms(blocks(), erx_blk_cache:kind(), [non_neg_integer()]) -> result([term()]).
forms(Blocks, Kind, Addresses) ->
    run(fun() -> fetch(Blocks, Kind, Addresses) end).

-doc """
The kind a block a plan of State writes at Address enters the cache as
(docs/design-storage.md, "The metadata cache"): a NAT or SSA block's;
in the main area a node segment's block a node, and a data segment's
Data, dentry for a checkpoint's dentry blocks and data for a file's
blocks or the cleaner's moves; data for any other, the checkpoint packs
and the SIT, which no step reads through the cache.
""".
-spec written_kind(state(), non_neg_integer(), dentry | data) -> erx_blk_cache:kind().
written_kind(#state{volume = #{superblock := Super, sit := Sit}}, Address, Data) ->
    #{nat_blkaddr := Nat, segment_count_nat := NatSegments, ssa_blkaddr := Ssa,
      segment_count_ssa := SsaSegments, main_blkaddr := Main} = Super,
    Within = fun(First, Segments) -> Address >= First andalso Address < First + Segments * ?BLOCKS_PER_SEG end,
    case Within(Nat, NatSegments) of
        true -> nat;
        false when Address >= Main ->
            case element((Address - Main) div ?BLOCKS_PER_SEG + 1, Sit) of
                #{type := Type} when Type >= ?ERX_F2FS_LOG_HOT_NODE -> node;
                #{} -> Data
            end;
        false ->
            case Within(Ssa, SsaSegments) of
                true -> summary;
                false -> data
            end
    end.

-doc """
Inode Ino, from the block its NAT entry places, under the codec's rules
for an inode block ([F 41], [F 42]).
""".
-spec inode(volume(), non_neg_integer(), blocks()) -> result(erx_f2fs_codec:inode()).
inode(Volume, Ino, Blocks) ->
    run(fun() -> ok(erx_f2fs_codec:node_as(node_form(Volume, Ino, Ino, Blocks), inode, Ino, Ino, 0)) end).

-doc "The file reference naming Inode: its nid and its generation.".
-spec file_ref(erx_f2fs_codec:inode()) -> node_ref().
file_ref(#{footer := #{ino := Ino}, i_generation := Generation}) -> {Ino, Generation}.

-doc "The largest node, on the largest nid and generation, which only sizes a grant's reserve.".
-spec largest_ref() -> node_ref().
largest_ref() -> {16#ffffffff, 16#ffffffff}.

-doc """
Node's nid, which a failed read of its inode is logged under. A term that
is no node, which presented/3 answers stale, is logged under nid 0.
""".
-spec ref_nid(node_ref()) -> non_neg_integer().
ref_nid({Nid, Generation}) when ?IS_REF(Nid, Generation) -> Nid;
ref_nid(_Malformed) -> 0.

-doc """
The inode Node names, read as inode/3 reads it, or stale when Node's file
was freed: its nid is free, holds another inode's node, or holds an inode
of another generation. Node was built from a valid inode of this volume,
so in this mount those states mean only that. A term that is no node (a
pair of non-negative integers) names no file and is stale too, so a node a
peer sends malformed answers an error. The one way from a node a caller
presents to its inode.
""".
-spec presented(volume(), node_ref(), blocks()) -> result(erx_f2fs_codec:inode()) | stale.
presented(Volume, {Nid, Generation}, Blocks) when ?IS_REF(Nid, Generation) ->
    case inode(Volume, Nid, Blocks) of
        {ok, #{i_generation := Generation}} = Found -> Found;
        {ok, #{}} -> stale;
        {error, {nat, Gone}} when Gone =:= free; Gone =:= owner -> stale;
        Other -> Other
    end;
presented(_Volume, _Malformed, _Blocks) -> stale.

-doc """
The slot of file block Block of Inode, a file with an address array:
in the array, or in the direct node its node ids lead to ([F 53]). A
slot's address is NULL_ADDR, NEW_ADDR, or a main area block the SIT marks
valid in a data log's segment, whose summary entry names the slot ([F 46]).
""".
-spec slot(volume(), erx_f2fs_codec:inode(), non_neg_integer(), blocks()) -> result(slot()).
slot(Volume, Inode, Block, Blocks) ->
    run(fun() ->
                Slot = find_slot(Volume, Inode, Block, Blocks),
                owned(Volume, [Slot], Blocks),
                Slot
        end).

-doc """
Length bytes of Inode's file from Offset, cut at its size: inline data
from the inode ([F 48]), else each block's from the address its slot
holds, a hole or a NEW_ADDR slot reading as zeros ([F 4]).
""".
-spec read(volume(), erx_f2fs_codec:inode(), non_neg_integer(), non_neg_integer(), blocks()) ->
          result(binary()).
read(Volume, Inode, Offset, Length, Blocks) ->
    run(fun() -> read_bytes(Volume, Inode, Offset, Length, Blocks) end).

-doc """
A symlink's target: its bytes, inline or in its first block, at most a
block of them.
""".
-spec symlink(volume(), erx_f2fs_codec:inode(), blocks()) -> result(binary()).
symlink(Volume, #{i_mode := Mode, i_size := Size} = Inode, Blocks) ->
    run(fun() ->
                require(Mode band ?ERX_F2FS_MODE_TYPE_MASK =:= ?ERX_F2FS_MODE_LNK, {file, type}),
                require(Size =< ?BLOCK_SIZE, {file, size}),
                read_bytes(Volume, Inode, 0, Size, Blocks)
        end).

-doc """
The entry of directory Dir named Name, or none: among its inline
dentries, or in the bucket Name's hash gives at each hash level from 0
([F 57], [F 58]). An entry matches by its stored hash and its name.
""".
-spec lookup(volume(), erx_f2fs_codec:inode(), binary(), blocks()) -> result(dentry() | none).
lookup(Volume, Dir, Name, Blocks) ->
    run(fun() ->
                require_directory(Dir),
                Hash = erx_f2fs_codec:dentry_hash(Name),
                Named = fun(Entries) -> named(Entries, Name, Hash) end,
                case Dir of
                    #{inline_dentries := _} -> Named(placed(ok(erx_f2fs_codec:inline_dentries(Dir)), 0));
                    #{} -> first_named(Named, Volume, Dir, buckets(Dir, Hash), Blocks)
                end
        end).

-doc """
Directory Dir's entries from position Position on, in position order,
and the position the next call starts from, past Position, or done after
the directory's last block.
""".
-spec readdir(volume(), erx_f2fs_codec:inode(), non_neg_integer(), blocks()) ->
          result({[dentry()], non_neg_integer() | done}).
readdir(Volume, Dir, Position, Blocks) ->
    run(fun() ->
                require_directory(Dir),
                entries_from(Volume, Dir, Position, Blocks)
        end).

%%% The NAT

%% The form of node Nid of inode Ino, as erx_f2fs_codec:node/2 makes it: a
%% dirty node's from the value the state holds, never encoded into a block
%% and decoded again (docs/design-f2fs.md, "Every fact is decoded once"),
%% else the cache's. Nid names a node, past the reserved
%% nids, whose NAT entries place no node ([F 6]). Its NAT entry is the
%% journal's or its block's in the copy
%% the version bitmap selects ([F 34], [F 35]); the entry is used, owned by
%% Ino and places the node at a valid block of a node log's segment. The
%% owner is checked here as well as in the node's footer, so another file's
%% node is refused before its block is asked for.
node_form(#{dirty := Dirty}, Nid, Ino, _Blocks) when is_map_key(Nid, Dirty) ->
    Value = maps:get(Nid, Dirty),
    require(node_ino(Value) =:= Ino, {nat, owner}),
    value_form(Value);
node_form(#{superblock := Super, checkpoint := Header, nat := Journal} = Volume, Nid, Ino, Blocks) ->
    require(erx_f2fs_codec:valid_nid(Super, Nid), {nat, nid}),
    #{block_addr := Address, ino := Owner} =
        case Journal of
            #{Nid := Entry} ->
                Entry;
            #{} ->
                PerBlock = ?ERX_F2FS_NAT_ENTRIES_PER_BLOCK,
                [Block] = fetch(Blocks, nat, [erx_f2fs_codec:current_block(nat, Super, Header,
                                                                           Nid div PerBlock)]),
                ok(erx_f2fs_codec:nat_entry(Block, Nid rem PerBlock))
        end,
    require(Address =/= ?ERX_F2FS_NULL_ADDR, {nat, free}),
    require(Owner =:= Ino, {nat, owner}),
    require(block_kind(Volume, Address) =:= node, {nat, block_addr}),
    [Node] = fetch(Blocks, node, [Address]),
    Node.

%% A dirty node's value as the form of its block: an inode's map as it is,
%% a direct or indirect node's words packed as the block holds them.
value_form({inode, _Inode} = Form) -> Form;
value_form({_Kind, Words, Footer}) -> {node, Footer, << <<Word:32/little>> || Word <- Words >>}.

%% A node form's footer.
form_footer({inode, #{footer := Footer}}) -> Footer;
form_footer({node, Footer, _Words}) -> Footer.

%% The kind of block at Address, data or node, when it is a main area block
%% the SIT marks valid: the kind of log its segment's SIT entry names, so a
%% data slot never reads a node and the NAT never places a node in a data
%% block ([F 21], [F 37]); else none.
block_kind(#{superblock := #{main_blkaddr := Main} = Super, sit := Sit}, Address) ->
    case Address >= Main andalso Address < erx_f2fs_codec:main_end(Super) of
        true ->
            #{valid_map := Map, type := Type} = element((Address - Main) div ?BLOCKS_PER_SEG + 1, Sit),
            case erx_f2fs_codec:bit(Map, (Address - Main) rem ?BLOCKS_PER_SEG) of
                1 when Type < ?ERX_F2FS_LOG_HOT_NODE -> data;
                1 -> node;
                0 -> none
            end;
        false ->
            none
    end.

%%% The node tree

%% File block Block's slot.
find_slot(Volume, #{addresses := Addresses, footer := #{ino := Ino}}, Block, _Blocks)
  when Block < byte_size(Addresses) div 4 ->
    checked_slot(Volume, {Ino, Block, erx_f2fs_codec:node_word(Addresses, Block)});
find_slot(Volume, #{addresses := Addresses, i_nid := Nids, footer := #{ino := Ino}}, Block, Blocks) ->
    case place(Block - byte_size(Addresses) div 4) of
        {Tree, Path} -> checked_slot(Volume, descend(Volume, Ino, lists:nth(Tree + 1, Nids), Path, Blocks));
        none -> none
    end;
find_slot(_Volume, _Inode, _Block, _Blocks) ->
    fail({file, inline}).

%% A slot's address is a hole, NEW_ADDR or a valid block of a data log's
%% segment ([F 4], [F 37]).
checked_slot(_Volume, none) ->
    none;
checked_slot(Volume, {_Nid, _Index, Address} = Slot) ->
    require(Address =:= ?ERX_F2FS_NULL_ADDR orelse Address =:= ?ERX_F2FS_NEW_ADDR orelse
                block_kind(Volume, Address) =:= data,
            {data, block_addr}),
    Slot.

%% Where the Block-th file block past the address array lies ([F 53]): under
%% the inode's node id Tree, through a path of {NodeOffset, Index} from that
%% node to the direct node, one a level; none past the double indirect
%% node's span. A file's nodes are numbered in tree order from the inode's
%% 0, so each tree's first offset follows the nodes of the trees before it.
place(Block) ->
    place(Block, lists:enumerate(0, ?TREE_DEPTHS), 1).

place(_Block, [], _Offset) ->
    none;
place(Block, [{Tree, Depth} | Trees], Offset) ->
    case span(Depth) of
        Span when Block < Span -> {Tree, path(Depth, Offset, Block)};
        Span -> place(Block - Span, Trees, Offset + tree_nodes(Depth))
    end.

%% A node at Depth, with node offset Offset, holding Block of its span: its
%% child's index, and the child's own path, whose offset follows the nodes
%% of the children before it.
path(1, Offset, Block) ->
    [{Offset, Block}];
path(Depth, Offset, Block) ->
    Span = span(Depth - 1),
    Child = Block div Span,
    [{Offset, Child} | path(Depth - 1, Offset + 1 + Child * tree_nodes(Depth - 1), Block rem Span)].

%% The file blocks under a node at Depth, and the nodes of its tree.
span(Depth) -> pow(?ERX_F2FS_NIDS_PER_BLOCK, Depth - 1) * ?ERX_F2FS_ADDRS_PER_BLOCK.

tree_nodes(1) -> 1;
tree_nodes(Depth) -> 1 + ?ERX_F2FS_NIDS_PER_BLOCK * tree_nodes(Depth - 1).

pow(_Base, 0) -> 1;
pow(Base, Exponent) -> Base * pow(Base, Exponent - 1).

%% Down the path from node Nid, each node read at the offset its parent
%% gives; node id 0 is no node, so no slot.
descend(_Volume, _Ino, 0, _Path, _Blocks) ->
    none;
descend(Volume, Ino, Nid, [{Offset, Index}], Blocks) ->
    {Nid, Index, erx_f2fs_codec:node_word(node(direct_node, Volume, Ino, Nid, Offset, Blocks), Index)};
descend(Volume, Ino, Nid, [{Offset, Index} | Path], Blocks) ->
    Children = node(indirect_node, Volume, Ino, Nid, Offset, Blocks),
    descend(Volume, Ino, erx_f2fs_codec:node_word(Children, Index), Path, Blocks).

%% The words of node Nid, taken as a direct or indirect node at Offset of
%% inode Ino's tree, so a node met at one place is never taken at another.
%% The cache decoded its block once; only its footer is compared here.
node(Structure, Volume, Ino, Nid, Offset, Blocks) ->
    ok(erx_f2fs_codec:node_as(node_form(Volume, Nid, Ino, Blocks), Structure, Nid, Ino, Offset)).

%% A node's words, or an inode's address array, from word From on, as a list.
words(Words, From) ->
    [Word || <<Word:32/little>> <= binary:part(Words, From * 4, byte_size(Words) - From * 4)].

%% Words with word Index replaced by Word.
replace_word(Words, Index, Word) ->
    <<Before:Index/binary-unit:32, _:32, After/binary>> = Words,
    <<Before/binary, Word:32/little, After/binary>>.

%%% Bytes

%% The file's bytes from Offset, cut at its size.
read_bytes(_Volume, #{i_size := Size}, Offset, Length, _Blocks)
  when Offset >= Size; Length =:= 0 ->
    <<>>;
read_bytes(_Volume, #{i_size := Size, inline_data := Data}, Offset, Length, _Blocks) ->
    binary:part(Data, Offset, min(Size, Offset + Length) - Offset);
read_bytes(Volume, #{i_size := Size} = Inode, Offset, Length, Blocks) ->
    End = min(Size, Offset + Length),
    First = Offset div ?BLOCK_SIZE,
    Read = file_blocks(Volume, Inode, range(First, (End - 1) div ?BLOCK_SIZE + 1), data, Blocks),
    Bytes = << <<(zeros_for_hole(Block))/binary>> || Block <- Read >>,
    binary:part(Bytes, Offset - First * ?BLOCK_SIZE, End - Offset).

zeros_for_hole(hole) -> <<0:(?BLOCK_SIZE * 8)>>;
zeros_for_hole(Bytes) -> Bytes.

%% File blocks Range of Inode as Kind's forms, data's bytes or a dentry
%% block's slots, or hole for a hole or a NEW_ADDR slot. Every slot is
%% found first, its owner checked, and the blocks are then asked at once.
file_blocks(Volume, Inode, Range, Kind, Blocks) ->
    slot_blocks(Volume, [find_slot(Volume, Inode, Block, Blocks) || Block <- Range], Kind, Blocks).

%% The form of Kind of each of Slots, or hole: a dirty dentry block's, as
%% the state holds it until the next checkpoint writes it, else a valid
%% data block's whose summary names its slot. none, a NULL_ADDR slot and a
%% NEW_ADDR slot no dirty block fills are holes.
slot_blocks(Volume, Slots, Kind, Blocks) ->
    Dirty = maps:get(dirty_dentries, Volume, #{}),
    Key = fun({Nid, Index, _Address}) -> {Nid, Index};
             (none) -> none
          end,
    Clean = [Slot || Slot <- Slots, not is_map_key(Key(Slot), Dirty)],
    owned(Volume, Clean, Blocks),
    Addresses = data_addresses(Clean),
    Data = maps:from_list(lists:zip(Addresses, fetch(Blocks, Kind, Addresses))),
    [slot_form(Key(Slot), Slot, Kind, Dirty, Data) || Slot <- Slots].

slot_form(Key, Slot, Kind, Dirty, Data) ->
    case Dirty of
        #{Key := Dentries} -> dirty_form(Kind, erx_f2fs_codec:encode_dentry_block(Dentries));
        #{} -> block_bytes(Slot, Data)
    end.

%% A dirty dentry block's form, from the block the next checkpoint writes.
dirty_form(data, Block) -> Block;
dirty_form(dentry, Block) -> ok(erx_f2fs_codec:dentry_block(Block)).

data_addresses(Slots) ->
    lists:usort([Address || {_Nid, _Index, Address} <- Slots, real(Address)]).

block_bytes({_Nid, _Index, Address}, Data) when is_map_key(Address, Data) ->
    maps:get(Address, Data);
block_bytes(_Hole, _Data) ->
    hole.

%% The blocks from First up to End, none when End is not past First.
range(First, End) -> lists:seq(First, max(First, End) - 1).

%%% Directories

require_directory(#{i_mode := Mode}) ->
    require(Mode band ?ERX_F2FS_MODE_TYPE_MASK =:= ?ERX_F2FS_MODE_DIR, {file, type}).

%% The first entry Named finds in the buckets' blocks, read a level at a
%% time, or none.
first_named(_Named, _Volume, _Dir, [], _Blocks) ->
    none;
first_named(Named, Volume, Dir, [Bucket | Buckets], Blocks) ->
    case Named(dentries(Volume, Dir, Bucket, Blocks)) of
        none -> first_named(Named, Volume, Dir, Buckets, Blocks);
        Entry -> Entry
    end.

named(Entries, Name, Hash) ->
    case lists:search(fun(#{name := Named, hash_code := Code}) ->
                              Named =:= Name andalso Code =:= Hash
                      end, Entries) of
        {value, Entry} -> Entry;
        false -> none
    end.

%% The blocks of Hash's bucket at each level a lookup searches, in level
%% order, bucket/3's, for the levels below i_current_depth up to the first
%% whose bucket starts at or past the directory's end, since every later
%% level's starts later.
buckets(#{i_current_depth := Depth, i_dir_level := DirLevel} = Dir, Hash) ->
    End = dir_end(Dir),
    [range(First, min(First + Size, End))
     || {First, Size} <- lists:takewhile(fun({First, _Size}) -> First < End end,
                                         [bucket(Level, DirLevel, Hash) || Level <- range(0, Depth)])].

%% The block past a directory's last: its size in blocks, never past the
%% largest block a file addresses.
dir_end(#{i_size := Size} = Dir) -> min((Size + ?BLOCK_SIZE - 1) div ?BLOCK_SIZE, file_blocks_max(Dir)).

%% The entries from Position on: the inline ones, or those of the dentry
%% blocks at most ?READDIR_STEPS steps from the block holding Position
%% reach, each step a block that holds data or a run of empty slots.
entries_from(_Volume, #{inline_dentries := _} = Dir, Position, _Blocks) ->
    {from(Position, placed(ok(erx_f2fs_codec:inline_dentries(Dir)), 0)), done};
entries_from(Volume, Dir, Position, Blocks) ->
    {Found, Next} = dentry_blocks(Volume, Dir, Position div ?DENTRY_SLOTS, dir_end(Dir),
                                  ?READDIR_STEPS, Blocks, []),
    Forms = slot_blocks(Volume, [Slot || {_Block, Slot} <- Found], dentry, Blocks),
    Entries = [placed(Dentries, Block * ?DENTRY_SLOTS)
               || {{Block, _Slot}, Dentries} <- lists:zip(Found, Forms)],
    {from(Position, lists:append(Entries)), Next}.

%% The dentry blocks from Block, {Block, Slot} each, that Steps steps
%% reach before End, and the position the next readdir starts from, or done
%% at End. A step takes one block that holds data, or skips a run of empty
%% slots in one node, so every step moves past Block.
dentry_blocks(_Volume, _Dir, Block, End, _Steps, _Blocks, Found) when Block >= End ->
    {lists:reverse(Found), done};
dentry_blocks(_Volume, _Dir, Block, _End, 0, _Blocks, Found) ->
    {lists:reverse(Found), Block * ?DENTRY_SLOTS};
dentry_blocks(Volume, Dir, Block, End, Steps, Blocks, Found) ->
    case extent(Volume, Dir, Block, Blocks) of
        {data, Slot} ->
            dentry_blocks(Volume, Dir, Block + 1, End, Steps - 1, Blocks, [{Block, Slot} | Found]);
        {empty, Count} ->
            dentry_blocks(Volume, Dir, Block + Count, End, Steps - 1, Blocks, Found)
    end.

%% What file block Block of Inode holds: {data, Slot}, the slot of a valid block, or {empty, Count}, the
%% run of Count blocks from Block that one node leaves empty, all NULL_ADDR
%% or NEW_ADDR slots of its address array or of one direct node, or the
%% span under node id 0 and under the node ids 0 that follow it in the same
%% indirect node ([F 4], [F 53]); each of the inode's five node ids is a run
%% of its own. Count is at least 1.
extent(Volume, #{addresses := Addresses, footer := #{ino := Ino}}, Block, _Blocks)
  when Block < byte_size(Addresses) div 4 ->
    slots_extent(Volume, Ino, Block, words(Addresses, Block));
extent(Volume, #{addresses := Addresses, i_nid := Nids, footer := #{ino := Ino}}, Block, Blocks) ->
    %% dir_end/1 keeps Block within the blocks a file addresses.
    {Tree, Path} = place(Block - byte_size(Addresses) div 4),
    extent_under(Volume, Ino, lists:nth(Tree + 1, Nids), Path, Blocks);
extent(_Volume, _Inode, _Block, _Blocks) ->
    fail({file, inline}).

%% The extent at the end of Path below node Nid: a node id of 0 leaves the
%% rest of its span empty.
extent_under(_Volume, _Ino, 0, Path, _Blocks) ->
    {empty, rest(Path)};
extent_under(Volume, Ino, Nid, [{Offset, Index}], Blocks) ->
    Addresses = node(direct_node, Volume, Ino, Nid, Offset, Blocks),
    slots_extent(Volume, Nid, Index, words(Addresses, Index));
extent_under(Volume, Ino, Nid, [{Offset, Index} | Path], Blocks) ->
    case words(node(indirect_node, Volume, Ino, Nid, Offset, Blocks), Index) of
        [0 | Later] ->
            Absent = length(lists:takewhile(fun(Child) -> Child =:= 0 end, Later)),
            {empty, rest(Path) + Absent * span(length(Path))};
        [Child | _] ->
            extent_under(Volume, Ino, Child, Path, Blocks)
    end.

%% The extent at the head of Slots, node Nid's slots from its slot Index on:
%% its data block's slot, or the run of empty slots it starts. A slot whose
%% dentry block the state holds dirty holds data, whatever its address.
slots_extent(Volume, Nid, Index, [Address | _] = Slots) ->
    Dirty = maps:get(dirty_dentries, Volume, #{}),
    Empty = fun({I, Slot}) -> not real(Slot) andalso not is_map_key({Nid, I}, Dirty) end,
    case length(lists:takewhile(Empty, lists:enumerate(Index, Slots))) of
        0 -> {data, checked_slot(Volume, {Nid, Index, Address})};
        Count -> {empty, Count}
    end.

%% The blocks from a path's block to the end of the node the path starts
%% at: the rest of its own child's span, and the spans of the later children.
rest([{_Offset, Index}]) ->
    ?ERX_F2FS_ADDRS_PER_BLOCK - Index;
rest([{_Offset, Index} | Path]) ->
    rest(Path) + (?ERX_F2FS_NIDS_PER_BLOCK - 1 - Index) * span(length(Path)).

from(Position, Entries) -> [Entry || #{position := At} = Entry <- Entries, At >= Position].

%% The entries of Dir's blocks Range, a hole or a NEW_ADDR slot holding
%% none.
dentries(Volume, Dir, Range, Blocks) ->
    lists:append([placed(Dentries, Block * ?DENTRY_SLOTS)
                  || {Block, Dentries} <- lists:zip(Range, file_blocks(Volume, Dir, Range, dentry, Blocks)),
                     Dentries =/= hole]).

%% A dentry area's entries at their positions from Base, "." only at
%% position 0 and ".." only at 1, where the format puts them ([F 61]).
placed(#{entries := Entries}, Base) ->
    [begin
         Entry = maps:remove(slot, Dentry#{position => Base + Slot}),
         require(dot_placed(Entry), {dir, dot}),
         Entry
     end || #{slot := Slot} = Dentry <- Entries].

dot_placed(#{name := <<".">>, position := Position}) -> Position =:= 0;
dot_placed(#{name := <<"..">>, position := Position}) -> Position =:= 1;
dot_placed(#{}) -> true.

%%% Owners

%% Each of Slots that holds a real address names a block whose summary
%% entry names that slot, its node and its index there ([F 46]), or the
%% read fails: the durable view's entry, a committed data log's from the
%% pack and else the SSA block of the block's segment, every one the
%% slots' segments lack asked at once. A committed node log's segment
%% holds no data block, so its entries are empty and name no slot.
owned(#{superblock := Super} = Volume, Slots, Blocks) ->
    Held = case Volume of
               #{held := Unpublished} -> Unpublished;
               #{logs := Logs, data_summaries := Data} ->
                   held(Logs, Data, pad([[] || {Type, _, _, _} <- Logs, Type >= ?ERX_F2FS_LOG_HOT_NODE]))
           end,
    Real = [{Nid, Index, place_in_main(Super, Address)}
            || {Nid, Index, Address} <- Slots, real(Address)],
    Summaries = segment_summaries(Super, Held, lists:usort([S || {_, _, {S, _}} <- Real]), Blocks),
    lists:foreach(fun({Nid, Index, {Segno, Offset}}) ->
                          require(names(maps:get(Segno, Summaries), Offset, Nid, Index), {data, owner})
                  end, Real).

%% The summaries a durable view holds outside the SSA, by segment: its
%% committed logs', the data logs' from the pack and the node logs' as
%% Nodes gives them, each a tuple of a segment's entries, empty past the
%% blocks a log has written ([F 45]).
held(Logs, Data, Nodes) ->
    maps:from_list(lists:zip([Segno || {_, Segno, _, _} <- Logs], pad(Data) ++ Nodes)).

%% A main area address's segment and its offset there.
place_in_main(#{main_blkaddr := Main}, Address) ->
    {(Address - Main) div ?BLOCKS_PER_SEG, (Address - Main) rem ?BLOCKS_PER_SEG}.

%% The summaries of each of Segments, by segment: Held's tuple of entries,
%% the entries a volume holds outside the SSA, else its SSA block's bytes
%% ([F 45]), every SSA block asked at once.
segment_summaries(#{ssa_blkaddr := Ssa}, Held, Segments, Blocks) ->
    Unheld = [Segno || Segno <- Segments, not is_map_key(Segno, Held)],
    Read = fetch(Blocks, summary, [Ssa + Segno || Segno <- Unheld]),
    maps:merge(maps:with(Segments, Held), maps:from_list(lists:zip(Unheld, Read))).

%% Entry Offset of a segment's summaries, a held tuple's or read alone
%% from its SSA block.
summary_at(Entries, Offset) when is_tuple(Entries) -> element(Offset + 1, Entries);
summary_at(Block, Offset) -> ok(erx_f2fs_codec:summary_entry(Block, Offset)).

%% Whether entry Offset of a segment's summaries names slot Index of node
%% Nid; an empty entry's nid, 0, is no node's.
names(Summaries, Offset, Nid, Index) ->
    case summary_at(Summaries, Offset) of
        #{nid := Nid, ofs_in_node := Index} -> true;
        #{} -> false
    end.

%%% Blocks and the one failure path

run(Read) ->
    try
        {ok, Read()}
    catch
        throw:{?MODULE, need, Addresses} -> {need, Addresses};
        throw:{?MODULE, nids} -> nids;
        throw:{?MODULE, failure, Failure} -> {error, Failure}
    end.

%% The forms of kind Kind of the blocks at Addresses, in order, or a need
%% of every one the cache lacks; a form its decoder refused fails the step
%% with the decoder's failure.
fetch(Blocks, Kind, Addresses) ->
    Forms = [erx_blk_cache:form(Blocks, Address, Kind) || Address <- Addresses],
    case [{Address, Kind} || {Address, miss} <- lists:zip(Addresses, Forms)] of
        [] -> [ok(Form) || Form <- Forms];
        Missing -> throw({?MODULE, need, lists:usort(Missing)})
    end.

%% A result's value; a need or failure goes on to the enclosing run.
ok({ok, Value}) -> Value;
ok({need, Addresses}) -> throw({?MODULE, need, Addresses});
ok({error, Failure}) -> fail(Failure).

require(true, _Failure) -> ok;
require(false, Failure) -> fail(Failure).

-spec fail(failure()) -> no_return().
fail(Failure) -> throw({?MODULE, failure, Failure}).

%%% The volume state

-doc """
State Ino of node Nid's footer and one body: an inode's map, a direct
node's address array or an indirect node's nids ([F 43], [F 53]).
""".
-type node_value() :: {inode, erx_f2fs_codec:inode()} |
                      {direct | indirect, [non_neg_integer()], erx_f2fs_codec:footer()}.

-doc """
A read-write volume's state (docs/design-f2fs.md, "The volume state"):
the tables as they stand, the six logs, the free sections, the
unpublished summaries, the epoch's dirty nodes and dentry blocks and the
counters. Only this module builds or changes it.
""".
-opaque state() :: #state{}.

-doc """
What the next checkpoint writes, from State: the tables, the six logs'
next blocks by type, the SIT segments and NAT entries changed or kept
in a journal since the checkpoint, the unpublished summaries, the dirty
nodes and dentry blocks, the counters and the orphans.
""".
-type epoch() :: #{volume := volume(), logs := [non_neg_integer()],
                   sit_segments := [non_neg_integer()],
                   nat := [{non_neg_integer(), erx_f2fs_codec:nat_entry()}],
                   summaries := [{non_neg_integer(), [erx_f2fs_codec:summary()]}],
                   nodes := [{non_neg_integer(), node_value()}],
                   dentries := [{{non_neg_integer(), non_neg_integer()},
                                 erx_f2fs_codec:dentries()}],
                   counts := #{atom() => non_neg_integer()},
                   orphans := [non_neg_integer()]}.

-doc """
The state of a read-write mount of Mounted, erx_f2fs_mount's answer,
taken from the durable view's blocks: every block live at the
checkpoint and every block of the walk's footprint (docs/design-f2fs.md,
"Read-write mounts: the mount checkpoint"). A section is free when it
holds none of them and no log of the checkpoint holds it. Each log
resumes at the block after the last of them in its section, over all its
segments, and takes the lowest free section instead when no block is
left there, when it is an SSR log, when another log shares its section,
or when the block it would resume at lies in another segment of its
section that holds a live block, whose summary only its SSA block holds.
A log that resumes in a segment of another type, which the mount allows
only of an empty one, enters it, so the SIT gives it the log's type.
The committed logs' summaries are their pack's, or for node logs without
them rebuilt from the footers of their segments' valid blocks ([F 31]);
the entries of invalid blocks are read by no one and are left empty.
""".
-spec state(erx_f2fs_mount:mounted(), blocks()) -> result(state()).
state(#{mode := {read_only, _}}, _Blocks) ->
    {error, {mode, read_only}};
state(#{superblock := #{main_blkaddr := Main, segs_per_sec := S},
        checkpoint := Header, sit := Sit, logs := Committed,
        footprint := Footprint, sit_journal := Journal, orphans := Orphans,
        data_summaries := Data, node_summaries := Node} = Mounted, Blocks) ->
    run(fun() ->
                Volume = maps:with([superblock, checkpoint, sit, nat, pack], Mounted),
                Sections = tuple_size(Sit) div S,
                Footed = lists:usort([(A - Main) div ?BLOCKS_PER_SEG div S || A <- Footprint]),
                LogSections = [Segno div S || {_, Segno, _, _} <- Committed],
                Held = lists:usort([Sec || Sec <- lists:seq(0, Sections - 1),
                                           not empty_section(Sit, S, Sec)] ++ Footed ++ LogSections),
                Free = ordsets:subtract(lists:seq(0, Sections - 1), Held),
                Summaries = held(Committed, Data, node_summaries(Volume, Committed, Node, Blocks)),
                State0 = #state{volume = Volume, logs = #{}, free = Free, summaries = Summaries,
                                sit_dirty = lists:usort([Segno || #{segno := Segno} <- Journal]),
                                nodes = #{}, dentries = #{}, orphans = Orphans, allocated = 0,
                                counts = maps:with([valid_block_count, valid_node_count,
                                                    valid_inode_count], Header)},
                lists:foldl(fun(Log, State) -> resume(State, Log, Footprint, LogSections) end,
                            State0, Committed)
        end).

%% The committed node logs' summaries: the pack's, or each valid block's
%% footer's nid ([F 31], [F 46]).
node_summaries(_Volume, _Logs, Node, _Blocks) when Node =/= none -> pad(Node);
node_summaries(#{superblock := #{main_blkaddr := Main}, sit := Sit}, Logs, none, Blocks) ->
    [begin
         #{valid_map := Map} = element(Segno + 1, Sit),
         Valid = [I || {I, 1} <- lists:enumerate(0, [B || <<B:1>> <= Map])],
         Footers = maps:from_list(
                     [{I, ok(erx_f2fs_codec:node_footer(Block))}
                      || {I, Block} <- lists:zip(Valid, fetch(Blocks, data, [Main + Segno * ?BLOCKS_PER_SEG + I
                                                                       || I <- Valid]))]),
         list_to_tuple([case Footers of
                            #{I := #{nid := Nid}} -> #{nid => Nid, version => 0, ofs_in_node => 0};
                            #{} -> ?NO_SUMMARY
                        end || I <- lists:seq(0, ?BLOCKS_PER_SEG - 1)])
     end || {Type, Segno, _, _} <- Logs, Type >= ?ERX_F2FS_LOG_HOT_NODE].

pad(Lists) ->
    [list_to_tuple(Entries ++ lists:duplicate(?BLOCKS_PER_SEG - length(Entries), ?NO_SUMMARY))
     || Entries <- Lists].

empty_section(Sit, S, Sec) ->
    lists:all(fun(Segno) -> maps:get(valid_blocks, element(Segno + 1, Sit)) =:= 0 end,
              lists:seq(Sec * S, Sec * S + S - 1)).

%% A log's next block at mount, from the last durable block in its section.
resume(#state{volume = #{superblock := #{main_blkaddr := Main, segs_per_sec := S}, sit := Sit}} = State,
       {Type, Segno, Offset, Alloc}, Footprint, LogSections) ->
    Sec = Segno div S,
    First = Main + Sec * S * ?BLOCKS_PER_SEG,
    Live = [First + K * ?BLOCKS_PER_SEG + I
            || K <- lists:seq(0, S - 1),
               #{valid_map := Map} <- [element(Sec * S + K + 1, Sit)],
               {I, 1} <- lists:enumerate(0, [B || <<B:1>> <= Map])],
    InSection = [A || A <- Footprint, A >= First, A < First + S * ?BLOCKS_PER_SEG],
    Next = lists:max([Main + Segno * ?BLOCKS_PER_SEG + Offset | [A + 1 || A <- Live ++ InSection]]),
    NextSegno = (Next - Main) div ?BLOCKS_PER_SEG,
    Shared = length([L || L <- LogSections, L =:= Sec]) > 1,
    Stranded = NextSegno =/= Segno andalso Next < First + S * ?BLOCKS_PER_SEG andalso
        maps:get(valid_blocks, element(NextSegno + 1, Sit)) > 0,
    case Alloc =:= ?ERX_F2FS_ALLOC_SSR orelse Shared orelse Stranded orelse
        Next =:= First + S * ?BLOCKS_PER_SEG of
        true -> take_section(State, Type);
        false ->
            case element(NextSegno + 1, Sit) of
                #{type := Type} when NextSegno =:= Segno -> put_log(State, Type, Next);
                %% Empty: the mount refuses a log's own segment that holds a
                %% valid block of another type (own_type/2, exact type), and a
                %% later segment holding one took the Stranded branch above.
                #{} -> enter(put_log(State, Type, Next), Type, NextSegno)
            end
    end.

put_log(#state{logs = Logs} = State, Type, Next) -> State#state{logs = Logs#{Type => Next}}.

%% The log takes the lowest free section and enters its first segment.
take_section(#state{free = []}, _Type) ->
    fail({space, no_free_section});
take_section(#state{free = [Sec | Free],
                    volume = #{superblock := #{main_blkaddr := Main, segs_per_sec := S}}} = State,
             Type) ->
    enter(put_log(State#state{free = Free}, Type, Main + Sec * S * ?BLOCKS_PER_SEG), Type, Sec * S).

%% A log enters Segno, a segment with no live block: the SIT gives it the
%% log's type and its summary starts empty.
enter(#state{volume = #{sit := Sit} = Volume, sit_dirty = Dirty, summaries = Summaries} = State,
      Type, Segno) ->
    Entry = element(Segno + 1, Sit),
    State#state{volume = Volume#{sit := setelement(Segno + 1, Sit, Entry#{type := Type})},
                sit_dirty = ordsets:add_element(Segno, Dirty),
                summaries = Summaries#{Segno => erlang:make_tuple(?BLOCKS_PER_SEG, ?NO_SUMMARY)}}.

-doc """
The next N blocks of log Type (docs/design-f2fs.md, "Allocation"), in
order, and the state with the log past them: within its section, then
the lowest free section, or enospc, the state unchanged.
""".
-spec allocate(state(), 0..5, non_neg_integer()) ->
          {ok, [non_neg_integer()], state()} | {error, enospc}.
allocate(State, Type, N) ->
    try
        {Addresses, Next} = lists:mapfoldl(fun(_, S) -> advance(S, Type) end, State, lists:seq(1, N)),
        {ok, Addresses, Next#state{allocated = Next#state.allocated + N}}
    catch
        throw:{?MODULE, failure, {space, no_free_section}} -> {error, enospc}
    end.

advance(#state{logs = Logs, volume = #{superblock := #{main_blkaddr := Main,
                                                        segs_per_sec := S}}} = State, Type) ->
    #{Type := Address} = Logs,
    Next = Address + 1,
    State1 = put_log(State, Type, Next),
    {Address, case (Next - Main) rem (S * ?BLOCKS_PER_SEG) of
                  0 -> take_section(State1, Type);
                  At when At rem ?BLOCKS_PER_SEG =:= 0 -> enter(State1, Type, (Next - Main) div ?BLOCKS_PER_SEG);
                  _ -> State1
              end}.

-doc "The next block of each log, by type.".
-spec logs(state()) -> [non_neg_integer()].
logs(#state{logs = Logs}) -> [maps:get(Type, Logs) || Type <- lists:seq(0, ?ERX_F2FS_SIT_TYPES - 1)].

-doc "The free sections, in order.".
-spec free_sections(state()) -> [non_neg_integer()].
free_sections(#state{free = Free}) -> Free.

%%% What the cleaner reads (docs/design-f2fs.md, "The cleaner")

-doc """
The closed sections, neither free nor any log's, in order, each
{Section, Valid}, Valid the valid blocks of its segments.
""".
-spec closed(state()) -> [{non_neg_integer(), non_neg_integer()}].
closed(#state{volume = #{superblock := #{main_blkaddr := Main, segs_per_sec := S}, sit := Sit},
              free = Free} = State) ->
    Open = maps:from_keys(Free ++ [(A - Main) div ?BLOCKS_PER_SEG div S || A <- logs(State)], open),
    [{Sec, lists:sum([maps:get(valid_blocks, element(Segno + 1, Sit))
                      || Segno <- lists:seq(Sec * S, Sec * S + S - 1)])}
     || Sec <- lists:seq(0, tuple_size(Sit) div S - 1), not is_map_key(Sec, Open)].

-doc """
Main segment Segno's type and its valid blocks, in order, each {Address,
Summary}: the summary entry State holds for the segment, else its SSA
block's ([F 45]), read only when the segment holds a valid block.
""".
-spec segment(state(), non_neg_integer(), blocks()) ->
          result({0..5, [{non_neg_integer(), erx_f2fs_codec:summary()}]}).
segment(#state{volume = #{superblock := #{main_blkaddr := Main} = Super, sit := Sit},
               summaries = Held}, Segno, Blocks) ->
    run(fun() ->
                #{type := Type, valid_map := Map} = element(Segno + 1, Sit),
                case [I || {I, 1} <- lists:enumerate(0, [B || <<B:1>> <= Map])] of
                    [] ->
                        {Type, []};
                    Valid ->
                        #{Segno := Entries} = segment_summaries(Super, Held, [Segno], Blocks),
                        {Type, [{Main + Segno * ?BLOCKS_PER_SEG + I, summary_at(Entries, I)} || I <- Valid]}
                end
        end).

-doc """
Node Nid as State holds it: free when its NAT entry places no node, else
the address the entry places it at, whether it is dirty, and its value,
the dirty one or its block's, read through the one lookup and decoded as
the kind of node its footer's offset names in its file's tree ([F 53]).
""".
-spec held_node(state(), non_neg_integer(), blocks()) ->
          result(free | #{address := non_neg_integer(), dirty := boolean(), value := node_value()}).
held_node(#state{nodes = Nodes} = State, Nid, Blocks) ->
    run(fun() ->
                #{block_addr := Address, ino := Ino} = nat_entry(State, Nid, Blocks),
                case Nodes of
                    #{Nid := Value} ->
                        #{address => Address, dirty => true, value => Value};
                    #{} when Address =:= ?ERX_F2FS_NULL_ADDR ->
                        free;
                    #{} ->
                        Form = node_form(view(State), Nid, Ino, Blocks),
                        #{address => Address, dirty => false, value => medium_node(Nid, Ino, Form)}
                end
        end).

-doc """
The address slot Index of a node's value holds, an inode's address array
or a direct node's, the slots set_slot/5 sets; none for any other slot.
""".
-spec value_slot(node_value(), non_neg_integer()) -> non_neg_integer() | none.
value_slot({inode, #{addresses := Addresses}}, Index) when Index < byte_size(Addresses) div 4 ->
    erx_f2fs_codec:node_word(Addresses, Index);
value_slot({direct, Addresses, _Footer}, Index) when Index < length(Addresses) ->
    lists:nth(Index + 1, Addresses);
value_slot(_Value, _Index) ->
    none.

%% A node's value from its form, of the kind its footer's offset names;
%% an inode only at its own nid, so no other nid is read as one.
medium_node(Nid, Ino, Form) ->
    #{flag := Flag} = Footer = form_footer(Form),
    Offset = Flag bsr ?ERX_F2FS_NODE_MARK_BITS,
    As = fun(Structure) -> ok(erx_f2fs_codec:node_as(Form, Structure, Nid, Ino, Offset)) end,
    case offset_kind(Offset) of
        inode when Nid =:= Ino -> {inode, As(inode)};
        inode -> fail({node, offset});
        direct -> {direct, words(As(direct_node), 0), Footer};
        indirect -> {indirect, words(As(indirect_node), 0), Footer};
        none -> fail({node, offset})
    end.

%% The kind of node at node offset Offset of a file's tree ([F 53]): the
%% inode at 0, then each tree in turn, as place/1 numbers them, a direct
%% node a tree of depth 1 and a deeper tree's first node an indirect one,
%% its children's trees after it; none past the double indirect tree.
offset_kind(0) -> inode;
offset_kind(Offset) -> offset_kind(Offset, ?TREE_DEPTHS, 1).

offset_kind(_Offset, [], _First) ->
    none;
offset_kind(Offset, [Depth | Depths], First) ->
    case tree_nodes(Depth) of
        Nodes when Offset < First + Nodes -> in_tree(Offset - First, Depth);
        Nodes -> offset_kind(Offset, Depths, First + Nodes)
    end.

in_tree(0, 1) -> direct;
in_tree(0, _Depth) -> indirect;
in_tree(At, Depth) -> in_tree((At - 1) rem tree_nodes(Depth - 1), Depth - 1).

-doc "The victim in progress, the section the cleaner is emptying, or none.".
-spec victim(state()) -> non_neg_integer() | none.
victim(#state{victim = Victim}) -> Victim.

-doc "State with Section the victim in progress.".
-spec put_victim(state(), non_neg_integer()) -> state().
put_victim(State, Section) -> State#state{victim = Section}.

-doc "The set of sections the cleaner passes over.".
-spec passed(state()) -> gb_sets:set(non_neg_integer()).
passed(#state{passed = Passed}) -> Passed.

-doc """
State with Section passed over by the cleaner, as a cleaning step over it
failed, and no longer the victim in progress.
""".
-spec pass_over(state(), non_neg_integer()) -> state().
pass_over(#state{victim = Victim, passed = Passed} = State, Section) ->
    State#state{victim = case Victim of
                             Section -> none;
                             _ -> Victim
                         end,
                passed = gb_sets:add_element(Section, Passed)}.

-doc """
The epoch's charge (docs/design-f2fs.md, "The room rule"): the blocks the
next checkpoint writes into the logs, its dirty nodes and dentry blocks.
The volume writes no fsync records, so the charge has no record's part.
""".
-spec charge(state()) -> #{nodes := non_neg_integer(), dentry_blocks := non_neg_integer()}.
charge(#state{nodes = Nodes, dentries = Dentries}) ->
    #{nodes => map_size(Nodes), dentry_blocks => map_size(Dentries)}.

-doc """
The blocks the epoch's charge stays within, one segment's, the least a
section holds, so no log a checkpoint writes takes more than one free
section for them; the walk's bound too (docs/design-f2fs.md, "The walk").
""".
-spec charge_bound() -> pos_integer().
charge_bound() -> ?BLOCKS_PER_SEG.

-doc """
Whether the room rule admits State, the state a step of Kind leaves
(docs/design-f2fs.md, "The room rule"): its charge within charge_bound/0,
and at least erx_f2fs_plan:need/1 free sections, ?CLEANING_SECTIONS more
for any step but a cleaning step. Every step that changes the volume is a
step, an unlink and the freeing of an orphan or a truncate included.
""".
-spec room(state(), step | cleaning) -> boolean().
room(#state{free = Free} = State, Kind) ->
    #{nodes := Nodes, dentry_blocks := Dentries} = charge(State),
    Nodes + Dentries =< charge_bound() andalso
        length(Free) >= erx_f2fs_plan:need(State) + margin(Kind).

margin(step) -> ?CLEANING_SECTIONS;
margin(cleaning) -> 0.

-doc """
State's free sections less those a read-write mount takes after a cut
that left Chain blocks of log Type written from its next block on, each naming the block
after it, as a checkpoint's nodes do (docs/design-f2fs.md, "The room
rule"): the blocks lie where the allocator places them, the walk reads
them and the block after them, and the mount's position rule (state/2)
moves the log past all of them, to a free section when they reach its
section's end. The mount walks from the committed checkpoint's position,
which is the log's next block while nothing but a checkpoint writes into
the log, as for the warm node log with no fsync records; and its free
set holds State's, so only the difference is the mount's. {error,
enospc} when no free section is left for them.
""".
-spec cut_free(state(), 0..5, non_neg_integer()) -> {ok, non_neg_integer()} | {error, enospc}.
cut_free(#state{logs = Logs, volume = #{superblock := #{main_blkaddr := Main, segs_per_sec := S}}} = State,
         Type, Chain) ->
    #{Type := Next} = Logs,
    Log = {Type, (Next - Main) div ?BLOCKS_PER_SEG, (Next - Main) rem ?BLOCKS_PER_SEG, ?ERX_F2FS_ALLOC_LFS},
    LogSections = [(A - Main) div ?BLOCKS_PER_SEG div S || A <- logs(State)],
    case allocate(State, Type, Chain) of
        {ok, Written, #state{logs = #{Type := End}} = Placed} ->
            case run(fun() -> resume(Placed, Log, Written ++ [End], LogSections) end) of
                {ok, #state{free = Free}} -> {ok, length(Free)};
                {error, {space, no_free_section}} -> {error, enospc}
            end;
        {error, enospc} ->
            {error, enospc}
    end.

-doc """
Whether State holds a change for the next checkpoint: a dirty node or
dentry block, or a NAT entry the epoch changed, as a freed node's.
""".
-spec changed(state()) -> boolean().
changed(#state{nodes = Nodes, dentries = Dentries, volume = #{nat := Nat}}) ->
    map_size(Nodes) + map_size(Dentries) + map_size(Nat) > 0.

-doc """
State with node Nid's value Value dirty, to be written by the next
checkpoint, and its file altered when Value changes the file's contents
from the node's dirty value.
""".
-spec put_node(state(), non_neg_integer(), node_value()) -> state().
put_node(#state{nodes = Nodes, altered = Altered} = State, Nid, Value) ->
    State#state{nodes = Nodes#{Nid => Value},
                altered = case alters(maps:find(Nid, Nodes), Value) of
                              true -> ordsets:add_element(node_ino(Value), Altered);
                              false -> Altered
                          end}.

%% Whether a node's value New changes its file's contents from Old, the
%% node's dirty value: an inode's size, addresses, node tree or inline
%% area, or any of a direct or indirect node, which holds only a file's
%% addresses. A node with no dirty value is read from the medium or made
%% here, and that alters no file: what alters it is the put that follows.
alters({ok, {inode, Old}}, {inode, New}) -> contents(Old) =/= contents(New);
alters({ok, Old}, New) -> Old =/= New;
alters(error, _New) -> false.

contents(Inode) -> maps:with([i_size, addresses, i_nid, inline_data, inline_dentries], Inode).

-doc """
State with the dentry block of slot Index of dirty node Owner dirty,
holding Dentries, and Owner's directory altered unless the block held
them already; the next checkpoint writes it to the warm data log.
""".
-spec put_dentries(state(), {non_neg_integer(), non_neg_integer()}, erx_f2fs_codec:dentries()) ->
          state().
put_dentries(#state{nodes = Nodes, dentries = Dentries, altered = Altered} = State, {Owner, _} = Slot, Value) ->
    State#state{dentries = Dentries#{Slot => Value},
                altered = case Dentries of
                              #{Slot := Value} -> Altered;
                              #{} -> ordsets:add_element(node_ino(maps:get(Owner, Nodes)), Altered)
                          end}.

%% Fun's {Answer, State} run as one step: {Answer, Altered, State}, Altered
%% the files whose data, size or entries the step changed.
step(State, Fun) ->
    {Answer, #state{altered = Altered} = Stepped} = Fun(State#state{altered = []}),
    {Answer, Altered, Stepped#state{altered = []}}.

-doc """
State with slot Index of dirty node Owner, an inode's address array or a
direct node, holding Address (docs/design-f2fs.md, "Allocation"): the
old address's valid bit cleared when its block's summary names the slot,
the new one's set with its summary entry, the owning inode's i_blocks
moved by the slots' weights, a real address or NEW_ADDR one and
NULL_ADDR none, and valid_block_count by the same less an old block the
summary does not confirm, which stays its owner's ([F 46]).
""".
-spec set_slot(state(), non_neg_integer(), non_neg_integer(), non_neg_integer(), blocks()) ->
          result(state()).
set_slot(#state{nodes = Nodes} = State, Owner, Index, Address, Blocks) ->
    run(fun() ->
                {Ino, Old, Node} = case maps:get(Owner, Nodes) of
                                       {inode, #{addresses := As} = I} ->
                                           {Owner, erx_f2fs_codec:node_word(As, Index),
                                            {inode, I#{addresses := replace_word(As, Index, Address)}}};
                                       {direct, As, #{ino := I} = Footer} ->
                                           {I, lists:nth(Index + 1, As),
                                            {direct, replace(As, Index, Address), Footer}}
                                   end,
                #{version := Version} = epoch_nat_entry(State, Owner, Blocks),
                Summary = #{nid => Owner, version => Version, ofs_in_node => Index},
                %% The old address the slot gives up: a block its summary does
                %% not confirm stays its owner's, so the slot clears nothing.
                Cleared = case not real(Old) orelse confirms(State, Old, Owner, Index, Blocks) of
                              true -> Old;
                              false -> ?ERX_F2FS_NULL_ADDR
                          end,
                State1 = mark(unmark(put_node(State, Owner, Node), Cleared), Address, Summary),
                count(State1, Ino, weight(Address) - weight(Old),
                      [{valid_block_count, weight(Address) - weight(Cleared)}])
        end).

-doc """
State with node Nid of inode Ino at Address (docs/design-f2fs.md,
"Allocation"): its NAT entry, a summary entry for a real address, and
every count a node block is in. A node that comes into being, its entry
NULL_ADDR before, adds one to valid_node_count, valid_block_count and
its inode's i_blocks, and an inode one to valid_inode_count; a freed
node, Address NULL_ADDR, takes away exactly that, bumps its entry's
version ([F 33]) and leaves its nid pending, out of the free nid pool
until the next commit ([R 25]); a node that moves changes no count. The inode whose
i_blocks changes must be dirty.
""".
-spec set_node(state(), non_neg_integer(), non_neg_integer(), non_neg_integer(), blocks()) ->
          result(state()).
set_node(State, Nid, Ino, Address, Blocks) ->
    run(fun() ->
                #{block_addr := Old, version := Version} = Entry = epoch_nat_entry(State, Nid, Blocks),
                Delta = weight(Address) - weight(Old),
                {Bumped, Pending} = case Delta of
                                        -1 -> {(Version + 1) band 16#ff, gb_sets:add(Nid, State#state.pending)};
                                        _ -> {Version, State#state.pending}
                                    end,
                #state{volume = #{nat := Nat} = Volume} = State1 =
                    mark(unmark(State, Old), Address, #{nid => Nid, version => 0, ofs_in_node => 0}),
                State2 = State1#state{pending = Pending,
                                      volume = Volume#{nat := Nat#{Nid => Entry#{block_addr := Address,
                                                                                 ino := Ino,
                                                                                 version := Bumped}}}},
                Counts = [{valid_node_count, Delta}, {valid_block_count, Delta}] ++
                    [{valid_inode_count, Delta} || Nid =:= Ino],
                case Delta of
                    -1 when Nid =:= Ino -> count(forget(State2, Nid), none, Delta, Counts);
                    -1 -> count(forget(State2, Nid), Ino, Delta, Counts);
                    _ -> count(State2, Ino, Delta, Counts)
                end
        end).

%% Whether Old, the real address slot Index of node Owner held, is a valid
%% block of a data log's segment whose summary names that slot: the
%% state's for a segment it holds, else its SSA block's. Any other address
%% is no block the slot owns.
confirms(#state{volume = #{superblock := Super} = Volume, summaries = Held}, Old, Owner, Index,
         Blocks) ->
    block_kind(Volume, Old) =:= data andalso
        begin
            {Segno, Offset} = place_in_main(Super, Old),
            #{Segno := Entries} = segment_summaries(Super, Held, [Segno], Blocks),
            names(Entries, Offset, Owner, Index)
        end.

%% A freed node is no longer dirty, nor any dentry block in its slots, so
%% no checkpoint writes it back.
forget(#state{nodes = Nodes, dentries = Dentries} = State, Nid) ->
    State#state{nodes = maps:remove(Nid, Nodes),
                dentries = maps:filter(fun({Owner, _}, _) -> Owner =/= Nid end, Dentries)}.

%% The NAT entry of Nid, a node the writer's epoch holds, each of which a
%% read checked or the free nids gave: past the NAT it breaks a rule of
%% the writer, {nat, epoch_nid}, not of the medium.
epoch_nat_entry(#state{volume = #{superblock := Super}} = State, Nid, Blocks) ->
    require(Nid < erx_f2fs_codec:nat_capacity(Super), {nat, epoch_nid}),
    nat_entry(State, Nid, Blocks).

%% A node's NAT entry as it stands: the epoch's or the journal's, else its
%% block's in the selected copy.
nat_entry(#state{volume = #{superblock := Super, checkpoint := Header, nat := Nat}}, Nid, Blocks) ->
    require(Nid < erx_f2fs_codec:nat_capacity(Super), {nat, nid}),
    case Nat of
        #{Nid := Entry} ->
            Entry;
        #{} ->
            PerBlock = ?ERX_F2FS_NAT_ENTRIES_PER_BLOCK,
            [Block] = fetch(Blocks, nat, [erx_f2fs_codec:current_block(nat, Super, Header, Nid div PerBlock)]),
            ok(erx_f2fs_codec:nat_entry(Block, Nid rem PerBlock))
    end.

weight(?ERX_F2FS_NULL_ADDR) -> 0;
weight(_) -> 1.

real(Address) -> Address =/= ?ERX_F2FS_NULL_ADDR andalso Address =/= ?ERX_F2FS_NEW_ADDR.

%% The valid bit of a real address, cleared or set; a block has one owner,
%% so a bit is never set twice or cleared when clear.
unmark(State, Address) ->
    case real(Address) of
        true -> valid_bit(State, Address, 0, none);
        false -> State
    end.

mark(State, Address, Summary) ->
    case real(Address) of
        true -> valid_bit(State, Address, 1, Summary);
        false -> State
    end.

valid_bit(#state{volume = #{superblock := #{main_blkaddr := Main} = Super, sit := Sit} = Volume,
                 sit_dirty = Dirty, summaries = Summaries} = State, Address, Bit, Summary) ->
    require(Address >= Main andalso Address < erx_f2fs_codec:main_end(Super), {sit, block_addr}),
    Segno = (Address - Main) div ?BLOCKS_PER_SEG,
    Offset = (Address - Main) rem ?BLOCKS_PER_SEG,
    #{valid_map := Map, valid_blocks := Count} = Entry = element(Segno + 1, Sit),
    <<Before:Offset/bitstring, Was:1, After/bitstring>> = Map,
    require(Was =:= 1 - Bit, {sit, valid_bit}),
    Sit1 = setelement(Segno + 1, Sit, Entry#{valid_map := <<Before/bitstring, Bit:1, After/bitstring>>,
                                             valid_blocks := Count + 2 * Bit - 1}),
    Summaries1 = case Summary of
                     none -> Summaries;
                     #{} ->
                         require(is_map_key(Segno, Summaries), {sit, summary}),
                         maps:update_with(Segno, fun(T) -> setelement(Offset + 1, T, Summary) end,
                                          Summaries)
                 end,
    State#state{volume = Volume#{sit := Sit1}, sit_dirty = ordsets:add_element(Segno, Dirty),
                summaries = Summaries1}.

%% The counters by Deltas, and Ino's i_blocks by Delta, unless Ino is none.
%% A live inode's i_blocks counts at least its own block, which only its
%% freeing takes away, with Ino none, so a change that would leave it below
%% one meets a crafted inode that understates what it holds, and fails its
%% check as the decoder's would.
count(#state{counts = Counts} = State, Ino, Delta, Deltas) ->
    Counts1 = lists:foldl(fun({Name, D}, C) -> maps:update_with(Name, fun(V) -> V + D end, C) end,
                          Counts, Deltas),
    State1 = State#state{counts = Counts1},
    case Ino =:= none orelse Delta =:= 0 of
        true -> State1;
        false ->
            {inode, #{i_blocks := IBlocks} = Inode} = maps:get(Ino, State1#state.nodes),
            require(IBlocks + Delta >= 1, {inode, blocks}),
            put_node(State1, Ino, {inode, Inode#{i_blocks := IBlocks + Delta}})
    end.

replace(List, Index, Value) ->
    {Before, [_ | After]} = lists:split(Index, List),
    Before ++ [Value | After].

-doc """
The volume as State holds it, for reads (docs/design-f2fs.md, "Inodes"):
its tables, its dirty nodes and dentry blocks, its summaries, which a
read takes for a segment they hold over the pack's and the SSA's, and its
counts, which statfs reads in place of the last checkpoint's.
""".
-spec view(state()) -> volume().
view(#state{volume = Volume, nodes = Nodes, summaries = Summaries, dentries = Dentries,
            counts = Counts}) ->
    Volume#{dirty => Nodes, dirty_dentries => Dentries, held => Summaries, counts => Counts}.

-doc """
The volume as a frozen volume's State holds it, its epoch clean once the
freezing checkpoint committed (docs/design-f2fs.md, "Freezing"): view/1's
volume without the dirty nodes, a read-only one to erx_f2fs_request, which
answers every mutation on it erofs.
""".
-spec frozen_view(state()) -> volume().
frozen_view(#state{nodes = Nodes, dentries = Dentries} = State) when Nodes =:= #{}, Dentries =:= #{} ->
    maps:remove(dirty, view(State)).

-doc """
The block a node's value is written as: its footer and its body, an
inode's under Super's rules ([F 41], [F 43], [F 53]).
""".
-spec encode_node(erx_f2fs_codec:superblock(), node_value()) -> binary().
encode_node(Super, {inode, Inode}) -> erx_f2fs_codec:encode_inode(Super, Inode);
encode_node(_Super, {direct, Addresses, Footer}) -> erx_f2fs_codec:encode_direct_node(Addresses, Footer);
encode_node(_Super, {indirect, Nids, Footer}) -> erx_f2fs_codec:encode_indirect_node(Nids, Footer).

node_ino({inode, #{footer := #{ino := Ino}}}) -> Ino;
node_ino({_Kind, _Body, #{ino := Ino}}) -> Ino.

-doc """
State with file blocks Placed of regular file Ino, each {Block, Address}
a block written at Address of the warm data log, set in its slot
(docs/design-f2fs.md, "Operations"): the node holding the slot made
dirty, from the medium when it was clean, then set_slot/5; and the
inode's size raised to at least Size and its mtime and ctime Time, in
nanoseconds; or, for {setattr, Changes}, the inode given Changes at Time as
change/4's setattr gives them, as a truncate's rewrite of the block
holding its new size sets that size with the setattr's other attributes,
so the move that publishes the size publishes them too. A slot no node holds gets the nodes on
its path made; a block past the largest a file addresses fails {file,
unmapped}, which the step that claimed the blocks refused first. A
write that would take valid_block_count past the space the volume offers
fails {space, full} (docs/design-f2fs.md, "The space a volume offers").
An inline file converts to blocks in the write ("Directories"): Placed
holds its block 0, which carries its bytes below the size, else the write
fails {file, inline}. It answers {Altered, State1}, Altered the files whose
data or size it changed: Ino, unless it placed no block and left the size.
""".
-spec write(state(), non_neg_integer(), [{non_neg_integer(), non_neg_integer()}],
            non_neg_integer() | {setattr, setattr_changes()}, non_neg_integer(), blocks()) ->
          stepped({[non_neg_integer()], state()}).
write(State, Ino, Placed, Size, Time, Blocks) ->
    run(fun() ->
                {set, Altered, Written} =
                    step(State, fun(S) -> {set, written(S, Ino, Placed, Size, Time, Blocks)} end),
                {Altered, Written}
        end).

%% State with write/6's blocks set and Ino's size and times.
written(State0, Ino, Placed, Size, Time, Blocks) ->
    Dirty = dirty_inode(State0, Ino, Blocks),
    Addressed = case inode_of(Dirty, Ino) of
                    #{inline_data := _} = Inline ->
                        require(lists:keymember(0, 1, Placed), {file, inline}),
                        addressed(Dirty, Ino, Inline);
                    #{} ->
                        Dirty
                end,
    State = lists:foldl(fun({Block, Address}, S) -> place_block(S, Ino, Block, Address, Blocks) end,
                        Addressed, Placed),
    {inode, #{i_size := Old} = Inode} = maps:get(Ino, State#state.nodes),
    Stamp = {Time div 1000000000, Time rem 1000000000},
    Written = case Size of
                  {setattr, Changes} -> attributed(Inode, Changes, Stamp);
                  _ -> stamped(Inode#{i_size := max(Old, Size)}, [mtime, ctime], Stamp)
              end,
    within_space(State0, put_node(State, Ino, {inode, Written})).

%% State, unless it raises valid_block_count from Before's past the space
%% the volume offers; a volume already past it may still rewrite its blocks.
within_space(#state{counts = #{valid_block_count := Before}},
             #state{volume = Volume, counts = #{valid_block_count := After}} = State) ->
    case After > max(Before, erx_f2fs_mount:offered(Volume)) of
        true -> fail({space, full});
        false -> State
    end.

%% State with inode Ino dirty, from the medium when it was clean.
dirty_inode(#state{nodes = Nodes} = State, Ino, _Blocks) when is_map_key(Ino, Nodes) ->
    State;
dirty_inode(State, Ino, Blocks) ->
    Inode = ok(erx_f2fs_codec:node_as(node_form(view(State), Ino, Ino, Blocks), inode, Ino, Ino, 0)),
    put_node(State, Ino, {inode, Inode}).

%% File block Block of dirty inode Ino set to Address, through the slot
%% held_slot/4 makes dirty.
place_block(State0, Ino, Block, Address, Blocks) ->
    {State, Owner, Index, _Old} = held_slot(State0, Ino, Block, Blocks),
    ok(set_slot(State, Owner, Index, Address, Blocks)).

-doc """
What the next checkpoint must place, from State: the dirty dentry blocks'
slots and the dirty nodes, each with its kind and inode, in order, for a
plan that allocates their addresses before it reads the epoch once
(docs/design-f2fs.md, "Every fact is decoded once").
""".
-spec dirty(state()) -> #{dentries := [{non_neg_integer(), non_neg_integer()}],
                          nodes := [{non_neg_integer(), inode | direct | indirect, non_neg_integer()}]}.
dirty(#state{nodes = Nodes, dentries = Dentries}) ->
    #{dentries => lists:sort(maps:keys(Dentries)),
      nodes => lists:sort([{Nid, element(1, Value), node_ino(Value)} || Nid := Value <- Nodes])}.

-doc "What the next checkpoint writes, from State.".
-spec epoch(state()) -> epoch().
epoch(#state{volume = #{nat := Nat} = Volume, sit_dirty = Sit, summaries = Summaries, nodes = Nodes,
             dentries = Dentries, counts = Counts, orphans = Orphans} = State) ->
    #{volume => Volume, logs => logs(State), sit_segments => Sit, nat => lists:sort(maps:to_list(Nat)),
      summaries => lists:sort([{Segno, tuple_to_list(T)} || Segno := T <- Summaries]),
      nodes => lists:sort(maps:to_list(Nodes)), dentries => lists:sort(maps:to_list(Dentries)),
      counts => Counts, orphans => Orphans}.

-doc """
State once a checkpoint whose header is Header, in the pack at Pack, has
committed (docs/design-f2fs.md, "Checkpoints"): the epoch's dirty state
cleared, the summaries the six logs' alone, and the free set every
section with no live block that no log holds, so the sections the epoch
emptied join it here and nowhere else, as the pending nids the scan has
passed join the free nid pool; those it has not it finds free itself.
The victim in progress ends when its section joins the free set, so no
victim outlives its section's freeing, and so does the cleaner's passing
over a section.
""".
-spec committed(state(), erx_f2fs_codec:checkpoint(), non_neg_integer()) -> state().
committed(#state{volume = #{superblock := #{main_blkaddr := Main, segs_per_sec := S}, sit := Sit} = Volume,
                 summaries = Summaries, nid_cursor = Cursor, pool = Pool, pending = Pending,
                 victim = Victim, passed = Passed} = State,
          Header, Pack) ->
    LogSegments = [(A - Main) div ?BLOCKS_PER_SEG || A <- logs(State)],
    LogSections = [Segno div S || Segno <- LogSegments],
    Free = [Sec || Sec <- lists:seq(0, tuple_size(Sit) div S - 1),
                   not lists:member(Sec, LogSections), empty_section(Sit, S, Sec)],
    State#state{volume = Volume#{checkpoint := Header, pack => Pack, nat := #{}},
                free = Free, summaries = maps:with(LogSegments, Summaries),
                sit_dirty = [], nodes = #{}, dentries = #{}, allocated = 0,
                pool = gb_sets:union(Pool, gb_sets:filter(fun(Nid) -> Nid < Cursor end, Pending)),
                pending = gb_sets:new(),
                victim = case lists:member(Victim, Free) of
                             true -> none;
                             false -> Victim
                         end,
                passed = gb_sets:subtract(Passed, gb_sets:from_list(Free))}.

%%% The namespace

-doc """
A change of the namespace (docs/design-f2fs.md, "Operations"), each one
step that erx_f2fs_request has checked against the view: a new regular
file, directory or symlink to Target Name in directory Dir with
permission bits Mode; a hard link Name in Dir to inode Ino; the
removal of Name from Dir, its inode an orphan when that was its last link
or it is a directory; the move of Name in Dir to NewName in NewDir,
replacing what NewName named there; a setattr of inode Ino, its size,
permission bits, atime and mtime, now or nanoseconds, and its ctime; and
the steps of a walk of a node tree, each answering done or more: a
truncate's freeing of the slots and nodes of Ino's file blocks from From
on, and the freeing of orphan Ino.
""".
-type change() :: {create, non_neg_integer(), binary(), regular | directory | {symlink, binary()},
                   non_neg_integer()} |
                  {link, non_neg_integer(), binary(), non_neg_integer()} |
                  {unlink, non_neg_integer(), binary()} |
                  {rename, non_neg_integer(), binary(), non_neg_integer(), binary()} |
                  {setattr, non_neg_integer(), setattr_changes()} |
                  {prune, non_neg_integer(), non_neg_integer()} | {reap, non_neg_integer()}.
-doc "What a setattr sets: the size, the permission bits, and atime and mtime, now or nanoseconds.".
-type setattr_changes() :: #{size => non_neg_integer(), mode => non_neg_integer(),
                             atime => now | non_neg_integer(), mtime => now | non_neg_integer()}.

-doc """
State with Change made at Time, in nanoseconds (docs/design-f2fs.md,
"Directories" and "Operations"): {ok, {Answer, Altered, State1}}, Answer
a create's {made, Nid, Inode}, a step's done or more, or ok, and Altered
the files whose data, size or entries it changed, read off the nodes and
dentry blocks it made dirty: a directory whose entries it changes, a moved
directory's ".." among them, and a file whose size or blocks it sets or
frees. Every node it changes is dirty and every dentry block it changes
dirty, written by the next checkpoint. A Linux inline directory the change
edits converts to a block directory first ("Directories"). It fails
{refused, enospc} when the NAT has no free nid, the directory's hash levels
no room for the name, the volume's space not the new blocks, a conversion's
dentry block included, or the orphan list no room for one more; {refused,
emlink} for an inode at the largest link count; {refused, enametoolong}
for a symlink's target that leaves no zero byte in the inline area; and {orphan, links}
for an orphan whose inode has a link.
""".
-spec change(state(), change(), non_neg_integer(), blocks()) ->
          stepped({term(), [non_neg_integer()], state()}).
change(State, Change, Time, Blocks) ->
    run(fun() ->
                step(State, fun(S0) ->
                                    {Answer, Changed} = made(S0, Change, {Time div 1000000000, Time rem 1000000000},
                                                             Blocks),
                                    {Answer, within_refused(S0, Changed)}
                            end)
        end).

%% within_space/2 with the space's failure as a refusal.
within_refused(Before, After) ->
    try within_space(Before, After)
    catch throw:{?MODULE, failure, {space, full}} -> fail({refused, enospc})
    end.

made(State0, {create, Dir, Name, Kind, Mode}, Time, Blocks) ->
    State1 = directory_to_change(State0, Dir, Blocks),
    {Nid, State2} = new_nid(State1),
    #{i_uid := Uid, i_gid := Gid} = inode_of(State2, Dir),
    Inode = new_inode(State2, Nid, Kind, Mode, Uid, Gid, {Dir, Name}, Time),
    Taken = State2#state{freed = maps:remove(Nid, State2#state.freed)},
    State3 = ok(set_node(put_node(Taken, Nid, {inode, Inode}),
                         Nid, Nid, ?ERX_F2FS_NEW_ADDR, Blocks)),
    State4 = case Kind of
                 directory -> linked(edit_area(State3, Nid, 0, fun(_Empty) -> dots(Nid, Dir) end, Blocks),
                                     Dir, 1);
                 _RegularOrSymlink -> State3
             end,
    State5 = inserted(State4, Dir, Name, Nid, erx_f2fs_codec:file_type(maps:get(i_mode, inode_of(State4, Nid))),
                      Time, Blocks),
    {{made, Nid, inode_of(State5, Nid)}, State5};
made(State0, {link, Dir, Name, Ino}, Time, Blocks) ->
    %% The name's file type is the inode's i_mode's, as the request checked
    %% it, never an entry's.
    State1 = directory_to_change(State0, Dir, Blocks),
    State2 = linked(dirty_inode(State1, Ino, Blocks), Ino, 1),
    Type = erx_f2fs_codec:file_type(maps:get(i_mode, inode_of(State2, Ino))),
    State3 = inserted(State2, Dir, Name, Ino, Type, Time, Blocks),
    {ok, changed_inode(State3, Ino, fun(Linked) -> stamped(Linked, [ctime], Time) end)};
made(State0, {unlink, Dir, Name}, Time, Blocks) ->
    State1 = directory_to_change(State0, Dir, Blocks),
    #{ino := Ino} = Entry = entry(State1, Dir, Name, Blocks),
    {ok, unnamed(removed(State1, Dir, Entry, Time, Blocks), Dir, Ino, Time, Blocks)};
made(State0, {rename, Dir, Name, NewDir, NewName}, Time, Blocks) ->
    State1 = directory_to_change(directory_to_change(State0, Dir, Blocks), NewDir, Blocks),
    #{ino := Ino} = Source = entry(State1, Dir, Name, Blocks),
    %% The moved inode's kind is its i_mode's, as the request checked it,
    %% never its entry's file type, which a crafted entry may misstate.
    Moving = dirty_inode(State1, Ino, Blocks),
    Type = erx_f2fs_codec:file_type(maps:get(i_mode, inode_of(Moving, Ino))),
    State2 = removed(Moving, Dir, Source, Time, Blocks),
    State3 = case ok(lookup(view(State2), inode_of(State2, NewDir), NewName, Blocks)) of
                 none -> State2;
                 #{ino := Old} = Target ->
                     unnamed(removed(State2, NewDir, Target, Time, Blocks), NewDir, Old, Time, Blocks)
             end,
    State4 = inserted(State3, NewDir, NewName, Ino, Type, Time, Blocks),
    State5 = case Type =:= ?ERX_F2FS_FT_DIR andalso Dir =/= NewDir of
                 true ->
                     Parent = fun(Area) -> repointed(Area, 1, NewDir) end,
                     linked(linked(edit_area(directory_to_change(State4, Ino, Blocks), Ino, 0, Parent,
                                             Blocks), Dir, -1), NewDir, 1);
                 false -> State4
             end,
    {ok, changed_inode(State5, Ino, fun(Moved) -> parented(stamped(Moved, [ctime], Time), {NewDir, NewName}) end)};
made(State0, {setattr, Ino, Changes}, Time, Blocks) ->
    State1 = dirty_inode(State0, Ino, Blocks),
    %% A size of 0 keeps no byte of an inline file, so it converts with no
    %% block ("Directories"); a truncate to any other size rewrites its
    %% block 0 through write/6, and a raise follows that truncate.
    State2 = case {Changes, inode_of(State1, Ino)} of
                 {#{size := 0}, #{inline_data := _} = Inline} -> addressed(State1, Ino, Inline);
                 _ -> State1
             end,
    {ok, changed_inode(State2, Ino, fun(Inode) -> attributed(Inode, Changes, Time) end)};
made(State0, {prune, Ino, From}, _Time, Blocks) ->
    pruned(dirty_inode(State0, Ino, Blocks), Ino, From, Blocks);
made(State, {reap, Ino}, _Time, Blocks) ->
    reaped(State, Ino, Blocks).

%% Inode with a setattr's Changes made at Time: its size, which also sets
%% mtime, its permission bits, atime and mtime, now or the nanoseconds
%% given, and ctime Time.
attributed(#{i_mode := Mode} = Inode, Changes, Time) ->
    Sized = case Changes of
                #{size := Size} -> stamped(Inode#{i_size := Size}, [mtime], Time);
                #{} -> Inode
            end,
    Moded = case Changes of
                #{mode := Bits} -> Sized#{i_mode := (Mode band bnot 8#7777) bor (Bits band 8#7777)};
                #{} -> Sized
            end,
    Timed = lists:foldl(fun(Field, I) ->
                                case Changes of
                                    #{Field := now} -> stamped(I, [Field], Time);
                                    #{Field := Nanos} -> stamped(I, [Field], {Nanos div 1000000000,
                                                                              Nanos rem 1000000000});
                                    #{} -> I
                                end
                        end, Moded, [atime, mtime]),
    stamped(Timed, [ctime], Time).

%% The entry Name of directory Dir as State holds it; the request found it.
entry(State, Dir, Name, Blocks) ->
    case ok(lookup(view(State), inode_of(State, Dir), Name, Blocks)) of
        none -> fail({dir, entry});
        Entry -> Entry
    end.

%% State with directory Dir dirty, a Linux inline directory converted to a
%% block directory (docs/design-f2fs.md, "Directories"): at i_dir_level 0
%% level 0 is one bucket of two blocks, so inline slot k, whatever its
%% hash, becomes slot k of block 0 and keeps its readdir position. Block 0
%% is then the one block in use: i_size one block and i_current_depth 1,
%% as a new directory has.
directory_to_change(State0, Dir, Blocks) ->
    State = dirty_inode(State0, Dir, Blocks),
    Inode = inode_of(State, Dir),
    require_directory(Inode),
    case Inode of
        #{inline_dentries := _} ->
            #{bitmap := Bitmap, entries := Entries} = ok(erx_f2fs_codec:inline_dentries(Inode)),
            Leveled = changed_inode(addressed(State, Dir, Inode), Dir,
                                    fun(D) -> D#{i_dir_level := 0, i_size := ?BLOCK_SIZE, i_current_depth := 1} end),
            Widened = #{bitmap => <<Bitmap/bitstring, 0:(?DENTRY_SLOTS - bit_size(Bitmap))>>, entries => Entries},
            edit_area(Leveled, Dir, 0, fun(_Hole) -> Widened end, Blocks);
        #{} ->
            State
    end.

%% State with dirty inline inode Ino, Inode, given an address array of
%% NULL_ADDR slots in place of its inline body (erx_f2fs_codec:addressed/2).
addressed(#state{volume = #{superblock := Super}} = State, Ino, Inode) ->
    put_node(State, Ino, {inode, erx_f2fs_codec:addressed(Super, Inode)}).

inode_of(#state{nodes = Nodes}, Ino) ->
    {inode, Inode} = maps:get(Ino, Nodes),
    Inode.

%% State with dirty inode Ino as Change makes it.
changed_inode(State, Ino, Change) -> put_node(State, Ino, {inode, Change(inode_of(State, Ino))}).

%% State with dirty inode Ino's links moved by Delta, refused at the
%% largest count a link adds to. A directory keeps at least its own "."
%% and its parent's entry, two links, so a change that would leave one
%% below two meets a crafted directory that understates its
%% subdirectories, and fails its check as the decoder's would.
linked(State, Ino, Delta) ->
    changed_inode(State, Ino, fun(#{i_links := Links, i_mode := Mode} = Inode) ->
                                      require(Links + Delta < ?LINK_MAX, {refused, emlink}),
                                      require(Links + Delta >= 2 orelse
                                                  Mode band ?ERX_F2FS_MODE_TYPE_MASK =/= ?ERX_F2FS_MODE_DIR,
                                              {inode, links}),
                                      Inode#{i_links := Links + Delta}
                              end).

%% Inode with the times Fields set to Time.
stamped(Inode, Fields, {Seconds, Nanos}) ->
    lists:foldl(fun(atime, I) -> I#{i_atime := Seconds, i_atime_nsec := Nanos};
                   (mtime, I) -> I#{i_mtime := Seconds, i_mtime_nsec := Nanos};
                   (ctime, I) -> I#{i_ctime := Seconds, i_ctime_nsec := Nanos}
                end, Inode, Fields).

%% An inode of one name, a directory or another inode of one link, names
%% its parent and its name ([F 40]); fsck.f2fs checks a directory's ".."
%% against its i_pino.
parented(#{i_mode := Mode, i_links := Links} = Inode, {Parent, Name})
  when Links =:= 1; Mode band ?ERX_F2FS_MODE_TYPE_MASK =:= ?ERX_F2FS_MODE_DIR ->
    Inode#{i_pino := Parent, i_name := Name, i_namelen := byte_size(Name)};
parented(Inode, _Name) ->
    Inode.

%% A new inode at Nid (docs/design-f2fs.md, "Inodes"): the codec's blank
%% inode with Kind's mode and links, a directory one dentry block's size
%% and depth 1 at i_dir_level 0, a symlink its target inline ("Operations"),
%% the times Time, and i_generation one more than the freed generation at
%% Nid, else the low 32 bits of the version of the checkpoint that commits
%% it. A freed nid waits for the next commit, so a nid takes one new inode
%% an epoch and no two inodes at one nid share a generation in the mount.
new_inode(#state{volume = #{superblock := Super, checkpoint := #{checkpoint_ver := Version}}, freed = Freed},
          Nid, Kind, Mode, Uid, Gid, Name, Time) ->
    Generation = case Freed of
                     #{Nid := Last} -> Last + 1;
                     #{} -> Version + 1
                 end,
    {Type, Links, Size, Depth} = case Kind of
                                     regular -> {?ERX_F2FS_MODE_REG, 1, 0, 0};
                                     directory -> {?ERX_F2FS_MODE_DIR, 2, ?BLOCK_SIZE, 1};
                                     {symlink, Target} -> {?ERX_F2FS_MODE_LNK, 1, byte_size(Target), 0}
                                 end,
    Inode = (erx_f2fs_codec:blank_inode(Super, Nid))#{i_mode := Type bor (Mode band 8#7777),
                                                       i_uid := Uid, i_gid := Gid, i_links := Links,
                                                       i_size := Size,
                                                       i_current_depth := Depth,
                                                       i_generation := Generation band 16#ffffffff},
    parented(stamped(bodied(Super, Inode, Kind), [atime, mtime, ctime], Time), Name).

%% A new inode's body: a symlink's target as the codec's inline data, which
%% must leave a zero byte after it in the inline area ([F 48]); any other
%% kind keeps the blank address array.
bodied(Super, Inode, {symlink, Target}) ->
    case erx_f2fs_codec:inline_data(Super, Inode, Target) of
        {ok, Inline} -> Inline;
        {error, room} -> fail({refused, enametoolong})
    end;
bodied(_Super, Inode, _Kind) ->
    Inode.

%% A new directory's block 0: "." itself and ".." its parent, in slots 0
%% and 1 ([F 61]).
dots(Self, Parent) ->
    Free = ?DENTRY_SLOTS - 2,
    #{bitmap => <<2#11:2, 0:Free>>,
      entries => [#{slot => Slot, hash_code => erx_f2fs_codec:dentry_hash(Name), ino => Ino,
                    file_type => ?ERX_F2FS_FT_DIR, name => Name}
                  || {Slot, Ino, Name} <- [{0, Self, <<".">>}, {1, Parent, <<"..">>}]]}.

%% A dentry area with the entry at Slot pointing at Ino.
repointed(#{entries := Entries} = Area, Slot, Ino) ->
    Area#{entries := [case Entry of
                          #{slot := Slot} -> Entry#{ino := Ino};
                          #{} -> Entry
                      end || Entry <- Entries]}.

%%% Dentries

%% State with Name, naming Ino of file type Type, in directory Dir
%% (docs/design-f2fs.md, "Directories"): in the first level, from 0, whose
%% bucket for Name's hash has a block with a run of free slots for it, the
%% depth grown when the level is new; i_size covers the block, and the
%% directory's mtime and ctime are Time. A block at or past the
%% directory's end holds no entry.
inserted(State, Dir, Name, Ino, Type, Time, Blocks) ->
    Hash = erx_f2fs_codec:dentry_hash(Name),
    Run = erx_f2fs_codec:name_slots(byte_size(Name)),
    {Level, Block, Slot} = free_place(State, inode_of(State, Dir), Hash, Run, 0, Blocks),
    Entry = #{slot => Slot, hash_code => Hash, ino => Ino, file_type => Type, name => Name},
    Placed = edit_area(State, Dir, Block,
                       fun(#{bitmap := Bitmap, entries := Entries}) ->
                               #{bitmap => bits(Bitmap, Slot, Run, 1),
                                 entries => lists:sort(fun(#{slot := A}, #{slot := B}) -> A =< B end,
                                                       [Entry | Entries])}
                       end, Blocks),
    changed_inode(Placed, Dir, fun(#{i_size := Size, i_current_depth := Depth} = D) ->
                                       stamped(D#{i_size := max(Size, (Block + 1) * ?BLOCK_SIZE),
                                                  i_current_depth := max(Depth, Level + 1)},
                                               [mtime, ctime], Time)
                               end).

%% The level, block and slot of the first run of Run free slots in the
%% bucket Hash gives at each level from Level on.
free_place(_State, _Dir, _Hash, _Run, Level, _Blocks) when Level >= ?ERX_F2FS_DIR_HASH_DEPTH_MAX ->
    fail({refused, enospc});
free_place(State, #{i_dir_level := DirLevel} = Dir, Hash, Run, Level, Blocks) ->
    {First, Size} = bucket(Level, DirLevel, Hash),
    require(First + Size =< file_blocks_max(Dir), {refused, enospc}),
    Free = [{Block, Slot} || Block <- range(First, First + Size),
                             {ok, Slot} <- [free_run(maps:get(bitmap, area(State, Dir, Block, Blocks)), Run)]],
    case Free of
        [{Block, Slot} | _] -> {Level, Block, Slot};
        [] -> free_place(State, Dir, Hash, Run, Level + 1, Blocks)
    end.

%% The first block and the blocks of Hash's bucket at level Level of a
%% directory whose i_dir_level is DirLevel ([F 58]): level n holds 2^(n + d)
%% buckets, at most 2^30, each of two blocks below level 31 and four from
%% it on, after the blocks of the levels before it.
bucket(Level, DirLevel, Hash) ->
    Start = lists:sum([buckets_at(N, DirLevel) * bucket_blocks(N) || N <- range(0, Level)]),
    {Start + Hash rem buckets_at(Level, DirLevel) * bucket_blocks(Level), bucket_blocks(Level)}.

buckets_at(Level, DirLevel) -> 1 bsl min(Level + DirLevel, ?ERX_F2FS_DIR_BUCKETS_LOG_MAX).

bucket_blocks(Level) when Level < ?ERX_F2FS_DIR_WIDE_LEVEL -> ?ERX_F2FS_DIR_BUCKET_BLOCKS;
bucket_blocks(_Level) -> ?ERX_F2FS_DIR_WIDE_BUCKET_BLOCKS.

file_blocks_max(#{addresses := Addresses}) -> addressed_blocks(byte_size(Addresses) div 4).

%% The first slot of a run of Run clear bits of Bitmap.
free_run(Bitmap, Run) -> free_run(Bitmap, Run, 0, 0).

free_run(_Bitmap, Run, Start, Run) -> {ok, Start};
free_run(Bitmap, _Run, Start, Found) when Start + Found >= bit_size(Bitmap) -> none;
free_run(Bitmap, Run, Start, Found) ->
    case erx_f2fs_codec:bit(Bitmap, Start + Found) of
        0 -> free_run(Bitmap, Run, Start, Found + 1);
        1 -> free_run(Bitmap, Run, Start + Found + 1, 0)
    end.

%% Bitmap with the Run bits from Slot set to Bit.
bits(Bitmap, Slot, Run, Bit) ->
    <<Before:Slot/bitstring, _:Run/bitstring, After/bitstring>> = Bitmap,
    <<Before/bitstring, (case Bit of 1 -> (1 bsl Run) - 1; 0 -> 0 end):Run, After/bitstring>>.

%% State with Entry, at its position in directory Dir, removed and the
%% directory's mtime and ctime Time; its block stays allocated.
removed(State, Dir, #{position := Position, name := Name}, Time, Blocks) ->
    Slot = Position rem ?DENTRY_SLOTS,
    Cleared = edit_area(State, Dir, Position div ?DENTRY_SLOTS,
                        fun(#{bitmap := Bitmap, entries := Entries}) ->
                                #{bitmap => bits(Bitmap, Slot, erx_f2fs_codec:name_slots(byte_size(Name)), 0),
                                  entries => [E || #{slot := S} = E <- Entries, S =/= Slot]}
                        end, Blocks),
    changed_inode(Cleared, Dir, fun(D) -> stamped(D, [mtime, ctime], Time) end).

%% The dentry area of file block Block of directory Dir as State holds it:
%% its slots, empty for a hole or a block at or past the directory's end.
area(State, Dir, Block, Blocks) ->
    case Block < dir_end(Dir) of
        true ->
            View = view(State),
            Slot = find_slot(View, Dir, Block, Blocks),
            case slot_blocks(View, [Slot], dentry, Blocks) of
                [hole] -> empty_area();
                [Dentries] -> Dentries
            end;
        false ->
            empty_area()
    end.

empty_area() ->
    Slots = ?DENTRY_SLOTS,
    #{bitmap => <<0:Slots>>, entries => []}.

%% State with block Block of directory Dir's dentries Edit(Area), dirty:
%% the slot made, its nodes created when none holds it, NEW_ADDR set in a
%% hole's slot, so the block counts from now on.
edit_area(State0, Dir, Block, Edit, Blocks) ->
    Area = area(State0, inode_of(State0, Dir), Block, Blocks),
    {State, Owner, Index, Address} = held_slot(State0, Dir, Block, Blocks),
    Counted = case Address of
                  ?ERX_F2FS_NULL_ADDR -> ok(set_slot(State, Owner, Index, ?ERX_F2FS_NEW_ADDR, Blocks));
                  _ -> State
              end,
    put_dentries(Counted, {Owner, Index}, Edit(Area)).

%%% Nodes

%% State with the node holding file block Block of dirty inode Ino dirty,
%% and that node's nid, the slot's index there and its address: the
%% inode's address array, or a direct node, each node on the path to it
%% created when its parent names none ([F 53]).
held_slot(State, Ino, Block, Blocks) ->
    #{addresses := Addresses, i_nid := Nids} = inode_of(State, Ino),
    case Block < byte_size(Addresses) div 4 of
        true ->
            {State, Ino, Block, erx_f2fs_codec:node_word(Addresses, Block)};
        false ->
            case place(Block - byte_size(Addresses) div 4) of
                none -> fail({file, unmapped});
                {Tree, Path} -> held_under(State, Ino, {inode, Tree}, lists:nth(Tree + 1, Nids), Path, Blocks)
            end
    end.

%% Down Path from Child, linked from Parent, to the direct node, made dirty:
%% a missing node is made, and an indirect node is read, made dirty only
%% when the child it links is missing and is made below it.
held_under(State0, Ino, Parent, Child, [{Offset, Index}], Blocks) ->
    {State, Nid} = case Child of
                       0 -> created_node(State0, Ino, Parent, direct, Offset, Blocks);
                       _ -> {dirty_node(State0, direct, Ino, Child, Offset, Blocks), Child}
                   end,
    {direct, Addresses, _Footer} = maps:get(Nid, State#state.nodes),
    {State, Nid, Index, lists:nth(Index + 1, Addresses)};
held_under(State0, Ino, Parent, 0, [{Offset, Index} | Path], Blocks) ->
    {State, Nid} = created_node(State0, Ino, Parent, indirect, Offset, Blocks),
    held_under(State, Ino, {Nid, Index}, 0, Path, Blocks);
held_under(State, Ino, _Parent, Nid, [{Offset, Index} | Path], Blocks) ->
    Nids = node(indirect_node, view(State), Ino, Nid, Offset, Blocks),
    case erx_f2fs_codec:node_word(Nids, Index) of
        0 -> held_under(dirty_node(State, indirect, Ino, Nid, Offset, Blocks), Ino, {Nid, Index}, 0, Path, Blocks);
        Child -> held_under(State, Ino, {Nid, Index}, Child, Path, Blocks)
    end.

%% A new node of inode Ino at node offset Offset, empty, linked from Parent:
%% the inode's node id Tree, or slot Index of an indirect node.
created_node(State0, Ino, Parent, Kind, Offset, Blocks) ->
    {Nid, State1} = new_nid(State0),
    Width = case Kind of
                direct -> ?ERX_F2FS_ADDRS_PER_BLOCK;
                indirect -> ?ERX_F2FS_NIDS_PER_BLOCK
            end,
    Footer = #{nid => Nid, ino => Ino, flag => Offset bsl ?ERX_F2FS_NODE_MARK_BITS, cp_ver => 0,
               next_blkaddr => 0},
    State2 = ok(set_node(put_node(State1, Nid, {Kind, lists:duplicate(Width, 0), Footer}), Nid, Ino,
                         ?ERX_F2FS_NEW_ADDR, Blocks)),
    Linked = case Parent of
                 {inode, Tree} ->
                     changed_inode(State2, Ino, fun(#{i_nid := Nids} = I) -> I#{i_nid := replace(Nids, Tree, Nid)} end);
                 {Above, Index} ->
                     {indirect, Nids, F} = maps:get(Above, State2#state.nodes),
                     put_node(State2, Above, {indirect, replace(Nids, Index, Nid), F})
             end,
    {Linked, Nid}.

%% State with node Nid of inode Ino, at node offset Offset, dirty, from the
%% medium when it was clean. The node is read through the view either way,
%% so a dirty one too is checked to be Ino's at Offset, of Kind: a crafted
%% node id never makes another file's node, or a node of another place,
%% hold the slot.
dirty_node(#state{nodes = Nodes} = State, Kind, Ino, Nid, Offset, Blocks) ->
    View = view(State),
    Words = node(case Kind of
                     direct -> direct_node;
                     indirect -> indirect_node
                 end, View, Ino, Nid, Offset, Blocks),
    case is_map_key(Nid, Nodes) of
        true ->
            State;
        false ->
            Footer = form_footer(node_form(View, Nid, Ino, Blocks)),
            put_node(State, Nid, {Kind, words(Words, 0), Footer})
    end.

%% The free nid pool's lowest nid and State without it; an empty pool ends
%% the step, which run/1 answers nids (docs/design-f2fs.md, "The volume
%% state"). The NAT entry the new node takes makes it used from then on.
new_nid(#state{pool = Pool} = State) ->
    case gb_sets:is_empty(Pool) of
        true ->
            throw({?MODULE, nids});
        false ->
            {Nid, Rest} = gb_sets:take_smallest(Pool),
            {Nid, State#state{pool = Rest}}
    end.

-doc """
State with the free nid pool filled from one run of at most 32 NAT blocks
at the scan's cursor, asked as one need, and the cursor at the first nid
past it (docs/design-f2fs.md, "The volume state"): a nid there joins the
pool when it is valid, its NAT entry as the state holds it is empty and no
step freed it since the checkpoint ([R 25]). The NAT's end refuses
enospc. The volume runs it between a request's steps, never inside one.
""".
-spec scan(state(), blocks()) -> result(state()).
scan(#state{pool = Pool, nid_cursor = Cursor, pending = Pending,
            volume = #{superblock := Super, checkpoint := Header, nat := Nat}} = State, Blocks) ->
    run(fun() ->
                PerBlock = ?ERX_F2FS_NAT_ENTRIES_PER_BLOCK,
                Capacity = erx_f2fs_codec:nat_capacity(Super),
                require(Cursor < Capacity, {refused, enospc}),
                First = Cursor div PerBlock,
                Run = lists:seq(First, min(First + ?NAT_RUN, (Capacity + PerBlock - 1) div PerBlock) - 1),
                Read = fetch(Blocks, nat, [erx_f2fs_codec:current_block(nat, Super, Header, I) || I <- Run]),
                End = min(Capacity, (lists:last(Run) + 1) * PerBlock),
                Free = [Nid || {Index, Block} <- lists:zip(Run, Read),
                               {Nid, Entry} <- lists:enumerate(Index * PerBlock, ok(erx_f2fs_codec:nat_block(Block))),
                               Nid < End, erx_f2fs_codec:valid_nid(Super, Nid),
                               maps:get(block_addr, maps:get(Nid, Nat, Entry)) =:= ?ERX_F2FS_NULL_ADDR,
                               not gb_sets:is_member(Nid, Pending)],
                State#state{nid_cursor = End, pool = gb_sets:union(Pool, gb_sets:from_list(Free))}
        end).

-doc """
{Answer, Scanned}: Step's answer on State, Step a step that makes nodes
(write/6, change/4) and Run the need loop that runs a step, a function
of the blocks given it, to its answer, and Scanned, State with every
scan that ran for the step (docs/design-f2fs.md, "The volume state"). A
step that answers nids has scan steps fill the pool until it holds one
more nid than it held when the step began, the least the step can need,
and runs again on the scanned state; a scan's refusal, enospc at the
NAT's end, or any answer of Run other than the scan's ok answers. Each
run of the step takes one more nid than the one before, and a step makes
a bounded number of nodes, so it runs a bounded number of times.
Scanned differs from State in the pool and its cursor alone, so a caller
that does not adopt the step's answer, a refusal, a failure or a step
the room rule turns away, keeps Scanned and never scans the same NAT
blocks again.
""".
-spec pooled(fun((state(), blocks()) -> stepped(Value)), state(),
             fun((fun((blocks()) -> stepped(Value) | result(state()))) -> Answer)) ->
          {Answer, state()} when Value :: term(), Answer :: term().
pooled(Step, State, Run) ->
    case Run(fun(Given) -> Step(State, Given) end) of
        nids ->
            case scanned(State, free_nids(State) + 1, Run) of
                {ok, Scanned} -> pooled(Step, Scanned, Run);
                Failed -> Failed
            end;
        Answer ->
            {Answer, State}
    end.

%% {ok, Scanned}, State with scan steps run until its pool holds Count
%% nids, or the first answer of Run that is not the scan's ok, with the
%% state the scans before it left.
scanned(State, Count, Run) ->
    case free_nids(State) >= Count of
        true ->
            {ok, State};
        false ->
            case Run(fun(Given) -> scan(State, Given) end) of
                {ok, Scanned} -> scanned(Scanned, Count, Run);
                Failed -> {Failed, State}
            end
    end.

-doc "How many nids the free nid pool holds.".
-spec free_nids(state()) -> non_neg_integer().
free_nids(#state{pool = Pool}) -> gb_sets:size(Pool).

%%% Freeing

%% State after inode Ino loses the name its entry in Dir gave it: a
%% directory, and another inode at its last link, keeps no link and becomes
%% an orphan, a directory's parent losing the link its ".." gave; another
%% inode loses a link. Each takes ctime Time. An orphan is freed by reap
%% steps once no grant holds it (docs/design-f2fs.md, "The interface"). A
%% named inode of no link is a crafted one, and fails its check.
unnamed(State0, Dir, Ino, Time, Blocks) ->
    State = dirty_inode(State0, Ino, Blocks),
    case inode_of(State, Ino) of
        #{i_mode := Mode} = Inode when Mode band ?ERX_F2FS_MODE_TYPE_MASK =:= ?ERX_F2FS_MODE_DIR ->
            linked(orphaned(State, Ino, Inode, Time), Dir, -1);
        #{i_links := 1} = Inode ->
            orphaned(State, Ino, Inode, Time);
        #{i_links := Links} = Inode ->
            require(Links > 1, {inode, links}),
            put_node(State, Ino, {inode, stamped(Inode#{i_links := Links - 1}, [ctime], Time)})
    end.

%% State with Ino an orphan of no link; refused when the orphan list is
%% full, at the bound Linux keeps: the orphan blocks that fit the pack's
%% segment beside its header, payload and summaries ([R 74]).
orphaned(#state{orphans = Orphans, volume = #{superblock := #{cp_payload := Payload}}} = State,
         Ino, Inode, Time) ->
    require(length(Orphans) < (?BLOCKS_PER_SEG - 8 - Payload) * ?ERX_F2FS_ORPHANS_PER_BLOCK,
            {refused, enospc}),
    put_node(State#state{orphans = Orphans ++ [Ino]}, Ino,
             {inode, stamped(Inode#{i_links := 0}, [ctime], Time)}).

%% One step of the freeing of orphan Ino (docs/design-f2fs.md, "Orphan
%% cleanup" and "The interface"): its file blocks pruned from the first,
%% then, once no node is left below it, its xattr node and the inode itself
%% freed through set_node/5, the orphan gone and its nid among the freed.
%% An orphan that keeps a link, or is the root, fails {orphan, links}.
reaped(#state{volume = #{superblock := #{root_ino := Root}}} = State0, Ino, Blocks) ->
    require(Ino =/= Root, {orphan, links}),
    State1 = dirty_inode(State0, Ino, Blocks),
    #{i_links := Links, i_xattr_nid := Xattr, i_generation := Generation} = inode_of(State1, Ino),
    require(Links =:= 0, {orphan, links}),
    require(Xattr =:= 0 orelse xattr_node(view(State1), Xattr, Ino, Blocks), {nat, owner}),
    case pruned(State1, Ino, 0, Blocks) of
        {more, State2} ->
            {more, State2};
        {done, State2} ->
            State3 = lists:foldl(fun(Nid, S) -> ok(set_node(S, Nid, Ino, ?ERX_F2FS_NULL_ADDR, Blocks)) end,
                                 State2, [Xattr || Xattr =/= 0] ++ [Ino]),
            {done, State3#state{orphans = lists:delete(Ino, State3#state.orphans),
                                freed = (State3#state.freed)#{Ino => Generation}}}
    end.

%% Whether node Xattr is inode Ino's: its NAT entry is Ino's and its footer
%% names Xattr and Ino, so freeing it never frees another file's node.
xattr_node(View, Xattr, Ino, Blocks) ->
    #{nid := Nid, ino := Owner} = form_footer(node_form(View, Xattr, Ino, Blocks)),
    Nid =:= Xattr andalso Owner =:= Ino.

%% One step of the truncation of dirty inode Ino's file blocks from file
%% block From on (docs/design-f2fs.md, "Operations"): the address array's
%% slots from From cleared, then the five node trees in order, a node that
%% lies wholly at or past From freed once its children are and unlinked
%% from its parent, so the tree a checkpoint between two steps commits
%% names no freed node, and a node From cuts keeping its slots and children
%% before From. A step frees at most ?FREE_NODES nodes: {done, State} when
%% nothing past From is left, else {more, State}. An inline inode holds no
%% slot.
pruned(State0, Ino, From, Blocks) ->
    case inode_of(State0, Ino) of
        #{addresses := Addresses, i_nid := Nids} ->
            Count = byte_size(Addresses) div 4,
            Kept = min(From, Count),
            State1 = cleared(State0, Ino, lists:enumerate(Kept, words(Addresses, Kept)), Blocks),
            Trees = lists:zip3(lists:seq(0, length(Nids) - 1), Nids, ?TREE_DEPTHS),
            pruned_trees(State1, Ino, From, Trees, Count, 1, ?FREE_NODES, Blocks);
        #{} ->
            {done, State0}
    end.

%% The trees from the one whose first file block is First and whose node
%% offset is Offset, with Budget nodes left to free in the step.
pruned_trees(State, _Ino, _From, [], _First, _Offset, _Budget, _Blocks) ->
    {done, State};
pruned_trees(State0, Ino, From, [{Tree, Nid, Depth} | Trees], First, Offset, Budget0, Blocks) ->
    Pruned = case Nid =/= 0 andalso First + span(Depth) > From of
                 true -> pruned_node(State0, Ino, {inode, Tree}, Nid, Depth, Offset, First, From, Budget0, Blocks);
                 false -> {kept, State0, Budget0}
             end,
    case Pruned of
        {stopped, State} ->
            {more, State};
        {_Left, State, Budget} ->
            pruned_trees(State, Ino, From, Trees, First + span(Depth), Offset + tree_nodes(Depth), Budget, Blocks)
    end.

%% Node Nid at Depth and node offset Offset, whose span starts at file block
%% First, linked from Parent, pruned from From with Budget nodes left to
%% free: {gone, State, Budget1} when it was freed, {kept, State, Budget1}
%% when it keeps slots before From, or {stopped, State} when the budget ran
%% out first.
pruned_node(State, _Ino, _Parent, _Nid, 1, _Offset, First, From, 0, _Blocks) when First >= From ->
    {stopped, State};
pruned_node(State, Ino, Parent, Nid, 1, Offset, First, From, Budget, Blocks) when First >= From ->
    Addresses = node(direct_node, view(State), Ino, Nid, Offset, Blocks),
    Released = released(State, Ino, Nid, words(Addresses, 0), Blocks),
    {gone, unlinked(ok(set_node(Released, Nid, Ino, ?ERX_F2FS_NULL_ADDR, Blocks)), Ino, Parent, Blocks),
     Budget - 1};
pruned_node(State, Ino, _Parent, Nid, 1, Offset, First, From, Budget, Blocks) ->
    Addresses = node(direct_node, view(State), Ino, Nid, Offset, Blocks),
    Past = lists:nthtail(From - First, lists:enumerate(0, words(Addresses, 0))),
    case [Slot || {_Index, Address} = Slot <- Past, Address =/= ?ERX_F2FS_NULL_ADDR] of
        [] -> {kept, State, Budget};
        Held -> {kept, cleared(dirty_node(State, direct, Ino, Nid, Offset, Blocks), Nid, Held, Blocks), Budget}
    end;
pruned_node(State0, Ino, Parent, Nid, Depth, Offset, First, From, Budget0, Blocks) ->
    Children = node(indirect_node, view(State0), Ino, Nid, Offset, Blocks),
    Span = span(Depth - 1),
    Below = [{K, Child} || {K, Child} <- lists:enumerate(0, words(Children, 0)), Child =/= 0,
                           First + (K + 1) * Span > From],
    case pruned_children(State0, Ino, {Nid, Offset}, Below, Depth - 1, First, From, Budget0, Blocks) of
        {stopped, _State} = Stopped ->
            Stopped;
        {State, 0} when First >= From ->
            {stopped, State};
        {State, Budget} when First >= From ->
            {gone, unlinked(ok(set_node(State, Nid, Ino, ?ERX_F2FS_NULL_ADDR, Blocks)), Ino, Parent, Blocks),
             Budget - 1};
        {State, Budget} ->
            {kept, State, Budget}
    end.

%% The children Below, {K, Nid} each, of indirect node Above at node offset
%% AboveOffset, whose span starts at First, each at Depth.
pruned_children(State, _Ino, _Above, [], _Depth, _First, _From, Budget, _Blocks) ->
    {State, Budget};
pruned_children(State0, Ino, {Above, AboveOffset} = Parent, [{K, Child} | Below], Depth, First, From,
                Budget0, Blocks) ->
    case pruned_node(State0, Ino, {Above, AboveOffset, K}, Child, Depth,
                     AboveOffset + 1 + K * tree_nodes(Depth), First + K * span(Depth), From, Budget0, Blocks) of
        {stopped, _State} = Stopped -> Stopped;
        {_Left, State, Budget} -> pruned_children(State, Ino, Parent, Below, Depth, First, From, Budget, Blocks)
    end.

%% State with a freed node's link cleared in its parent: the inode's node
%% id Tree, or slot K of the indirect node Above at node offset AboveOffset.
unlinked(State, Ino, {inode, Tree}, _Blocks) ->
    changed_inode(State, Ino, fun(#{i_nid := Nids} = Inode) -> Inode#{i_nid := replace(Nids, Tree, 0)} end);
unlinked(State0, Ino, {Above, AboveOffset, K}, Blocks) ->
    State = dirty_node(State0, indirect, Ino, Above, AboveOffset, Blocks),
    {indirect, Nids, Footer} = maps:get(Above, State#state.nodes),
    put_node(State, Above, {indirect, replace(Nids, K, 0), Footer}).

%% State with the slots Slots, {Index, Address} each, of dirty node Owner
%% cleared through set_slot/5, and any dirty dentry block of a cleared
%% slot dropped, so no checkpoint places it again.
cleared(State, Owner, Slots, Blocks) ->
    lists:foldl(fun({Index, Address}, #state{dentries = Dentries} = S) ->
                        Dropped = S#state{dentries = maps:remove({Owner, Index}, Dentries)},
                        case Address of
                            ?ERX_F2FS_NULL_ADDR -> Dropped;
                            _ -> ok(set_slot(Dropped, Owner, Index, ?ERX_F2FS_NULL_ADDR, Blocks))
                        end
                end, State, Slots).

%% State with the slots Addresses of node Owner, freed with it, given up:
%% each takes one from inode Ino's i_blocks, and a NEW_ADDR slot, or a real
%% block whose summary names the slot, one from valid_block_count, the
%% block's valid bit cleared; a block the summary does not name stays its
%% owner's ([F 46]).
released(State, Ino, Owner, Addresses, Blocks) ->
    lists:foldl(fun({_Index, ?ERX_F2FS_NULL_ADDR}, S) -> S;
                   ({_Index, ?ERX_F2FS_NEW_ADDR}, S) -> count(S, Ino, -1, [{valid_block_count, -1}]);
                   ({Index, Address}, S) ->
                        case confirms(S, Address, Owner, Index, Blocks) of
                            true -> count(unmark(S, Address), Ino, -1, [{valid_block_count, -1}]);
                            false -> count(S, Ino, -1, [])
                        end
                end, State, lists:enumerate(0, Addresses)).

%%% Sizes and holds

-doc """
The bytes regular file Inode holds at most: its address array's blocks
and the spans of its five node trees ([F 53]). An inline file holds what
the address array its first write converts it to holds: the inode's 923
words less the extra attributes' and the inline xattr area's, which
clearing INLINE_DATA leaves where they are ([F 48]).
""".
-spec max_size(erx_f2fs_codec:inode()) -> non_neg_integer().
max_size(#{addresses := Addresses}) -> addressed_blocks(byte_size(Addresses) div 4) * ?BLOCK_SIZE;
max_size(#{inline_data := _, i_extra_isize := ExtraSize, inline_xattr := Xattr}) ->
    addressed_blocks(?ERX_F2FS_ADDRS_PER_INODE - (ExtraSize + byte_size(Xattr)) div 4) * ?BLOCK_SIZE;
max_size(#{}) -> 0.

%% The file blocks an address array of Slots slots and the five node trees
%% address.
addressed_blocks(Slots) -> Slots + lists:sum([span(D) || D <- ?TREE_DEPTHS]).

-doc """
State with Node held by Grant (docs/design-f2fs.md, "The interface"):
by its walks, once however often it walks the node, until it forgets it,
or by one of its opens, until that open's clunk. A held inode is never
freed, so its nid keeps the generation Node names while any hold lasts.
""".
-spec hold(state(), term(), node_ref(), walk | open) -> state().
hold(#state{holds = Holds} = State, Grant, Node, Kind) ->
    {Walked, Opens} = maps:get({Grant, Node}, Holds, {false, 0}),
    State#state{holds = Holds#{{Grant, Node} => case Kind of
                                                   walk -> {true, Opens};
                                                   open -> {Walked, Opens + 1}
                                               end}}.

-doc """
State with the hold of Kind that Grant placed on Node released; a hold it
does not have, a stale node's among them, changes nothing.
""".
-spec release(state(), term(), node_ref(), walk | open) -> state().
release(#state{holds = Holds} = State, Grant, Node, Kind) ->
    case {Kind, maps:get({Grant, Node}, Holds, {false, 0})} of
        {walk, {_, 0}} -> State#state{holds = maps:remove({Grant, Node}, Holds)};
        {walk, {_, Opens}} -> State#state{holds = Holds#{{Grant, Node} := {false, Opens}}};
        {open, {false, Opens}} when Opens =< 1 -> State#state{holds = maps:remove({Grant, Node}, Holds)};
        {open, {Walked, Opens}} -> State#state{holds = Holds#{{Grant, Node} => {Walked, max(Opens - 1, 0)}}}
    end.

-doc "State with every hold Grant placed released, as at its end.".
-spec release_grant(state(), term()) -> state().
release_grant(#state{holds = Holds} = State, Grant) ->
    State#state{holds = maps:filter(fun({G, _Node}, _Held) -> G =/= Grant end, Holds)}.

-doc "The nodes Grant holds by a walk or a make, each released by Grant's forget.".
-spec walked(state(), term()) -> [node_ref()].
walked(#state{holds = Holds}, Grant) ->
    [Node || {G, Node} := {true, _Opens} <- Holds, G =:= Grant].

-doc "The orphans no grant holds, in the order they became orphans, whose freeing may run.".
-spec unheld_orphans(state()) -> [non_neg_integer()].
unheld_orphans(#state{orphans = []}) ->
    [];
unheld_orphans(#state{orphans = Orphans, holds = Holds}) ->
    Held = #{Nid => true || {_Grant, {Nid, _Generation}} := _Held <- Holds},
    [Ino || Ino <- Orphans, not is_map_key(Ino, Held)].
