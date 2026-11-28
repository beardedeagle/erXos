%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause
%%
%% The boot code in boot_code/0 is FreeBSD's (sbin/newfs_msdos/mkfs_msdos.c:185-215
%% at release/15.1.0), under this notice:
%%
%% Copyright (c) 1998 Robert Nordier
%% All rights reserved.
%%
%% Redistribution and use in source and binary forms, with or without
%% modification, are permitted provided that the following conditions
%% are met:
%% 1. Redistributions of source code must retain the above copyright
%%    notice, this list of conditions and the following disclaimer.
%% 2. Redistributions in binary form must reproduce the above copyright
%%    notice, this list of conditions and the following disclaimer in
%%    the documentation and/or other materials provided with the
%%    distribution.
%%
%% THIS SOFTWARE IS PROVIDED BY THE AUTHOR(S) ``AS IS'' AND ANY EXPRESS
%% OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED
%% WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE
%% ARE DISCLAIMED.  IN NO EVENT SHALL THE AUTHOR(S) BE LIABLE FOR ANY
%% DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
%% DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE
%% GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS
%% INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY,
%% WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE
%% OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE,
%% EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

-module(erx_fat_format).
-moduledoc """
The pure core of `newfs_msdos` (docs/design-newfs-msdos.md, "A plan, and the
readers' verdict on it"): the layout of an empty FAT16 or FAT32 volume, and the
bytes of each of its sectors as a function of the sector's number.

* **layout/2** is FreeBSD 15.1's sizing arithmetic (mkfs_msdos.c:336-347 and
  457-603) in exact integers, for the options newfs_msdos keeps: the cluster size
  by volume size, the type by volume size, the reserved region aligned by at most
  two passes, the FAT's size from an estimate of the clusters, and FreeBSD's count
  of clusters, K_F, which decides its refusals and its cut of a FAT16 volume to
  the type's largest count. The second pass counts the FATs' sectors twice, as
  FreeBSD does (mkfs_msdos.c:554-559 and :568), so K_F is short after it; the
  volume's count K is what the boot sector describes, the count every reader
  takes. A command line FreeBSD refuses, one erXos refuses (FAT12, clusters over
  32 KiB, a FAT32 reserved region that does not hold sectors 0 to 8, a media byte
  the specification does not give), and a size that FreeBSD's 32-bit arithmetic
  would wrap are each refused by name, as a refusal() that message/1 words.
* **sector/2** is FreeBSD's write loop (mkfs_msdos.c:651-791) turned into a
  function of the sector number: a boot sector at 0, and on FAT32 at 6; FSInfo at
  1 and 7; sectors 2 and 8 zero but for the signature, so the FAT32 boot record and
  its copy are the specification's three signed sectors each; each FAT's first
  sector with the reserved entries erx_fat_alloc:first_entries/2 gives; the label's
  entry, erx_fat_entry:label/2, in the root's first sector; and zero for every
  other sector, the data area included. The structures are encoded through
  erx_abi_packed's layouts of abi/formats/fat.txt.
* **written/2** is the set of sectors a format writes: FreeBSD's, from 0 to the end
  of the root (extent/1), and every sector the drives' probe reads, so no stale
  signature outlives the format.

A layout's readers' verdict (erx_fat's admission, the probe, the writable rule) is
the command's (erx_cmd_newfs_msdos:plan/2): this module states none of their rules.
It holds no file, clock or process; the command finds the size and the time.
""".

-export([layout/2, sector/2, extent/1, written/2, type/1, clusters/1, fat_sectors/1, report/2, message/1,
         fat16_hint/3]).
-export_type([options/0, layout/0, refusal/0, run/0]).

-include("generated/erx_abi.hrl").

-define(SECTOR, 512).
%% A directory entry's bytes, and FAT16's root of 512 of them (mkfs_msdos.c:67).
-define(ENTRY, 32).
-define(ROOT_ENTRIES_16, 512).
%% FreeBSD's geometry of a regular file (mkfs_msdos.c:911-914), and no hidden sectors.
-define(SECTORS_PER_TRACK, 63).
-define(HEADS, 255).
%% Where FAT32's boot record lies: FSInfo at 1, and the copy of sectors 0 to 2 at 6.
-define(FSINFO, 1).
-define(BACKUP, 6).
%% FAT32's root directory is its first cluster.
-define(ROOT_CLUSTER, 2).
%% FAT32's reserved region holds the boot record and its copy, sectors 0 to 8.
-define(RESERVED_MIN_32, (?BACKUP + 3)).
%% FreeBSD's default FAT32 reserved region, 16384 bytes (mkfs_msdos.c:526).
-define(RESERVED_DEFAULT_32, (16384 div ?SECTOR)).
%% The largest cluster the specification allows (BPB_SecPerClus): 32 KiB.
-define(CLUSTER_SECTORS_MAX, (32768 div ?SECTOR)).
-define(FATS_MAX, 16).
%% FreeBSD's largest counts of clusters (mkfs_msdos.c:75-76), below the
%% specification's limits (abi/formats/fat.txt): the formatter's own bound.
-define(MAX_CLUSTERS_16, 16#fff4).
-define(MAX_CLUSTERS_32, 16#ffffff4).
%% The reserved FAT entries, 0 and 1 (mkfs_msdos.c:68).
-define(RESERVED_ENTRIES, 2).
%% The most sectors a FAT volume's 32-bit field holds.
-define(SECTORS_MAX, 16#ffffffff).
-define(MEDIA_DEFAULT, 16#f0).
-define(UNIX_EPOCH_GREGORIAN, 62167219200).

-doc """
The options newfs_msdos keeps, already parsed, and the format's time: `time`, the
second and microsecond of the time to write, as UNIX seconds of the calendar time
it shows (the `-T` second, or the clock's local time). `fat_type` is `-F`;
`cluster` the later of `-c` and `-b`; `size` is `-s`; `fats` is `-n`; `reserved`
is `-r`; `media` is `-m`; `volume_id` is `-I`; `label` is `-L`; `oem` is `-O`;
`info_sector` and `backup_sector` are `-i` and `-k`; `align` is `-A`. Each
integer is within the range FreeBSD's parser takes for its option
(newfs_msdos.c:104-186).
""".
-type options() :: #{time := {non_neg_integer(), 0..999999},
                     fat_type => pos_integer(),
                     cluster => {c, pos_integer()} | {b, pos_integer()},
                     size => pos_integer(),
                     fats => pos_integer(),
                     reserved => pos_integer(),
                     media => byte(),
                     volume_id => 0..16#ffffffff,
                     label => binary(),
                     oem => binary(),
                     info_sector => pos_integer(),
                     backup_sector => pos_integer(),
                     align => boolean()}.

-doc """
Why a command line or a size gets no layout; message/1 words each. The hint of
`fat12` is fat16_hint/3's, `none` from layout/2.
""".
-type refusal() :: {fat_type, pos_integer()}
                 | {fat16_option, i | k}
                 | {boot_record, i | k, pos_integer()}
                 | {block_size, not_power_of_two | too_small, pos_integer()}
                 | {sectors_per_cluster, not_power_of_two, pos_integer()}
                 | {cluster_over_32k, c | b, pos_integer()}
                 | {fats, pos_integer()}
                 | {media, byte()}
                 | {media_not_in_specification, byte()}
                 | {label, binary()}
                 | {oem, binary()}
                 | align_with_reserved
                 | {reserved, Need :: pos_integer(), Have :: pos_integer()}
                 | {too_many_sectors, pos_integer()}
                 | metadata
                 | {too_few_clusters, non_neg_integer(), 16 | 32, pos_integer()}
                 | {fat12, none | {cluster, pos_integer()} | {size, pos_integer(), pos_integer() | none}}.

-doc "A run of sectors: the first and how many.".
-type run() :: {non_neg_integer(), pos_integer()}.

-doc """
A volume's layout: its type, its boot sector as erx_abi_packed's map of
erx_fat16_boot_sector or erx_fat32_boot_sector, from which every region follows,
the label's directory entry or `none`, FreeBSD's count of clusters K_F and the
volume's K, and FreeBSD's warnings for it.
""".
-record(layout, {type :: 16 | 32,
                 boot :: map(),
                 label :: <<_:256>> | none,
                 clusters :: pos_integer(),
                 warnings :: [{fat_type_limits, pos_integer()}]}).
-opaque layout() :: #layout{}.

%% ---------------------------------------------------------------------------
%% The layout
%% ---------------------------------------------------------------------------

-doc """
FreeBSD's layout for Options on a file of Sectors 512-byte sectors (see the
module's doc), or the first refusal its steps reach.
""".
-spec layout(options(), pos_integer()) -> {ok, layout()} | {error, refusal()}.
layout(Options, Sectors) ->
    try
        {ok, build(Options, Sectors)}
    catch
        throw:{?MODULE, Refusal} -> {error, Refusal}
    end.

refuse(Refusal) -> throw({?MODULE, Refusal}).

%% The steps of docs/design-newfs-msdos.md, "The layout", in FreeBSD's order of its
%% checks (mkfs_msdos.c:263-603).
build(Options, Sectors) ->
    Oem = oem(Options),
    Size = maps:get(size, Options, Sectors),
    Size =< ?SECTORS_MAX orelse refuse({too_many_sectors, Size}),
    Label = label(Options),
    Chosen = chosen_type(Options),
    PerCluster = cluster_sectors(Options, Size),
    Fats = fats(Options),
    Media = media(Options),
    Reserved = reserved(Options),
    Type = case Chosen of
               by_size -> type_by_size(Size, PerCluster, Fats, Reserved);
               _ -> Chosen
           end,
    {ReservedSectors, FatSectors, Metadata} =
        alignment(Type, Size, PerCluster, Fats, region(Type, Reserved)),
    {Total, Warnings} = freebsd_count(Type, Size, PerCluster, FatSectors, Metadata),
    RootSectors = root_sectors(Type),
    Clusters = (Total - ReservedSectors - Fats * FatSectors - RootSectors) div PerCluster,
    Boot = boot(Type, #{oem => Oem, per_cluster => PerCluster, reserved => ReservedSectors, fats => Fats,
                        total => Total, media => Media, fat_sectors => FatSectors,
                        volume_id => volume_id(Options), label => mklabel(maps:get(label, Options, <<"NO NAME">>))}),
    #layout{type = Type, boot = Boot, label = Label, clusters = Clusters, warnings = Warnings}.

oem(#{oem := Oem}) when byte_size(Oem) > 8 -> refuse({oem, Oem});
oem(#{oem := Oem}) -> setstr(Oem, 8);
oem(#{}) -> <<"BSD4.4  ">>.

%% The label's directory entry, or none without -L; the label checked as FreeBSD's
%% oklabel checks it (mkfs_msdos.c:1062-1073).
label(#{label := Label, time := {Second, _Micro}}) ->
    oklabel(Label) orelse refuse({label, Label}),
    erx_fat_entry:encode(erx_fat_entry:label(mklabel(Label), Second));
label(#{}) ->
    none.

oklabel(Label) when byte_size(Label) < 1; byte_size(Label) > 11 -> false;
oklabel(<<First, _/binary>> = Label) ->
    First > $\s andalso lists:all(fun(C) -> C >= $\s andalso not lists:member(C, "\"*+,./:;<=>?[\\]|") end,
                                  binary_to_list(Label)).

%% FreeBSD's mklabel (mkfs_msdos.c:1078-1088): ASCII letters in upper case, padded
%% with spaces to 11 bytes, a first byte 0xE5 written as 0x05.
mklabel(Label) ->
    case setstr(<< <<(upper(C))>> || <<C>> <= Label >>, 11) of
        <<16#e5, Rest/binary>> -> <<16#05, Rest/binary>>;
        Padded -> Padded
    end.

upper(C) when C >= $a, C =< $z -> C - $a + $A;
upper(C) -> C.

%% FreeBSD's setstr: Text padded with spaces to Length bytes.
setstr(Text, Length) -> <<Text/binary, (binary:copy(<<$\s>>, Length - byte_size(Text)))/binary>>.

%% The type -F, -i or -k chooses (mkfs_msdos.c:360-374), or by_size.
chosen_type(#{fat_type := 12}) -> refuse({fat_type, 12});
chosen_type(#{fat_type := 16} = Options) ->
    [refuse({fat16_option, Option}) || {Key, Option} <- [{info_sector, i}, {backup_sector, k}],
                                       is_map_key(Key, Options)],
    16;
chosen_type(#{fat_type := 32} = Options) -> boot_record(Options), 32;
chosen_type(#{fat_type := Other}) -> refuse({fat_type, Other});
chosen_type(Options) when is_map_key(info_sector, Options); is_map_key(backup_sector, Options) ->
    boot_record(Options), 32;
chosen_type(#{}) -> by_size.

%% FSInfo and the backup boot sector stay where the specification puts them.
boot_record(Options) ->
    [refuse({boot_record, Option, Value})
     || {Key, Option, Wanted} <- [{info_sector, i, ?FSINFO}, {backup_sector, k, ?BACKUP}],
        Value <- [maps:get(Key, Options, Wanted)], Value =/= Wanted],
    ok.

%% Sectors per cluster: -b or -c (mkfs_msdos.c:377-404), or by the volume's size
%% (:336-347).
cluster_sectors(#{cluster := {b, Bytes}}, _Size) ->
    power_of_two(Bytes) orelse refuse({block_size, not_power_of_two, Bytes}),
    Bytes >= ?SECTOR orelse refuse({block_size, too_small, Bytes}),
    Bytes =< ?CLUSTER_SECTORS_MAX * ?SECTOR orelse refuse({cluster_over_32k, b, Bytes}),
    Bytes div ?SECTOR;
cluster_sectors(#{cluster := {c, PerCluster}}, _Size) ->
    power_of_two(PerCluster) orelse refuse({sectors_per_cluster, not_power_of_two, PerCluster}),
    PerCluster =< ?CLUSTER_SECTORS_MAX orelse refuse({cluster_over_32k, c, PerCluster}),
    PerCluster;
cluster_sectors(#{}, Size) when Size =< 6000 -> 1;
cluster_sectors(#{}, Size) when Size =< 1 bsl 17 -> 8;
cluster_sectors(#{}, Size) when Size =< 1 bsl 19 -> 16;
cluster_sectors(#{}, Size) when Size =< 1 bsl 21 -> 32;
cluster_sectors(#{}, _Size) -> 64.

power_of_two(N) -> N > 0 andalso N band (N - 1) =:= 0.

fats(#{fats := Fats}) when Fats > ?FATS_MAX -> refuse({fats, Fats});
fats(Options) -> maps:get(fats, Options, 2).

%% FreeBSD refuses a media byte below 0xF0 (mkfs_msdos.c:421-425); the
%% specification allows 0xF0 and 0xF8 to 0xFF alone (BPB_Media).
media(#{media := Media}) when Media < 16#f0 -> refuse({media, Media});
media(#{media := Media}) when Media < 16#f8, Media =/= 16#f0 -> refuse({media_not_in_specification, Media});
media(Options) -> maps:get(media, Options, ?MEDIA_DEFAULT).

reserved(#{reserved := _, align := true}) -> refuse(align_with_reserved);
reserved(#{reserved := Reserved}) -> {given, Reserved};
reserved(#{}) -> default.

%% FreeBSD's choice of type by size (mkfs_msdos.c:457-480): FAT12 below the
%% metadata and clusters of the smallest FAT16 volume, FAT16 below those of the
%% largest, with the reserved count -r gives or one sector, and FAT16's root.
type_by_size(Size, PerCluster, Fats, Reserved) ->
    {Smallest, Largest} = fat16_sizes(PerCluster, Fats, Reserved),
    if
        Size < Smallest -> refuse({fat12, none});
        Size < Largest -> 16;
        true -> 32
    end.

%% The sizes between which FreeBSD chooses FAT16: the metadata and clusters of the
%% smallest FAT16 volume, and those of the largest.
fat16_sizes(PerCluster, Fats, Reserved) ->
    Before = case Reserved of {given, R} -> R; default -> 1 end + root_sectors(16),
    {Before + fat_sectors(16, ?ERX_FAT16_CLUSTERS_MIN) * Fats + ?ERX_FAT16_CLUSTERS_MIN * PerCluster,
     Before + fat_sectors(16, ?MAX_CLUSTERS_16) * Fats + (?MAX_CLUSTERS_16 + 1) * PerCluster}.

%% The sectors of a FAT numbering Clusters clusters and the reserved entries
%% (mkfs_msdos.c:554-555), counted in nibbles as FreeBSD counts them.
fat_sectors(Type, Clusters) ->
    ceil_div((?RESERVED_ENTRIES + Clusters) * (Type div 4), ?SECTOR * 2).

ceil_div(A, B) -> (A + B - 1) div B.

root_sectors(16) -> ?ROOT_ENTRIES_16 * ?ENTRY div ?SECTOR;
root_sectors(32) -> 0.

max_clusters(16) -> ?MAX_CLUSTERS_16;
max_clusters(32) -> ?MAX_CLUSTERS_32.

min_clusters(16) -> ?ERX_FAT16_CLUSTERS_MIN;
min_clusters(32) -> ?ERX_FAT32_CLUSTERS_MIN.

%% The reserved region (mkfs_msdos.c:481-530): -r as given, at least what keeps
%% FAT32's boot record out of the first FAT, or a base the alignment grows.
region(16, {given, Reserved}) -> {given, Reserved};
region(32, {given, Reserved}) when Reserved < ?RESERVED_MIN_32 -> refuse({reserved, ?RESERVED_MIN_32, Reserved});
region(32, {given, Reserved}) -> {given, Reserved};
region(16, default) -> {base, 1};
region(32, default) -> {base, ?RESERVED_DEFAULT_32}.

%% FreeBSD's alignment loop (mkfs_msdos.c:522-581), in the two steps it takes for
%% the options kept. The first sizes the FAT from the clusters estimated after one
%% sector per FAT. When the data area then starts off a cluster's boundary and the
%% reserved region was not given, the second grows the region by the rest of a
%% cluster and keeps the FAT's size, so it always aligns: FreeBSD's "Alignment
%% failed" and "sectors/FAT limits" warnings never fire for these options. The
%% second step's metadata sum counts the FATs' sectors twice, as FreeBSD's does
%% (:554-559 and :568). Answers the reserved sectors, the FAT's and FreeBSD's
%% metadata sum.
alignment(Type, Size, PerCluster, Fats, Region) ->
    Reserved = case Region of {given, R} -> R; {base, Base} -> Base end,
    Before = Reserved + root_sectors(Type),
    Before + Fats =< Size orelse refuse(metadata),
    Estimate = (Size - Before - Fats) * ?SECTOR * 2 div (PerCluster * ?SECTOR * 2 + Type div 4 * Fats),
    FatSectors = fat_sectors(Type, min(Estimate, max_clusters(Type))),
    case {Region, (Before + FatSectors * Fats) rem PerCluster} of
        {{base, _}, Misaligned} when Misaligned =/= 0 ->
            Grown = Before + PerCluster - Misaligned,
            Grown + FatSectors * Fats =< Size orelse refuse(metadata),
            {Reserved + PerCluster - Misaligned, FatSectors, Grown + FatSectors * Fats + (FatSectors - 1) * Fats};
        _ ->
            {Reserved, FatSectors, Before + FatSectors * Fats}
    end.

%% FreeBSD's count of clusters (mkfs_msdos.c:582-603): the data area its metadata
%% sum leaves, at most what the FAT numbers; refused below the type's minimum, and
%% the volume cut to the type's largest count above it. A sum past the volume, which
%% FreeBSD's unsigned subtraction would wrap, is metadata that exceeds the volume.
%% Answers the volume's sectors and the cut's warning.
freebsd_count(Type, Size, PerCluster, FatSectors, Metadata) ->
    Metadata =< Size orelse refuse(metadata),
    Counted = min((Size - Metadata) div PerCluster,
                  FatSectors * ?SECTOR * 2 div (Type div 4) - ?RESERVED_ENTRIES),
    Counted >= min_clusters(Type) orelse refuse({too_few_clusters, Counted, Type, min_clusters(Type)}),
    case Counted > max_clusters(Type) of
        true ->
            Cut = Metadata + (max_clusters(Type) + 1) * PerCluster - 1,
            {Cut, [{fat_type_limits, Cut}]};
        false ->
            {Size, []}
    end.

%% The volume ID from the time (mkfs_msdos.c:711-720), in FreeBSD's unsigned
%% 32-bit arithmetic.
volume_id(#{volume_id := Id}) -> Id;
volume_id(#{time := {Second, Micro}}) ->
    {{Year, Month, Day}, {Hour, Minute, Sec}} = calendar:gregorian_seconds_to_datetime(Second + ?UNIX_EPOCH_GREGORIAN),
    (((Month bsl 8 bor Day) + (Sec bsl 8 bor (Micro div 10))) bsl 16 bor (Year + (Hour bsl 8 bor Minute)))
        band 16#ffffffff.

%% The boot sector (mkfs_msdos.c:677-726) as erx_abi_packed's map of its type's
%% layout: total sectors in the 16-bit field when they fit, FreeBSD's jump to its
%% boot code, the boot code, and the signature.
boot(Type, #{oem := Oem, per_cluster := PerCluster, reserved := Reserved, fats := Fats, total := Total,
             media := Media, fat_sectors := FatSectors, volume_id := VolumeId, label := Label}) ->
    {Total16, Total32} = case Total =< 16#ffff of true -> {Total, 0}; false -> {0, Total} end,
    {CodeAt, CodeEnd} = boot_code_region(Type),
    Bpb = #{jmp_boot => <<16#eb, (CodeAt - 2), 16#90>>, oem_name => Oem, byts_per_sec => ?SECTOR,
            sec_per_clus => PerCluster, rsvd_sec_cnt => Reserved, num_fats => Fats,
            root_ent_cnt => root_sectors(Type) * ?SECTOR div ?ENTRY, tot_sec16 => Total16, media => Media,
            fat_sz16 => case Type of 16 -> FatSectors; 32 -> 0 end, sec_per_trk => ?SECTORS_PER_TRACK,
            num_heads => ?HEADS, hidd_sec => 0, tot_sec32 => Total32},
    Identity = #{bpb => Bpb, drv_num => 0, reserved1 => 0, boot_sig => ?ERX_FAT_EXTENDED_BOOT_SIGNATURE,
                 vol_id => VolumeId, vol_lab => Label, fil_sys_type => setstr(<<"FAT", (integer_to_binary(Type))/binary>>, 8),
                 boot_code => pad(boot_code(), CodeEnd - CodeAt), signature => ?ERX_FAT_BOOT_SIGNATURE},
    case Type of
        16 -> Identity;
        32 -> Identity#{fat_sz32 => FatSectors, ext_flags => 0, fs_ver => 0, root_clus => ?ROOT_CLUSTER,
                        fs_info => ?FSINFO, bk_boot_sec => ?BACKUP, reserved => <<0:96>>}
    end.

boot_code_region(16) -> {?ERX_FAT16_BOOT_SECTOR_OFF_BOOT_CODE, ?ERX_FAT16_BOOT_SECTOR_OFF_SIGNATURE};
boot_code_region(32) -> {?ERX_FAT32_BOOT_SECTOR_OFF_BOOT_CODE, ?ERX_FAT32_BOOT_SECTOR_OFF_SIGNATURE}.

boot_layout(16) -> erx_fat16_boot_sector;
boot_layout(32) -> erx_fat32_boot_sector.

pad(Bytes, Length) -> <<Bytes/binary, 0:((Length - byte_size(Bytes)) * 8)>>.

%% FreeBSD's boot code (see the notice at the top of this file): x86 real-mode code
%% that prints the message after it and waits for a key, so a PC that boots the
%% volume says "Non-system disk".
boot_code() ->
    <<16#fa, 16#31, 16#c0, 16#8e, 16#d0, 16#bc, 16#00, 16#7c, 16#fb, 16#8e, 16#d8, 16#e8, 16#00, 16#00,
      16#5e, 16#83, 16#c6, 16#19, 16#bb, 16#07, 16#00, 16#fc, 16#ac, 16#84, 16#c0, 16#74, 16#06, 16#b4,
      16#0e, 16#cd, 16#10, 16#eb, 16#f5, 16#30, 16#e4, 16#cd, 16#16, 16#cd, 16#19,
      "\r\nNon-system disk\r\nPress any key to reboot\r\n", 0>>.

%% ---------------------------------------------------------------------------
%% The sectors
%% ---------------------------------------------------------------------------

-doc "The volume's FAT type.".
-spec type(layout()) -> 16 | 32.
type(#layout{type = Type}) -> Type.

-doc "The volume's count of clusters, K: what its boot sector describes.".
-spec clusters(layout()) -> pos_integer().
clusters(#layout{clusters = Clusters}) -> Clusters.

-doc "The sectors of each of the volume's FATs.".
-spec fat_sectors(layout()) -> pos_integer().
fat_sectors(Layout) -> maps:get(fat_sectors, regions(Layout)).

-doc """
The bytes of sector N of the volume, for any N below its size: one of the kinds of
the module's doc, and zero for every sector that is none of them.
""".
-spec sector(layout(), non_neg_integer()) -> <<_:4096>>.
sector(Layout = #layout{type = Type, boot = Boot, label = Label}, N) ->
    case kind(Layout, N) of
        boot -> erx_abi_packed:encode(boot_layout(Type), Boot);
        fsinfo -> fsinfo();
        signed -> <<0:((?SECTOR - 2) * 8), ?ERX_FAT_BOOT_SIGNATURE:16/little>>;
        fat -> pad(erx_fat_alloc:first_entries(Type, media_byte(Boot)), ?SECTOR);
        label -> pad(Label, ?SECTOR);
        zero -> <<0:(?SECTOR * 8)>>
    end.

%% Which kind of sector N is, in the precedence of FreeBSD's write loop.
kind(#layout{type = 32}, N) when N =:= 0; N =:= ?BACKUP -> boot;
kind(#layout{type = 16}, 0) -> boot;
kind(#layout{type = 32}, N) when N =:= ?FSINFO; N =:= ?BACKUP + ?FSINFO -> fsinfo;
kind(#layout{type = 32}, N) when N =:= ?FSINFO + 1; N =:= ?BACKUP + ?FSINFO + 1 -> signed;
kind(Layout = #layout{label = Label}, N) ->
    #{reserved := Reserved, fat_sectors := FatSectors, root := Root} = regions(Layout),
    if
        N >= Reserved, N < Root, (N - Reserved) rem FatSectors =:= 0 -> fat;
        N =:= Root, Label =/= none -> label;
        true -> zero
    end.

fsinfo() ->
    erx_abi_packed:encode(erx_fat_fsinfo,
                          #{lead_sig => ?ERX_FAT_FSINFO_LEAD_SIGNATURE, reserved1 => <<0:(480 * 8)>>,
                            struc_sig => ?ERX_FAT_FSINFO_STRUCT_SIGNATURE, free_count => ?ERX_FAT_FSINFO_UNKNOWN,
                            nxt_free => ?ERX_FAT_FSINFO_UNKNOWN, reserved2 => <<0:96>>,
                            trail_sig => ?ERX_FAT_FSINFO_TRAIL_SIGNATURE}).

media_byte(#{bpb := #{media := Media}}) -> Media.

%% The regions the boot sector implies: the reserved sectors, each FAT's sectors,
%% the root's first sector and how many sectors of it the format writes (FAT16's
%% fixed root, or FAT32's first cluster).
regions(#layout{type = Type, boot = Boot = #{bpb := #{rsvd_sec_cnt := Reserved, num_fats := Fats,
                                                      sec_per_clus := PerCluster} = Bpb}}) ->
    FatSectors = case Type of 16 -> maps:get(fat_sz16, Bpb); 32 -> maps:get(fat_sz32, Boot) end,
    #{reserved => Reserved, fat_sectors => FatSectors, root => Reserved + Fats * FatSectors,
      root_sectors => case Type of 16 -> root_sectors(16); 32 -> PerCluster end}.

-doc "FreeBSD's sectors written: from 0 to the end of the root (mkfs_msdos.c:651).".
-spec extent(layout()) -> pos_integer().
extent(Layout) ->
    #{root := Root, root_sectors := RootSectors} = regions(Layout),
    Root + RootSectors.

-doc """
The sectors a format of the layout writes, as ascending runs that neither overlap
nor touch: those from 0 to extent/1, and each of Probe, the sectors the drives'
probe reads (erx_media_probe:sectors/0).
""".
-spec written(layout(), [non_neg_integer()]) -> [run()].
written(Layout, Probe) ->
    Extent = extent(Layout),
    lists:reverse(lists:foldl(fun(N, [{First, Count} | Runs]) when N =:= First + Count -> [{First, Count + 1} | Runs];
                                 (N, Runs) -> [{N, 1} | Runs]
                              end, [{0, Extent}], lists:usort([N || N <- Probe, N >= Extent]))).

%% ---------------------------------------------------------------------------
%% What the command prints
%% ---------------------------------------------------------------------------

-doc """
What newfs_msdos prints for the layout of file Path: its two lines for standard
output, FreeBSD's (mkfs_msdos.c:604-607 and print_bpb, :1016-1041) with the
volume's count of clusters in the first; and FreeBSD's warnings, each a line
without the command's name, for standard error.
""".
-spec report(layout(), iodata()) -> {iodata(), [iodata()]}.
report(Layout = #layout{type = Type, clusters = Clusters, warnings = Warnings}, Path) ->
    #{bpb := Bpb} = Boot = Layout#layout.boot,
    #{sec_per_clus := PerCluster} = Bpb,
    Sectors = Clusters * PerCluster,
    %% The path's bytes go out as the user gave them, whatever their encoding.
    First = [Path, io_lib:format(": ~b sector~s in ~b FAT~b cluster~s (~b bytes/cluster)~n",
                                 [Sectors, plural(Sectors), Clusters, Type, plural(Clusters), PerCluster * ?SECTOR])],
    {[First, print_bpb(Type, Boot)], [warning(Warning) || Warning <- Warnings]}.

plural(1) -> "";
plural(_) -> "s".

print_bpb(Type, Boot = #{bpb := Bpb}) ->
    #{byts_per_sec := Bytes, sec_per_clus := PerCluster, rsvd_sec_cnt := Reserved, num_fats := Fats,
      root_ent_cnt := RootEntries, tot_sec16 := Total16, media := Media, fat_sz16 := FatSize16,
      sec_per_trk := PerTrack, num_heads := Heads, hidd_sec := Hidden, tot_sec32 := Total32} = Bpb,
    [io_lib:format("BytesPerSec=~b SecPerClust=~b ResSectors=~b FATs=~b", [Bytes, PerCluster, Reserved, Fats]),
     [io_lib:format(" RootDirEnts=~b", [RootEntries]) || RootEntries =/= 0],
     [io_lib:format(" Sectors=~b", [Total16]) || Total16 =/= 0],
     [" Media=", hex(Media)],
     [io_lib:format(" FATsecs=~b", [FatSize16]) || FatSize16 =/= 0],
     io_lib:format(" SecPerTrack=~b Heads=~b HiddenSecs=~b", [PerTrack, Heads, Hidden]),
     [io_lib:format(" HugeSectors=~b", [Total32]) || Total32 =/= 0],
     case Type of
         16 -> [];
         32 -> #{fat_sz32 := FatSize32, root_clus := Root, fs_info := FsInfo, bk_boot_sec := Backup} = Boot,
               io_lib:format(" FATsecs=~b RootCluster=~b FSInfo=~b Backup=~b", [FatSize32, Root, FsInfo, Backup])
     end,
     "\n"].

%% C's %#x: lower-case hexadecimal after 0x.
hex(N) -> ["0x", string:lowercase(integer_to_list(N, 16))].

warning({fat_type_limits, Sectors}) -> io_lib:format("warning: FAT type limits file system to ~b sectors", [Sectors]).

-doc """
The message newfs_msdos prints for Refusal, without the command's name: FreeBSD's
own words for its refusals, and erXos's for the others.
""".
-spec message(refusal()) -> iodata().
message({fat_type, 12}) -> "FAT12 is not supported";
message({fat_type, Type}) -> io_lib:format("~b: bad FAT type", [Type]);
message({fat16_option, Option}) -> io_lib:format("-~s is not a legal FAT12/16 option", [Option]);
message({boot_record, Option, Value}) ->
    io_lib:format("-~s ~b: FSInfo is sector ~b and the backup boot sector ~b", [Option, Value, ?FSINFO, ?BACKUP]);
message({block_size, not_power_of_two, Bytes}) -> io_lib:format("block size (~b) is not a power of 2", [Bytes]);
message({block_size, too_small, Bytes}) ->
    io_lib:format("block size (~b) is too small; minimum is ~b", [Bytes, ?SECTOR]);
message({sectors_per_cluster, not_power_of_two, PerCluster}) ->
    io_lib:format("sectors/cluster (~b) is not a power of 2", [PerCluster]);
message({cluster_over_32k, Option, Value}) ->
    io_lib:format("-~s ~b: clusters over 32 KiB are outside the FAT specification", [Option, Value]);
message({fats, Fats}) -> io_lib:format("number of FATs (~b) is too large; maximum is ~b", [Fats, ?FATS_MAX]);
message({media, Media}) -> ["illegal media descriptor (", hex(Media), ")"];
message({media_not_in_specification, Media}) ->
    ["-m ", hex(Media), ": the FAT specification allows 0xf0 and 0xf8 to 0xff"];
message({label, Label}) -> [Label, ": bad volume label"];
message({oem, Oem}) -> [Oem, ": OEM string too long"];
message(align_with_reserved) -> "align (-A) is incompatible with -r";
message({reserved, Need, Have}) -> io_lib:format("too few reserved sectors (need ~b have ~b)", [Need, Have]);
message({too_many_sectors, Sectors}) ->
    io_lib:format("~b sectors are more than a FAT volume holds (~b); give -s", [Sectors, ?SECTORS_MAX]);
message(metadata) -> "meta data exceeds file system size";
message({too_few_clusters, Clusters, Type, Min}) ->
    io_lib:format("~b clusters too few clusters for FAT~b, need ~b", [Clusters, Type, Min]);
message({fat12, {cluster, PerCluster}}) ->
    io_lib:format("FAT12 is not supported; -F 16 -c ~b makes this volume FAT16", [PerCluster]);
message({fat12, {size, Sectors, Min}}) when is_integer(Min) ->
    io_lib:format("FAT12 is not supported, and ~b sectors are too few for FAT16: it needs ~b with -F 16 -c 1",
                  [Sectors, Min]);
message({fat12, _}) -> "FAT12 is not supported".

-doc """
The FAT12 refusal with the form that works (docs/design-newfs-msdos.md, "Where
FreeBSD would choose FAT12"), for Options on a file of Sectors sectors, which
layout/2 refused as `{fat12, none}`: the largest cluster size at which Accepts
takes `-F 16` with the other options; or else the smallest volume of more sectors
than this one that Accepts takes with `-F 16 -c 1`, or `none` if no volume up to
FreeBSD's largest FAT16 volume of 1-sector clusters is accepted. Only FAT12 by
size is `{fat12, none}`, a refusal layout/2 makes after every option is checked,
so Options' FAT count and reserved region are valid here. Accepts
is the command's whole decision, the readers' verdict included, so the answer is
one that is accepted when run.
""".
-spec fat16_hint(options(), pos_integer(), fun((options(), pos_integer()) -> boolean())) -> refusal().
fat16_hint(Options, Sectors, Accepts) ->
    Sixteen = (maps:without([info_sector, backup_sector], Options))#{fat_type => 16},
    case lists:search(fun(C) -> Accepts(Sixteen#{cluster => {c, C}}, Sectors) end, cluster_sizes()) of
        {value, Largest} ->
            {fat12, {cluster, Largest}};
        false ->
            Size = maps:get(size, Options, Sectors),
            {_Smallest, Last} = fat16_sizes(1, fats(Options), reserved(Options)),
            Sizes = lists:seq(Size + 1, max(Size, Last)),
            One = maps:remove(size, Sixteen#{cluster => {c, 1}}),
            {fat12, {size, Size, case lists:search(fun(S) -> Accepts(One, S) end, Sizes) of
                                     {value, Smallest} -> Smallest;
                                     false -> none
                                 end}}
    end.

%% Every cluster size newfs_msdos makes, the largest first.
cluster_sizes() -> halvings(?CLUSTER_SECTORS_MAX).

halvings(1) -> [1];
halvings(N) -> [N | halvings(N div 2)].

