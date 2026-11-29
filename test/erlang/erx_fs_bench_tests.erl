%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

%% EUnit cases of the fs benchmark's guest (bench/erx_fs_bench.erl) over a scratch
%% directory of the host's file system: every operation measures one sample a count of
%% its cell, each as the summary the host judges (benchmark, operation, parameters,
%% the raw samples); the scratch directory is gone after the run, also when a cell
%% fails; an operation the guest does not run fails its cell with a reason, and a
%% scratch directory that cannot be made fails every cell.
-module(erx_fs_bench_tests).
-include_lib("eunit/include/eunit.hrl").

-define(CLOCK, #{clock => counter, frequency_hz => 1000000000}).
-define(OPERATIONS,
        [{<<"seq-write">>, #{bytes => 8192, chunk => 4096}},
         {<<"seq-read">>, #{bytes => 8192, chunk => 4096}},
         {<<"append-sync">>, #{bytes => 4096}},
         {<<"append-small">>, #{bytes => 100}},
         {<<"create-small">>, #{bytes => 1024}},
         {<<"dir-lookup">>, #{entries => 20}},
         {<<"dir-list">>, #{entries => 20}}]).

fs_bench_test_() ->
    {foreach, fun scratch/0, fun remove/1,
     [fun(Dir) -> {"every operation measures its samples", fun() -> every_operation_measures(Dir) end} end,
      fun(Dir) -> {"the scratch directory is gone after the run", fun() -> directory_is_removed(Dir) end} end,
      fun(Dir) -> {"an unknown operation fails its cell", fun() -> unknown_operation_fails(Dir) end} end,
      fun(Dir) -> {"an unmakeable directory fails every cell", fun() -> unmakeable_directory_fails(Dir) end} end]}.

scratch() ->
    Dir = filename:join(os:getenv("TMPDIR", "/tmp"), "erx-fs-bench-" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = file:make_dir(Dir),
    list_to_binary(Dir).

remove(Dir) -> _ = file:del_dir_r(Dir), ok.

arguments(Dir, Operations) ->
    #{warmup => 1, samples => 3, directory => <<Dir/binary, "/work">>,
      cells => [#{operation => Operation, parameters => Parameters} || {Operation, Parameters} <- Operations]}.

every_operation_measures(Dir) ->
    Cells = erx_fs_bench:cells(arguments(Dir, ?OPERATIONS), ?CLOCK),
    ?assertEqual([Operation || {Operation, _} <- ?OPERATIONS], [maps:get(operation, Cell) || Cell <- Cells]),
    [?assertMatch(#{benchmark := <<"fs">>, status := <<"measured">>, samples := 3, raw := [_, _, _]}, Cell) || Cell <- Cells],
    ?assertMatch(#{conditions := #{parameters := #{bytes := 8192, chunk := 4096}}}, hd(Cells)).

directory_is_removed(Dir) ->
    _ = erx_fs_bench:cells(arguments(Dir, ?OPERATIONS), ?CLOCK),
    ?assertEqual({error, enoent}, file:read_file_info(<<Dir/binary, "/work">>)).

unknown_operation_fails(Dir) ->
    [Cell] = erx_fs_bench:cells(arguments(Dir, [{<<"rename-storm">>, #{}}]), ?CLOCK),
    ?assertMatch(#{status := <<"failed">>, samples := 0, reason := <<"the operation is not one the guest runs">>}, Cell),
    ?assertEqual({error, enoent}, file:read_file_info(<<Dir/binary, "/work">>)).

unmakeable_directory_fails(Dir) ->
    Arguments = (arguments(Dir, ?OPERATIONS))#{directory => <<Dir/binary, "/missing/work">>},
    Cells = erx_fs_bench:cells(Arguments, ?CLOCK),
    ?assertEqual(length(?OPERATIONS), length(Cells)),
    [?assertMatch(#{status := <<"failed">>, reason := <<"the scratch directory was not made: enoent">>}, Cell)
     || Cell <- Cells].
