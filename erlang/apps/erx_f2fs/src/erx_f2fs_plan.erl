%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_f2fs_plan).
-moduledoc """
F2FS's checkpoint plan (docs/design-f2fs.md, "Checkpoints"): a pure
function from erx_f2fs_core's state to the blocks a checkpoint writes, in
phases, and the state once it has committed. The volume process writes
each phase and then flushes, and adopts the committed state only once
the last flush is answered, so an address enters the state only after
its block's write is answered and the commit block is written only after
a flush answered after every write it covers (orderings 1 and 2 of "The
durable view is never overwritten").

The first phase holds, each in address order: the dirty dentry blocks,
each allocated in the warm data log and set in its directory's slot;
the dirty nodes, direct nodes and inodes before indirect nodes, each
allocated in the warm node log with its footer completed there: the
committed version with the committed CRC in its upper 32 bits, the
log's next block, and no fsync or dentry mark ([F 43]); the NAT blocks
holding an entry the epoch changed or the journal kept, and the SIT
blocks holding a segment the epoch changed or the journal kept, each
whole into the copy the committed version bitmap does not select, its
bit flipped ([F 34], [F 38]); the SSA block of every unpublished summary
whose segment is not one of the new checkpoint's logs ([F 45]); and the
new pack, in the pack the committed checkpoint is not in, but for its
last block: the header, its payload, the orphan blocks, the current data
logs' three summaries and, at an unmount checkpoint, the current node
logs' three ([F 20]). The second phase is that last block, the header's copy
([F 22]). The volume writes only two logs, warm node and warm data
(docs/design-f2fs.md, "Scope: features and forms"), so every node goes
to the first and every dentry block to the second.

The header carries the version one above the committed one, the
counters, the six logs' next blocks, every log LFS, CRC_RECOVERY,
ORPHAN_PRESENT exactly when orphans exist, UMOUNT exactly at an unmount
checkpoint, FSCK and QUOTA_NEED_FSCK when the committed checkpoint had
them, and the free segments: those with no valid block that are not a
log's ([T 74]). The journals are empty and the pack's summaries are in
the normal form. After an ordinary checkpoint the node logs' summaries
are rebuilt from their footers by the next read-write mount ([F 31]); an
unmount checkpoint, the volume's last write, carries them, as Linux's
does.

A failure is {Structure, Rule}, a NAT block's read failing its decoder,
or {space, no_free_section} when a log cannot take a section.
""".

-export([checkpoint/3, need/1]).
-export_type([plan/0, kind/0]).

-include("generated/erx_abi.hrl").

-define(BLOCKS_PER_SEG, (1 bsl ?ERX_F2FS_LOG_BLOCKS_PER_SEG)).
-define(LOG_TYPES, ?ERX_F2FS_SIT_TYPES).
-define(WARM_DATA, 1).
-define(WARM_NODE, (?ERX_F2FS_LOG_HOT_NODE + 1)).
-define(LOGS_PER_KIND, 3).
%% The flags a checkpoint keeps from the one before it ([R 27]).
-define(KEPT_FLAGS, (?ERX_F2FS_CP_FSCK bor ?ERX_F2FS_CP_QUOTA_NEED_FSCK)).

-doc """
What a checkpoint is: ordinary, or the unmount checkpoint a freeze or an
unmount writes, after which the volume writes nothing.
""".
-type kind() :: ordinary | unmount.

-doc "A plan's phases, each the blocks it writes in address order, a flush after each.".
-type plan() :: [[{non_neg_integer(), binary()}]].

-doc """
The free sections the next checkpoint takes, need in the room rule
(docs/design-f2fs.md, "The room rule"): the larger of those its blocks
take as checkpoint/2 allocates them, the charge's dentry blocks in the
warm data log and then its nodes in the warm node log, and those a mount
after a cut during it takes, the warm node log moved past the nodes it
wrote and the block the walk reads after them (erx_f2fs_core:cut_free/3).
At that mount the warm data log, which the walk never reads, resumes
where the committed checkpoint left it, which the allocator never leaves
at a section's end, and the logs the volume does not write stay where
they are, so neither takes a section. One more than the free sections
when the logs cannot take what they need.
""".
-spec need(erx_f2fs_core:state()) -> non_neg_integer().
need(State) ->
    Free = length(erx_f2fs_core:free_sections(State)),
    #{nodes := Nodes, dentry_blocks := Dentries} = erx_f2fs_core:charge(State),
    Running = case erx_f2fs_core:allocate(State, ?WARM_DATA, Dentries) of
                  {ok, _, WithDentries} -> placed(erx_f2fs_core:allocate(WithDentries, ?WARM_NODE, Nodes));
                  {error, enospc} -> {error, enospc}
              end,
    Mount = erx_f2fs_core:cut_free(State, ?WARM_NODE, Nodes),
    max(taken(Free, Running), taken(Free, Mount)).

placed({ok, _Addresses, Placed}) -> {ok, length(erx_f2fs_core:free_sections(Placed))};
placed({error, enospc}) -> {error, enospc}.

taken(Free, {ok, Left}) -> Free - Left;
taken(Free, {error, enospc}) -> Free + 1.

-doc """
The checkpoint of State of Kind from Blocks, the metadata cache: {ok,
Plan, Committed}, the state once Plan's last flush is answered, {need,
Needs} naming the NAT and SSA blocks it needs and their kinds, or {error, Failure}.
""".
-spec checkpoint(erx_f2fs_core:state(), kind(), erx_f2fs_core:blocks()) ->
          {ok, plan(), erx_f2fs_core:state()} | {need, [erx_f2fs_core:need()]} |
          {error, erx_f2fs_core:failure()}.
checkpoint(State0, Kind, Blocks) ->
    try
        #{dentries := Slots, nodes := Dirty} = erx_f2fs_core:dirty(State0),
        {DentryPlaces, State1} = lists:mapfoldl(fun(Slot, S) -> dentry(Slot, S, Blocks) end, State0, Slots),
        {Leaves, Indirect} = lists:partition(fun({_Nid, NodeKind, _Ino}) -> NodeKind =/= indirect end, Dirty),
        {NodePlaces, State2} = lists:mapfoldl(fun(N, S) -> node(N, S, Blocks) end, State1,
                                              Leaves ++ Indirect),
        %% Placing changes no dirty value but the dentry addresses set in
        %% their owners: every node moves from NEW_ADDR or a real address to a
        %% real one, which changes no count, so the epoch read after every
        %% placement holds what each block encodes.
        #{volume := #{superblock := Super, pack := Pack, checkpoint := Committed},
          dentries := Dentries, nodes := Nodes} = Epoch = erx_f2fs_core:epoch(State2),
        DentryBlocks = maps:from_list(Dentries),
        NodeValues = maps:from_list(Nodes),
        DentryWrites = [{Address, erx_f2fs_codec:encode_dentry_block(maps:get(Slot, DentryBlocks))}
                        || {Slot, Address} <- DentryPlaces],
        NodeWrites = [{Address, erx_f2fs_core:encode_node(Super, completed(maps:get(Nid, NodeValues),
                                                                           fun(Footer) -> footer(Footer, Committed, Next) end))}
                      || {Nid, Address, Next} <- NodePlaces],
        {NatWrites, NatBitmap} = nat(Epoch, Blocks),
        {SitWrites, SitBitmap} = sit(Epoch),
        Header = header(Epoch, Kind, NatBitmap, SitBitmap),
        NewPack = other_pack(Super, Pack),
        PackBlocks = erx_f2fs_codec:encode_pack(Super, Header, maps:get(orphans, Epoch),
                                                pack_summaries(Epoch, Kind)),
        {Body, [{Last, Copy}]} = lists:split(length(PackBlocks) - 1, lists:enumerate(NewPack, PackBlocks)),
        Phase1 = lists:keysort(1, DentryWrites ++ NodeWrites ++ NatWrites ++ SitWrites ++
                                  ssa(Epoch) ++ Body),
        {ok, Read} = decode_header(Super, PackBlocks),
        {ok, [Phase1, [{Last, Copy}]], erx_f2fs_core:committed(State2, Read, NewPack)}
    catch
        throw:{?MODULE, need, Addresses} -> {need, Addresses};
        throw:{?MODULE, failure, Failure} -> {error, Failure}
    end.

%% A dirty dentry block's slot given an address in the warm data log:
%% {Slot, Address}, and the state with the slot set.
dentry({Owner, Index} = Slot, State, Blocks) ->
    {[Address], State1} = allocate(State, ?WARM_DATA),
    {{Slot, Address}, result(erx_f2fs_core:set_slot(State1, Owner, Index, Address, Blocks))}.

%% A dirty node given an address in the warm node log: {Nid, Address,
%% Next}, Next the log's next block, read after the allocation, which its
%% footer names; and the state with its NAT entry set. Its block is
%% encoded once every node is placed, from the epoch's one reading.
node({Nid, _Kind, Ino}, State, Blocks) ->
    {[Address], State1} = allocate(State, ?WARM_NODE),
    Next = lists:nth(?WARM_NODE + 1, erx_f2fs_core:logs(State1)),
    {{Nid, Address, Next}, result(erx_f2fs_core:set_node(State1, Nid, Ino, Address, Blocks))}.

%% A node's value with its footer completed by Complete.
completed({inode, #{footer := Footer} = Inode}, Complete) -> {inode, Inode#{footer := Complete(Footer)}};
completed({Kind, Body, Footer}, Complete) -> {Kind, Body, Complete(Footer)}.

footer(#{flag := Flag} = Footer, #{checkpoint_ver := Version, crc := Crc}, Next) ->
    Footer#{flag := Flag band bnot (?ERX_F2FS_NODE_MARK_FSYNC bor ?ERX_F2FS_NODE_MARK_DENTRY),
            cp_ver := Version bor (Crc bsl 32), next_blkaddr := Next}.

allocate(State, Type) ->
    case erx_f2fs_core:allocate(State, Type, 1) of
        {ok, Addresses, State1} -> {Addresses, State1};
        {error, enospc} -> fail({space, no_free_section})
    end.

%% Each NAT block holding an entry the epoch changed or the journal kept:
%% its selected copy's entries with those over them, into the other copy.
nat(#{volume := #{superblock := Super, checkpoint := #{nat_version_bitmap := Bitmap} = Header},
      nat := Entries}, Blocks) ->
    PerBlock = ?ERX_F2FS_NAT_ENTRIES_PER_BLOCK,
    Grouped = group(fun({Nid, _}) -> Nid div PerBlock end, Entries),
    Current = [erx_f2fs_codec:current_block(nat, Super, Header, Index) || {Index, _} <- Grouped],
    Read = result(erx_f2fs_core:forms(Blocks, nat, Current)),
    Writes = [{erx_f2fs_codec:table_block(nat, Super, 1 - erx_f2fs_codec:bit(Bitmap, Index), Index),
               erx_f2fs_codec:encode_nat_block(
                 lists:foldl(fun({Nid, Entry}, Acc) -> replace(Acc, Nid rem PerBlock, Entry) end,
                             decoded(erx_f2fs_codec:nat_block(Block)), Changed))}
              || {{Index, Changed}, Block} <- lists:zip(Grouped, Read)],
    {Writes, flip(Bitmap, [Index || {Index, _} <- Grouped])}.

%% Each SIT block holding a segment the epoch changed or the journal kept,
%% from the state's SIT, into the other copy.
sit(#{volume := #{superblock := Super, checkpoint := #{sit_version_bitmap := Bitmap}, sit := Sit},
      sit_segments := Segments}) ->
    PerBlock = ?ERX_F2FS_SIT_ENTRIES_PER_BLOCK,
    Indices = lists:usort([Segno div PerBlock || Segno <- Segments]),
    Writes = [{erx_f2fs_codec:table_block(sit, Super, 1 - erx_f2fs_codec:bit(Bitmap, Index), Index),
               erx_f2fs_codec:encode_sit_block(
                 [element(Segno + 1, Sit)
                  || Segno <- lists:seq(Index * PerBlock,
                                        min(tuple_size(Sit), (Index + 1) * PerBlock) - 1)])}
              || Index <- Indices],
    {Writes, flip(Bitmap, Indices)}.

%% The SSA block of every unpublished summary whose segment is not one of
%% the new checkpoint's logs ([F 45]).
ssa(#{volume := #{superblock := #{ssa_blkaddr := Ssa, main_blkaddr := Main}, sit := Sit},
      logs := Logs, summaries := Summaries}) ->
    LogSegments = [(A - Main) div ?BLOCKS_PER_SEG || A <- Logs],
    [{Ssa + Segno, erx_f2fs_codec:encode_summary_block(Entries, summary_type(element(Segno + 1, Sit)))}
     || {Segno, Entries} <- Summaries, not lists:member(Segno, LogSegments)].

summary_type(#{type := Type}) when Type >= ?ERX_F2FS_LOG_HOT_NODE -> ?ERX_F2FS_SUMMARY_NODE;
summary_type(#{}) -> ?ERX_F2FS_SUMMARY_DATA.

%% The pack's summaries in the normal form: the current data logs', hot,
%% warm and cold, and at an unmount checkpoint the current node logs' after
%% them ([F 20]).
pack_summaries(#{logs := Logs} = Epoch, Kind) ->
    {Data, Node} = lists:split(?LOGS_PER_KIND, Logs),
    DataSummaries = [log_summary(Epoch, A, ?ERX_F2FS_SUMMARY_DATA) || A <- Data],
    NodeSummaries = case Kind of
                        ordinary -> [];
                        unmount -> [log_summary(Epoch, A, ?ERX_F2FS_SUMMARY_NODE) || A <- Node]
                    end,
    DataSummaries ++ NodeSummaries.

%% The summary block of the log whose next block is Address; every log's
%% segment has its entry in the state, from the mount on (erx_f2fs_core).
log_summary(#{volume := #{superblock := #{main_blkaddr := Main}}, summaries := Summaries}, Address, Type) ->
    {_Segno, Entries} = lists:keyfind((Address - Main) div ?BLOCKS_PER_SEG, 1, Summaries),
    erx_f2fs_codec:encode_summary_block(Entries, Type).

header(#{volume := #{superblock := #{main_blkaddr := Main}, checkpoint := Committed, sit := Sit},
         logs := Logs, counts := Counts, orphans := Orphans}, Kind, NatBitmap, SitBitmap) ->
    #{checkpoint_ver := Version, ckpt_flags := Flags, cur_node_segno := NodeSegnos,
      cur_node_blkoff := NodeOffsets, cur_data_segno := DataSegnos,
      cur_data_blkoff := DataOffsets, alloc_type := Alloc} = Committed,
    Positions = [{(A - Main) div ?BLOCKS_PER_SEG, (A - Main) rem ?BLOCKS_PER_SEG} || A <- Logs],
    {Data, Node} = lists:split(?LOGS_PER_KIND, Positions),
    LogSegments = [Segno || {Segno, _} <- Positions],
    Free = length([Segno || {Segno, #{valid_blocks := 0}} <- lists:enumerate(0, tuple_to_list(Sit)),
                            not lists:member(Segno, LogSegments)]),
    maps:merge(Committed,
               Counts#{checkpoint_ver => Version + 1,
                       free_segment_count => Free,
                       cur_node_segno => over([S || {S, _} <- Node], NodeSegnos),
                       cur_node_blkoff => over([O || {_, O} <- Node], NodeOffsets),
                       cur_data_segno => over([S || {S, _} <- Data], DataSegnos),
                       cur_data_blkoff => over([O || {_, O} <- Data], DataOffsets),
                       alloc_type => binary:copy(<<?ERX_F2FS_ALLOC_LFS>>, byte_size(Alloc)),
                       ckpt_flags => ?ERX_F2FS_CP_CRC_RECOVERY bor (Flags band ?KEPT_FLAGS) bor
                           case Orphans of
                               [] -> 0;
                               _ -> ?ERX_F2FS_CP_ORPHAN_PRESENT
                           end bor
                           case Kind of
                               ordinary -> 0;
                               unmount -> ?ERX_F2FS_CP_UMOUNT
                           end,
                       checksum_offset => (1 bsl ?ERX_F2FS_LOG_BLOCK_SIZE) - 4,
                       nat_version_bitmap => NatBitmap, sit_version_bitmap => SitBitmap}).

%% The header as a mount reads it, its CRC included.
decode_header(#{cp_payload := Payload} = Super, [Header | Rest]) ->
    erx_f2fs_codec:checkpoint(Super, Header, lists:sublist(Rest, Payload)).

other_pack(#{cp_blkaddr := First}, First) -> First + ?BLOCKS_PER_SEG;
other_pack(#{cp_blkaddr := First}, _Pack) -> First.

%% A log array's first three entries replaced, the rest kept ([F 21]).
over(New, Old) -> New ++ lists:nthtail(length(New), Old).

flip(Bitmap, Indices) ->
    lists:foldl(fun(Index, Bits) ->
                        <<Before:Index/bitstring, Bit:1, After/bitstring>> = Bits,
                        <<Before/bitstring, (1 - Bit):1, After/bitstring>>
                end, Bitmap, Indices).

group(Key, List) ->
    maps:to_list(maps:groups_from_list(Key, List)).

replace(List, Index, Value) ->
    {Before, [_ | After]} = lists:split(Index, List),
    Before ++ [Value | After].

result({ok, Value}) -> Value;
result({need, Addresses}) -> throw({?MODULE, need, Addresses});
result({error, Failure}) -> fail(Failure).

decoded({ok, Value}) -> Value;
decoded({error, Failure}) -> fail(Failure).

-spec fail(erx_f2fs_core:failure()) -> no_return().
fail(Failure) -> throw({?MODULE, failure, Failure}).
