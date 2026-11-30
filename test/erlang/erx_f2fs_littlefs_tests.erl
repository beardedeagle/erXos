%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

%% The file-semantics corpus on littlefs (docs/design-f2fs.md, "Testing on
%% the host"): the interpreter's fixed workloads and the host slice's
%% generated ones, each cell's seeds at its geometry, run through
%% erx_f2fs_interp on erx_f2fs_backend_littlefs and judged against the
%% model, with littlefs's documented differences taken out by the backend
%% (workload/1 and view/1); and a case for each of those differences,
%% which shows littlefs answers it as documented. Run by
%% test/host/erx_f2fs_littlefs_test.rb, beside the littlefs NIF built for
%% the host.

-module(erx_f2fs_littlefs_tests).

-include_lib("eunit/include/eunit.hrl").

-define(BACKEND, erx_f2fs_backend_littlefs).
%% The workloads whose first disagreement is littlefs's handle keeping its
%% file as it was at the handle's open
%% (a_handle_sees_another_handles_write_only_when_opened_after_it_test),
%% each with the trace index and the expectation it breaks there: a read
%% through such a handle, or the durable listing after its fsync, which
%% writes the size it saw back over a truncate by path. littlefs's
%% difference, recorded in docs/todo-storage.md; past it the workload is
%% not judged.
-define(STALE_HANDLES, #{"files" => {11, reply}, "small one_file seed 1" => {11, reply},
                         "small one_file seed 2" => {5, reply}, "small node_tree seed 1" => {4, durable}}).

corpus_agrees_with_the_model_test_() ->
    Fixed = [{Label, cell(small, fixed, none), Ops} || {Label, Ops} <- erx_f2fs_workload:fixed()],
    Generated = [{lists:flatten(io_lib:format("~p ~p seed ~p", [Geometry, Profile, Seed])),
                  cell(Geometry, Profile, Seed), erx_f2fs_workload:generate(Seed, Profile)}
                 || #{geometry := Geometry, profile := Profile, seeds := Seeds} <- erx_f2fs_workload:cells(),
                    Seed <- Seeds],
    [{Label, {timeout, 300, fun() -> judged(Cell, Ops, maps:get(Label, ?STALE_HANDLES, none)) end}}
     || {Label, Cell, Ops} <- Fixed ++ Generated].

%% littlefs keeps no links and no symlinks: a make of either is eperm and
%% changes nothing.
links_and_symlinks_are_refused_test() ->
    F = [<<"f">>],
    #{events := Events, final := Final} =
        erx_f2fs_interp:run(cell(small, fixed, none),
                            [{create, h, F, 8#644}, {close, h}, {link, F, [<<"g">>]}, {symlink, <<"f">>, [<<"s">>]}]),
    ?assertMatch([ok, ok, {error, eperm}, {error, eperm}], [Reply || #{reply := Reply} <- Events]),
    ?assertMatch([{[<<"f">>], #{kind := regular}}], [Entry || {Path, _} = Entry <- Final, Path =/= []]).

%% littlefs keeps no modes: a chmod answers enotsup, and a file shows 0644 and a
%% directory 0755 whatever their modes were made or changed to.
modes_are_not_kept_test() ->
    #{events := Events, final := Final} =
        erx_f2fs_interp:run(cell(small, fixed, none),
                            [{create, h, [<<"f">>], 8#700}, {mkdir, [<<"d">>], 8#711}, {chmod, [<<"f">>], 8#600}]),
    ?assertMatch([_, _, {error, enotsup}], [Reply || #{reply := Reply} <- Events]),
    ?assertEqual([{[], 8#755}, {[<<"d">>], 8#755}, {[<<"f">>], 8#644}],
                 [{Path, Mode} || {Path, #{mode := Mode}} <- Final]).

%% littlefs commits a file's bytes at that file's own sync: after an fsync
%% of one file, a fresh mount shows the bytes another file holds unsynced
%% as missing, where the model's fsync commits the whole tree; a sync, an
%% fsync of every handle, commits both.
an_fsync_commits_its_own_file_alone_test() ->
    F = [<<"f">>], G = [<<"g">>],
    #{events := [_, _, _, _, #{durable := AtFsync}, #{durable := AtSync}]} =
        erx_f2fs_interp:run(cell(small, fixed, none),
                            [{create, f, F, 8#644}, {create, g, G, 8#644}, {write, f, 0, <<"ff">>},
                             {write, g, 0, <<"gg">>}, {fsync, f}, sync]),
    ?assertEqual([{F, 2}, {G, 0}], sizes(AtFsync)),
    ?assertEqual([{F, 2}, {G, 2}], sizes(AtSync)).

%% A littlefs handle reads its file as it was at the handle's open, with
%% the handle's own writes: another handle's write is not seen even after
%% that handle's sync, and a handle opened after the sync sees it.
a_handle_sees_another_handles_write_only_when_opened_after_it_test() ->
    F = [<<"f">>],
    #{events := Events} =
        erx_f2fs_interp:run(cell(small, fixed, none),
                            [{create, w, F, 8#644}, {open, r, F, read}, {write, w, 0, <<"new">>},
                             {fsync, w}, {read, r, 0, 3}, {open, s, F, read}, {read, s, 0, 3}]),
    ?assertMatch([ok, ok, {ok, 3}, ok, {ok, <<>>}, ok, {ok, <<"new">>}], [Reply || #{reply := Reply} <- Events]).

%% A read of no bytes answers none and leaves the volume serving.
a_read_of_no_bytes_answers_none_test() ->
    #{events := Events} =
        erx_f2fs_interp:run(cell(small, fixed, none),
                            [{create, h, [<<"f">>], 8#644}, {read, h, 0, 0}, {write, h, 0, <<"x">>}]),
    ?assertEqual([ok, {ok, <<>>}, {ok, 1}], [Reply || #{reply := Reply} <- Events]).

sizes(Listing) -> [{Path, Size} || {Path, #{kind := regular, size := Size}} <- Listing].

cell(Geometry, Profile, Seed) ->
    #{seed => Seed, profile => Profile, geometry => Geometry, backend => ?BACKEND}.

%% Ops run on littlefs and judged as erx_f2fs_interp:agree/2 judges a
%% backend, littlefs's documented differences taken out and its listings
%% compared through its view: ok, or for a workload of STALE_HANDLES the
%% failure it names, at its index and of its expectation, the workload
%% run up to that index.
judged(Cell, Ops, Expected) ->
    Served = ?BACKEND:workload(Ops),
    Trace = erx_f2fs_interp:run(Cell, case Expected of
                                          none -> Served;
                                          {Index, _} -> lists:sublist(Served, Index)
                                      end),
    case {erx_f2fs_interp:check(Trace, fun ?BACKEND:view/1), Expected} of
        {ok, none} -> ok;
        {{failed, {At, _Op, Why}}, {At, Kind}} when element(1, Why) =:= Kind -> ok;
        {Outcome, _} ->
            Upto = [{I, Op, Reply} || #{index := I, op := Op, reply := Reply} <- maps:get(events, Trace)],
            error({disagreement, Cell, Outcome, {expected, Expected}, {trace, Upto}})
    end.
