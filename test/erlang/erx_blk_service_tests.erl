%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

%% EUnit cases of the first boot's fresh sector (docs/design-storage.md, "The first
%% boot"): its decoder, erx_blk_table:flags/1, and the partition process, erx_blk_service,
%% which reads it before it admits the table, names each window's flag in the window's
%% info and clears a flag at the window's clear_fresh/1. The encodings are written out
%% here, not taken from erx_abi.hrl, so a wrong row of abi/medium.txt fails these cases.
%% The device is a stand-in registered as erx_blk over a medium held in its own state,
%% which logs every request it takes and fails the ones a case names.
%% test/host/erx_blk_test.rb runs them on stock's emulator.

-module(erx_blk_service_tests).
-include_lib("eunit/include/eunit.hrl").
-include("generated/erx_abi.hrl").

-define(SECTOR, 512).
-define(DATA, ?ERX_MEDIUM_DATA_SECTORS_MIN).
-define(CAPACITY, (?ERX_MEDIUM_DATA_START + ?DATA)).
-define(FRESH, (?ERX_MEDIUM_RECORD_START + 1)).

%% Block 0 of a partition, 4 KiB, which the stamp fills with 64 lines, eight a sector.
-define(STAMP_SECTORS, 8).
-define(STAMP, <<"erxos partition stamp: no volume yet; the first boot makes one.\n">>).

-define(BOTH,<<"erxos fresh partitions: vault data\n">>).
-define(VAULT, <<"erxos fresh partitions: vault\n">>).
-define(DATA_ONLY, <<"erxos fresh partitions: data\n">>).

sector(Text) -> <<Text/binary, 0:((?SECTOR - byte_size(Text)) * 8)>>.
zeros() -> <<0:(?SECTOR * 8)>>.
stamp_sector() -> binary:copy(?STAMP, ?SECTOR div byte_size(?STAMP)).

%% The decoder: each encoding names its partitions; zeros, any one byte changed at the
%% first or the last offset, and a sector whose first half is an encoding and whose
%% second half is not, name none.
encodings_test_() ->
    Named = [{?BOTH, [vault, data]}, {?VAULT, [vault]}, {?DATA_ONLY, [data]}],
    [?_assertEqual(Roles, erx_blk_table:flags(sector(Text))) || {Text, Roles} <- Named] ++
        [?_assertEqual([], erx_blk_table:flags(zeros())),
         ?_assertEqual([], erx_blk_table:flags(<<>>)),
         ?_assertEqual([], erx_blk_table:flags(<<(sector(?BOTH))/binary, 0>>)),
         ?_assertEqual([], erx_blk_table:flags(binary:part(sector(?BOTH), 0, ?SECTOR - 1)))] ++
        [?_assertEqual([], erx_blk_table:flags(flip(sector(Text), Offset)))
         || {Text, _} <- Named, Offset <- [0, ?SECTOR - 1]] ++
        [?_assertEqual([], erx_blk_table:flags(<<(binary:part(sector(Text), 0, ?SECTOR div 2))/binary,
                                                 (binary:copy(<<16#e5>>, ?SECTOR div 2))/binary>>))
         || {Text, _} <- Named].

%% An encoding whose last byte differs, a zero turned into one, names none: the sector is
%% compared whole, not its text alone.
a_sector_differing_in_its_last_byte_names_none_test() ->
    ?assertEqual([], [Text || Text <- [?BOTH, ?VAULT, ?DATA_ONLY],
                              erx_blk_table:flags(flip(sector(Text), ?SECTOR - 1)) =/= []]).

%% The encoding of each set of flags is the one the decoder names, and no flags is zeros.
encode_test_() ->
    [?_assertEqual(sector(?BOTH), erx_blk_table:fresh_sector([vault, data])),
     ?_assertEqual(sector(?VAULT), erx_blk_table:fresh_sector([vault])),
     ?_assertEqual(sector(?DATA_ONLY), erx_blk_table:fresh_sector([data])),
     ?_assertEqual(zeros(), erx_blk_table:fresh_sector([])),
     ?_assertEqual(?FRESH, erx_blk_table:fresh_place())].

flip(Bytes, Offset) ->
    <<Before:Offset/binary, Byte, After/binary>> = Bytes,
    <<Before/binary, (Byte bxor 1), After/binary>>.

%% Each case starts the stand-in device and the partition process, and ends both.
service_test_() ->
    {foreach, fun() -> ok end, fun(ok) -> stop() end,
     [fun a_packed_medium_names_both_windows_fresh/0,
      fun clears_answer_after_the_read_back_and_keep_the_other_flag/0,
      fun a_clear_on_a_window_without_a_flag_is_refused/0,
      fun a_clear_whose_read_back_differs_leaves_the_window_fresh/0,
      fun a_clear_whose_write_or_flush_fails_leaves_the_window_fresh/0,
      fun a_failed_read_of_the_fresh_sector_names_every_window_and_none_fresh/0,
      fun a_malformed_fresh_sector_names_none_fresh/0,
      fun no_window_writes_the_fresh_sector/0,
      fun a_flag_over_a_partition_whose_block_0_is_not_the_stamp_names_no_format/0,
      fun a_flag_over_an_unreadable_block_0_names_no_format/0,
      fun a_clear_from_a_process_that_is_not_the_window_is_refused/0,
      fun a_window_whose_block_0_a_format_replaced_is_no_longer_fresh/0]}.

a_packed_medium_names_both_windows_fresh() ->
    start(sector(?BOTH), #{}),
    ?assertEqual(#{record => false, boot_a => false, boot_b => false, vault => true, data => true},
                 maps:map(fun(_Role, Window) -> fresh(Window) end, windows())),
    ?assertEqual([], writes()).

%% The data window's clear writes the vault's flag alone, flushes, reads the sector back
%% and only then answers; the vault's then leaves zeros, and neither window is fresh.
clears_answer_after_the_read_back_and_keep_the_other_flag() ->
    start(sector(?BOTH), #{}),
    #{vault := Vault, data := Data} = windows(),
    Before = length(ops()),
    ?assertEqual(ok, erx_blk_window:clear_fresh(Data)),
    ?assertEqual([{write, ?FRESH, sector(?VAULT)}, flush, {read, ?FRESH, 1}], lists:nthtail(Before, ops())),
    ?assertEqual({false, true}, {fresh(Data), fresh(Vault)}),
    ?assertEqual(ok, erx_blk_window:clear_fresh(Vault)),
    ?assertEqual(zeros(), medium_sector(?FRESH)),
    ?assertEqual({false, false}, {fresh(Data), fresh(Vault)}).

a_clear_on_a_window_without_a_flag_is_refused() ->
    start(sector(?DATA_ONLY), #{}),
    #{vault := Vault, boot_a := Boot, data := Data} = windows(),
    ?assertEqual({error, einval}, erx_blk_window:clear_fresh(Vault)),
    ?assertEqual({error, einval}, erx_blk_window:clear_fresh(Boot)),
    ?assertEqual(ok, erx_blk_window:clear_fresh(Data)),
    ?assertEqual({error, einval}, erx_blk_window:clear_fresh(Data)),
    ?assertEqual([{write, ?FRESH, zeros()}], writes()).

%% A read-back that differs from what was written answers an error, and the flag stays in
%% the partition process's state, so the window stays fresh and a later clear writes the
%% sector from that state.
a_clear_whose_read_back_differs_leaves_the_window_fresh() ->
    start(sector(?BOTH), #{{read_back, ?FRESH} => sector(?BOTH)}),
    #{data := Data, vault := Vault} = windows(),
    ?assertEqual({error, eio}, erx_blk_window:clear_fresh(Data)),
    ?assertEqual({true, true}, {fresh(Data), fresh(Vault)}),
    fault(#{}),
    ?assertEqual(ok, erx_blk_window:clear_fresh(Vault)),
    ?assertEqual(sector(?DATA_ONLY), medium_sector(?FRESH)),
    ?assertEqual({true, false}, {fresh(Data), fresh(Vault)}).

a_clear_whose_write_or_flush_fails_leaves_the_window_fresh() ->
    start(sector(?BOTH), #{write => {error, erofs}}),
    #{data := Data} = windows(),
    ?assertEqual({error, erofs}, erx_blk_window:clear_fresh(Data)),
    ?assert(fresh(Data)),
    fault(#{flush => {error, io}}),
    ?assertEqual({error, eio}, erx_blk_window:clear_fresh(Data)),
    ?assert(fresh(Data)),
    fault(#{}),
    ?assertEqual(ok, erx_blk_window:clear_fresh(Data)),
    ?assertNot(fresh(Data)).

%% A read of the fresh sector that fails names no partition: the table is admitted as
%% read, every window is named, none is fresh, and nothing is written.
a_failed_read_of_the_fresh_sector_names_every_window_and_none_fresh() ->
    start(sector(?BOTH), #{{read, ?FRESH} => {error, io}}),
    Windows = windows(),
    ?assertEqual([boot_a, boot_b, data, record, vault], lists:sort(maps:keys(Windows))),
    ?assertEqual([], [Role || Role := Window <- Windows, fresh(Window)]),
    ?assertEqual({error, einval}, erx_blk_window:clear_fresh(maps:get(data, Windows))),
    ?assertEqual([], writes()).

a_malformed_fresh_sector_names_none_fresh() ->
    start(flip(sector(?BOTH), ?SECTOR - 1), #{}),
    ?assertEqual([], [Role || Role := Window <- windows(), fresh(Window)]).

%% The record window covers the fresh sector but takes no write in the record partition's
%% first MiB, the boot sector's and the fresh sector's erase unit, so nothing but the
%% partition process sets or clears a flag; the reset count's sector, the first of the
%% next MiB, takes one.
no_window_writes_the_fresh_sector() ->
    start(zeros(), #{}),
    #{record := Record} = windows(),
    Offset = ?FRESH - ?ERX_MEDIUM_RECORD_START,
    ?assertEqual({error, erofs}, erx_blk_window:write(Record, Offset, sector(?BOTH))),
    ?assertEqual({error, erofs}, erx_blk_window:write(Record, Offset - 1, <<(zeros())/binary, (sector(?BOTH))/binary>>)),
    ?assertEqual({error, erofs}, erx_blk_window:write(Record, 0, zeros())),
    ?assertEqual({error, erofs}, erx_blk_window:write(Record, ?ERX_MEDIUM_ERASE_SECTORS - 1, zeros())),
    ?assertEqual(ok, erx_blk_window:write(Record, ?ERX_MEDIUM_ERASE_SECTORS, zeros())),
    ?assertEqual(zeros(), medium_sector(?FRESH)),
    %% A window of another role, such as a drive's on another device, writes the sector
    %% of its own whose number the fresh sector's is.
    ?assertEqual({ok, ?FRESH}, erx_blk_table:place_write({drive, 0, ?CAPACITY}, ?FRESH, 1)),
    ?assertEqual([], [Role || Role := Window <- windows(), fresh(Window)]).

%% A set flag counts only while its partition's block 0 is the stamp as the packer wrote
%% it: here the last byte of the data partition's block 0 differs, so the data window is
%% not fresh and nothing is written, while the vault's is. The vault's clear keeps the
%% data partition's flag in the sector, which names nothing while the stamp is gone, and
%% the data window's own clear is refused.
a_flag_over_a_partition_whose_block_0_is_not_the_stamp_names_no_format() ->
    Last = ?ERX_MEDIUM_DATA_START + ?STAMP_SECTORS - 1,
    start(sector(?BOTH), #{}, #{Last => flip(stamp_sector(), ?SECTOR - 1)}),
    #{vault := Vault, data := Data} = windows(),
    ?assertEqual({true, false}, {fresh(Vault), fresh(Data)}),
    ?assertEqual([], writes()),
    ?assertEqual({error, einval}, erx_blk_window:clear_fresh(Data)),
    ?assertEqual(ok, erx_blk_window:clear_fresh(Vault)),
    ?assertEqual([{write, ?FRESH, sector(?DATA_ONLY)}], writes()),
    ?assertEqual({false, false}, {fresh(Vault), fresh(Data)}).

%% A block 0 that does not read is no stamp: the vault's read fails at its fourth sector,
%% so the vault window is not fresh, the data window is, and nothing is written.
a_flag_over_an_unreadable_block_0_names_no_format() ->
    start(sector(?BOTH), #{{read, ?ERX_MEDIUM_VAULT_START + 3} => {error, io}}),
    #{vault := Vault, data := Data} = windows(),
    ?assertEqual({false, true}, {fresh(Vault), fresh(Data)}),
    ?assertEqual({error, einval}, erx_blk_window:clear_fresh(Vault)),
    ?assertEqual([], writes()).

%% The flag a clear drops is that of the window that asks, known by its pid: a process
%% that is not a window, here the case's own, clears nothing whatever its message names.
a_clear_from_a_process_that_is_not_the_window_is_refused() ->
    start(sector(?BOTH), #{}),
    #{data := Data} = windows(),
    ?assertNotEqual(ok, gen_server:call(erx_blk_service, {clear_fresh, data})),
    ?assertNotEqual(ok, gen_server:call(erx_blk_service, clear_fresh)),
    ?assert(fresh(Data)),
    ?assertEqual([], writes()).

%% Once a format's last write has replaced the stamp in block 0, the window is no longer
%% fresh, though its flag is still set and its clear still answers: an ask after the
%% format, as a restarted mount step makes, never formats the volume just made.
a_window_whose_block_0_a_format_replaced_is_no_longer_fresh() ->
    start(sector(?BOTH), #{}),
    #{vault := Vault, data := Data} = windows(),
    ?assert(fresh(Data)),
    ?assertEqual(ok, erx_blk:write(?ERX_MEDIUM_DATA_START, zeros())),
    ?assertEqual({false, true}, {fresh(Data), fresh(Vault)}),
    ?assertEqual(ok, erx_blk_window:clear_fresh(Data)),
    ?assertEqual(sector(?VAULT), medium_sector(?FRESH)).

%% The partition process over a medium holding the good table, Fresh at the fresh sector
%% and the stamp over block 0 of the vault's and the data partition, with Sectors replacing
%% the sectors they name, the stand-in failing what Faults names.
start(Fresh, Faults) -> start(Fresh, Faults, #{}).

start(Fresh, Faults, Sectors) ->
    Records = maps:from_list([{Sector, Bytes} || {{Name, Sector}, {Name, Bytes}}
                                                     <- lists:zip(erx_blk_table:records(),
                                                                  erx_blk_table_tests:records(?DATA))]),
    Stamps = maps:from_list([{Start + Offset, stamp_sector()}
                             || Start <- [?ERX_MEDIUM_VAULT_START, ?ERX_MEDIUM_DATA_START],
                                Offset <- lists:seq(0, ?STAMP_SECTORS - 1)]),
    Medium = maps:merge(maps:merge(Records, Stamps), Sectors#{?FRESH => Fresh}),
    Device = spawn(fun() -> device(#{medium => Medium, faults => Faults, ops => []}) end),
    true = register(erx_blk, Device),
    {ok, Service} = erx_blk_service:start_link(),
    unlink(Service),
    ok.

stop() ->
    lists:foreach(fun(Name) ->
                          case whereis(Name) of
                              undefined -> ok;
                              Pid -> end_process(Pid)
                          end
                  end, [erx_blk_service, erx_blk]).

end_process(Pid) ->
    Monitor = monitor(process, Pid),
    exit(Pid, kill),
    receive {'DOWN', Monitor, process, Pid, _} -> ok end.

windows() ->
    maps:from_list([{Role, Window} || Role <- [record, boot_a, boot_b, vault, data],
                                      {ok, Window} <- [erx_blk_service:window(Role)]]).

fresh(Window) ->
    {ok, #{fresh := Fresh}} = erx_blk_window:info(Window),
    Fresh.

ops() -> control(ops).
writes() -> [Op || Op = {write, _, _} <- ops()].
medium_sector(Sector) -> control({sector, Sector}).
fault(Faults) -> control({faults, Faults}).

control(Request) ->
    erx_blk ! {control, self(), Request},
    receive {control, Answer} -> Answer after 5000 -> error(no_device_answer) end.

%% The stand-in: info, reads, writes and flushes over the medium, each logged in ops; a
%% fault {read, Sector} answers its value instead to any read that covers Sector, a fault
%% write or flush to every write or flush, and {read_back, Sector} answers its bytes to a
%% read of Sector once that sector has been written.
device(State = #{medium := Medium, ops := Ops}) ->
    receive
        {'$gen_call', From, Stamped} ->
            Request = unstamped(Stamped),
            {Answer, Next} = answer(Request, State),
            gen_server:reply(From, Answer),
            device(Next#{ops := Ops ++ [Request]});
        {control, From, ops} ->
            From ! {control, Ops},
            device(State);
        {control, From, {sector, Sector}} ->
            From ! {control, maps:get(Sector, Medium, zeros())},
            device(State);
        {control, From, {faults, New}} ->
            From ! {control, ok},
            device(State#{faults := New, written => false});
        _Other ->
            device(State)
    end.

%% A request without the acceptance time erx_blk stamps on it, which the stand-in ignores.
unstamped({read, current, Sector, Count, _Accepted}) -> {read, Sector, Count};
unstamped({write, current, Sector, Bytes, _Accepted}) -> {write, Sector, Bytes};
unstamped({flush, current, _Accepted}) -> flush;
unstamped(info) -> info.

answer(info, State) ->
    {{ok, #{transport => virtio_mmio, capacity => ?CAPACITY, max_sectors => 8, flush => true, detail => #{}}}, State};
answer({read, Sector, 1}, State = #{medium := Medium, faults := Faults}) ->
    case {Faults, maps:get(written, State, false)} of
        {#{{read, Sector} := Failed}, _} -> {Failed, State};
        {#{{read_back, Sector} := Bytes}, true} -> {{ok, Bytes}, State};
        _ -> {{ok, maps:get(Sector, Medium, zeros())}, State}
    end;
answer({read, Sector, Count}, State = #{medium := Medium, faults := Faults}) ->
    Sectors = lists:seq(Sector, Sector + Count - 1),
    case [Failed || S <- Sectors, {read, Faulty} := Failed <- Faults, Faulty =:= S] of
        [Failed | _] -> {Failed, State};
        [] -> {{ok, << <<(maps:get(S, Medium, zeros()))/binary>> || S <- Sectors >>}, State}
    end;
answer({write, Sector, Bytes}, State = #{medium := Medium, faults := Faults}) ->
    case Faults of
        #{write := Failed} -> {Failed, State};
        #{} -> {ok, State#{medium := Medium#{Sector => Bytes}, written => true}}
    end;
answer(flush, State = #{faults := Faults}) ->
    {maps:get(flush, Faults, ok), State}.
