%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

%% newfs_msdos's pure core, erx_fat_format (docs/design-newfs-msdos.md): FreeBSD's
%% layout on the design's examples and at the boundaries of its tables, erXos's
%% refusals by name, the FAT32 boot record, and a property test that runs the FAT
%% server's own admission and checker over random layouts. Each volume is read
%% through a function that raises for a sector the format does not write, so a
%% reader that reads a sector the format leaves as it was fails here.
-module(erx_fat_format_tests).

-include_lib("eunit/include/eunit.hrl").

-define(SECTOR, 512).
%% 1980-01-01 00:00:00 UTC, the reproducible -T of the design's examples.
-define(T, 315532800).
-define(SIGNATURE, <<16#55, 16#aa>>).

%% ---------------------------------------------------------------------------
%% Fixtures
%% ---------------------------------------------------------------------------

%% Options as the command passes them, at the reproducible time.
options(Given) -> maps:merge(#{time => {?T, 0}}, Given).

layout(Given, Sectors) ->
    {ok, Layout} = erx_fat_format:layout(options(Given), Sectors),
    Layout.

refusal(Given, Sectors) ->
    {error, Refusal} = erx_fat_format:layout(options(Given), Sectors),
    Refusal.

%% The volume's sectors as a reader sees them: the format's bytes on every sector it
%% writes, and an error raised for any other.
read(Layout) ->
    Runs = erx_fat_format:written(Layout, erx_media_probe:sectors()),
    fun(N) ->
            lists:any(fun({First, Count}) -> N >= First andalso N < First + Count end, Runs)
                orelse error({not_written, N}),
            {ok, erx_fat_format:sector(Layout, N)}
    end.

admission(Layout, Sectors) -> erx_fat:admission(read(Layout), Sectors).

boot(Layout) ->
    erx_abi_packed:decode(boot_name(erx_fat_format:type(Layout)), erx_fat_format:sector(Layout, 0)).

%% The two lines report/2 prints for a file named f, each without its newline.
lines(Layout) ->
    {Lines, _Warnings} = erx_fat_format:report(Layout, "f"),
    ["" | Reversed] = lists:reverse(string:split(text(Lines), "\n", all)),
    lists:reverse(Reversed).

first_line(Layout) -> hd(lines(Layout)).

second_line(Layout) -> lists:nth(2, lines(Layout)).

text(Iodata) -> lists:flatten(io_lib:format("~s", [Iodata])).

%% What the command accepts, standing in for its plan/2 here: a layout the FAT
%% server admits, of the type it chose.
accepts(Options, Sectors) ->
    case erx_fat_format:layout(Options, Sectors) of
        {ok, Layout} ->
            case admission(Layout, Sectors) of
                {ok, Fat} -> maps:get(type, erx_fat:info(Fat)) =:= erx_fat_format:type(Layout);
                {error, _} -> false
            end;
        {error, _} ->
            false
    end.

%% ---------------------------------------------------------------------------
%% FreeBSD's layout
%% ---------------------------------------------------------------------------

%% fsimg's FAT16 image: the alignment takes a second pass, after which FreeBSD's own
%% count is 8,112; the boot sector describes 8,143, which the first line prints.
an_8_mib_fat16_volume_takes_two_passes_and_prints_its_own_count_test() ->
    Layout = layout(#{fat_type => 16, cluster => {c, 2}}, 16384),
    ?assertEqual("f: 16286 sectors in 8143 FAT16 clusters (1024 bytes/cluster)", first_line(Layout)),
    ?assertEqual("BytesPerSec=512 SecPerClust=2 ResSectors=2 FATs=2 RootDirEnts=512 Sectors=16384 Media=0xf0 "
                 "FATsecs=32 SecPerTrack=63 Heads=255 HiddenSecs=0", second_line(Layout)),
    ?assertEqual(98, erx_fat_format:extent(Layout)).

%% fsimg's FAT32 image: the FAT sized from the clusters estimated after the FATs'
%% own sectors.
a_40_mib_fat32_volume_has_freebsds_fat_size_test() ->
    Layout = layout(#{fat_type => 32, cluster => {c, 1}}, 81920),
    ?assertEqual("f: 80628 sectors in 80628 FAT32 clusters (512 bytes/cluster)", first_line(Layout)),
    ?assertEqual("BytesPerSec=512 SecPerClust=1 ResSectors=32 FATs=2 Media=0xf0 SecPerTrack=63 Heads=255 "
                 "HiddenSecs=0 HugeSectors=81920 FATsecs=630 RootCluster=2 FSInfo=1 Backup=6", second_line(Layout)),
    ?assertEqual(32 + 2 * 630 + 1, erx_fat_format:extent(Layout)).

the_cluster_size_table_switches_after_6000_sectors_test() ->
    ?assertMatch(#{bpb := #{sec_per_clus := 1}}, boot(layout(#{fat_type => 16}, 6000))),
    %% At 6,001 sectors the table gives 8-sector clusters, too few of them for FAT16.
    ?assertMatch({too_few_clusters, 744, 16, 4085}, refusal(#{fat_type => 16}, 6001)).

the_cluster_size_table_has_freebsds_other_steps_test() ->
    Steps = [{1 bsl 17, 8}, {1 bsl 17 + 1, 16}, {1 bsl 19, 16}, {1 bsl 19 + 1, 32}, {1 bsl 21, 32},
             {1 bsl 21 + 1, 64}],
    [?assertMatch({Sectors, #{bpb := #{sec_per_clus := PerCluster}}}, {Sectors, boot(layout(#{}, Sectors))})
     || {Sectors, PerCluster} <- Steps].

%% FreeBSD's type by size: FAT12 below 4,150 sectors with the defaults, which
%% newfs_msdos refuses, and FAT32 from FAT16's largest volume of 64-sector clusters.
the_type_by_size_has_freebsds_boundaries_test() ->
    ?assertEqual({fat12, none}, refusal(#{}, 4149)),
    ?assertEqual(16, erx_fat_format:type(layout(#{}, 4150))),
    ?assertEqual(16, erx_fat_format:type(layout(#{}, 4194144))),
    %% FreeBSD chooses FAT32 there, too few clusters of 64 sectors for it, and refuses.
    ?assertMatch({too_few_clusters, _, 32, 65525}, refusal(#{}, 4194145)).

%% FAT16's least count of clusters: 4,085 accepted, 4,084 refused with FreeBSD's
%% message.
fat16s_least_count_of_clusters_is_4085_test() ->
    ?assertMatch("f: 4085 sectors in 4085 FAT16 clusters" ++ _, first_line(layout(#{fat_type => 16}, 4150))),
    Refusal = refusal(#{fat_type => 16}, 4149),
    ?assertEqual({too_few_clusters, 4084, 16, 4085}, Refusal),
    ?assertEqual("4084 clusters too few clusters for FAT16, need 4085", text(erx_fat_format:message(Refusal))).

%% FAT32's least count, 65,525, at the smallest volume that reaches it.
fat32s_least_count_of_clusters_is_65525_test() ->
    Options = #{fat_type => 32, cluster => {c, 1}},
    Smallest = hd([S || S <- lists:seq(66000, 67500), element(1, erx_fat_format:layout(options(Options), S)) =:= ok]),
    ?assertMatch("f: 65525 sectors in 65525 FAT32" ++ _, first_line(layout(Options, Smallest))),
    ?assertEqual({too_few_clusters, 65524, 32, 65525}, refusal(Options, Smallest - 1)).

%% A second pass counts the FATs twice in FreeBSD's count, which then falls below
%% FAT16's minimum where the volume's own count does not: FreeBSD refuses, and so
%% does newfs_msdos.
freebsds_short_count_decides_its_refusal_test() ->
    ?assertEqual({too_few_clusters, 4084, 16, 4085}, refusal(#{fat_type => 16, cluster => {c, 8}}, 32780)).

a_fat16_volume_past_the_largest_count_is_cut_with_freebsds_warning_test() ->
    Layout = layout(#{fat_type => 16, cluster => {c, 1}}, 200000),
    {_Lines, [Warning]} = erx_fat_format:report(Layout, "f"),
    ?assertEqual("warning: FAT type limits file system to 66069 sectors", text(Warning)),
    ?assertMatch(#{bpb := #{tot_sec16 := 0, tot_sec32 := 66069}}, boot(Layout)).

%% Each FAT's first sector holds entry 0, the media byte with every other bit set,
%% and entry 1, an end-of-chain mark whose clean bits are set.
each_fat16_fat_begins_with_its_reserved_entries_test() ->
    Layout = layout(#{fat_type => 16, cluster => {c, 2}, media => 16#f8}, 16384),
    [?assertEqual({N, <<16#f8, 16#ff, 16#ff, 16#ff, 0:(508 * 8)>>}, {N, erx_fat_format:sector(Layout, N)})
     || N <- [2, 2 + 32]],
    ?assertEqual(<<0:4096>>, erx_fat_format:sector(Layout, 3)).

the_written_set_adds_the_probes_sectors_past_the_extent_test() ->
    Layout = layout(#{fat_type => 16, cluster => {c, 2}}, 16384),
    ?assertEqual([{0, 98}, {130, 1}, {514, 1}], erx_fat_format:written(Layout, [0, 2, 8, 18, 64, 130, 514, 130])).

%% ---------------------------------------------------------------------------
%% The layouts erXos's readers refuse
%% ---------------------------------------------------------------------------

%% FreeBSD's FAT numbers fewer clusters than its boot sector describes: the FAT
%% server refuses the volume, and the sizes beside it are admitted.
a_fat_too_small_for_its_volume_is_not_admitted_test() ->
    [?assertEqual({Given, Sectors, {error, {not_its_volume, fat_size}}},
                  {Given, Sectors, admission(layout(Given, Sectors), Sectors)})
     || {Given, Sectors} <- [{#{}, 4160}, {#{}, 4161}, {#{fat_type => 32, cluster => {c, 1}}, 131072}]],
    [?assertMatch({Sectors, {ok, _}}, {Sectors, admission(layout(#{}, Sectors), Sectors)}) || Sectors <- [4159, 4162]].

a_fat16_count_too_large_for_its_fields_is_not_admitted_test() ->
    Layout = layout(#{fat_type => 16, cluster => {c, 2}}, 131596),
    ?assertMatch("f: 131050 sectors in 65525 FAT16" ++ _, first_line(Layout)),
    ?assertEqual({error, {not_its_volume, fat32_fields}}, admission(Layout, 131596)).

%% ---------------------------------------------------------------------------
%% The FAT32 boot record
%% ---------------------------------------------------------------------------

the_fat32_boot_record_and_its_copy_are_signed_test() ->
    Layout = layout(#{fat_type => 32, cluster => {c, 1}}, 81920),
    Sector = fun(N) -> erx_fat_format:sector(Layout, N) end,
    [?assertEqual({N, ?SIGNATURE}, {N, binary:part(Sector(N), 510, 2)}) || N <- [0, 1, 2, 6, 7, 8]],
    [?assertMatch({N, #{lead_sig := 16#41615252, struc_sig := 16#61417272, free_count := 16#ffffffff,
                        nxt_free := 16#ffffffff, trail_sig := 16#aa550000}},
                  {N, erx_abi_packed:decode(erx_fat_fsinfo, Sector(N))}) || N <- [1, 7]],
    [?assertEqual({N, <<0:(510 * 8), 16#55, 16#aa>>}, {N, Sector(N)}) || N <- [2, 8]],
    ?assertEqual(Sector(0), Sector(6)),
    ?assertMatch(#{fs_info := 1, bk_boot_sec := 6, root_clus := 2}, boot(Layout)),
    [?assertEqual({N, <<0:4096>>}, {N, Sector(N)}) || N <- [3, 4, 5, 9, 31]].

the_boot_sector_has_freebsds_jump_names_and_code_test() ->
    <<Jump:3/binary, Oem:8/binary, _/binary>> = Sector16 = erx_fat_format:sector(layout(#{fat_type => 16}, 65536), 0),
    ?assertEqual({<<16#eb, 16#3c, 16#90>>, <<"BSD4.4  ">>}, {Jump, Oem}),
    ?assertEqual(<<"NO NAME    FAT16   ", 16#fa, 16#31>>, binary:part(Sector16, 43, 21)),
    %% FreeBSD's 84 bytes of code end with the message they print, then zeros.
    ?assertEqual(<<"\r\nPress any key to reboot\r\n", 0, 0:((510 - 62 - 84) * 8), 16#55, 16#aa>>,
                 binary:part(Sector16, 62 + 84 - 28, 512 - (62 + 84 - 28))),
    <<Jump32:3/binary, _/binary>> = erx_fat_format:sector(layout(#{fat_type => 32, cluster => {c, 1}}, 81920), 0),
    ?assertEqual(<<16#eb, 16#58, 16#90>>, Jump32).

%% ---------------------------------------------------------------------------
%% Options
%% ---------------------------------------------------------------------------

a_label_is_upper_cased_padded_and_written_as_the_roots_first_entry_test() ->
    Time = ?T + 86400 * 400 + 3600 * 13 + 60 * 7 + 9,
    Layout = layout(#{fat_type => 16, cluster => {c, 2}, label => <<"stick16">>, time => {Time, 0}}, 16384),
    ?assertMatch(#{vol_lab := <<"STICK16    ">>}, boot(Layout)),
    Root = erx_fat_format:sector(Layout, erx_fat_format:extent(Layout) - 32),
    {short, Entry} = erx_fat_entry:decode(binary:part(Root, 0, 32)),
    ?assertMatch(#{name := <<"STICK16    ">>, attributes := 16#28, created := <<0:40>>, accessed := 0,
                   high := 0, low := 0, size := 0}, Entry),
    ?assertEqual(erx_fat_entry:held_mtime(Time), erx_fat_entry:mtime(Entry)),
    ?assertEqual(<<0:(480 * 8)>>, binary:part(Root, 32, 480)).

a_label_starting_with_e5_is_written_with_05_test() ->
    ?assertMatch(#{vol_lab := <<16#05, "AB        ">>}, boot(layout(#{fat_type => 16, label => <<16#e5, "ab">>}, 65536))).

%% FreeBSD's volume ID from the time: the second and the microseconds' tenths are
%% ORed, not added, before the sum with the month and day.
the_volume_id_is_freebsds_formula_test() ->
    Id = fun(Time) -> maps:get(vol_id, boot(layout(#{fat_type => 16, time => Time}, 65536))) end,
    ?assertEqual((257 bsl 16) bor 1980, Id({?T, 0})),
    %% 1980-01-01 00:00:07.005: 7 << 8 | 500 is 2036.
    ?assertEqual(((257 + 2036) bsl 16) bor 1980, Id({?T + 7, 5000})),
    ?assertEqual(16#1234abcd, maps:get(vol_id, boot(layout(#{fat_type => 16, volume_id => 16#1234abcd}, 65536)))).

%% FAT32's reserved region must hold sectors 0 to 8.
fat32_needs_nine_reserved_sectors_test() ->
    Refusal = refusal(#{fat_type => 32, reserved => 8}, 81920),
    ?assertEqual("too few reserved sectors (need 9 have 8)", text(erx_fat_format:message(Refusal))),
    Layout = layout(#{fat_type => 32, cluster => {c, 1}, reserved => 9}, 81920),
    ?assertEqual(<<16#f0, 16#ff, 16#ff, 16#0f, 16#ff, 16#ff, 16#ff, 16#0f, 16#ff, 16#ff, 16#ff, 16#0f>>,
                 binary:part(erx_fat_format:sector(Layout, 9), 0, 12)),
    ?assertMatch({ok, _}, admission(Layout, 81920)).

clusters_over_32_kib_are_refused_test() ->
    ?assertMatch(#{bpb := #{sec_per_clus := 64}}, boot(layout(#{cluster => {c, 64}}, 1 bsl 23))),
    ?assertEqual("-c 128: clusters over 32 KiB are outside the FAT specification",
                 text(erx_fat_format:message(refusal(#{cluster => {c, 128}}, 1 bsl 23)))),
    ?assertEqual({cluster_over_32k, b, 65536}, refusal(#{cluster => {b, 65536}}, 1 bsl 23)),
    ?assertMatch(#{bpb := #{sec_per_clus := 64}}, boot(layout(#{cluster => {b, 32768}}, 1 bsl 23))).

each_refused_value_is_named_test() ->
    Cases = [{#{fat_type => 12}, "FAT12 is not supported"},
             {#{fat_type => 24}, "24: bad FAT type"},
             {#{fat_type => 16, backup_sector => 6}, "-k is not a legal FAT12/16 option"},
             {#{backup_sector => 2}, "-k 2: FSInfo is sector 1 and the backup boot sector 6"},
             {#{info_sector => 3}, "-i 3: FSInfo is sector 1 and the backup boot sector 6"},
             {#{cluster => {c, 3}}, "sectors/cluster (3) is not a power of 2"},
             {#{cluster => {b, 1000}}, "block size (1000) is not a power of 2"},
             {#{cluster => {b, 256}}, "block size (256) is too small; minimum is 512"},
             {#{fats => 17}, "number of FATs (17) is too large; maximum is 16"},
             {#{media => 16#ef}, "illegal media descriptor (0xef)"},
             {#{media => 16#f1}, "-m 0xf1: the FAT specification allows 0xf0 and 0xf8 to 0xff"},
             {#{label => <<"a.b">>}, "a.b: bad volume label"},
             {#{label => <<" ab">>}, " ab: bad volume label"},
             {#{label => <<"twelve bytes">>}, "twelve bytes: bad volume label"},
             {#{label => <<>>}, ": bad volume label"},
             {#{oem => <<"ninebytes">>}, "ninebytes: OEM string too long"},
             {#{reserved => 4, align => true}, "align (-A) is incompatible with -r"},
             {#{size => 1 bsl 32}, "4294967296 sectors are more than a FAT volume holds (4294967295); give -s"},
             {#{fat_type => 16, reserved => 20000}, "meta data exceeds file system size"}],
    [?assertEqual({Given, Message}, {Given, text(erx_fat_format:message(refusal(Given, 16384)))})
     || {Given, Message} <- Cases],
    [?assertEqual({Media, 16}, {Media, erx_fat_format:type(layout(#{fat_type => 16, media => Media}, 65536))})
     || Media <- [16#f0, 16#f8, 16#ff]],
    ?assertEqual(32, erx_fat_format:type(layout(#{backup_sector => 6, info_sector => 1}, 1 bsl 23))).

%% Where FreeBSD would choose FAT12, the refusal names the form that works, and the
%% form is accepted when run.
fat12s_refusal_names_the_fat16_form_that_works_test() ->
    {fat12, {cluster, PerCluster}} = Refusal = erx_fat_format:fat16_hint(options(#{}), 16384, fun accepts/2),
    ?assertEqual("FAT12 is not supported; -F 16 -c 2 makes this volume FAT16", text(erx_fat_format:message(Refusal))),
    ?assert(accepts(options(#{fat_type => 16, cluster => {c, PerCluster}}), 16384)),
    ?assertNot(accepts(options(#{fat_type => 16, cluster => {c, PerCluster * 2}}), 16384)),
    {fat12, {size, 3000, Min}} = Small = erx_fat_format:fat16_hint(options(#{}), 3000, fun accepts/2),
    ?assertEqual("FAT12 is not supported, and 3000 sectors are too few for FAT16: it needs 4150 with -F 16 -c 1",
                 text(erx_fat_format:message(Small))),
    ?assert(accepts(options(#{fat_type => 16, cluster => {c, 1}}), Min)),
    ?assertNot(accepts(options(#{fat_type => 16, cluster => {c, 1}}), Min - 1)).

%% ---------------------------------------------------------------------------
%% The property test
%% ---------------------------------------------------------------------------

%% Random kept options and sizes chosen evenly on a log scale from 1 sector to
%% 2^32 - 1. Each layout is refused, or its boot sector decodes and encodes to the
%% same bytes, its written set lies within the file, its data area starts on a
%% cluster's boundary unless -r was given, the FAT server admits it as the type and
%% count it printed, clean (or refuses it as the design's verdict table says FreeBSD's
%% arithmetic reaches: a FAT too small for its count, or a FAT16 count past FAT16),
%% and, up to 256 MiB, the checker finds nothing on it.
random_layouts_are_admitted_and_check_clean_test_() ->
    {timeout, 300, fun() ->
                           rand:seed(exsss, {16#fa7, 16#f0, 16#12}),
                           Runs = [property(random_options(), random_size()) || _ <- lists:seq(1, 600)],
                           %% The draws reach the readers, and the checker, often enough to mean something.
                           Tally = maps:merge(#{admitted => 0, checked => 0}, maps:from_list(tally(Runs))),
                           ?assertMatch(#{admitted := A, checked := C} when A >= 50 andalso C >= 50, Tally)
                   end}.

tally(Runs) -> [{Outcome, length([R || R <- Runs, R =:= Outcome])} || Outcome <- lists:usort(Runs)].

random_size() ->max(1, trunc(math:exp(rand:uniform() * math:log(16#ffffffff)))).

random_options() ->
    Pick = fun(Choices) -> lists:nth(rand:uniform(length(Choices)), Choices) end,
    Draws = [{fat_type, Pick([none, none, 16, 32])},
             {cluster, Pick([none, none, {c, 1 bsl (rand:uniform(7) - 1)}, {b, 512 bsl (rand:uniform(7) - 1)}])},
             {fats, Pick([none, none, 1, 2, 3, 16])},
             {reserved, Pick([none, none, none, 1, 9, 40])},
             {media, Pick([none, 16#f8, 16#ff])},
             {label, Pick([none, <<"erxos">>])},
             {oem, Pick([none, <<"erxos">>])},
             {align, Pick([none, true])},
             {time, {rand:uniform(1 bsl 33), rand:uniform(1000000) - 1}}],
    Options = maps:from_list([Draw || {_Key, Value} = Draw <- Draws, Value =/= none]),
    case Options of
        #{reserved := _} -> maps:remove(align, Options);
        _ -> Options
    end.

property(Options, Sectors) ->
    case erx_fat_format:layout(Options, Sectors) of
        {error, _Refusal} -> refused;
        {ok, Layout} -> admitted(Options, Sectors, Layout)
    end.

admitted(Options, Sectors, Layout) ->
    Case = {Options, Sectors},
    Type = erx_fat_format:type(Layout),
    Sector0 = erx_fat_format:sector(Layout, 0),
    Boot = #{bpb := Bpb} = boot(Layout),
    ?assertEqual({Case, Sector0}, {Case, erx_abi_packed:encode(boot_name(Type), Boot)}),
    #{rsvd_sec_cnt := Reserved, num_fats := Fats, sec_per_clus := PerCluster, tot_sec16 := Total16,
      tot_sec32 := Total32, root_ent_cnt := RootEntries} = Bpb,
    FatSectors = case Type of 16 -> maps:get(fat_sz16, Bpb); 32 -> maps:get(fat_sz32, Boot) end,
    Total = max(Total16, Total32),
    DataStart = Reserved + Fats * FatSectors + RootEntries * 32 div ?SECTOR,
    Clusters = (Total - DataStart) div PerCluster,
    {Last, Count} = lists:last(erx_fat_format:written(Layout, erx_media_probe:sectors())),
    ?assert(Last + Count =< Sectors),
    is_map_key(reserved, Options) orelse ?assertEqual({Case, 0}, {Case, DataStart rem PerCluster}),
    ?assertMatch({_, "f: " ++ _}, {Case, first_line(Layout)}),
    ?assertEqual({Case, integer_to_list(Clusters)},
                 {Case, lists:nth(5, string:split(first_line(Layout), " ", all))}),
    Numbered = FatSectors * ?SECTOR div (Type div 8) - 2,
    case admission(Layout, Sectors) of
        {error, {not_its_volume, fat32_fields}} when Type =:= 16, Clusters >= 65525 ->
            verdict_refused;
        {error, {not_its_volume, fat_size}} when Clusters > Numbered ->
            verdict_refused;
        {ok, Fat} ->
            ?assertMatch({_, #{type := Type, clusters := Clusters, clean := true, hard_error := false}},
                         {Case, erx_fat:info(Fat)}),
            case Total =< 1 bsl 19 of
                true ->
                    ?assertMatch({_, {ok, [], _}}, {Case, erx_fat_check:check(read(Layout), Sectors)}),
                    checked;
                false ->
                    admitted
            end;
        Other ->
            ?assertEqual({Case, admitted}, {Case, Other})
    end.

boot_name(16) -> erx_fat16_boot_sector;
boot_name(32) -> erx_fat32_boot_sector.
