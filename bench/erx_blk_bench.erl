%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_blk_bench).
-moduledoc """
The blk benchmark's guest (docs/design-storage.md, "Performance";
docs/todo-performance.md, the SD controller's programmed I/O): the block driver's
throughput and request rate as a client of the block service sees them, through the
data partition's window (erx_blk_service:window(data), erx_blk_window), which maps
its sectors to the data partition's and to nothing else. It runs in the domain that
holds the block device, the storage domain, where the harness loads it by erpc.

The scratch region is the last Scratch sectors of the data window. Each operation
runs at each request size of Sizes sectors, one request outstanding at a time:

  seq-read    a sample is Requests reads of the size, one after another, from a
              cursor that moves through the scratch region and back to its start
  seq-write   a sample is Requests writes the same way
  rand-read   a sample is one read at a random sector of the region, aligned to the
              size, from a seeded generator, so every run reads the same sectors
  rand-write  a sample is one write the same way

Every write puts back the bytes an untimed read of the same sectors took just before
it, and the data partition's file system, erx_lfs_sup under erx_storage_sup, is
stopped for the run and started again after it, so no other writer reaches those
sectors between the two and the benchmark leaves the partition as it found it; /data
answers errors meanwhile. A write cell ends with an untimed flush. A
read that answers anything but the size's bytes, a refused write or a failed flush
fails the cell. A size above the transport's max_sectors is unsupported: the window
refuses such a request (einval), and the benchmark does not split it.

cells/2 runs under erx_bench_hist:run/1, which prints the CLOCK line before these
BENCH lines; the host judges them (Erx::BenchMeasurement). Every cell is reported,
whatever happens to it, so the host sees how each ended.
""".
-export([cells/2]).

-ifdef(TEST).
%% For test/erlang/erx_blk_bench_tests.erl only: act/4 (one sample of an operation),
%% timed/4 and start/0 (samples from the seeded start), cell/5 (a cell's summary) and
%% reason/2 (a BENCH line's reason), each documented at its definition.
-export([act/4, cell/5, reason/2, start/0, timed/4]).
-endif.

-define(BENCHMARK, <<"blk">>).
-define(SECTOR_BYTES, 512).
-define(OPERATIONS, [<<"seq-read">>, <<"seq-write">>, <<"rand-read">>, <<"rand-write">>]).
-define(SEED, {16#b1, 16#0c, 16#4b}).
-define(SERVICE_POLLS, 600).
-define(POLL_MS, 100).
-define(REASON_CHARS, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 ,:_()-").

-doc """
The cells for the expensive profile's Warmup and Samples, Requests per sequential
sample, the scratch region's Scratch sectors and the request Sizes, timed on Clock:
each operation in order, each at each size.
""".
-spec cells(#{warmup := non_neg_integer(), samples := pos_integer(), requests := pos_integer(),
              scratch := pos_integer(), sizes := [pos_integer()]}, map()) -> [map()].
cells(#{sizes := Sizes} = Arguments, Clock) ->
    Region = region(Arguments),
    Stopped = try supervisor:terminate_child(erx_storage_sup, erx_lfs_sup) catch exit:Gone -> {error, Gone} end,
    try
        Ready = case Stopped of
                    ok -> Region;
                    {error, Why} -> {error, reason("the data file system did not stop", Why)}
                end,
        [cell(Operation, Size, Ready, Arguments, Clock) || Operation <- ?OPERATIONS, Size <- Sizes]
    after
        _ = Stopped =:= ok andalso supervisor:restart_child(erx_storage_sup, erx_lfs_sup)
    end.

%% The data window, its scratch region's first sector and length, and the transport's
%% largest request, or why there is none. The block service is waited for, since the
%% harness may reach the storage domain before the service has started.
region(#{scratch := Scratch}) ->
    case served(?SERVICE_POLLS) of
        {ok, Window} ->
            {ok, #{sectors := Sectors, max_sectors := Max}} = erx_blk_window:info(Window),
            if
                Sectors >= Scratch ->
                    {ok, #{window => Window, first => Sectors - Scratch, length => Scratch, max => Max}};
                true ->
                    {error, reason("the data window is smaller than the scratch region", Sectors)}
            end;
        {error, Why} ->
            {error, reason("the storage domain serves no data window", Why)}
    end.

served(0) ->
    {error, no_service};
served(Polls) ->
    case whereis(erx_blk_service) of
        undefined -> timer:sleep(?POLL_MS), served(Polls - 1);
        _ -> erx_blk_service:window(data)
    end.

%% A reason a BENCH line can carry (Erx::BenchRecord::REASON): Text and the term, any
%% character outside the pattern's replaced, at most 80 characters.
reason(Text, Term) ->
    Raw = lists:flatten(io_lib:format("~s: ~0p", [Text, Term])),
    Safe = [case lists:member(C, ?REASON_CHARS) of true -> C; false -> $_ end || C <- Raw],
    list_to_binary(lists:sublist(Safe, 80)).

cell(Operation, Size, {error, Why}, Arguments, Clock) ->
    summary(Operation, Size, Arguments, {failed, Why}, [], Clock);
cell(Operation, Size, {ok, #{max := Max}}, Arguments, Clock) when Size > Max ->
    Why = iolist_to_binary(io_lib:format("the transport moves at most ~b sectors a request", [Max])),
    summary(Operation, Size, Arguments, {unsupported, Why}, [], Clock);
cell(Operation, Size, {ok, Region}, #{warmup := Warmup, samples := Samples} = Arguments, Clock) ->
    Act = act(Operation, Size, Region, Arguments),
    {Outcome, Taken} = try
                           {ok, _, Warm} = timed(Act, Warmup, start(), []),
                           {ok, Timed, _} = timed(Act, Samples, Warm, []),
                           measured(Timed, Operation, Region)
                       catch
                           throw:{failed, Why} -> {{failed, Why}, []};
                           Class:Raised -> {{failed, reason("the cell raised", {Class, Raised})}, []}
                       end,
    summary(Operation, Size, Arguments, Outcome, Taken, Clock).

%% A write cell's samples count only once the flush after them has completed.
measured(Taken, Operation, #{window := Window}) when Operation =:= <<"seq-write">>;
                                                          Operation =:= <<"rand-write">> ->
    case erx_blk_window:flush(Window) of
        ok -> {measured, Taken};
        {error, enotsup} -> {measured, Taken};
        {error, _} -> {{failed, <<"the flush after the writes failed">>}, Taken}
    end;
measured(Taken, _Operation, _Region) ->
    {measured, Taken}.

%% Count samples of Act, each its ticks, in the order taken. Act takes the cell's
%% position, the next sequential slot and the random generator, and answers its ticks
%% and the next position.
timed(_Act, 0, Position, Taken) ->
    {ok, lists:reverse(Taken), Position};
timed(Act, Count, Position, Taken) ->
    {Ticks, Next} = Act(Position),
    timed(Act, Count - 1, Next, [Ticks | Taken]).

%% The position a cell starts at: the region's first slot and the generator's seed, so
%% every run of a cell reaches the same sectors in the same order.
start() -> #{slot => 0, rand => rand:seed_s(exsss, ?SEED)}.

%% One sample's act: the untimed preparation, the timed requests, and their ticks.
act(Operation, Size, #{window := Window, first := First, length := Length}, #{requests := Requests}) ->
    Slots = Length div Size,
    case Operation of
        <<"seq-read">> ->
            fun(Position) ->
                {Sector, Next} = sequential(Position, First, Slots, Size, Requests),
                {time(fun() -> reads(Window, Sector, Size, Requests) end), Next}
            end;
        <<"seq-write">> ->
            fun(Position) ->
                {Sector, Next} = sequential(Position, First, Slots, Size, Requests),
                Saved = [read(Window, Sector + Index * Size, Size) || Index <- lists:seq(0, Requests - 1)],
                {time(fun() -> writes(Window, Sector, Size, Saved) end), Next}
            end;
        <<"rand-read">> ->
            fun(Position) ->
                {Sector, Next} = random(Position, First, Slots, Size),
                {time(fun() -> read(Window, Sector, Size) end), Next}
            end;
        <<"rand-write">> ->
            fun(Position) ->
                {Sector, Next} = random(Position, First, Slots, Size),
                Saved = read(Window, Sector, Size),
                {time(fun() -> write(Window, Sector, Saved) end), Next}
            end
    end.

%% The first sector of the next Requests slots, back at the region's start when they
%% would run past its end.
sequential(#{slot := Slot} = Position, First, Slots, Size, Requests) ->
    From = case Slot + Requests > Slots of
               true -> 0;
               false -> Slot
           end,
    {First + Size * From, Position#{slot := From + Requests}}.

%% A slot drawn uniformly from the region's.
random(#{rand := Rand} = Position, First, Slots, Size) ->
    {Value, Next} = rand:uniform_s(Slots, Rand),
    {First + Size * (Value - 1), Position#{rand := Next}}.

%% The ticks Timed takes; what it answers is checked by the reads and writes it makes.
time(Timed) ->
    Start = erlang:monotonic_time(),
    _ = Timed(),
    erlang:monotonic_time() - Start.

reads(_Window, _Sector, _Size, 0) -> ok;
reads(Window, Sector, Size, Left) ->
    _ = read(Window, Sector, Size),
    reads(Window, Sector + Size, Size, Left - 1).

writes(_Window, _Sector, _Size, []) -> ok;
writes(Window, Sector, Size, [Bytes | Rest]) ->
    ok = write(Window, Sector, Bytes),
    writes(Window, Sector + Size, Size, Rest).

read(Window, Sector, Size) ->
    Bytes = Size * ?SECTOR_BYTES,
    case erx_blk_window:read(Window, Sector, Size) of
        {ok, <<_:Bytes/binary>> = Data} -> Data;
        {ok, _} -> throw({failed, <<"a read answered other than the sectors asked">>});
        {error, Why} -> throw({failed, reason("a read failed", Why)})
    end.

write(Window, Sector, Data) ->
    case erx_blk_window:write(Window, Sector, Data) of
        ok -> ok;
        {error, Why} -> throw({failed, reason("a write failed", Why)})
    end.

summary(Operation, Size, #{requests := Requests, scratch := Scratch}, Outcome, Taken, Clock) ->
    {Status, Said} = case Outcome of
                           measured -> {<<"measured">>, #{}};
                           {unsupported, Why} -> {<<"unsupported">>, #{reason => Why}};
                           {failed, Why} -> {<<"failed">>, #{reason => Why}}
                       end,
    PerSample = case Operation of
                    <<"seq-", _/binary>> -> Requests;
                    _ -> 1
                end,
    Parameters = #{sectors => Size, requests => PerSample, scratch => Scratch},
    Conditions = #{load => <<"idle">>, placement => <<"runtime">>, clock => maps:get(clock, Clock),
                   batch => 1, parameters => Parameters},
    Fields = #{benchmark => ?BENCHMARK, operation => Operation, conditions => Conditions,
               frequency_hz => maps:get(frequency_hz, Clock), status => Status,
               counts => #{lost => 0, early => 0, missed => 0}, raw => Taken},
    erx_bench_hist:cell(maps:merge(Fields, Said), Taken).
