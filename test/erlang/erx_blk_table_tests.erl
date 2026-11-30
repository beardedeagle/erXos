%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

%% EUnit cases of erx_blk_table, the boot medium's partition table and a window's check
%% (test/host/erx_blk_table_test.rb runs them). The records are built here from the PC
%% partition table's published format, with its offsets written out rather than taken
%% from erx_abi.hrl, so a wrong offset in the ABI file fails these cases; the layout's
%% sectors come from erx_abi.hrl, the layout's one source.

-module(erx_blk_table_tests).

-include_lib("eunit/include/eunit.hrl").
-include("generated/erx_abi.hrl").

%% The good table as its five sectors, for the partition process's cases
%% (erx_blk_service_tests).
-export([records/1, packed_records/1]).

-define(EXTRA, 4096).
-define(DATA, (?ERX_MEDIUM_DATA_SECTORS_MIN + ?EXTRA)).
-define(CAPACITY, (?ERX_MEDIUM_DATA_START + ?DATA)).

%% A record: 446 bytes the reader ignores, four 16-byte entries, the signature 55 aa.
record(Entries) ->
    Padded = Entries ++ lists:duplicate(4 - length(Entries), {0, 0, 0, 0}),
    <<(binary:copy(<<16#e5>>, 446))/binary,
      << <<Status:8, 16#fe, 16#ff, 16#ff, Type:8, 16#fe, 16#ff, 16#ff, Start:32/little, Count:32/little>>
         || {Status, Type, Start, Count} <- Padded >>/binary,
      16#55, 16#aa>>.

%% The good table of a medium whose data partition has Data sectors, each record's sector.
records(Data) -> [{Name, record(Entries)} || {Name, Entries} <- table(Data)].

%% The good table as the packer writes it (Erx::MediumImage), each record's sector: every
%% cylinder-head-sector field zeros, an extended boot record's 446 bytes before its
%% entries zeros, and the master boot record's, which a rewrite keeps, 16#e5 here so that
%% keeping them shows.
packed_records(Data) ->
    [{Name, packed(Name, padded(Entries))} || {Name, Entries} <- table(Data)].

packed(Name, Entries) ->
    Before = case Name of
                 mbr -> binary:copy(<<16#e5>>, 446);
                 _Ebr -> binary:copy(<<0>>, 446)
             end,
    <<Before/binary,
      << <<Status:8, 0:24, Type:8, 0:24, Start:32/little, Count:32/little>> || {Status, Type, Start, Count} <- Entries >>/binary,
      16#55, 16#aa>>.

%% The good table of a medium whose data partition has Data sectors, record by record in
%% medium order, each written out from the format: an extended boot record's first entry
%% starts from the record's own sector, and its link from the extended partition's start,
%% spanning the next record and its partition.
table(Data) ->
    End = ?ERX_MEDIUM_DATA_START + Data,
    Extended = ?ERX_MEDIUM_SYSTEM_A_EBR,
    SystemBEnd = ?ERX_MEDIUM_SYSTEM_B_START + ?ERX_MEDIUM_SYSTEM_SECTORS,
    VaultEnd = ?ERX_MEDIUM_VAULT_START + ?ERX_MEDIUM_VAULT_SECTORS,
    [{mbr, [{0, ?ERX_MEDIUM_RECORD_TYPE, ?ERX_MEDIUM_RECORD_START, ?ERX_MEDIUM_RECORD_SECTORS},
            {0, ?ERX_MEDIUM_BOOT_TYPE, ?ERX_MEDIUM_BOOT_A_START, ?ERX_MEDIUM_BOOT_SECTORS},
            {0, ?ERX_MEDIUM_BOOT_TYPE, ?ERX_MEDIUM_BOOT_B_START, ?ERX_MEDIUM_BOOT_SECTORS},
            {0, ?ERX_MEDIUM_EXTENDED_TYPE, Extended, End - Extended}]},
     {system_a_ebr, [{0, ?ERX_MEDIUM_SYSTEM_TYPE, ?ERX_MEDIUM_SYSTEM_A_START - ?ERX_MEDIUM_SYSTEM_A_EBR,
                      ?ERX_MEDIUM_SYSTEM_SECTORS},
                     {0, ?ERX_MEDIUM_LINK_TYPE, ?ERX_MEDIUM_SYSTEM_B_EBR - Extended,
                      SystemBEnd - ?ERX_MEDIUM_SYSTEM_B_EBR}]},
     {system_b_ebr, [{0, ?ERX_MEDIUM_SYSTEM_TYPE, ?ERX_MEDIUM_SYSTEM_B_START - ?ERX_MEDIUM_SYSTEM_B_EBR,
                      ?ERX_MEDIUM_SYSTEM_SECTORS},
                     {0, ?ERX_MEDIUM_LINK_TYPE, ?ERX_MEDIUM_VAULT_EBR - Extended, VaultEnd - ?ERX_MEDIUM_VAULT_EBR}]},
     {vault_ebr, [{0, ?ERX_MEDIUM_VAULT_TYPE, ?ERX_MEDIUM_VAULT_START - ?ERX_MEDIUM_VAULT_EBR, ?ERX_MEDIUM_VAULT_SECTORS},
                  {0, ?ERX_MEDIUM_LINK_TYPE, ?ERX_MEDIUM_DATA_EBR - Extended, End - ?ERX_MEDIUM_DATA_EBR}]},
     {data_ebr, [{0, ?ERX_MEDIUM_DATA_TYPE, ?ERX_MEDIUM_DATA_START - ?ERX_MEDIUM_DATA_EBR, Data}]}].

admit(Capacity, Table) ->
    erx_blk_table:admit(Capacity, [record(Entries) || {_Name, Entries} <- Table]).

%% The layout's windows, each partition's under its role in abi/manifest.txt's
%% mf_window_role, but the record partition's, which holds two of those roles' records.
windows(Data) ->
    [{record, ?ERX_MEDIUM_RECORD_START, ?ERX_MEDIUM_RECORD_SECTORS},
     {boot_a, ?ERX_MEDIUM_BOOT_A_START, ?ERX_MEDIUM_BOOT_SECTORS},
     {boot_b, ?ERX_MEDIUM_BOOT_B_START, ?ERX_MEDIUM_BOOT_SECTORS},
     {vault, ?ERX_MEDIUM_VAULT_START, ?ERX_MEDIUM_VAULT_SECTORS},
     {data, ?ERX_MEDIUM_DATA_START, Data}].

-define(SYSTEM_A, {system, ?ERX_MEDIUM_SYSTEM_A_START, ?ERX_MEDIUM_SYSTEM_SECTORS}).
-define(SYSTEM_B, {system, ?ERX_MEDIUM_SYSTEM_B_START, ?ERX_MEDIUM_SYSTEM_SECTORS}).
%% A system_image record as the domain library writes it to the system window's holder.
-define(RECORD, ["system_image", "8192", "8192", "4096", "5a", lists:duplicate(64, $0)]).

%% Every layout role but the record partition's, and the system window's, is the name
%% abi/manifest.txt gives a window role.
roles_are_the_manifest_s_test() ->
    {a, System, ok} = erx_blk_table:booted([["boot", "normal", "a"], ?RECORD]),
    Roles = [Role || {Role, _, _} <- windows(?DATA) ++ System, Role =/= record],
    ?assertEqual([], Roles -- [Name || {Name, _Value} <- ?ERX_MF_WINDOW_ROLE_MEMBERS]).

%% PW1, the derivation from the boot words: the one system window lies on the system
%% partition of the slot `-erx_record boot VALUE SLOT` names, and a boot that names no
%% slot, an unknown boot or a runtime given no such words, has none.
booted_test_() ->
    [?_assertEqual({a, [?SYSTEM_A], ok}, erx_blk_table:booted([["console", "pl011"], ["boot", "normal", "a"], ?RECORD])),
     ?_assertEqual({a, [?SYSTEM_A], ok}, erx_blk_table:booted([["boot", "trial", "a"], ?RECORD])),
     ?_assertEqual({b, [?SYSTEM_B], ok}, erx_blk_table:booted([?RECORD, ["boot", "normal", "b"]])),
     ?_assertEqual({b, [?SYSTEM_B], ok}, erx_blk_table:booted([["boot", "trial", "b"], ?RECORD])),
     ?_assertEqual({none, [], ok}, erx_blk_table:booted([["boot", "unknown", "none"], ?RECORD])),
     ?_assertEqual({none, [], ok}, erx_blk_table:booted([])),
     ?_assertEqual({none, [], ok}, erx_blk_table:booted([["console", "pl011", "1", "2", "3"]]))].

%% The system window follows the system_image record, which the domain library gives the
%% holder of the manifest's system window row alone: a holder given none, one that does
%% not parse or two keeps the slot, for its images, but has no system window, and the
%% refusal.
booted_without_a_record_test_() ->
    [?_assertMatch({a, [], {error, {bad_device_record, _}}}, erx_blk_table:booted(Arguments))
     || Arguments <- [[["boot", "normal", "a"]], [["boot", "normal", "a"], ["system_image", "8192"]],
                      [["boot", "normal", "a"], ?RECORD, ?RECORD]]].

%% Every pair boot_pair.h refuses, a word too many or too few, two lists, and terms that
%% are not init's arguments: no slot and no window, and the refusal.
booted_refusals_test_() ->
    [?_assertEqual({none, [], {error, bad_boot}}, erx_blk_table:booted(Arguments))
     || Arguments <- [[["boot", "unknown", "a"]], [["boot", "normal", "none"]], [["boot", "normal", "c"]],
                      [["boot", "other", "a"]], [["boot", "normal"]], [["boot"]], [["boot", "normal", "a", "x"]],
                      [["boot", "normal", "a"], ["boot", "normal", "a"]], [["boot", 1, "a"]],
                      not_a_list, <<"boot normal a">>]].

%% The system window is read-only, as an image window is; every layout window is not.
read_only_test_() ->
    [?_assert(erx_blk_table:read_only(system)),
     ?_assert(erx_blk_table:read_only({image, <<"release">>})) |
     [?_assertNot(erx_blk_table:read_only(Role)) || {Role, _, _} <- windows(?DATA)]].

%% The admitted table equals the layout: the five records are read where the layout puts
%% them, and the good table's windows are the layout's partitions.
good_table_is_admitted_test() ->
    ?assertEqual({ok, windows(?DATA)}, admit(?CAPACITY, table(?DATA))).

data_partition_may_end_before_the_medium_test() ->
    ?assertEqual({ok, windows(?ERX_MEDIUM_DATA_SECTORS_MIN)},
                 admit(?CAPACITY, table(?ERX_MEDIUM_DATA_SECTORS_MIN))).

data_partition_past_the_medium_is_refused_test() ->
    ?assertEqual({error, {data_ebr, 1, sectors}}, admit(?CAPACITY, table(?DATA + 1))).

data_partition_below_the_minimum_is_refused_test() ->
    ?assertEqual({error, {data_ebr, 1, sectors}}, admit(?CAPACITY, table(?ERX_MEDIUM_DATA_SECTORS_MIN - 1))).

medium_below_the_layout_is_refused_test() ->
    Small = erx_blk_table:minimum_sectors() - 1,
    ?assertEqual({error, {capacity, Small}}, admit(Small, table(?ERX_MEDIUM_DATA_SECTORS_MIN))),
    ?assertEqual({error, {capacity, nonsense}}, admit(nonsense, table(?DATA))),
    ?assertEqual(ok, erx_blk_table:check_capacity(erx_blk_table:minimum_sectors())).

%% Exactly four extended boot records, at the sectors the layout fixes.
records_are_where_the_layout_puts_them_test() ->
    ?assertEqual([{mbr, 0}, {system_a_ebr, ?ERX_MEDIUM_SYSTEM_A_EBR}, {system_b_ebr, ?ERX_MEDIUM_SYSTEM_B_EBR},
                  {vault_ebr, ?ERX_MEDIUM_VAULT_EBR}, {data_ebr, ?ERX_MEDIUM_DATA_EBR}],
                 erx_blk_table:records()).

%% Every field of every entry, changed alone, is refused with that record, entry and field;
%% the first differing field in status, type, start, sectors order is the one named.
every_field_is_checked_test_() ->
    Good = table(?DATA),
    [?_assertEqual({error, {Name, Index, Field}}, admit(?CAPACITY, change(Good, Name, Index, Field)))
     || {Name, _} <- Good, Index <- [1, 2, 3, 4], Field <- [status, type, start, sectors],
        not (Name =:= data_ebr andalso Index =:= 1 andalso Field =:= sectors)].

change(Table, Name, Index, Field) ->
    Full = padded(proplists:get_value(Name, Table)),
    {Status, Type, Start, Count} = lists:nth(Index, Full),
    Changed = case Field of
                  status -> {16#80, Type, Start, Count};
                  type -> {Status, Type bxor 1, Start, Count};
                  start -> {Status, Type, Start + 1, Count};
                  sectors -> {Status, Type, Start, Count + 1}
              end,
    lists:keyreplace(Name, 1, Table, {Name, lists:sublist(Full, Index - 1) ++ [Changed] ++ lists:nthtail(Index, Full)}).

padded(Entries) -> Entries ++ lists:duplicate(4 - length(Entries), {0, 0, 0, 0}).

%% A fifth chained record is refused: the data partition's record names no next record,
%% and admission follows no chain, so a link there, even one to a well-formed record just
%% past the data partition, is a difference from the layout.
a_fifth_chained_record_is_refused_test() ->
    Good = table(?DATA),
    Fifth = {0, ?ERX_MEDIUM_LINK_TYPE, ?ERX_MEDIUM_DATA_START + ?DATA - ?ERX_MEDIUM_SYSTEM_A_EBR, 2048},
    Linked = lists:keyreplace(data_ebr, 1, Good, {data_ebr, proplists:get_value(data_ebr, Good) ++ [Fifth]}),
    ?assertEqual({error, {data_ebr, 2, type}}, admit(?CAPACITY, Linked)).

%% The grown end, written out: the medium's end rounded down to 1 MiB, 2048 sectors,
%% and capped at 2^32 sectors less 1 MiB, so every 32-bit field of the table holds it.
grown_end(Capacity) -> min(Capacity - Capacity rem 2048, (1 bsl 32) - 2048).

%% The longest data partition admitted ends at the cap, on a medium far past 2 TiB, and
%% one sector more is refused by its own record, before any 32-bit field could wrap.
a_data_partition_past_the_cap_is_refused_test() ->
    Longest = (1 bsl 32) - 2048 - ?ERX_MEDIUM_DATA_START,
    Capacity = 1 bsl 40,
    ?assertEqual({ok, windows(Longest)}, admit(Capacity, table(Longest))),
    ?assertEqual({error, {data_ebr, 1, sectors}}, admit(Capacity, table(Longest + 1))).

%% A medium whose end is not on 1 MiB admits a data partition to the last boundary before
%% it and refuses one a sector longer, though the medium holds it.
a_data_partition_past_the_grown_end_is_refused_test() ->
    Capacity = ?CAPACITY + 1000,
    ?assertEqual({ok, windows(?DATA)}, admit(Capacity, table(?DATA))),
    ?assertEqual({error, {data_ebr, 1, sectors}}, admit(Capacity, table(?DATA + 1))).

%% An extended entry or a link entry that reaches the grown end while the data partition's
%% record names a shorter partition, as a cut rewrite leaves them, is refused: each must
%% be the derivation for the data partition's own length.
an_extended_or_link_entry_past_the_data_partition_is_refused_test() ->
    Capacity = ?CAPACITY + 8 * 2048,
    Short = table(?DATA),
    Long = table(?DATA + 8 * 2048),
    Mixed = fun(Name) -> lists:keyreplace(Name, 1, Short, lists:keyfind(Name, 1, Long)) end,
    ?assertEqual({error, {mbr, 4, sectors}}, admit(Capacity, Mixed(mbr))),
    ?assertEqual({error, {vault_ebr, 2, sectors}}, admit(Capacity, Mixed(vault_ebr))),
    ?assertEqual({error, {mbr, 4, sectors}}, admit(Capacity, Mixed(data_ebr))).

%% grow/2 over the packed table on media of every size the design names, the minimum, one
%% sector and one MiB more, an unaligned end, 64 GB and past 2 TiB and far past the cap: the records it
%% derives, written over those read, admit a data window that ends at the grown end, and
%% a second grow/2 over them writes nothing.
the_grown_records_admit_the_grown_end_test_() ->
    Minimum = erx_blk_table:minimum_sectors(),
    [{integer_to_list(Capacity), fun() -> grows_to_its_end(Capacity) end}
     || Capacity <- [Minimum, Minimum + 1, Minimum + 2048, ?CAPACITY + 1000, 125000000, (1 bsl 32) + 12345, 1 bsl 40]].

grows_to_its_end(Capacity) ->
    Packed = [Bytes || {_Name, Bytes} <- records(?ERX_MEDIUM_DATA_SECTORS_MIN)],
    Sectors = grown_end(Capacity) - ?ERX_MEDIUM_DATA_START,
    {ok, Sectors, Writes} = erx_blk_table:grow(Capacity, Packed),
    Grown = written(Packed, Writes),
    ?assertEqual({ok, windows(Sectors)}, erx_blk_table:admit(Capacity, Grown)),
    ?assertEqual({ok, Sectors, []}, erx_blk_table:grow(Capacity, Grown)).

%% The records the packer writes for the grown end are the derivation's byte for byte, so
%% a medium packed for its own size, or grown once, is written nothing.
the_packer_s_records_are_the_derivation_test() ->
    Capacity = ?CAPACITY + 1000,
    Packed = [Bytes || {_Name, Bytes} <- packed_records(grown_end(Capacity) - ?ERX_MEDIUM_DATA_START)],
    ?assertEqual({ok, grown_end(Capacity) - ?ERX_MEDIUM_DATA_START, []}, erx_blk_table:grow(Capacity, Packed)).

%% The records Writes leave on a medium whose records/0 sectors held Sectors.
written(Sectors, Writes) ->
    [proplists:get_value(Place, Writes, Bytes) || {{_Name, Place}, Bytes} <- lists:zip(erx_blk_table:records(), Sectors)].

%% grow/2 writes only the three records whose entries follow the data partition's length,
%% whatever the other two hold; it keeps the master boot record's bytes before its
%% entries, the disk identifier among them, and writes an extended boot record whole,
%% zeros, its entries and the signature, whatever the sector held before.
grow_writes_only_the_length_records_test() ->
    [Mbr, _SystemA, _SystemB, _Vault, _Data] = Packed = [Bytes || {_Name, Bytes} <- records(?DATA)],
    Garbage = [Mbr, not_a_record, <<>>, binary:copy(<<16#e5>>, 512), <<1, 2, 3>>],
    {ok, _Sectors, Writes} = erx_blk_table:grow(?CAPACITY + 2048, Garbage),
    ?assertEqual([0, ?ERX_MEDIUM_VAULT_EBR, ?ERX_MEDIUM_DATA_EBR], [Place || {Place, _Bytes} <- Writes]),
    [{0, NewMbr}, {_, NewVault}, {_, NewData}] = Writes,
    ?assertEqual(binary:part(Mbr, 0, 446), binary:part(NewMbr, 0, 446)),
    [?assertEqual({binary:copy(<<0>>, 446), <<16#55, 16#aa>>}, {binary:part(Ebr, 0, 446), binary:part(Ebr, 510, 2)})
     || Ebr <- [NewVault, NewData]],
    %% Each entry's cylinder-head-sector fields are zeros, as the packer writes them.
    <<_:446/binary, Entry:16/binary, _/binary>> = NewData,
    ?assertMatch(<<0, 0, 0, 0, ?ERX_MEDIUM_DATA_TYPE, 0, 0, 0, _:8/binary>>, Entry),
    ?assertMatch({ok, _, _}, erx_blk_table:grow(?CAPACITY, Packed)).

%% grow/2 refuses what admission would: a medium too small for the layout and a master
%% boot record that is not one sector, whose bytes before the entries it cannot keep.
grow_refusals_test_() ->
    Packed = [Bytes || {_Name, Bytes} <- records(?DATA)],
    [?_assertEqual({error, {capacity, ?ERX_MEDIUM_DATA_START}}, erx_blk_table:grow(?ERX_MEDIUM_DATA_START, Packed)),
     ?_assertEqual({error, {capacity, nonsense}}, erx_blk_table:grow(nonsense, Packed)),
     ?_assertEqual({error, {mbr, size}}, erx_blk_table:grow(?CAPACITY, [<<0:4088>> | tl(Packed)])),
     ?_assertEqual({error, {mbr, size}}, erx_blk_table:grow(?CAPACITY, [not_a_record | tl(Packed)]))].

bad_records_are_refused_test() ->
    [Mbr, SystemA, SystemB, Vault, Data] = [record(Entries) || {_, Entries} <- table(?DATA)],
    Unsigned = <<(binary:part(Vault, 0, 510))/binary, 16#aa, 16#55>>,
    ?assertEqual({error, {vault_ebr, signature}}, erx_blk_table:admit(?CAPACITY, [Mbr, SystemA, SystemB, Unsigned, Data])),
    ?assertEqual({error, {mbr, size}}, erx_blk_table:admit(?CAPACITY, [binary:part(Mbr, 0, 511), SystemA, SystemB, Vault, Data])),
    ?assertEqual({error, {mbr, size}}, erx_blk_table:admit(?CAPACITY, [<<Mbr/binary, 0>>, SystemA, SystemB, Vault, Data])),
    ?assertEqual({error, {system_b_ebr, size}}, erx_blk_table:admit(?CAPACITY, [Mbr, SystemA, <<>>, Vault, Data])),
    ?assertEqual({error, {data_ebr, size}}, erx_blk_table:admit(?CAPACITY, [Mbr, SystemA, SystemB, Vault, not_a_sector])),
    ?assertEqual({error, {mbr, size}}, erx_blk_table:admit(?CAPACITY, [<<>>, SystemA, SystemB, Vault, Data])).

%% The layout itself: records and partitions in medium order, each starting where the one
%% before it ends but for the gaps before the record partition and boot A, each boundary on
%% 1 MiB, every logical partition 1 MiB after its record, a slot's two partitions and its
%% system partition's record 256 MiB, every sector the MBR can address, and the MBR's
%% entries ending where its signature starts.
layout_is_consistent_test() ->
    Spans = [{0, 1}, {?ERX_MEDIUM_RECORD_START, ?ERX_MEDIUM_RECORD_SECTORS},
             {?ERX_MEDIUM_BOOT_A_START, ?ERX_MEDIUM_BOOT_SECTORS}, {?ERX_MEDIUM_BOOT_B_START, ?ERX_MEDIUM_BOOT_SECTORS},
             {?ERX_MEDIUM_SYSTEM_A_EBR, 2048}, {?ERX_MEDIUM_SYSTEM_A_START, ?ERX_MEDIUM_SYSTEM_SECTORS},
             {?ERX_MEDIUM_SYSTEM_B_EBR, 2048}, {?ERX_MEDIUM_SYSTEM_B_START, ?ERX_MEDIUM_SYSTEM_SECTORS},
             {?ERX_MEDIUM_VAULT_EBR, 2048}, {?ERX_MEDIUM_VAULT_START, ?ERX_MEDIUM_VAULT_SECTORS},
             {?ERX_MEDIUM_DATA_EBR, 2048}, {?ERX_MEDIUM_DATA_START, ?ERX_MEDIUM_DATA_SECTORS_MIN}],
    Pairs = lists:zip(lists:droplast(Spans), tl(Spans)),
    lists:foreach(fun({{Start, Count}, {Next, _}}) -> ?assert(Start + Count =< Next) end, Pairs),
    lists:foreach(fun({{Start, Count}, {Next, _}}) -> ?assertEqual(Start + Count, Next) end, lists:nthtail(2, Pairs)),
    ?assert(lists:all(fun({Start, _}) -> Start rem 2048 =:= 0 end, tl(Spans))),
    ?assertEqual(256 * 2048, ?ERX_MEDIUM_BOOT_SECTORS + 2048 + ?ERX_MEDIUM_SYSTEM_SECTORS),
    ?assert(?ERX_MEDIUM_DATA_START + ?ERX_MEDIUM_DATA_SECTORS_MIN < 1 bsl 32),
    ?assertEqual(446, ?ERX_MBR_ENTRIES_OFFSET),
    ?assertEqual(510, ?ERX_MBR_SIGNATURE_OFFSET),
    ?assertEqual(?ERX_MBR_SIGNATURE_OFFSET, ?ERX_MBR_ENTRIES_OFFSET + ?ERX_MBR_ENTRIES * ?ERX_MBR_ENTRY_SIZE).

place_test_() ->
    Window = {vault, 1000, 10},
    [?_assertEqual({ok, 1000}, erx_blk_table:place(Window, 0, 1)),
     ?_assertEqual({ok, 1009}, erx_blk_table:place(Window, 9, 1)),
     ?_assertEqual({ok, 1002}, erx_blk_table:place(Window, 2, 8)),
     ?_assertEqual({error, erange}, erx_blk_table:place(Window, 10, 1)),
     ?_assertEqual({error, erange}, erx_blk_table:place(Window, 9, 2)),
     ?_assertEqual({error, erange}, erx_blk_table:place(Window, 1 bsl 70, 1)),
     ?_assertEqual({error, einval}, erx_blk_table:place(Window, 0, 0)),
     ?_assertEqual({error, einval}, erx_blk_table:place(Window, -1, 1)),
     ?_assertEqual({error, einval}, erx_blk_table:place(Window, 0, one)),
     ?_assertEqual({error, einval}, erx_blk_table:place(Window, 1.0, 1))].

%% The record_volume window lies on the whole record partition for the holder whose
%% system_image record names it, whatever the boot words name, since the record partition
%% belongs to neither slot; a record without the word, or one the reader refuses, gives
%% none. The window takes no write: abi/manifest.txt does not mark the role writable.
-define(VOLUME, {record_volume, ?ERX_MEDIUM_RECORD_START, ?ERX_MEDIUM_RECORD_SECTORS}).

booted_record_volume_test_() ->
    Named = ?RECORD ++ ["record_volume"],
    [?_assertEqual({a, [?SYSTEM_A, ?VOLUME], ok}, erx_blk_table:booted([["boot", "normal", "a"], Named])),
     ?_assertEqual({none, [?VOLUME], ok}, erx_blk_table:booted([["boot", "unknown", "none"], Named])),
     ?_assertEqual({none, [?VOLUME], ok}, erx_blk_table:booted([Named])),
     ?_assertEqual({none, [?VOLUME], {error, bad_boot}}, erx_blk_table:booted([["boot", "normal", "c"], Named])),
     ?_assertEqual({a, [?SYSTEM_A], ok}, erx_blk_table:booted([["boot", "normal", "a"], ?RECORD])),
     ?_assertMatch({a, [], {error, {bad_device_record, _}}}, erx_blk_table:booted([["boot", "normal", "a"], Named, Named])),
     ?_assert(erx_blk_table:read_only(record_volume))].
