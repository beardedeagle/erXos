%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_f2fs_interp).
-moduledoc """
The interpreter every F2FS host test runs a workload through
(docs/design-f2fs.md, "Testing on the host"): run/2 runs a workload on one
backend and answers its trace, and check/1 judges a trace against the
reference model, erx_f2fs_model.

A backend is a module with this module's callbacks: erx_f2fs_backend_model
runs the model itself and erx_f2fs_backend_volume erXos's F2FS over the
test window; each further backend (littlefs, OTP's file module over a
mounted directory) is one more such module. The client, a process of its
own, holds the backend and runs the workload, and reports every request
and reply to the run's recorder, a second process, with the version the
backend's medium has committed after the reply. It also reports listings:
the current tree after every sync and remount and at the end, and the
durable tree, through a fresh read of the medium, after every fsync, sync
and remount and whenever the committed version moves.

The trace is what the recorder received, in order, with the run's cell:
its seed, geometry, profile and backend, and the SHA-256 of the image the
backend started on. check/1 replays the trace on the model: every reply
must be one the model answers, every current listing the model's tree T,
and every durable listing one of its durable trees D. A version that moves
on a request the model does not commit at is a checkpoint the backend
took of its own, during or at the end of that request, so D becomes the
request's states of progress (erx_f2fs_model:committed/2). The first
disagreement is the run's failure, with the trace's index of the event.
""".

-export([run/2, check/1, check/2, agree/2, advance/2]).
-export_type([trace/0, event/0, failure/0, cell/0]).

-doc """
What a run is made of: its seed and profile (none for a fixed workload),
the geometry the backend formats, and the backend module.
""".
-type cell() :: #{seed := pos_integer() | none, profile := erx_f2fs_workload:profile() | fixed,
                  geometry := erx_f2fs_workload:geometry(), backend := module()}.
-doc """
One request and its reply, with the version committed after it and the
listings taken there.
""".
-type event() :: #{index := pos_integer(), op := erx_f2fs_model:op(), reply := erx_f2fs_model:reply(),
                   committed := non_neg_integer(), current => erx_f2fs_listing:listing(),
                   durable => erx_f2fs_listing:listing()}.
-doc "A run's record: its cell, starting image and version, events and final listing.".
-type trace() :: #{cell := cell(), image := binary(), started := non_neg_integer(),
                   events := [event()], final := erx_f2fs_listing:listing()}.
-type failure() :: {Index :: pos_integer() | final, erx_f2fs_model:op() | none,
                    {reply, erx_f2fs_model:reply(), model, [erx_f2fs_model:reply()]}
                    | {current | durable, [term()]}}.

-doc """
The backend's state from a fresh volume of the geometry, and the SHA-256
of the image it starts on.
""".
-callback start(erx_f2fs_workload:geometry()) -> {State :: term(), Image :: binary()}.
-doc "Op run on the backend: its reply and the next state.".
-callback request(erx_f2fs_model:op(), State) -> {erx_f2fs_model:reply(), State}.
-doc "The version the backend's medium has committed.".
-callback committed(State :: term()) -> non_neg_integer().
-doc "The listing of the backend's current tree, comparable to the model's.".
-callback current(State :: term()) -> erx_f2fs_listing:listing().
-doc "The listing of what the backend's medium holds durably.".
-callback durable(State :: term()) -> erx_f2fs_listing:listing().
-callback stop(State :: term()) -> ok.

%%% Running

-doc """
Workload run on Cell's backend in a client of its own: the trace. A run
that never ends is ended by its caller's deadline, the EUnit case's.
""".
-spec run(cell(), [erx_f2fs_model:op()]) -> trace().
run(#{backend := Backend, geometry := Geometry} = Cell, Workload) ->
    Runner = self(),
    Recorder = spawn_link(fun() -> recorder(Runner, []) end),
    Client = spawn_link(fun() -> client(Recorder, Backend, Geometry, Workload) end),
    receive
        {Recorder, Image, Started, Events, Final} ->
            unlink(Client),
            #{cell => Cell, image => Image, started => Started, events => Events, final => Final}
    end.

%% The recorder: every event the client reports, in the order received,
%% answered to the runner once the client is done.
recorder(Runner, Events) ->
    receive
        {event, Event} -> recorder(Runner, [Event | Events]);
        {done, Image, Started, Final} -> Runner ! {self(), Image, Started, lists:reverse(Events), Final}
    end.

client(Recorder, Backend, Geometry, Workload) ->
    {State0, Image} = Backend:start(Geometry),
    Started = Backend:committed(State0),
    {State, _Version} =
        lists:foldl(fun({Index, Op}, {S, Version}) ->
                            {Reply, S1} = Backend:request(Op, S),
                            Committed = Backend:committed(S1),
                            Listings = listings(Backend, S1, Op, Committed =/= Version),
                            Recorder ! {event, Listings#{index => Index, op => Op, reply => Reply,
                                                         committed => Committed}},
                            {S1, Committed}
                    end, {State0, Started}, lists:enumerate(Workload)),
    Final = Backend:current(State),
    ok = Backend:stop(State),
    Recorder ! {done, Image, Started, Final}.

%% The listings taken after Op: the current tree after a sync or remount,
%% the durable tree after an fsync, sync or remount and whenever the
%% committed version moved.
listings(Backend, State, Op, Moved) ->
    Current = case Op of
                  sync -> #{current => Backend:current(State)};
                  remount -> #{current => Backend:current(State)};
                  _ -> #{}
              end,
    case Moved orelse durable_point(Op) of
        true -> Current#{durable => Backend:durable(State)};
        false -> Current
    end.

%% Where a client lists the durable tree whatever the version did: an
%% operation that asks for durability.
durable_point(sync) -> true;
durable_point(remount) -> true;
durable_point({fsync, _}) -> true;
durable_point(_Op) -> false.

%%% Judging

-doc "Trace judged against the model: ok, or its first disagreement.".
-spec check(trace()) -> ok | {failed, failure()}.
check(Trace) -> check(Trace, fun(Listing) -> Listing end).

-doc """
Trace judged against the model with every listing, the model's and the
backend's, seen through View, which leaves out what a backend does not
keep (erx_f2fs_backend_littlefs:view/1).
""".
-spec check(trace(), fun((erx_f2fs_listing:listing()) -> erx_f2fs_listing:listing())) -> ok | {failed, failure()}.
check(#{started := Started, events := Events, final := Final}, View) ->
    try lists:foldl(fun(Event, Acc) -> judged(Event, Acc, View) end, {erx_f2fs_model:new(), Started}, Events) of
        {Model, _Version} ->
            case erx_f2fs_listing:diff(View(erx_f2fs_model:listing(erx_f2fs_model:tree(Model))), View(Final)) of
                [] -> ok;
                Diff -> {failed, {final, none, {current, Diff}}}
            end
    catch
        throw:{failed, _} = Failed -> Failed
    end.

judged(#{index := Index, op := Op} = Event, {Model, Version}, View) ->
    {Model2, Committed} = advance(Event, {Model, Version}),
    case Event of
        #{current := Current} -> listed(Index, Op, current, [erx_f2fs_model:tree(Model2)], Current, View);
        #{} -> ok
    end,
    case Event of
        #{durable := Durable} -> listed(Index, Op, durable, erx_f2fs_model:durable(Model2), Durable, View);
        #{} -> ok
    end,
    {Model2, Committed}.

-doc """
The model after Event, from the model and the committed version before
it: Op stepped, its reply one the model answers, and a version that moved
where the model did not commit taken as a checkpoint of the backend's own
during Op or at its end. A reply the model does not answer throws
{failed, Failure}.
""".
-spec advance(event(), {erx_f2fs_model:model(), non_neg_integer()}) ->
          {erx_f2fs_model:model(), non_neg_integer()}.
advance(#{index := Index, op := Op, reply := Reply, committed := Committed}, {Model, Version}) ->
    {Model1, Replies} = erx_f2fs_model:step(Op, Model),
    lists:member(Reply, Replies) orelse throw({failed, {Index, Op, {reply, Reply, model, Replies}}}),
    Model2 = case Committed =/= Version andalso
                 erx_f2fs_model:durable(Model1) =:= erx_f2fs_model:durable(Model) of
                 true -> element(1, erx_f2fs_model:step(Op, erx_f2fs_model:committed(Model, Op)));
                 false -> Model1
             end,
    {Model2, Committed}.

%% Listing is one of Trees', or the run fails with its difference from the
%% first of them.
listed(Index, Op, Which, [First | _] = Trees, Listing, View) ->
    Diffs = [erx_f2fs_listing:diff(View(erx_f2fs_model:listing(T)), View(Listing)) || T <- Trees],
    case lists:member([], Diffs) of
        true -> ok;
        false -> throw({failed, {Index, Op, {Which, erx_f2fs_listing:diff(View(erx_f2fs_model:listing(First)), View(Listing))}}})
    end.

%%% For EUnit

-doc """
Cell's workload run and judged, for an EUnit case: ok, or an error naming
the cell, the failure and the trace's events up to it.
""".
-spec agree(cell(), [erx_f2fs_model:op()]) -> ok.
agree(Cell, Workload) ->
    Trace = run(Cell, Workload),
    case check(Trace) of
        ok -> ok;
        {failed, {Index, _, _} = Failure} ->
            Upto = [{I, Op, Reply} || #{index := I, op := Op, reply := Reply} <- maps:get(events, Trace),
                                      Index =:= final orelse I =< Index],
            error({disagreement, Cell, Failure, {image, maps:get(image, Trace)}, {trace, Upto}})
    end.
