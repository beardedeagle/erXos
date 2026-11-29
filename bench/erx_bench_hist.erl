%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_bench_hist).
-moduledoc """
The Erlang guests' histogram, clock calibration and lines (docs/design-bench.md,
"The histogram", "The one clock", "A benchmark"), the Erlang twin of the C
library of test/guest/bench/. An Erlang guest reads ERTS's monotonic time in its
native unit, which on erXos is erx_clock_ns, the system counter in nanoseconds
(otp/erts/emulator/sys/erxos/sys_time.c), so its clock is `counter`; under stock
OTP, as on Linux's Erlang guest, it is the operating system's monotonic clock, so
its clock is `monotonic`. Either way its ticks are nanoseconds.

A histogram's buckets are powers of two split into 64 equal parts: a value under
64 has a bucket of its own, and a larger one shares its bucket with the values
that agree with it in the six bits below its top bit. Each non-empty bucket is
reported as [low, last, count]. The host's Erx::BenchMeasurement is the lines'
one validator; this module only builds them. A cell's samples are the list the
caller timed, in the order it took them, so the summary is a pure function of
that list.

run/1 is a boot's entry: one calibration, whose CLOCK line serves every
benchmark the boot runs, then each guest module's cells (erx_xdomain_bench,
erx_wake_bench), each module exporting cells(Arguments, Clock). main/1 is a stock
OTP boot's entry: the same run, printed under the oracle's identity line.
""".
-export([main/1, run/1, bucket/1, bounds/1, batch/2, cell/2, calibrate/0, clock_line/1, cell_line/1,
         reason/2]).

%% Sub-buckets per octave, and the largest samples a line carries.
-define(SUB, 64).
-define(LARGEST, 16).
%% Back-to-back reads that calibrate the clock, the clock's steps a batch must span,
%% and the largest batch.
-define(CALIBRATION_PAIRS, 10000).
-define(BATCH_SPAN, 100).
-define(BATCH_MAX, 256).
%% The characters a BENCH line's reason may carry (Erx::BenchRecord::REASON).
-define(REASON_CHARS, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 ,:_()-").

-doc """
A reason a BENCH line can carry: Text and the term, any character outside the
pattern's replaced, at most 80 characters. Every guest builds its failed and
unsupported cells' reasons with it.
""".
-spec reason(string(), term()) -> binary().
reason(Text, Term) ->
    Raw = lists:flatten(io_lib:format("~s: ~0p", [Text, Term])),
    Safe = [case lists:member(C, ?REASON_CHARS) of true -> C; false -> $_ end || C <- Raw],
    list_to_binary(lists:sublist(Safe, 80)).

-doc """
A stock OTP boot's entry (docs/design-bench.md, "Linux's Erlang guest"): prints the
oracle's identity line, ERX_ORACLE <version> <flavour>, then run(Guests)'s lines, a
line each, on standard output, and halts the node. The host refuses a boot whose
identity is not the OTP release and flavour it expects.
""".
-spec main([{module(), map()}]) -> no_return().
main(Guests) ->
    Release = erlang:system_info(otp_release),
    {ok, Version} = file:read_file(filename:join([code:root_dir(), "releases", Release, "OTP_VERSION"])),
    io:format("ERX_ORACLE ~s ~s~n", [string:trim(Version), erlang:system_info(emu_flavor)]),
    [io:put_chars([Line, $\n]) || Line <- run(Guests)],
    erlang:halt(0).

-doc """
A boot's lines from the guests it runs, each {Module, Arguments}: the CLOCK line,
then each guest's BENCH lines, Module:cells(Arguments, Clock), in order. A guest
that raises leaves no line, so the host reports its cells as not run; a
calibration that raises leaves no line at all.
""".
-spec run([{module(), map()}]) -> [binary()].
run(Guests) ->
    try calibrate() of
        Clock -> [clock_line(Clock) | lists:append([guest_lines(Guest, Clock) || Guest <- Guests])]
    catch
        _:_ -> []
    end.

guest_lines({Module, Arguments}, Clock) ->
    try
        [cell_line(Cell) || Cell <- Module:cells(Arguments, Clock)]
    catch
        _:_ -> []
    end.

-doc "The index of the bucket holding a non-negative Value.".
-spec bucket(non_neg_integer()) -> non_neg_integer().
bucket(Value) when is_integer(Value), Value >= 0, Value < ?SUB ->
    Value;
bucket(Value) when is_integer(Value), Value >= ?SUB ->
    Shift = top_bit(Value) - 6,
    ?SUB + Shift * ?SUB + ((Value bsr Shift) band (?SUB - 1)).

-doc "The lowest and the last value bucket Index holds, both included.".
-spec bounds(non_neg_integer()) -> {non_neg_integer(), non_neg_integer()}.
bounds(Index) when is_integer(Index), Index >= 0, Index < ?SUB ->
    {Index, Index};
bounds(Index) when is_integer(Index), Index >= ?SUB ->
    Shift = (Index - ?SUB) div ?SUB,
    Low = (?SUB + (Index - ?SUB) rem ?SUB) bsl Shift,
    {Low, Low + (1 bsl Shift) - 1}.

%% The position of Value's top bit, for Value of at least one.
top_bit(Value) -> top_bit(Value bsr 1, 0).

top_bit(0, Bit) -> Bit;
top_bit(Rest, Bit) -> top_bit(Rest bsr 1, Bit + 1).

-doc """
The batch an operation is timed in from its warm-up median (docs/design-bench.md,
"The one clock", short operations): 1 when the median spans 100 of the clock's
steps, and otherwise the smallest power of two of operations that does, at most
256. An Erlang guest's ticks are nanoseconds of a clock that may step more
coarsely, so a step is the calibration's increment, not one tick: the rule is the
C guests', which count the counter's own ticks.
""".
-spec batch(non_neg_integer(), pos_integer()) -> pos_integer().
batch(Median, Increment) when is_integer(Median), Median >= 0, is_integer(Increment), Increment > 0 ->
    span(Median, ?BATCH_SPAN * Increment, 1).

span(Median, Span, Batch) when Median * Batch >= Span; Batch >= ?BATCH_MAX -> Batch;
span(Median, Span, Batch) -> span(Median, Span, Batch * 2).

-doc """
A cell's summary from the samples it took, in the order taken, as the fields a
BENCH line carries: samples, histogram, min and max (only with a sample), and the
sixteen largest as [sequence, value], or every sample where there are fewer, the
largest first. Conditions is the cell's benchmark, operation, conditions, status,
reason (absent when measured), counts and frequency, which the line carries as
given.
""".
-spec cell(map(), [non_neg_integer()]) -> map().
cell(Conditions, Samples) ->
    Tally = fun(Value, Counts) -> maps:update_with(bucket(Value), fun(N) -> N + 1 end, 1, Counts) end,
    Counted = lists:foldl(Tally, #{}, Samples),
    Histogram = [begin {Low, Last} = bounds(Index), [Low, Last, Count] end
                 || {Index, Count} <- lists:sort(maps:to_list(Counted))],
    Indexed = lists:zip(lists:seq(0, length(Samples) - 1), Samples),
    Largest = lists:sublist(lists:sort(fun({_, A}, {_, B}) -> A >= B end, Indexed), ?LARGEST),
    Extremes = case Samples of
                   [] -> #{};
                   _ -> #{min => lists:min(Samples), max => lists:max(Samples)}
               end,
    maps:merge(Conditions#{samples => length(Samples), histogram => Histogram,
                           largest => [[Sequence, Value] || {Sequence, Value} <- Largest]},
               Extremes).

-doc """
The calibration of the clock (docs/design-bench.md, "The one clock") as the fields
a CLOCK line carries: its frequency, the smallest increment of 10,000
back-to-back reads, the median of their differences as the read's cost, and the
rounding of a timed wait, whole milliseconds for ERTS's timers. The clock is the
one ERTS's monotonic time reads (clock_name/0). An Erlang guest
reads no cycle counter and stamps no cell across CPUs, so cycles_per_tick is
unknown and pairs is empty.
""".
-spec calibrate() -> map().
calibrate() ->
    Differences = lists:sort([read_pair() || _ <- lists:seq(1, ?CALIBRATION_PAIRS)]),
    Increment = case [Difference || Difference <- Differences, Difference > 0] of
                    [Smallest | _] -> Smallest;
                    [] -> error(no_increment_observed)
                end,
    #{clock => clock_name(), frequency_hz => erlang:convert_time_unit(1, second, native),
      increment => Increment, read_cost => lists:nth((length(Differences) + 1) div 2, Differences),
      wait_rounding => erlang:convert_time_unit(1, millisecond, native),
      cycles_per_tick => <<"unknown">>, pairs => []}.

%% The clock ERTS's monotonic time reads, as ERTS reports its source: on erXos
%% erx_clock_ns, the system counter (otp/erts/emulator/sys/erxos/sys_time.c), and
%% under stock OTP the operating system's monotonic clock, CLOCK_MONOTONIC on Linux
%% or the clock ERTS takes elsewhere. An ERTS with no operating-system clock beneath
%% its monotonic time has no clock a line can name, so calibrate/0 raises.
clock_name() ->
    case lists:keyfind(function, 1, erlang:system_info(os_monotonic_time_source)) of
        {function, erx_clock_ns} -> <<"counter">>;
        {function, _} -> <<"monotonic">>;
        false -> error(no_os_monotonic_clock)
    end.

read_pair() ->
    First = erlang:monotonic_time(),
    erlang:monotonic_time() - First.

-doc "A CLOCK line from a calibration, without its line end.".
-spec clock_line(map()) -> binary().
clock_line(Clock) -> line(<<"CLOCK ">>, Clock).

-doc "A BENCH line from a cell, without its line end.".
-spec cell_line(map()) -> binary().
cell_line(Cell) -> line(<<"BENCH ">>, Cell).

%% A line and its checksum (docs/design-bench.md, "A benchmark"): a space and the CRC-32 of
%% the line's bytes before it, in eight lowercase hexadecimal digits, so a line damaged on
%% its way to the host is refused rather than read.
line(Kind, Fields) ->
    Line = iolist_to_binary([Kind, json:encode(Fields)]),
    <<Line/binary, " ", (binary:encode_hex(<<(erlang:crc32(Line)):32>>, lowercase))/binary>>.
