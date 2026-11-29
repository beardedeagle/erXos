%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

%% EUnit cases of the blk benchmark's guest (bench/erx_blk_bench.erl), compiled with TEST,
%% over a real data window (erx_blk_window) in front of a stand-in device process
%% registered as erx_blk that holds a disk of numbered sectors and logs every request it
%% takes: a sequential sample walks the scratch region in order and starts again at its
%% start; random samples are the seed's draws, so every run reaches the same sectors, each
%% aligned to the size and inside the region; the writes of seq-write and rand-write land
%% in the region and put back what they read, so the disk ends as it began; a size above
%% the transport's largest request is unsupported and a failed read fails the cell, each
%% as a summary the host judges; and a reason holds only characters a BENCH line carries.
%% test/host/erx_blk_bench_test.rb runs them on stock's emulator.

-module(erx_blk_bench_tests).
-include_lib("eunit/include/eunit.hrl").

-define(SECTOR, 512).
%% The stand-in's disk, the data window over its sectors START to START + LENGTH - 1, and
%% the scratch region, SCRATCH sectors from FIRST in the window, so a lost offset of
%% either reaches other sectors than the ones each case names.
-define(DISK_SECTORS, 32).
-define(START, 8).
-define(LENGTH, 16).
-define(FIRST, 4).
-define(SCRATCH, 8).
-define(MAX, 8).
%% The device's sector of the region's sector S.
-define(AT(S), (?START + ?FIRST + (S))).
-define(CLOCK, #{clock => <<"counter">>, frequency_hz => 1000000}).

blk_bench_test_() ->
    {foreach, fun() -> start_device(answer) end, fun stop_device/1,
     [fun a_sequential_sample_walks_the_region_and_starts_again/0,
      fun random_samples_are_the_seeds_draws_aligned_inside_the_region/0,
      fun every_write_lands_in_the_region_and_puts_back_what_it_read/0,
      fun a_size_above_the_largest_request_is_unsupported/0,
      fun a_reason_holds_only_what_a_bench_line_carries/0]}.

a_failed_read_fails_the_cell_test() ->
    Device = start_device(refuse_reads),
    try
        Cell = erx_blk_bench:cell(<<"rand-read">>, 1, {ok, region()}, arguments(1), ?CLOCK),
        ?assertMatch(#{status := <<"failed">>, reason := <<"a read failed: eio">>, samples := 0}, Cell)
    after
        stop_device(Device)
    end.

%% Two requests a sample over the region's 8 sectors of 2: slots 0 and 1, then 2 and 3,
%% then, since two more would run past the region's end, 0 and 1 again.
a_sequential_sample_walks_the_region_and_starts_again() ->
    Act = erx_blk_bench:act(<<"seq-read">>, 2, region(), #{requests => 2}),
    {ok, Ticks, _} = erx_blk_bench:timed(Act, 3, erx_blk_bench:start(), []),
    ?assertMatch([_, _, _], Ticks),
    ?assert(lists:all(fun(T) -> is_integer(T) andalso T >= 0 end, Ticks)),
    ?assertEqual([{read, ?AT(Sector), 2} || Sector <- [0, 2, 4, 6, 0, 2]], requests_since_last_ask()).

%% The seed's twelve draws over the region's four slots of 2 sectors, the same each run.
random_samples_are_the_seeds_draws_aligned_inside_the_region() ->
    Act = erx_blk_bench:act(<<"rand-read">>, 2, region(), #{requests => 1}),
    Expected = [{read, ?AT(Sector), 2} || Sector <- [2, 4, 0, 2, 0, 2, 4, 0, 0, 0, 6, 2]],
    {ok, _, _} = erx_blk_bench:timed(Act, 12, erx_blk_bench:start(), []),
    ?assertEqual(Expected, requests_since_last_ask()),
    {ok, _, _} = erx_blk_bench:timed(Act, 12, erx_blk_bench:start(), []),
    ?assertEqual(Expected, requests_since_last_ask()).

every_write_lands_in_the_region_and_puts_back_what_it_read() ->
    Before = disk(),
    [begin
         Act = erx_blk_bench:act(Operation, 2, region(), #{requests => 3}),
         {ok, _, _} = erx_blk_bench:timed(Act, 4, erx_blk_bench:start(), [])
     end || Operation <- [<<"seq-write">>, <<"rand-write">>]],
    Writes = [Sector || {write, Sector, _} <- requests_since_last_ask()],
    ?assertEqual(4 * 3 + 4, length(Writes)),
    ?assert(lists:all(fun(Sector) -> Sector >= ?AT(0) andalso Sector + 2 =< ?AT(?SCRATCH) end, Writes)),
    ?assertEqual(Before, disk()).

a_size_above_the_largest_request_is_unsupported() ->
    Cell = erx_blk_bench:cell(<<"seq-read">>, ?MAX * 2, {ok, region()}, arguments(64), ?CLOCK),
    ?assertMatch(#{benchmark := <<"blk">>, operation := <<"seq-read">>, status := <<"unsupported">>, samples := 0,
                   conditions := #{parameters := #{sectors := 16, requests := 64, scratch := ?SCRATCH}}}, Cell),
    ?assertEqual([], requests_since_last_ask()).

a_reason_holds_only_what_a_bench_line_carries() ->
    Reason = erx_bench_hist:reason("a read failed", {<<"\e[31m\n">>, lists:duplicate(100, $x)}),
    ?assert(byte_size(Reason) =< 80),
    Allowed = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 ,:_()-",
    ?assert(lists:all(fun(C) -> lists:member(C, Allowed) end, binary_to_list(Reason))),
    ?assertMatch(<<"a read failed: ", _/binary>>, Reason).

%% The data window over the stand-in and its scratch region, in the shape
%% erx_blk_bench's region/1 answers.
region() ->
    {ok, Window} = erx_blk_window:start_link({data, ?START, ?LENGTH}, ?MAX),
    #{window => Window, first => ?FIRST, length => ?SCRATCH, max => ?MAX}.

arguments(Requests) -> #{warmup => 0, samples => 1, requests => Requests, scratch => ?SCRATCH}.

%% A device process stand-in under the name erx_blk, answering the window's read, write
%% and flush calls: a disk whose every sector holds its number, the requests it took in
%% order, and, when Mode is refuse_reads, eio for a read.
start_device(Mode) ->
    Disk = << <<Sector:(?SECTOR)/unit:8>> || Sector <- lists:seq(0, ?DISK_SECTORS - 1) >>,
    Device = spawn(fun() -> device(Mode, Disk, []) end),
    true = register(erx_blk, Device),
    Device.

device(Mode, Disk, Log) ->
    receive
        {'$gen_call', From, Stamped} ->
            %% erx_blk names each call's medium as its second element and stamps it with its
            %% acceptance as the last; the window here carries current, and the log keeps the
            %% request without either.
            current = element(2, Stamped),
            Request = erlang:delete_element(2, erlang:delete_element(tuple_size(Stamped), Stamped)),
            {Answer, Next} = answer(Mode, Request, Disk),
            gen_server:reply(From, Answer),
            device(Mode, Next, [Request | Log]);
        {state, From} ->
            From ! {state, Disk, lists:reverse(Log)},
            device(Mode, Disk, [])
    end.

%% The answer to one request and the disk after it.
answer(refuse_reads, {read, _, _}, Disk) ->
    {{error, eio}, Disk};
answer(_Mode, {read, Sector, Count}, Disk) ->
    {{ok, binary:part(Disk, Sector * ?SECTOR, Count * ?SECTOR)}, Disk};
answer(_Mode, {write, Sector, Bytes}, Disk) ->
    <<Head:(Sector * ?SECTOR)/binary, _:(byte_size(Bytes))/binary, Tail/binary>> = Disk,
    {ok, <<Head/binary, Bytes/binary, Tail/binary>>};
answer(_Mode, {flush}, Disk) ->
    {ok, Disk}.

%% The disk, and the requests the device took since the last ask: each ask clears them.
state() ->
    erx_blk ! {state, self()},
    receive {state, Disk, Log} -> {Disk, Log} end.

disk() -> element(1, state()).

requests_since_last_ask() -> element(2, state()).

stop_device(Device) ->
    Monitor = monitor(process, Device),
    exit(Device, kill),
    receive {'DOWN', Monitor, process, Device, _} -> ok end.
