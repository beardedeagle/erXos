%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_fat).
-moduledoc """
The FAT server's read path (docs/design-storage.md, "Removable media: FAT", and
docs/design-drives.md, "FAT"): one FAT16 or FAT32 volume of a drive, read through
the function it is handed, which reads a run of 512-byte sectors of the volume's
placement, as many as mount/3 was told one call reads, at most 64 KiB. It holds no
device and no process; the volume process (erx_media_volume) holds what mount/3
answers and runs each operation on it. Every
byte of the volume is untrusted input.

* **The mount.** The boot sector's type is erx_fat_read:boot_sector/1's, the
  decoder the drives' probe used; FAT16 and FAT32 are admitted, with 512-byte
  sectors, a power-of-two cluster of at most 128 sectors, every region inside
  the placement, and a FAT that holds an entry for every cluster of the data
  area. Anything else is `not_its_volume`. The FAT read is the first copy, or the
  one FAT32's mirroring flags name active; its second entry's clean bit is the
  volume's dirty flag.
* **Directories.** A directory is read entry by entry to its end marker or its
  last entry: FAT16's root as its fixed region, every other directory as its
  cluster chain, at most 65,536 entries (2 MiB), the specification's bound,
  followed a link and read a sector at a time, so a walk holds one sector and one
  cluster's number whatever the directory's size; the chain is followed to its end
  even past the end marker, so a directory whose chain the read path refuses is
  refused whatever its entries hold. A
  long name counts only when its entries run in order from the last to the first,
  each with the checksum of the short entry that follows them, and its UTF-16 is
  valid and fits 255 bytes of UTF-8; otherwise the entry is listed under its short
  name, decoded as code page 437 with the case flags Windows writes. A name the
  specification forbids (a `/`, a control, `.` or `..` among them) is never
  listed, so no name a medium supplies reaches outside its directory. Deleted
  entries, volume labels and the `.` and `..` entries are not listed.
* **Lookups.** A name is found by its bytes, or else as the first entry whose
  name compares equal by erx_fat_name:key/1, each UTF-16 code unit of the Basic
  Multilingual Plane uppercased by the generated case table.
* **Reads.** A chain is followed from its first cluster as many steps as the read
  needs, at most as many as the volume has clusters, each link a cluster of the
  data area, and only the clusters the read answers are kept, so what a read holds
  does not grow with its file. The FAT is read in runs from the sector of the
  first entry a walk needs, as many sectors as the links it still follows fill
  when they lie in a row, at most a run, so the links a run holds cost no read, and
  the data as runs of the sectors that hold the bytes asked for, each stretch of
  them that lies in a row one read. Nothing read is kept past the call that read
  it. A link out of the data area, an end of chain before the clusters needed and
  a read past more links than the volume has clusters are `does_not_read`, and so
  is a walk that meets a cluster twice by the read's last cluster: the walk goes on
  from that cluster at least as many links as it took to reach it from the first
  cluster, or to the chain's end, unless an earlier check found the end ("Chain
  positions"), and meeting it again within those links refuses the read, since any loop the
  read reached holds that cluster and is no longer than that. A read answers at
  most the bytes the directory entry's size gives.
* **Chain positions.** read/4 answers the file's node with the position the read
  reached, its last cluster's index and number, and a later read through that node
  whose first cluster is not before it walks on from there, so a file read in
  order follows its chain once. The node also carries what the loop check found:
  once a check meets the chain's end, the chain holds no loop and no read through
  the node checks again; once one finds the chain running past its size's end, or
  looping, each check looks only as far as its own read needs; until then each
  looks twice as far as the one before, at least as far as its own read needs and
  so refusing exactly what that refuses. A read through a positioned node answers exactly what one through the
  node a walk finds answers. Only read/4 answers a node holding a position, and the
  position holds while the FAT links of the file's chain do: a change of a file's
  chain answers its node through with_contents/3 or refreshed/2, which drop it; a
  writable mount's check found every chain disjoint and a batch links only free
  clusters, so no other file's change touches it; and a read-only mount changes
  nothing.
* **The ownership check.** check/3 runs before a writable mount writes anything:
  two passes over the FAT the server reads, each in runs of as many sectors as the
  function it is handed reads at once, and a walk of every directory, which
  marks in two sets of one bit a cluster every cluster an entry links to and every
  name's first cluster, and finds a cluster linked to twice, a first cluster named
  twice or linked to, a dot entry that names no parent, and a reached cluster whose
  entry is free or bad. Any finding, a directory the read path would refuse with
  `does_not_read` among them, is `tree`; the sets are atomics local to the call.
  The directories found and not yet walked wait on a stack, atomics too, within an
  eighth of the volume's memory bound, ?CHECK_PENDING_MAX of them; a volume that
  pushes more is `too_large`, as one of too many clusters is.
* **The write path's view.** fold/4 folds a function over a directory's entries
  as erx_fat_dir places names in it, a sector at a time, and answers the
  directory's sectors, size, end marker and first cluster, so no caller holds a
  directory's entries to read them. with_read/2 reads the volume through another
  function, the batch's view of it. Every entry is decoded by erx_fat_entry.

A sector the function does not answer with 512 bytes is `read_failed`, about the
medium's reading and not the volume's form. Each finding leaves through one
throw, `{erx_fat, Finding}`, caught at each exported entry; anything else the read
function raises propagates.
""".

-export([mount/2, mount/3, sector_runs/1, admission/2, info/1, layout/1, geometry/1, checked_clusters_max/0, check/1, check/3, root/1, walk/3, attr/1, list/2, read/4, key/1]).
-export([with_read/2, first/1, fold/4, entry_node/4, cluster_sectors/2, entry_slot/2, refreshed/2, with_contents/3,
         with_attributes/3]).
-export_type([fat/0, fat_node/0, finding/0, refusal/0, read_sector/0, read_run/0, dir/0, event/0]).

-include("generated/erx_abi.hrl").

-define(SECTOR, 512).
-include("erx_fat_entry.hrl").

-define(ENTRIES_PER_SECTOR, (?SECTOR div ?ENTRY)).
%% A short name's first byte 0x05 stands for 0xE5 (section 6.1).
-define(KANJI_E5, 16#05).
%% The boot sector's extended signature, behind which its serial and label lie.
-define(EXTENDED_BOOT, 16#29).
%% 1980-01-01T00:00:00Z, FAT's first time, in seconds since the UNIX epoch.
-define(FAT_EPOCH, 315532800).
%% The least entry that ends a chain (section 4.1).
-define(END_MARK_16, 16#fff8).
-define(END_MARK_32, 16#0ffffff8).
%% FAT32's largest count of clusters, whose numbers end below the bad mark,
%% 16#0ffffff7, and the one file-system version FAT32 defines, 0.0, as fsimg, the
%% server's oracle, admits them (lib/formats/fat/codec.c:191-201 and :221-223 at
%% fsimg b6c1ea2).
-define(CLUSTERS_MAX_32, 16#0ffffff5).
-define(VERSION_32, 0).
%% The value a bad cluster's entry holds (section 4.1).
-define(BAD_16, 16#fff7).
-define(BAD_32, 16#0ffffff7).
%% What the ownership check holds is arrays outside the heap, fixed in size before it
%% reads a sector, which the volume's memory bound counts at exactly that size; its
%% heap holds one sector or one run of the FAT (?RUN_MAX), the directory being walked
%% with its parent, and the walk's accumulator at a time. The two sets, one bit a
%% cluster each, stay within half of the bound, so the check holds at most 4,194,304
%% clusters.
-define(CHECKED_CLUSTERS_MAX, (?ERX_MEDIA_VOLUME_BYTES div 2 * 8 div 2)).
%% The stack of directories found and not yet walked, two 8-byte slots each, its
%% first cluster and its parent's, stays within an eighth of the bound: 16,384. The
%% rest of the bound holds the volume's heap.
-define(CHECK_PENDING_MAX, (?ERX_MEDIA_VOLUME_BYTES div 8 div 16)).
%% The longest run a read holds, of a file's data or of the FAT a walk or a pass of
%% the check reads, a thirty-second of the volume's memory bound (64 KiB of 2 MiB)
%% whatever its function would read.
-define(RUN_MAX, (?ERX_MEDIA_VOLUME_BYTES div 32 div ?SECTOR)).

-type read_sector() :: fun((non_neg_integer()) -> {ok, binary()} | {error, term()}).
%% Count sectors of the volume from First, one window request's worth at most.
-type read_run() :: fun((First :: non_neg_integer(), Count :: pos_integer()) -> {ok, binary()} | {error, term()}).
-type finding() :: not_its_volume | does_not_read | read_failed.
%% Why admission refuses a volume, the boot sector's first failed rule.
-type refusal() :: not_fat | fat12 | sector_size | no_clusters | fat32_fields | cluster_size | reserved
                 | fat_count | active_fat | longer_than_file | data_area | fat_size | version
                 | cluster_count | root.

%% The volume as its boot sector lays it out, in sectors from the placement's start.
%% root is FAT16's fixed root region, {fixed, FirstSector, Entries}, or FAT32's root
%% cluster. fat_start is the FAT the server reads, first_fat the first of the fats
%% copies of fat_sectors each; fsinfo is FAT32's FSInfo sector when the boot sector
%% names one in the reserved area.
-record(fat, {read :: read_run(),
              run_max :: pos_integer(),
              type :: 16 | 32,
              per_cluster :: pos_integer(),
              fat_start :: pos_integer(),
              first_fat :: pos_integer(),
              fats :: pos_integer(),
              fat_sectors :: pos_integer(),
              fsinfo :: pos_integer() | none,
              mirrored :: boolean(),
              hard_error :: boolean(),
              data_start :: pos_integer(),
              clusters :: pos_integer(),
              root :: {fixed, pos_integer(), pos_integer()} | pos_integer(),
              label :: binary() | none,
              media :: byte(),
              serial :: non_neg_integer() | none,
              clean :: boolean()}).

%% A file or directory: which it is, its key (root; a directory by its first
%% cluster, so two entries naming one directory name one key; a file by where its
%% entry lies, {file, ParentKey, Index}); its first cluster (0 for an empty file),
%% its size and its modification time; and for a file, where along its chain the
%% last read through the node reached, or none ("Reads").
-type key() :: root | {dir, pos_integer()} | {file, root | {dir, pos_integer()}, non_neg_integer()}.
-record(fat_node, {key :: key(),
                   kind :: dir | file,
                   first :: non_neg_integer() | root,
                   size :: non_neg_integer(),
                   mtime :: non_neg_integer(),
                   read_only :: boolean(),
                   chain = none :: none | position()}).

%% A file's chain position, {Index, Cluster, Looked}: the chain's Index-th cluster,
%% counted from 0, is Cluster, the last cluster a read reached; Looked is what the
%% loop checks found (check/4): `ends`, the chain ends; `long`, it runs on past
%% where its size ends, or loops; otherwise the budget of the last check.
-type position() :: {non_neg_integer(), pos_integer(), ends | long | non_neg_integer()}.

-opaque fat() :: #fat{}.
-opaque fat_node() :: #fat_node{}.

%% A directory as fold/4 answers it: its sectors in order, each of
%% ?ENTRIES_PER_SECTOR entries but the last of FAT16's root; its count of entries;
%% the index of its end marker, or its count when it has none; and its first
%% cluster, or fixed for FAT16's root, which cannot grow.
-type dir() :: #{sectors := tuple(), total := non_neg_integer(), end_at := non_neg_integer(),
                 cluster := pos_integer() | fixed}.
%% An entry as fold/4 meets it: deleted, a long-name entry, or a short entry with
%% what it names, {Name, Node, Start} with Start the index of the name's first
%% entry, or none when it names nothing the volume serves.
-type event() :: deleted | long | {short, erx_fat_entry:short(), {binary(), fat_node(), non_neg_integer()} | none}.

%% ---------------------------------------------------------------------------
%% The read path
%% ---------------------------------------------------------------------------

-doc """
The volume of a placement of Sectors sectors, read through Read: its admission
from the boot sector and its FAT's second entry.
""".
-spec mount(read_sector(), non_neg_integer()) -> {ok, fat()} | {error, finding()}.
mount(Read, Sectors) ->
    mount(sector_runs(Read), Sectors, 1).

-doc """
mount/2 of a volume read through ReadRun, which reads at most RunMax sectors in one
call: a file's data, as many of its sectors as lie in a row, and its chain's FAT
are read in runs of that length, so a medium that costs a round trip a read, as a
USB stick does, is not read a sector at a time.
""".
-spec mount(read_run(), non_neg_integer(), pos_integer()) -> {ok, fat()} | {error, finding()}.
mount(ReadRun, Sectors, RunMax) ->
    case guarded(fun() -> admit(ReadRun, RunMax, Sectors, run(ReadRun, 0, 1)) end) of
        {error, {not_its_volume, _Why}} -> {error, not_its_volume};
        Admitted -> Admitted
    end.

-doc """
Read, a function that reads one sector, as a read_run(): Count sectors read one at
a time, the first that does not answer 512 bytes the run's answer.
""".
-spec sector_runs(read_sector()) -> read_run().
sector_runs(Read) ->
    fun(First, Count) -> sectors_read(Read, First, First + Count, []) end.

sectors_read(_Read, End, End, Got) ->
    {ok, iolist_to_binary(lists:reverse(Got))};
sectors_read(Read, Sector, End, Got) ->
    case Read(Sector) of
        {ok, <<_:?SECTOR/binary>> = Bytes} -> sectors_read(Read, Sector + 1, End, [Bytes | Got]);
        {ok, _Short} -> {error, read_failed};
        Error -> Error
    end.

-doc """
mount/2 with the reason a volume is not admitted: the first rule of the module's
doc that its boot sector fails, which the checker (erx_fat_check) reports.
""".
-spec admission(read_sector(), non_neg_integer()) ->
          {ok, fat()} | {error, {not_its_volume, refusal()} | does_not_read | read_failed}.
admission(Read, Sectors) ->
    Runs = sector_runs(Read),
    guarded(fun() -> admit(Runs, 1, Sectors, run(Runs, 0, 1)) end).

-doc """
What the volume's status shows of it: its type, label, serial, its dirty and
hard-error flags and whether its FATs are mirrored, the last three what
erx_fat_alloc:writable/1 reads as the writable rule's fourth condition.
""".
-spec info(fat()) -> #{type := 16 | 32, label := binary() | none, serial := non_neg_integer() | none,
                       clean := boolean(), hard_error := boolean(), mirrored := boolean(),
                       cluster_bytes := pos_integer(), clusters := pos_integer()}.
info(#fat{type = Type, label = Label, serial = Serial, clean = Clean, hard_error = HardError,
          mirrored = Mirrored, per_cluster = PerCluster, clusters = Clusters}) ->
    #{type => Type, label => Label, serial => Serial, clean => Clean, hard_error => HardError,
      mirrored => Mirrored, cluster_bytes => PerCluster * ?SECTOR, clusters => Clusters}.

-doc """
Where the volume keeps what erx_fat_alloc writes: its FATs, the first first, its
count of clusters and FAT32's FSInfo sector; with the function that reads the
volume's sectors.
""".
-spec layout(fat()) -> erx_fat_alloc:layout().
layout(#fat{read = Read, run_max = RunMax, type = Type, first_fat = First, fats = Fats, fat_sectors = FatSectors,
            clusters = Clusters, fsinfo = FsInfo}) ->
    #{read => Read, run_max => RunMax, type => Type, fat_start => First, fats => Fats, fat_sectors => FatSectors,
      clusters => Clusters, fsinfo => FsInfo}.

-doc """
What the checker (erx_fat_check) reads of the volume beyond layout/1: its root
directory, FAT16's fixed region {fixed, FirstSector, Entries} or FAT32's root
cluster, and the boot sector's media byte, which a FAT's first entry repeats.
""".
-spec geometry(fat()) -> #{root := {fixed, pos_integer(), pos_integer()} | pos_integer(), media := byte()}.
geometry(#fat{root = Root, media = Media}) -> #{root => Root, media => Media}.

-doc "The most clusters the ownership check, check/1, examines; a larger volume is too_large.".
-spec checked_clusters_max() -> pos_integer().
checked_clusters_max() -> ?CHECKED_CLUSTERS_MAX.

-doc "The volume's root directory.".
-spec root(fat()) -> fat_node().
root(_Fat) ->
    #fat_node{key = root, kind = dir, first = root, size = 0, mtime = ?FAT_EPOCH, read_only = false}.

-doc "Which file or directory a node is, the same for as long as the volume is mounted.".
-spec key(fat_node()) -> key().
key(#fat_node{key = Key}) -> Key.

-doc "A node's kind, size, modification time in UNIX seconds, and read-only attribute.".
-spec attr(fat_node()) -> #{kind := dir | file, size := non_neg_integer(), mtime := non_neg_integer(),
                            read_only := boolean()}.
attr(#fat_node{kind = Kind, size = Size, mtime = Mtime, read_only = ReadOnly}) ->
    #{kind => Kind, size => Size, mtime => Mtime, read_only => ReadOnly}.

-doc "The entry of directory Dir named Name (see the module's doc), or `not_found`.".
-spec walk(fat_node(), binary(), fat()) -> {ok, fat_node()} | {error, not_found | not_dir | finding()}.
walk(#fat_node{kind = dir} = Dir, Name, Fat) ->
    guarded(fun() ->
                    Match = fold_dir(Dir, Fat, fun(_Index, {short, _, {Other, Node, _}}, M) ->
                                                       erx_fat_name:match(M, Other, Node);
                                                  (_Index, _Event, M) -> M
                                               end, erx_fat_name:match(Name)),
                    case erx_fat_name:matched(Match) of
                        none -> fail(not_found);
                        Node -> Node
                    end
            end);
walk(#fat_node{kind = file}, _Name, _Fat) ->
    {error, not_dir}.

-doc "Directory Dir's entries, each name with its node, in the order the volume holds them.".
-spec list(fat_node(), fat()) -> {ok, [{binary(), fat_node()}]} | {error, not_dir | finding()}.
list(#fat_node{kind = dir} = Dir, Fat) ->
    guarded(fun() -> entries(Dir, Fat) end);
list(#fat_node{kind = file}, _Fat) ->
    {error, not_dir}.

-doc """
At most Count bytes of file File from Offset, none past its size, and File holding
the chain position the read reached, from which a later read of the file through it
resumes ("Reads"). Only read/4 answers a node holding a position: every other
function that answers a node answers it with none, so no change of a file's chain
leaves its node one.
""".
-spec read(fat_node(), non_neg_integer(), non_neg_integer(), fat()) ->
          {ok, binary(), fat_node()} | {error, is_dir | finding()}.
read(#fat_node{kind = dir}, _Offset, _Count, _Fat) ->
    {error, is_dir};
read(#fat_node{size = Size} = File, Offset, Count, _Fat) when Offset >= Size; Count =:= 0 ->
    {ok, <<>>, File};
read(#fat_node{first = First, size = Size, chain = At} = File, Offset, Count, Fat = #fat{per_cluster = PerCluster}) ->
    Read = fun() ->
                   Bytes = PerCluster * ?SECTOR,
                   End = min(Size, Offset + Count),
                   Skip = Offset div Bytes,
                   {Chain, Position} = clusters(Fat, First, At, {Skip, (End - 1) div Bytes}, (Size - 1) div Bytes),
                   %% Only the sectors that hold the bytes asked for, from the chain's
                   %% From-th sector to its To-th.
                   From = (Offset - Skip * Bytes) div ?SECTOR,
                   To = (End - Skip * Bytes - 1) div ?SECTOR,
                   Data = iolist_to_binary([run(Fat#fat.read, Start, Sectors)
                                            || {Start, Sectors} <- data_runs(Fat, Chain, From, To)]),
                   {binary:copy(binary:part(Data, (Offset - Skip * Bytes) rem ?SECTOR, End - Offset)),
                    File#fat_node{chain = Position}}
           end,
    case guarded(Read) of
        {ok, {Answer, Reading}} -> {ok, Answer, Reading};
        {error, Finding} -> {error, Finding}
    end.

%% The From-th to the To-th sectors of the clusters of Chain, counted from the first
%% cluster's first sector, as runs {Start, Count} of contiguous sectors of at most
%% the volume's run_max each, in order.
data_runs(Fat = #fat{per_cluster = PerCluster, run_max = Max}, Chain, From, To) ->
    Pieces = [{cluster_start(Fat, Cluster) + max(From - I * PerCluster, 0),
               min(To - I * PerCluster, PerCluster - 1) - max(From - I * PerCluster, 0) + 1}
              || {I, Cluster} <- lists:enumerate(0, Chain)],
    lists:reverse(lists:foldl(fun(Piece, Runs) -> joined(Piece, Runs, Max) end, [], Pieces)).

%% Runs, last first, with the run {Start, Count} after them: joined to the last when
%% it follows it, cut at Max sectors a run.
joined({_Start, 0}, Runs, _Max) ->
    Runs;
joined({Start, Count}, [{Last, Had} | Runs], Max) when Last + Had =:= Start, Had < Max ->
    Taken = min(Count, Max - Had),
    joined({Start + Taken, Count - Taken}, [{Last, Had + Taken} | Runs], Max);
joined({Start, Count}, Runs, Max) ->
    joined({Start + min(Count, Max), Count - min(Count, Max)}, [{Start, min(Count, Max)} | Runs], Max).

-doc "The volume read through Read, the batch's view of it (erx_fat_dir).".
-spec with_read(fat(), read_run()) -> fat().
with_read(Fat, Read) -> Fat#fat{read = Read}.

-doc "A node's first cluster: 0 for an empty file, root for the root directory.".
-spec first(fat_node()) -> non_neg_integer() | root.
first(#fat_node{first = First}) -> First.

-doc "File File with first cluster First and size Size, as a removed file is kept by its server.".
-spec with_contents(fat_node(), non_neg_integer(), non_neg_integer()) -> fat_node().
with_contents(#fat_node{kind = file} = File, First, Size) -> File#fat_node{first = First, size = Size, chain = none}.

-doc """
File File modified at Mtime (UNIX seconds, as an entry holds it) and read-only
exactly when ReadOnly, as a removed file is kept by its server.
""".
-spec with_attributes(fat_node(), non_neg_integer(), boolean()) -> fat_node().
with_attributes(#fat_node{kind = file} = File, Mtime, ReadOnly) ->
    File#fat_node{mtime = Mtime, read_only = ReadOnly, chain = none}.

-doc """
The node a file's or directory's short entry Short names as entry Index of directory
Dir, as walk/3 over the volume read through Fat answers it once Dir holds the entry
there and its name.
""".
-spec entry_node(fat_node(), non_neg_integer(), erx_fat_entry:short(), fat()) -> fat_node().
entry_node(#fat_node{kind = dir, key = Parent}, Index, Short, Fat) -> short_node(Fat, Parent, Index, Short).

-doc """
Where file File's short entry lies, `{Sector, Offset}`: entry Index of the directory
its key names, whose sectors are followed afresh, so the slot is the one the volume
read through Fat holds.
""".
-spec entry_slot(fat_node(), fat()) -> {ok, {pos_integer(), non_neg_integer()}} | {error, finding()}.
entry_slot(#fat_node{key = {file, Parent, Index}}, Fat) ->
    guarded(fun() -> slot_of(Parent, Index, Fat) end).

-doc """
File File as the volume read through Fat holds its entry now: the same key, with its
entry's first cluster, size, time and read-only attribute. An entry that no longer
names a file is `does_not_read`.
""".
-spec refreshed(fat_node(), fat()) -> {ok, fat_node()} | {error, finding()}.
refreshed(#fat_node{key = {file, Parent, Index}} = File, Fat) ->
    guarded(fun() ->
                    {Sector, Offset} = slot_of(Parent, Index, Fat),
                    <<_:Offset/binary, Bytes:?ENTRY/binary, _/binary>> = run(Fat#fat.read, Sector, 1),
                    case erx_fat_entry:decode(Bytes) of
                        {short, Short} ->
                            erx_fat_entry:kind(Short) =:= file orelse fail(does_not_read),
                            File#fat_node{first = erx_fat_entry:first(Short, Fat#fat.type),
                                          size = maps:get(size, Short), mtime = erx_fat_entry:mtime(Short),
                                          read_only = erx_fat_entry:read_only(Short), chain = none};
                        _ -> fail(does_not_read)
                    end
            end).

%% Entry Index of the directory key Parent names: its sector and byte offset.
slot_of(Parent, Index, Fat) ->
    Dir = #fat_node{key = Parent, kind = dir, first = case Parent of root -> root; {dir, C} -> C end,
                    size = 0, mtime = ?FAT_EPOCH, read_only = false},
    {{_Counted, Found}, Total} = dir_fold(Dir, Fat, nth_sector(Index div ?ENTRIES_PER_SECTOR), {0, none}),
    Index < Total orelse fail(does_not_read),
    {Found, Index rem ?ENTRIES_PER_SECTOR * ?ENTRY}.

%% A dir_fold/4 step that finds the Wanted-th sector, counting from 0: its accumulator
%% is the count of sectors met and the one found, none until then.
nth_sector(Wanted) ->
    fun(Sector, _Entries, {Counted, _None}) when Counted =:= Wanted -> {Counted + 1, Sector};
       (_Sector, _Entries, {Counted, Found}) -> {Counted + 1, Found}
    end.

-doc "The sectors of data cluster Cluster, in order.".
-spec cluster_sectors(fat(), pos_integer()) -> {ok, [pos_integer()]} | {error, does_not_read}.
cluster_sectors(Fat = #fat{clusters = Clusters}, Cluster) ->
    guarded(fun() -> cluster_sectors_of(Fat, data_cluster(Clusters, Cluster)) end).

-doc """
Fun(Index, Event, Acc) folded over directory Dir's entries to its end marker, a
sector at a time (event()), with the directory as dir() answers it.
""".
-spec fold(fat_node(), fat(), fun((non_neg_integer(), event(), Acc) -> Acc), Acc) ->
          {ok, {Acc, dir()}} | {error, not_dir | finding()}.
fold(#fat_node{kind = dir} = Dir, Fat, Fun, Acc) ->
    guarded(fun() ->
                    Step = kept_step(entry_step(Fat, fun event/2)),
                    {{{_Phase, Cursor}, Sectors}, Total} =
                        dir_fold(Dir, Fat, Step, {{reading, cursor(Dir, Fat, Fun, Acc)}, []}),
                    #{index := End, acc := Folded} = Cursor,
                    {Folded, #{sectors => list_to_tuple(lists:reverse(Sectors)), total => Total,
                               end_at => End, cluster => dir_cluster(Dir, Fat)}}
            end);
fold(#fat_node{kind = file}, _Fat, _Fun, _Acc) ->
    {error, not_dir}.

guarded(Fun) ->
    try {ok, Fun()}
    catch throw:{?MODULE, Finding} -> {error, Finding}
    end.

fail(Finding) -> throw({?MODULE, Finding}).

%% ---------------------------------------------------------------------------
%% The volume
%% ---------------------------------------------------------------------------

%% The BIOS parameter block (section 3.1), then FAT16's tail or FAT32's (sections
%% 3.2 and 3.3), each destructured once. A FAT32 volume states its size and its
%% FAT's only in their 32-bit fields.
admit(Read, RunMax, Sectors, <<_:11/binary, ?SECTOR:16/little, PerCluster, Reserved:16/little, Fats,
                       RootEntries:16/little, Total16:16/little, Media, FatSize16:16/little, _:8/binary,
                       Total32:32/little, Tail/binary>> = Boot) ->
    Total = case Total16 of 0 -> Total32; _ -> Total16 end,
    Type = case erx_fat_read:boot_sector(Boot) of
               {fat, 16} -> 16;
               {fat, 32} when FatSize16 =:= 0, Total16 =:= 0 -> 32;
               {fat, 32} -> fail({not_its_volume, fat32_fields});
               {fat, 12} -> fail({not_its_volume, fat12});
               {fat, none} -> fail({not_its_volume, no_clusters});
               not_fat -> fail({not_its_volume, not_fat})
           end,
    #{fat_size := FatSectors, active := Active, root := RootCluster, serial := Serial, label := Label,
      version := Version, fsinfo := FsInfo, mirrored := Mirrored} = tail(Type, FatSize16, Tail),
    RootSector = Reserved + Fats * FatSectors,
    DataStart = RootSector + (RootEntries * ?ENTRY + ?SECTOR - 1) div ?SECTOR,
    Clusters = (Total - DataStart) div max(PerCluster, 1),
    admitted([{cluster_size, lists:member(PerCluster, [1, 2, 4, 8, 16, 32, 64, 128])},
              {reserved, Reserved >= 1}, {fat_count, Fats >= 1}, {active_fat, Active < Fats},
              {longer_than_file, Total =< Sectors}, {data_area, DataStart < Total}, {no_clusters, Clusters >= 1},
              {fat_size, FatSectors * ?SECTOR >= (Clusters + 2) * (Type div 8)},
              {version, Type =:= 16 orelse Version =:= ?VERSION_32},
              {cluster_count, Type =:= 16 orelse Clusters =< ?CLUSTERS_MAX_32}]),
    Root = case {Type, RootCluster} of
               {16, none} when RootEntries >= 1 -> {fixed, RootSector, RootEntries};
               {32, Cluster} when RootEntries =:= 0 -> data_cluster(Clusters, Cluster);
               _ -> fail({not_its_volume, root})
           end,
    Fat = #fat{read = Read, run_max = min(RunMax, ?RUN_MAX), type = Type, per_cluster = PerCluster, fat_start = Reserved + Active * FatSectors,
               first_fat = Reserved, fats = Fats, fat_sectors = FatSectors, mirrored = Mirrored,
               fsinfo = case FsInfo of N when N >= 1, N < Reserved -> N; _ -> none end,
               data_start = DataStart, clusters = Clusters, root = Root,
               label = Label, media = Media, serial = Serial, clean = true, hard_error = false},
    #{clean := Clean, hard_error := HardError} = erx_fat_alloc:volume_flags(Type, raw_entry(Fat, 1)),
    Fat#fat{clean = Clean, hard_error = HardError};
admit(_Read, _RunMax, _Sectors, Boot) ->
    case erx_fat_read:boot_sector(Boot) of
        not_fat -> fail({not_its_volume, not_fat});
        {fat, _Type} -> fail({not_its_volume, sector_size})
    end.

%% The rules, each {Reason, Holds}, in order: the first that fails is the refusal.
admitted(Rules) ->
    case lists:keyfind(false, 2, Rules) of
        false -> ok;
        {Reason, false} -> fail({not_its_volume, Reason})
    end.

%% FAT16's tail holds its serial and label; FAT32's its FAT size, mirroring flags
%% and root cluster before them. A FAT32 volume whose flags turn mirroring off
%% reads the FAT they name.
tail(16, FatSize16, <<_Drive, _, Signature, Serial:32/little, Label:11/binary, _/binary>>) ->
    identity(Signature, Serial, Label, #{fat_size => FatSize16, active => 0, root => none, version => 0,
                                         fsinfo => none, mirrored => true});
tail(32, _FatSize16, <<FatSize32:32/little, Flags:16/little, Version:16/little, Root:32/little, Info:16/little,
                       _Backup:16, _:12/binary, _Drive, _, Signature, Serial:32/little, Label:11/binary,
                       _/binary>>) ->
    Mirrored = Flags band 16#80 =:= 0,
    Active = case Mirrored of true -> 0; false -> Flags band 16#0f end,
    identity(Signature, Serial, Label, #{fat_size => FatSize32, active => Active, root => Root, version => Version,
                                         fsinfo => Info, mirrored => Mirrored}).

%% The serial and label behind the extended signature. The label is text a status
%% line shows, so one holding a control character is none, as an empty one is.
identity(?EXTENDED_BOOT, Serial, Label, Tail) ->
    Text = short_text(Label),
    Shown = Text =/= <<>> andalso Text =/= <<"NO NAME">>
        andalso not lists:any(fun(C) -> C < 16#20 end, unicode:characters_to_list(Text)),
    Tail#{serial => Serial, label => case Shown of true -> Text; false -> none end};
identity(_Signature, _Serial, _Label, Tail) ->
    Tail#{serial => none, label => none}.

%% The value of Cluster's entry in the FAT the server reads.
raw_entry(#fat{read = Read, type = Type, fat_start = FatStart}, Cluster) ->
    {Index, Offset} = erx_fat_alloc:entry_place(Type, Cluster),
    <<_:Offset/binary, Entry:Type/little, _/binary>> = run(Read, FatStart + Index, 1),
    Entry.

%% Cluster, when it is one of the Clusters clusters of the data area, the one check
%% every cluster a walk reaches passes: the root directory's first, a directory
%% entry's first and every link. A free, reserved or bad entry is none, and breaks
%% its chain.
data_cluster(Clusters, Cluster) ->
    case data_area(Clusters, Cluster) of
        true -> Cluster;
        false -> fail(does_not_read)
    end.

%% Whether Cluster is one of the Clusters clusters of the data area. No end-of-chain
%% mark is: FAT16 has fewer than 16#fff6 clusters and FAT32 at most 16#0ffffff5.
data_area(Clusters, Cluster) when is_integer(Cluster), Cluster >= 2, Cluster < Clusters + 2 -> true;
data_area(_Clusters, _Cluster) -> false.

%% What entry Entry links to: end of chain, or the next cluster of the data area.
link_of(#fat{type = Type, clusters = Clusters}, Entry) ->
    case Entry band mask(Type) of
        Mark when Type =:= 16, Mark >= ?END_MARK_16; Type =:= 32, Mark >= ?END_MARK_32 -> end_of_chain;
        Next -> data_cluster(Clusters, Next)
    end.

mask(16) -> 16#ffff;
mask(32) -> 16#0fffffff.

%% The clusters of the chain from First from its Skip-th to its Last-th, counted from
%% 0, first to last, and the position the walk reached, the Last-th; FileLast is the
%% last cluster the file's size takes. The walk resumes from At, the position an
%% earlier read through the same chain reached, when Skip is not before it, since
%% that read followed every link up to it; otherwise it starts at First. Last at or
%% past as many clusters as the volume has, a chain that ends before Last, and one
%% the loop check refuses (unlooped/4) are does_not_read. The skipped clusters are
%% followed, not kept, and the FAT is read a run at a time (cached_entry/4), each
%% run for the links the walk and its check still follow.
clusters(#fat{clusters = Clusters}, _First, _At, {_Skip, Last}, _FileLast) when Last >= Clusters ->
    fail(does_not_read);
clusters(Fat, First, At, {Skip, Last}, FileLast) ->
    {Index, Cluster, Looked} = case At of
                                   {Reached, _, _} when Reached =< Skip -> At;
                                   {_, _, Checked} -> {0, data_cluster(Fat#fat.clusters, First), Checked};
                                   none -> {0, data_cluster(Fat#fat.clusters, First), 0}
                               end,
    Check = check(Fat, Last, Looked, FileLast),
    {Kept, Mark, Cache} = kept(Fat, Cluster, Index, Skip, {Last, checked_entries(Check)}, none, []),
    {Kept, {Last, Mark, unlooped(Fat, Mark, Check, Cache)}}.

%% Cluster, the Index-th of the chain counted from 0, and the clusters after it to the
%% Last-th, each kept from the Skip-th on: the clusters kept, the Last-th, Mark, and
%% the run of the FAT read last. Got holds those kept before Cluster, last first, and
%% Cache the run read last (cached_link/4), read for the links still to follow and
%% the Extra entries the check reads next.
kept(_Fat, Cluster, Last, _Skip, {Last, _Extra}, Cache, Got) ->
    {lists:reverse([Cluster | Got]), Cluster, Cache};
kept(Fat, Cluster, Index, Skip, {Last, Extra} = Reach, Cache, Got) ->
    case cached_link(Fat, Cluster, Last - Index + Extra, Cache) of
        {end_of_chain, _} -> fail(does_not_read);
        {Next, Cache1} when Index >= Skip -> kept(Fat, Next, Index + 1, Skip, Reach, Cache1, [Cluster | Got]);
        {Next, Cache1} -> kept(Fat, Next, Index + 1, Skip, Reach, Cache1, Got)
    end.

%% The loop check of a walk to the Last-th cluster of a chain, Mark, which refuses
%% the walk when the chain met a cluster twice by Mark. When the i-th and the j-th
%% clusters are one, i < j =< Last, the chain from the i-th on repeats every j - i
%% links, at most Last, and Mark lies in that loop, so it comes round again within
%% Last links: the check follows Last links on from Mark, and stops early, accepted,
%% at a link out of the data area, an end of chain among them, since every link of a
%% loop is a data cluster. Holding one cluster, it refuses every loop the read
%% reaches. A walk that resumed from a position owes the same check, since the bound
%% counts the links from the chain's first cluster to Mark, Last, not those the walk
%% followed.
%%
%% Looked is what the checks of earlier reads found on the same chain, and the
%% budget, the links this check follows, is never less than Last, so it refuses
%% exactly what a check of Last links refuses; the links past the Last-th only look
%% for the chain's end. `ends`: a check met a link out of the data area, so the chain
%% ends and holds no loop, and nothing is followed. `long`: a check followed the
%% links to where the file's size ends, Ahead links on from Mark, or as many as the
%% volume has clusters, and the chain ran on, or it met Mark again past Last, so the
%% chain loops; no end is to be found, and the budget is Last, what every check
%% cost before positions. Otherwise twice the budget before, at most one more than
%% the file has clusters, or than the volume has. So an honest file read in order is
%% found loop-free within about the logarithm of its clusters' reads, its checks
%% following at most about twice its chain in all, and no chain makes a check follow
%% more than twice Last links for more than about that many reads. check/4 answers
%% `ends` or {Last, Budget, Ahead, Spent}, Spent what the check answers when it
%% follows its whole budget.
check(_Fat, _Last, ends, _FileLast) ->
    ends;
check(_Fat, Last, long, FileLast) ->
    {Last, Last, FileLast - Last + 1, long};
check(#fat{clusters = Clusters}, Last, Looked, FileLast) ->
    Budget = min(min(Clusters, FileLast + 1), max(Last, 2 * Looked)),
    Ahead = FileLast - Last + 1,
    {Last, Budget, Ahead, case Budget >= min(Ahead, Clusters) of true -> long; false -> Budget end}.

%% The entries the check reads first, from Mark's on: those to the end of a chain the
%% file's size takes, within its budget.
checked_entries(ends) -> 0;
checked_entries({_Last, Budget, Ahead, _Spent}) -> min(Budget, Ahead).

%% The check: `ends`, `long` or its budget.
unlooped(_Fat, _Mark, ends, _Cache) ->
    ends;
unlooped(Fat, Mark, Bounds, Cache) ->
    looked(Fat, Mark, Mark, 1, Bounds, Cache).

%% Cluster, Step links on from Mark, followed on to Budget links. Its FAT is read for
%% the links to the end of a chain the file's size takes, Ahead links on from Mark,
%% and past it for the rest of the budget, so the check of a read near a file's end
%% reads no run past the chain's last entry.
looked(_Fat, _Mark, _Cluster, Step, {_Last, Budget, _Ahead, Spent}, _Cache) when Step > Budget ->
    Spent;
looked(Fat = #fat{type = Type, clusters = Clusters}, Mark, Cluster, Step, {Last, Budget, Ahead, _} = Bounds, Cache) ->
    Need = case Step =< Ahead of
               true -> min(Budget, Ahead) - Step + 1;
               false -> Budget - Step + 1
           end,
    {Entry, Cache1} = cached_entry(Fat, Cluster, Need, Cache),
    Next = Entry band mask(Type),
    case data_area(Clusters, Next) of
        false -> ends;
        true when Next =:= Mark, Step =< Last -> fail(does_not_read);
        true when Next =:= Mark -> long;
        true -> looked(Fat, Mark, Next, Step + 1, Bounds, Cache1)
    end.

%% Cluster's link, end of chain or the next cluster of the data area (link_of/2), and the
%% run of the FAT it lies in (cached_entry/4), read for the Need links still to follow.
cached_link(Fat, Cluster, Need, Cache) ->
    {Entry, Cache1} = cached_entry(Fat, Cluster, Need, Cache),
    {link_of(Fat, Entry), Cache1}.

%% Cluster's entry, and the run of FAT sectors it lies in, kept for the next entry
%% (erx_fat_alloc:run_entry/4); the run lives only as long as the walk. A miss reads
%% the sectors the Need entries from Cluster's on fill when they lie in a row, as a
%% file's chain mostly does, at most a run: a walk that follows sixteen links reads
%% one sector or two, not a run.
cached_entry(#fat{read = Read, type = Type, fat_start = FatStart, fat_sectors = FatSectors, run_max = Max},
             Cluster, Need, Cache) ->
    {_Index, Offset} = erx_fat_alloc:entry_place(Type, Cluster),
    Sectors = (Offset + Need * (Type div 8) + ?SECTOR - 1) div ?SECTOR,
    case erx_fat_alloc:run_entry(Read, {Type, FatStart, FatSectors, min(Max, Sectors)}, Cluster, Cache) of
        {ok, Entry, Cache1} -> {Entry, Cache1};
        {error, read_failed} -> fail(read_failed)
    end.

%% The first sector of data cluster Cluster.
cluster_start(#fat{data_start = DataStart, per_cluster = PerCluster}, Cluster) ->
    DataStart + (Cluster - 2) * PerCluster.

cluster_sectors_of(Fat = #fat{per_cluster = PerCluster}, Cluster) ->
    First = cluster_start(Fat, Cluster),
    lists:seq(First, First + PerCluster - 1).


%% ---------------------------------------------------------------------------
%% The ownership check
%% ---------------------------------------------------------------------------

-doc """
The ownership check a writable mount runs before it writes anything
(docs/design-storage.md, "The ownership check"): `ok` when the volume's names and
chains form one tree; `{read_only, too_large}` for a volume of more than
?CHECKED_CLUSTERS_MAX clusters, read not at all; `{read_only, tree}` for a
finding; `{error, read_failed}` when a sector does not read. The whole check reads
the volume through ReadRun, never through Fat's own function: the FAT in runs of at
most Max sectors, and at most ?RUN_MAX, so a medium that costs a round trip a read,
as a USB stick does, is not read a sector at a time; its directories a sector at a
time.
""".
-spec check(fat(), read_run(), pos_integer()) -> ok | {read_only, too_large | tree} | {error, read_failed}.
check(#fat{clusters = Clusters}, _ReadRun, _Max) when Clusters > ?CHECKED_CLUSTERS_MAX ->
    {read_only, too_large};
check(Volume = #fat{clusters = Clusters}, ReadRun, Max) ->
    Fat = with_read(Volume, ReadRun),
    Sets = {bits(Clusters), bits(Clusters)},
    Runs = {ReadRun, min(Max, ?RUN_MAX)},
    try
        fat_pass(Fat, Runs, fun(Cluster, Value) -> linked_once(Fat, Sets, Cluster, Value) end),
        names_pass(Fat, Sets),
        fat_pass(Fat, Runs, fun(Cluster, Value) -> held_allocated(Fat, Sets, Cluster, Value) end)
    catch
        throw:{?MODULE, read_failed} -> {error, read_failed};
        throw:{?MODULE, too_large} -> {read_only, too_large};
        throw:{?MODULE, _Tree} -> {read_only, tree}
    end.

-doc "check/3 of Fat read through its own function, in the runs it was mounted with.".
-spec check(fat()) -> ok | {read_only, too_large | tree} | {error, read_failed}.
check(Fat = #fat{read = Read, run_max = RunMax}) ->
    check(Fat, Read, RunMax).

%% Fun applied to every cluster of the data area with its entry's value, the FAT the
%% server reads taken from start to end in runs, {ReadRun, Max}, of at most Max
%% sectors. The pass holds one run and the next cluster's number and builds nothing,
%% so it needs the same memory whatever the volume's size.
fat_pass(Fat = #fat{clusters = Clusters}, Runs, Fun) ->
    fat_pass(Fat, Runs, Fun, 2, Clusters + 2).

%% The clusters from Cluster up to End, End not among them: those whose entries the
%% run from the sector holding Cluster's entry holds, then the rest. A run ends at
%% the sector holding End - 1's entry, inside the FAT, which mount/2 admitted as
%% holding an entry for every cluster; no entry straddles two sectors.
fat_pass(_Fat, _Runs, _Fun, End, End) ->
    ok;
fat_pass(Fat = #fat{type = Type, fat_start = Start}, Runs = {ReadRun, Max}, Fun, Cluster, End) ->
    {Index, Skip} = erx_fat_alloc:entry_place(Type, Cluster),
    {Last, _} = erx_fat_alloc:entry_place(Type, End - 1),
    Count = min(Max, Last - Index + 1),
    Next = min(End, Cluster + (Count * ?SECTOR - Skip) * 8 div Type),
    Bytes = (Next - Cluster) * Type div 8,
    <<_:Skip/binary, Entries:Bytes/binary, _/binary>> = run(ReadRun, Start + Index, Count),
    fat_entries(Entries, Type, Cluster, Fun),
    fat_pass(Fat, Runs, Fun, Next, End).

%% Count sectors from First, read through ReadRun; anything but exactly their bytes is
%% read_failed.
run(ReadRun, First, Count) ->
    Size = Count * ?SECTOR,
    case ReadRun(First, Count) of
        {ok, <<Bytes:Size/binary>>} -> Bytes;
        _ -> fail(read_failed)
    end.

%% Fun applied to each entry of Entries, the first Cluster's.
fat_entries(<<>>, _Type, _Cluster, _Fun) ->
    ok;
fat_entries(Entries, Type, Cluster, Fun) ->
    <<Entry:Type/little, Rest/binary>> = Entries,
    Fun(Cluster, Entry band mask(Type)),
    fat_entries(Rest, Type, Cluster + 1, Fun).

%% What an entry holds: free, bad, the end of a chain, a link to a cluster of the
%% data area, or a value the specification gives no entry (section 4.1).
entry_kind(#fat{type = Type, clusters = Clusters}, Value) ->
    case Value of
        0 -> free;
        _ when Type =:= 16, Value =:= ?BAD_16; Type =:= 32, Value =:= ?BAD_32 -> bad;
        _ when Type =:= 16, Value >= ?END_MARK_16; Type =:= 32, Value >= ?END_MARK_32 -> end_of_chain;
        _ when Value >= 2, Value < Clusters + 2 -> {to, Value};
        _ -> invalid
    end.

%% The first pass: every cluster an entry links to marked once.
linked_once(Fat, {Linked, _Named}, _Cluster, Value) ->
    case entry_kind(Fat, Value) of
        {to, Next} -> mark(Linked, Next) andalso fail(tree);
        invalid -> fail(tree);
        _ -> ok
    end.

%% The third pass: a cluster a chain or a name reaches holds neither free nor bad.
held_allocated(Fat, {Linked, Named}, Cluster, Value) ->
    Held = marked(Linked, Cluster) orelse marked(Named, Cluster),
    Held andalso lists:member(entry_kind(Fat, Value), [free, bad]) andalso fail(tree).

%% The second pass: the directories walked from the root, FAT32's root cluster
%% named first, those found and not yet walked held on a stack of ?CHECK_PENDING_MAX
%% places outside the heap.
names_pass(Fat = #fat{root = Root}, Sets) ->
    is_integer(Root) andalso named(Fat, Sets, Root),
    Stack = atomics:new(2 * ?CHECK_PENDING_MAX, [{signed, false}]),
    directories(Fat, Sets, Stack, directory(Fat, Sets, Stack, root, 0, 0)).

%% Each directory on Stack once, Depth of them, the last pushed first.
directories(_Fat, _Sets, _Stack, 0) ->
    ok;
directories(Fat, Sets, Stack, Depth) ->
    Dir = atomics:get(Stack, 2 * Depth - 1),
    Parent = atomics:get(Stack, 2 * Depth),
    directories(Fat, Sets, Stack, directory(Fat, Sets, Stack, Dir, Parent, Depth - 1)).

%% Directory Dir walked with Depth directories below it on Stack, and the depth its
%% subdirectories leave: Dir is root or a subdirectory's first cluster, and Parent
%% the cluster its `..` names, 0 for the root (section 6.1). A subdirectory holds
%% both its dot entries.
directory(Fat, Sets, Stack, Dir, Parent, Depth) ->
    Node = #fat_node{key = root, kind = dir, first = Dir, size = 0, mtime = ?FAT_EPOCH, read_only = false},
    {#{dot := Dot, dotdot := DotDot, depth := Pushed}, _Total} =
        fold_entries(Node, Fat,
                     fun(Entry, Acc = #{index := Index}) -> (owned(Fat, Sets, Dir, Parent, Entry, Acc))#{index := Index + 1} end,
                     #{dot => false, dotdot => false, stack => Stack, depth => Depth, index => 0}),
    Dir =:= root orelse (Dot andalso DotDot) orelse fail(tree),
    Pushed.

%% One entry of directory Dir: a name's first cluster named, a subdirectory pushed,
%% and a subdirectory's `.` and `..`, its first two entries as the specification
%% places them, matched against its own first cluster and its parent's. Deleted, long-name and label entries hold no cluster (sections 6 and
%% 7), and the root has no dot entries, so any it holds are not read.
owned(Fat = #fat{type = Type}, Sets, Dir, Parent, {short, Short = #{name := Name}}, Acc = #{index := Index}) ->
    First = erx_fat_entry:first(Short, Type),
    case {Name, erx_fat_entry:kind(Short)} of
        {_, label} -> Acc;
        {_, _} when Dir =:= root, Name =:= ?DOT orelse Name =:= ?DOTDOT -> Acc;
        {?DOT, _} -> (Index =:= 0 andalso First =:= Dir) orelse fail(tree), Acc#{dot := true};
        {?DOTDOT, _} -> (Index =:= 1 andalso First =:= Parent) orelse fail(tree), Acc#{dotdot := true};
        {_, dir} -> named(Fat, Sets, First), pushed(First, number(Dir), Acc);
        {_, file} when First =:= 0 -> Acc;
        {_, file} -> named(Fat, Sets, First), Acc
    end;
owned(_Fat, _Sets, _Dir, _Parent, _Unnamed, Acc) ->
    Acc.

%% Directory Dir, whose `..` names Parent, pushed on the stack; a stack already full
%% is too_large.
pushed(_Dir, _Parent, #{depth := Depth}) when Depth >= ?CHECK_PENDING_MAX ->
    fail(too_large);
pushed(Dir, Parent, Acc = #{stack := Stack, depth := Depth}) ->
    ok = atomics:put(Stack, 2 * Depth + 1, Dir),
    ok = atomics:put(Stack, 2 * Depth + 2, Parent),
    Acc#{depth := Depth + 1}.

%% The cluster a directory's children's `..` entries name.
number(root) -> 0;
number(Cluster) -> Cluster.

%% First, a name's first cluster: a cluster of the volume, so never 0, which no
%% subdirectory's entry may give, that no entry links to and no other name gives.
named(#fat{clusters = Clusters}, {Linked, Named}, First) ->
    First >= 2 andalso First < Clusters + 2 orelse fail(tree),
    marked(Linked, First) andalso fail(tree),
    mark(Named, First) andalso fail(tree).

%% A set of clusters, one bit each, local to one check.
bits(Clusters) -> atomics:new((Clusters + 63) div 64, [{signed, false}]).

%% Cluster added to Set; whether Set held it before.
mark(Set, Cluster) ->
    {Word, Bit} = bit(Cluster),
    Old = atomics:get(Set, Word),
    ok = atomics:put(Set, Word, Old bor Bit),
    Old band Bit =/= 0.

marked(Set, Cluster) ->
    {Word, Bit} = bit(Cluster),
    atomics:get(Set, Word) band Bit =/= 0.

bit(Cluster) -> {(Cluster - 2) div 64 + 1, 1 bsl ((Cluster - 2) rem 64)}.

%% ---------------------------------------------------------------------------
%% Directories
%% ---------------------------------------------------------------------------

%% Fun(Sector, Entries, Acc) folded over directory Dir's sectors in order, Entries the
%% count of the directory's entries a sector holds, and the directory's count of
%% entries: {Acc, Total}. FAT16's root is its fixed region; any other directory is its
%% cluster chain, followed a link at a time to its end of chain within the clusters
%% ?DIR_ENTRIES_MAX entries fill, each link a cluster of the data area. A chain that
%% loops never reaches its end, so it runs out of clusters and is does_not_read, as
%% one that leaves the data area is. The walk holds one cluster's number and builds
%% nothing, so it needs the same memory whatever the directory's size; a cluster's
%% sectors are folded before its link is read.
dir_fold(#fat_node{first = root}, #fat{root = {fixed, First, Count}}, Fun, Acc) ->
    {region_fold(First, Count, Fun, Acc), Count};
dir_fold(#fat_node{first = root}, Fat = #fat{root = Cluster}, Fun, Acc) ->
    chain_fold(Fat, Cluster, Fun, Acc);
dir_fold(#fat_node{first = First}, Fat, Fun, Acc) ->
    chain_fold(Fat, First, Fun, Acc).

chain_fold(Fat = #fat{per_cluster = PerCluster, clusters = Clusters}, First, Fun, Acc) ->
    Max = min(Clusters, max(1, (?DIR_ENTRIES_MAX * ?ENTRY) div (PerCluster * ?SECTOR))),
    links_fold(Fat, data_cluster(Clusters, First), 1, Max, Fun, Acc, none).

%% Cluster, the Taken-th of a chain of at most Max, folded, then the rest of the chain,
%% its FAT read a run at a time through Cache (cached_entry/4).
links_fold(Fat = #fat{per_cluster = PerCluster}, Cluster, Taken, Max, Fun, Acc, Cache) ->
    Entries = PerCluster * ?ENTRIES_PER_SECTOR,
    Folded = region_fold(cluster_start(Fat, Cluster), Entries, Fun, Acc),
    case cached_link(Fat, Cluster, Max - Taken + 1, Cache) of
        {end_of_chain, _} -> {Folded, Taken * Entries};
        {_Next, _} when Taken =:= Max -> fail(does_not_read);
        {Next, Cache1} -> links_fold(Fat, Next, Taken + 1, Max, Fun, Folded, Cache1)
    end.

%% Fun folded over the sectors from Sector on that hold Left entries.
region_fold(_Sector, 0, _Fun, Acc) ->
    Acc;
region_fold(Sector, Left, Fun, Acc) ->
    Entries = min(?ENTRIES_PER_SECTOR, Left),
    region_fold(Sector + 1, Left - Entries, Fun, Fun(Sector, Entries, Acc)).

%% Fun(Entry, Acc) folded over directory Dir's entries, each decoded, a sector read at a
%% time, to its end marker or its last entry, and the directory's count of entries:
%% {Acc, Total}. The walk of its sectors goes on to their end without reading them, so a
%% chain the read path refuses is refused whatever its entries hold.
fold_entries(Dir, Fat, Fun, Acc) ->
    {{_Phase, Folded}, Total} = dir_fold(Dir, Fat, entry_step(Fat, Fun), {reading, Acc}),
    {Folded, Total}.

%% Step, a dir_fold/4 step, with each sector's number kept as well: the accumulator
%% is {State, Kept}, Step's own and the sectors met so far, last first.
kept_step(Step) ->
    fun(Sector, Entries, {State, Kept}) -> {Step(Sector, Entries, State), [Sector | Kept]} end.

%% The step of fold_entries/4 for one sector, whose accumulator is {reading, Acc} or
%% {ended, Acc}: its entries folded while the directory has not ended.
entry_step(#fat{read = Read}, Fun) ->
    fun(_Sector, _Entries, {ended, _Acc} = Ended) -> Ended;
       (Sector, Entries, {reading, Acc}) -> entries_of(run(Read, Sector, 1), Entries, Fun, Acc)
    end.

entries_of(_Bytes, 0, _Fun, Acc) ->
    {reading, Acc};
entries_of(<<Bytes:?ENTRY/binary, Rest/binary>>, Left, Fun, Acc) ->
    case erx_fat_entry:decode(Bytes) of
        end_of_directory -> {ended, Acc};
        Entry -> entries_of(Rest, Left - 1, Fun, Fun(Entry, Acc))
    end.

%% A directory's entries, each name with its node, in order.
entries(Dir, Fat) ->
    Got = fold_dir(Dir, Fat, fun(_Index, {short, _, {Name, Node, _}}, Acc) -> [{Name, Node} | Acc];
                                (_Index, _Event, Acc) -> Acc
                             end, []),
    lists:reverse(Got).

%% Fun folded over a directory's entries through one cursor (cursor/4), to its end
%% marker.
fold_dir(Dir, Fat, Fun, Acc) ->
    {#{acc := Folded}, _Total} = fold_entries(Dir, Fat, fun event/2, cursor(Dir, Fat, Fun, Acc)),
    Folded.

%% The cursor fold_dir/4 and fold/4 move over a directory's entries: the step Fun and
%% its accumulator, the index of the next entry, which ends at the end marker's, and
%% Long, the long name being gathered across entries and sectors, none or
%% {long, Next, Sum, Parts, Start}: the order number the next entry must carry, the
%% checksum all carry, the parts read so far, first part first, and the index of its
%% first entry.
cursor(#fat_node{key = Parent}, Fat, Fun, Acc) ->
    #{fat => Fat, parent => Parent, step => Fun, index => 0, long => none, acc => Acc}.

%% Fun fed one entry, the long name gathered so far moved on, the cursor at the next
%% entry.
event(Entry, Cursor = #{index := Index, long := Long, step := Fun, acc := Acc}) ->
    {Event, Next} = case Entry of
                        deleted -> {deleted, none};
                        bad_long -> {long, none};
                        {long, Order, Last, Sum, Part} -> {long, long_part(Order, Last, Sum, Part, Long, Index)};
                        {short, Short} -> {{short, Short, listed(Short, Long, Cursor)}, none}
                    end,
    Cursor#{long := Next, acc := Fun(Index, Event, Acc), index := Index + 1}.

%% A directory's first cluster, as dir() answers it: fixed for FAT16's root.
dir_cluster(#fat_node{first = root}, #fat{root = {fixed, _, _}}) -> fixed;
dir_cluster(#fat_node{first = root}, #fat{root = Cluster}) -> Cluster;
dir_cluster(#fat_node{first = First}, _Fat) -> First.

%% What short entry Short names, after long name Long: {Name, Node, Start}, or none
%% for a label, a dot entry or a name the volume may not serve.
listed(Short = #{name := Bytes, flags := Case}, Long, #{fat := Fat, parent := Parent, index := Index}) ->
    Kind = erx_fat_entry:kind(Short),
    case Kind =/= label andalso binary:first(Bytes) =/= $. andalso name(Bytes, Case, Long, Index) of
        {Name, Start} -> {Name, short_node(Fat, Parent, Index, Short), Start};
        _ -> none
    end.

%% The node short entry Short, a file's or a directory's, names as entry Index of the
%% directory keyed Parent.
short_node(Fat, Parent, Index, Short) ->
    Kind = erx_fat_entry:kind(Short),
    First = erx_fat_entry:first(Short, Fat#fat.type),
    #fat_node{key = node_key(Fat, Kind, First, Parent, Index), kind = Kind, first = First,
              size = case Kind of file -> maps:get(size, Short); dir -> 0 end,
              mtime = erx_fat_entry:mtime(Short), read_only = erx_fat_entry:read_only(Short)}.

node_key(#fat{root = First}, dir, First, _Parent, _Index) -> root;
node_key(_Fat, dir, First, _Parent, _Index) -> {dir, First};
node_key(_Fat, file, _First, Parent, Index) -> {file, Parent, Index}.

%% A long name's entries run from its last, flagged, down to order number 1, each
%% with the same checksum; any other entry starts the gathering again or drops it.
long_part(Order, true, Sum, Part, _Long, Index) when Order >= 1 ->
    {long, Order - 1, Sum, [Part], Index};
long_part(Order, false, Sum, Part, {long, Order, Sum, Parts, Start}, _Index) when Order >= 1 ->
    {long, Order - 1, Sum, [Part | Parts], Start};
long_part(_Order, _Last, _Sum, _Part, _Long, _Index) ->
    none.

%% The entry's name with the index of its first entry: its long name when one
%% complete, matching and valid precedes it, else its short name at Index, and none
%% when neither is a name the volume may serve.
name(Short, Case, {long, 0, Sum, Parts, Start}, Index) ->
    case Sum =:= erx_fat_name:checksum(Short) andalso long_name(iolist_to_binary(Parts)) of
        Name when is_binary(Name) -> {Name, Start};
        _ -> name(Short, Case, none, Index)
    end;
name(Short, Case, _Long, Index) ->
    case erx_fat_name:valid(short_name(Short, Case)) of
        none -> none;
        Name -> {Name, Index}
    end.

%% The UTF-16 code units up to the terminating zero, as UTF-8.
long_name(Units) ->
    Text = take_units(Units, <<>>),
    case unicode:characters_to_binary(Text, {utf16, little}, utf8) of
        Name when is_binary(Name), byte_size(Name) =< 255 -> erx_fat_name:valid(Name);
        _ -> none
    end.

take_units(<<0:16, _/binary>>, Got) -> Got;
take_units(<<Unit:2/binary, Rest/binary>>, Got) -> take_units(Rest, <<Got/binary, Unit/binary>>);
take_units(<<>>, Got) -> Got.

%% An 8.3 name: its base and extension, trailing spaces dropped, each lower-cased
%% when its case flag says so, and joined by a period when the extension is not
%% empty. A first byte 0x05 stands for 0xE5.
short_name(<<?KANJI_E5, Rest:10/binary>>, Case) ->
    short_name(<<16#e5, Rest/binary>>, Case);
short_name(<<Base:8/binary, Extension:3/binary>>, Case) ->
    B = cased(short_text(Base), Case band ?LOWER_BASE),
    case cased(short_text(Extension), Case band ?LOWER_EXTENSION) of
        <<>> -> B;
        E -> <<B/binary, $., E/binary>>
    end.

cased(Text, 0) -> Text;
cased(Text, _) -> << <<(case C of _ when C >= $A, C =< $Z -> C + 32; _ -> C end)/utf8>> || <<C/utf8>> <= Text >>.

%% Bytes of a short name or label as code page 437, trailing spaces and NULs dropped.
short_text(Bytes) ->
    Trimmed = trim_spaces(Bytes, byte_size(Bytes)),
    << <<(cp437(Byte))/utf8>> || <<Byte>> <= Trimmed >>.

-define(CP437_HIGH,
        {16#00c7, 16#00fc, 16#00e9, 16#00e2, 16#00e4, 16#00e0, 16#00e5, 16#00e7, 16#00ea, 16#00eb, 16#00e8,
         16#00ef, 16#00ee, 16#00ec, 16#00c4, 16#00c5, 16#00c9, 16#00e6, 16#00c6, 16#00f4, 16#00f6, 16#00f2,
         16#00fb, 16#00f9, 16#00ff, 16#00d6, 16#00dc, 16#00a2, 16#00a3, 16#00a5, 16#20a7, 16#0192, 16#00e1,
         16#00ed, 16#00f3, 16#00fa, 16#00f1, 16#00d1, 16#00aa, 16#00ba, 16#00bf, 16#2310, 16#00ac, 16#00bd,
         16#00bc, 16#00a1, 16#00ab, 16#00bb, 16#2591, 16#2592, 16#2593, 16#2502, 16#2524, 16#2561, 16#2562,
         16#2556, 16#2555, 16#2563, 16#2551, 16#2557, 16#255d, 16#255c, 16#255b, 16#2510, 16#2514, 16#2534,
         16#252c, 16#251c, 16#2500, 16#253c, 16#255e, 16#255f, 16#255a, 16#2554, 16#2569, 16#2566, 16#2560,
         16#2550, 16#256c, 16#2567, 16#2568, 16#2564, 16#2565, 16#2559, 16#2558, 16#2552, 16#2553, 16#256b,
         16#256a, 16#2518, 16#250c, 16#2588, 16#2584, 16#258c, 16#2590, 16#2580, 16#03b1, 16#00df, 16#0393,
         16#03c0, 16#03a3, 16#03c3, 16#00b5, 16#03c4, 16#03a6, 16#0398, 16#03a9, 16#03b4, 16#221e, 16#03c6,
         16#03b5, 16#2229, 16#2261, 16#00b1, 16#2265, 16#2264, 16#2320, 16#2321, 16#00f7, 16#2248, 16#00b0,
         16#2219, 16#00b7, 16#221a, 16#207f, 16#00b2, 16#25a0, 16#00a0}).

trim_spaces(Bytes, Size) when Size > 0, binary_part(Bytes, Size - 1, 1) =:= <<" ">>;
                              Size > 0, binary_part(Bytes, Size - 1, 1) =:= <<0>> ->
    trim_spaces(Bytes, Size - 1);
trim_spaces(Bytes, Size) ->
    binary_part(Bytes, 0, Size).

%% Code page 437's upper half, from Unicode's mapping table
%% (https://www.unicode.org/Public/MAPPINGS/VENDORS/MICSFT/PC/CP437.TXT, SHA-256
%% 6bad4dabcdf5940227c7d81fab130dcb18a77850b5d79de28b5dc4e047b0aaac); the lower half
%% is ASCII.
cp437(Byte) when Byte < 16#80 -> Byte;
cp437(Byte) -> element(Byte - 16#7f, ?CP437_HIGH).


