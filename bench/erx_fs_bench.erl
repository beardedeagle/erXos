%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_fs_bench).
-moduledoc """
The fs benchmark's guest (docs/design-f2fs.md, "Performance"): the data file system
as a program of the system domain sees it, through `file`, in a scratch directory
of its own. It runs in the Erlang shell of the system domain, which reaches /data,
and the cells name no file system: the same cells measure littlefs and F2FS,
whichever the image mounts. Each cell is one operation, timed a sample at a time on
the boot's clock after Warmup untimed samples:

  seq-write     create a file, write Bytes of it in Chunk-byte writes, sync it and
                close it; the file is removed untimed
  seq-read      open a file of Bytes, read it through in Chunk-byte reads, close it
  append-sync   append Bytes to an open file and sync it, the commit latency of one
                fsync
  append-small  append Bytes to an open file without a sync, the short append a
                program makes
  create-small  create a file of Bytes and close it; the file is removed untimed
  dir-lookup    stat a seeded random name of a directory of Entries files
  dir-list      list that directory

A cell that cannot run, or whose call answers anything but what was asked, fails
with a reason a BENCH line carries; the scratch directory is removed after the
run. cells/2 runs under erx_bench_hist:run/1, which prints the CLOCK line before
these cells' BENCH lines.
""".

-export([cells/2]).

-define(BENCHMARK, <<"fs">>).
-define(SEED, {16#f5, 16#2f, 16#7}).

-doc """
The cells for the expensive profile's Warmup and Samples, each Declared cell
(#{operation := binary(), parameters := map()}, the parameters the landing cell
declares), on Clock, in Directory.
""".
-spec cells(#{warmup := non_neg_integer(), samples := pos_integer(), directory := binary(),
              cells := [#{operation := binary(), parameters := map()}]}, map()) -> [map()].
cells(#{directory := Directory, cells := Declared} = Arguments, Clock) ->
    _ = file:del_dir_r(Directory),
    Made = file:make_dir(Directory),
    try
        [cell(Cell, Directory, Arguments, Clock, Made) || Cell <- Declared]
    after
        _ = file:del_dir_r(Directory)
    end.

cell(#{operation := Operation, parameters := Parameters}, Directory, Arguments, Clock, Made) ->
    summary(Operation, Parameters, Clock, outcome(Operation, Parameters, Directory, Arguments, Made)).

outcome(_Operation, _Parameters, _Directory, _Arguments, {error, Why}) ->
    {failed, erx_bench_hist:reason("the scratch directory was not made", Why), []};
outcome(Operation, Parameters, Directory, #{warmup := Warmup, samples := Samples}, ok) ->
    try
        {Act, Cleanup} = prepare(Operation, Parameters, Directory),
        try
            {_, Seeded} = sample(Act, Warmup, rand:seed_s(exsss, ?SEED), []),
            {Taken, _} = sample(Act, Samples, Seeded, []),
            {measured, <<>>, Taken}
        after
            Cleanup()
        end
    catch
        throw:{failed, Why} -> {failed, Why, []};
        Class:Raised -> {failed, erx_bench_hist:reason("the cell raised", {Class, Raised}), []}
    end.

%% Count samples of Act, each its ticks, in the order taken, and the generator after them.
sample(_Act, 0, Rand, Taken) ->
    {lists:reverse(Taken), Rand};
sample(Act, Count, Rand, Taken) ->
    {Ticks, Next} = Act(Rand),
    sample(Act, Count - 1, Next, [Ticks | Taken]).

%% An operation's sample, as a fun from the generator to the ticks and the generator
%% after it, and what removes the cell's files.
prepare(<<"seq-write">>, #{bytes := Bytes, chunk := Chunk}, _Directory) when Bytes rem Chunk =/= 0 ->
    throw({failed, <<"the file is not a whole number of chunks">>});
prepare(<<"seq-write">>, #{bytes := Bytes, chunk := Chunk}, Directory) ->
    Path = path(Directory, <<"seq-write">>),
    Data = binary:copy(<<$w>>, Chunk),
    Act = fun(Rand) ->
              Ticks = time(fun() ->
                               F = ok(file:open(Path, [write, binary]), "an open failed"),
                               try
                                   [ok(file:write(F, Data), "a write failed") || _ <- lists:seq(1, Bytes div Chunk)],
                                   ok = ok(file:sync(F), "a sync failed")
                               after
                                   ok = ok(file:close(F), "a close failed")
                               end
                           end),
              ok = ok(file:delete(Path), "a delete failed"),
              {Ticks, Rand}
          end,
    {Act, fun() -> file:delete(Path) end};
prepare(<<"seq-read">>, #{bytes := Bytes, chunk := Chunk}, Directory) ->
    Path = path(Directory, <<"seq-read">>),
    ok = ok(file:write_file(Path, binary:copy(<<$r>>, Bytes)), "the file was not made"),
    Act = fun(Rand) ->
              Ticks = time(fun() ->
                               F = ok(file:open(Path, [read, binary]), "an open failed"),
                               try
                                   Bytes = read_through(F, Chunk, 0)
                               after
                                   ok = ok(file:close(F), "a close failed")
                               end
                           end),
              {Ticks, Rand}
          end,
    {Act, fun() -> file:delete(Path) end};
prepare(<<"append-sync">>, #{bytes := Bytes}, Directory) ->
    appending(<<"append-sync">>, Bytes, true, Directory);
prepare(<<"append-small">>, #{bytes := Bytes}, Directory) ->
    appending(<<"append-small">>, Bytes, false, Directory);
prepare(<<"create-small">>, #{bytes := Bytes}, Directory) ->
    Path = path(Directory, <<"create-small">>),
    Data = binary:copy(<<$c>>, Bytes),
    Act = fun(Rand) ->
              Ticks = time(fun() -> ok = ok(file:write_file(Path, Data), "a create failed") end),
              ok = ok(file:delete(Path), "a delete failed"),
              {Ticks, Rand}
          end,
    {Act, fun() -> file:delete(Path) end};
prepare(<<"dir-lookup">>, #{entries := Entries}, Directory) ->
    Tree = filled(Directory, <<"dir-lookup">>, Entries),
    Act = fun(Rand) ->
              {Index, Next} = rand:uniform_s(Entries, Rand),
              Name = name(Tree, Index),
              {time(fun() -> _ = ok(file:read_file_info(Name), "a stat failed") end), Next}
          end,
    {Act, fun() -> file:del_dir_r(Tree) end};
prepare(<<"dir-list">>, #{entries := Entries}, Directory) ->
    Tree = filled(Directory, <<"dir-list">>, Entries),
    Act = fun(Rand) ->
              Ticks = time(fun() ->
                               Names = ok(file:list_dir(Tree), "a listing failed"),
                               Entries = length(Names)
                           end),
              {Ticks, Rand}
          end,
    {Act, fun() -> file:del_dir_r(Tree) end};
prepare(_Operation, _Parameters, _Directory) ->
    throw({failed, <<"the operation is not one the guest runs">>}).

%% Appends of Bytes to one open file, each synced or not.
appending(Name, Bytes, Sync, Directory) ->
    Path = path(Directory, Name),
    F = ok(file:open(Path, [write, append, binary]), "an open failed"),
    Data = binary:copy(<<$a>>, Bytes),
    Act = fun(Rand) ->
              Ticks = time(fun() ->
                               ok = ok(file:write(F, Data), "a write failed"),
                               Sync andalso ok(file:sync(F), "a sync failed")
                           end),
              {Ticks, Rand}
          end,
    {Act, fun() -> _ = file:close(F), file:delete(Path) end}.

%% A directory of Entries empty files, made untimed.
filled(Directory, Name, Entries) ->
    Tree = path(Directory, Name),
    ok = ok(file:make_dir(Tree), "the directory was not made"),
    [ok = ok(file:write_file(name(Tree, Index), <<>>), "an entry was not made") || Index <- lists:seq(1, Entries)],
    Tree.

name(Tree, Index) -> path(Tree, integer_to_binary(Index)).

path(Directory, Name) -> <<Directory/binary, $/, Name/binary>>.

read_through(F, Chunk, Total) ->
    case file:read(F, Chunk) of
        {ok, Data} -> read_through(F, Chunk, Total + byte_size(Data));
        eof -> Total;
        {error, Why} -> throw({failed, erx_bench_hist:reason("a read failed", Why)})
    end.

%% What a call answered, or the cell's failure.
ok(ok, _Text) -> ok;
ok({ok, Value}, _Text) -> Value;
ok(Answer, Text) -> throw({failed, erx_bench_hist:reason(Text, Answer)}).

%% The ticks Timed takes; its own matches fail the cell when a call answers wrongly.
time(Timed) ->
    Start = erlang:monotonic_time(),
    _ = Timed(),
    erlang:monotonic_time() - Start.

summary(Operation, Parameters, Clock, {Status, Why, Taken}) ->
    Said = case Why of
               <<>> -> #{};
               _ -> #{reason => Why}
           end,
    Conditions = #{load => <<"idle">>, placement => <<"runtime">>, clock => maps:get(clock, Clock),
                   batch => 1, parameters => Parameters},
    Fields = #{benchmark => ?BENCHMARK, operation => Operation, conditions => Conditions,
               frequency_hz => maps:get(frequency_hz, Clock), status => atom_to_binary(Status),
               counts => #{lost => 0, early => 0, missed => 0}, raw => Taken},
    erx_bench_hist:cell(maps:merge(Fields, Said), Taken).
