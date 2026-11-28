%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

%% EUnit cases of the media domain's rungs of docs/design-recovery.md over the block
%% window stand-in, erx_ram_window, with its faults: a window request dropped or
%% delayed, and a break that ends an unclean window ("Promises across a break";
%% docs/design-drives.md, "Failure handling"). The volumes are the FAT16 and FAT32
%% images of ERX_FAT_IMAGES (test/fixtures/fat_volumes.rb), each holding hello.txt.

-module(erx_media_recovery_tests).
-include_lib("eunit/include/eunit.hrl").
-include("erx_fs_waits.hrl").

-import(erx_media_volume_tests, [image/1, mbr/2, sectors/1, facet/1]).

-define(SECTOR, 512).
-define(START, 2048).
-define(HELLO, <<"hello, stick\n">>).
%% Longer than the volume's window deadline, the case's own bound on a wait it ends.
-define(CASE_BOUND_S, 60).

%% A medium of two volumes, FAT16 then FAT32, behind one whole-medium window.
two_volume_medium() ->
    [Fat16, Fat32] = [image("fat16.img"), image("fat32.img")],
    Second = ?START + sectors(Fat16),
    mbr([{16#0e, ?START, sectors(Fat16)}, {16#0c, Second, sectors(Fat32)}], [{?START, Fat16}, {Second, Fat32}]).

%% The one volume of a medium with no table, read through Window, and its hello.txt.
mounted(Window) ->
    ok = erx_media_volume:new_mounts(),
    {ok, Sup} = erx_media_medium:start_link(),
    {none, [{_, Volume}], 0} = erx_media_medium:read(Sup, Window),
    {Volume, hello(Volume)}.

hello(Volume) ->
    {ok, dir, Root} = erx_media_volume:root(Volume),
    {ok, file, File} = erx_media_volume:walk(Volume, Root, <<"hello.txt">>),
    File.

%% A read of File's first bytes, as the media tree hands the volume one, and its answer
%% within Ms.
read(Volume, File, Ms) ->
    Alias = alias(),
    Volume ! ?ERX_FS_WAIT({self(), Alias}, {read, File, 0, 64}),
    answer(Alias, Ms).

answer(Alias, Ms) ->
    receive ?ERX_FS_ANSWER(Alias, Result) -> Result after Ms -> unanswered end.

ends(Pid) ->
    Monitor = monitor(process, Pid),
    receive {'DOWN', Monitor, process, Pid, _} -> true after 2000 -> false end.

%% A window request dropped unanswered ends at the volume's own deadline: the read
%% answers eio, not a hang, and the volume serves the next read.
a_dropped_window_request_ends_at_the_volumes_deadline_test_() ->
    {timeout, ?CASE_BOUND_S, fun dropped_request/0}.

dropped_request() ->
    Window = erx_ram_window:proxy(image("fat16.img"), ok),
    {Volume, File} = mounted(Window),
    ok = erx_ram_window:fault(Window, {read, silent}),
    ?assertEqual({error, eio}, read(Volume, File, (?CASE_BOUND_S - 5) * 1000)),
    ?assertEqual({ok, ?HELLO}, read(Volume, File, 2000)).

%% A window request answered late, within the deadline, is waited for: the read
%% answers its data.
a_delayed_window_request_is_waited_for_test() ->
    Window = erx_ram_window:proxy(image("fat16.img"), ok),
    {Volume, File} = mounted(Window),
    ok = erx_ram_window:fault(Window, {read, {late, 500}}),
    ?assertEqual(unanswered, read(Volume, File, 100)),
    ?assertEqual({ok, ?HELLO}, read(Volume, File, 2000)).

%% Two volumes on one whole-medium window (docs/design-recovery.md's case table). A
%% break that finds the window clean is unseen. A writes kept.txt and syncs; then it
%% writes over kept.txt and syncs again, its writes answered and its flush held; B reads; a
%% break finds the window unclean and ends it, dropping the volatile part. Both
%% volumes end with the medium, A's second sync is never answered ok, and the drive's
%% next ask mounts the medium afresh from a new window over what the break left: both
%% volumes read, and kept.txt holds what the first sync made durable.
an_unclean_break_ends_both_volumes_and_the_medium_mounts_afresh_test_() ->
    {timeout, 30, fun unclean_break/0}.

unclean_break() ->
    Window = erx_ram_window:start(two_volume_medium(), #{notify => self()}),
    Facet = spawn(fun() -> facet(Window) end),
    ok = erx_media_volume:new_mounts(),
    {ok, Drive} = erx_media_drive:start_link(0, fun() -> Facet end),
    unlink(Drive),
    try
        {ok, #{table := {mbr, [{_, A}, {_, B}], 0}}} = gen_server:call(Drive, medium, 5000),
        [FileA, FileB] = [hello(Volume) || Volume <- [A, B]],
        ?assertEqual(carried_on, erx_ram_window:break(Window)),
        ?assertEqual({ok, ?HELLO}, read(A, FileA, 2000)),
        ?assertEqual(ok, written(A, <<"kept\n">>)),
        ok = erx_ram_window:fault(Window, {flush, {late, 30000}}),
        Test = self(),
        spawn(fun() -> Test ! {synced, written(A, <<"lost\n">>)} end),
        ?assertEqual(held, receive {held, Window, flush} -> held after 5000 -> running end),
        Alias = alias(),
        B ! ?ERX_FS_WAIT({self(), Alias}, {read, FileB, 0, 64}),
        {ended, Left} = erx_ram_window:break(Window),
        ?assertEqual([true, true], [ends(Volume) || Volume <- [A, B]]),
        ?assertNotEqual(ok, receive {synced, Synced} -> Synced after 2000 -> unanswered end),
        ?assertNotMatch({ok, _}, answer(Alias, 0)),
        Fresh = erx_ram_window:start(Left, #{}),
        Facet ! {window, Fresh},
        {ok, #{table := {mbr, [{_, A2}, {_, B2}], 0}}} = gen_server:call(Drive, medium, 5000),
        ?assertEqual([{ok, ?HELLO}, {ok, ?HELLO}], [read(Volume, hello(Volume), 2000) || Volume <- [A2, B2]]),
        {ok, dir, Root} = erx_media_volume:root(A2),
        {ok, file, Kept} = erx_media_volume:walk(A2, Root, <<"kept.txt">>),
        ?assertEqual({ok, <<"kept\n">>}, read(A2, Kept, 2000))
    after
        [exit(P, kill) || P <- [Drive, Facet]]
    end.

%% Bytes written at the start of kept.txt on Volume, made if it is not there, and
%% synced: the sync's answer, or the volume's end.
written(Volume, Bytes) ->
    try
        {ok, dir, Root} = erx_media_volume:root(Volume),
        {ok, file, File} = erx_media_volume:create(Volume, Root, <<"kept.txt">>, open),
        {ok, _} = erx_media_volume:write(Volume, File, 0, Bytes),
        erx_media_volume:fsync(Volume)
    catch
        exit:Why -> {ended, Why}
    end.
