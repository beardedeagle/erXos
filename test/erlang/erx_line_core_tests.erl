%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

%% Explores erx_line_core, the line keeper's state machine (docs/design-bluetooth.md, "The
%% controller's line", "A reset"), exhaustively up to a bound: from a fresh line, every
%% event the world can send in every reachable state, breadth first, each state once.
%% The bound, ?DEPTH events, holds three requests and two resets that each power cycle
%% (six events of the world apiece); past it only the buffer's length grows.
%%
%% The world is a model of what the edge, erx_line, and the processes around it do. The
%% edge's two process-making actions are stepped at once with their result: a start
%% answers both {ok, Pid} and {error, refused}, each a branch, and a notifier is a fresh
%% process. The world then sends, in any order: a read, a write or a reset (at most
%% ?REQUESTS in all), a flush of any request held, a byte of input or more input than the
%% buffer holds, the written answer of any write a driver holds, a late answer no write
%% matches, the end of any process (a driver's crash, an ended one's exit, a notifier's
%% answer of ok or of a refusal), and the edge's wake-up, a hint the core may take at any
%% time: at the core's next deadline, when it holds one, the one time the world's clock
%% moves to, and early, at the time it is.
%%
%% After each event the state must hold:
%%
%% * no driver started with flow none survives a reset: outside a reset there is none;
%% * the one driver of the grant's flow alive is the core's driver, and bytes are sent
%%   only to it;
%% * a reset in progress waits for an event the world can still send, so it ends;
%% * a reset answers ok only with a fresh driver and an empty buffer, and eio only with
%%   the line broken with none;
%% * each deadline is the power line's own off or on time, or the line's write deadline,
%%   on from the event that set it, and the edge's wake-up comes no later;
%% * a wake-up before every deadline the core holds changes nothing, and one at a
%%   deadline runs it, so the core then holds no deadline at or before that time;
%% * a write handed to the driver ends: its deadline is still to come, or has ended the
%%   driver, whose end answers it.
-module(erx_line_core_tests).

-include_lib("eunit/include/eunit.hrl").
-include("generated/erx_abi.hrl").
-include("erx_fs_waits.hrl").

-define(REQUESTS, 3).
-define(DEPTH, 18).
-define(RESET_DONE, {ok, 5, 0}).
%% The time a fresh line starts at, in the edge's milliseconds.
-define(NOW, 1000).

%% The world: the core, the processes the edge made, each {Pid, Kind, live | killed},
%% the time, the written answers drivers owe as {Driver, Token}, the requests sent and
%% the waits of the resets among them, and the power line's times.
-record(world, {core, procs = [], now = ?NOW, owed = [], sent = 0, resets = [], next = 0, power}).

explore_without_a_power_line_test_() ->
    {timeout, 120, fun() -> explore(none) end}.

explore_with_a_power_line_test_() ->
    {timeout, 120, fun() -> explore(#{off => 60, on => 90}) end}.

explore(Power) ->
    Grant = spawn(fun() -> receive stop -> ok end end),
    {Core, Actions} = erx_line_core:new(Power),
    try
        Starts = perform(Actions, #world{core = Core, power = Power}),
        Seen = bfs([{W, 0} || W <- Starts], #{}, Grant),
        Steps = lists:usort([step_kind(Step) || {_, _, Step} <- maps:values(Seen)]),
        %% The bound reaches every step of the reset, so the exploration is not vacuous.
        Expected = case Power of
                       none -> [idle, stopping];
                       _ -> [failing, idle, notifying, releasing, stopping, waiting]
                   end,
        ?assertEqual(Expected, Steps)
    after
        Grant ! stop
    end.

step_kind(none) -> idle;
step_kind({stopping, _}) -> stopping;
step_kind({notifying, _, _}) -> notifying;
step_kind({waiting, _, _}) -> waiting;
step_kind(Atom) when is_atom(Atom) -> Atom.

%% Breadth first over unseen states; Seen maps a state's key to its reset step.
bfs([], Seen, _Grant) ->
    Seen;
bfs([{W, Depth} | Queue], Seen, Grant) ->
    Key = key(W),
    case Seen of
        #{Key := _} ->
            bfs(Queue, Seen, Grant);
        #{} ->
            #{reset := Reset} = erx_line_core:facts(W#world.core),
            Step = case Reset of none -> none; {_, _, S} -> S end,
            Next = case Depth < ?DEPTH of
                       true -> [{N, Depth + 1} || E <- events(W, Grant), N <- deliver(E, W)];
                       false -> []
                   end,
            bfs(Queue ++ Next, Seen#{Key => {W, Depth, Step}}, Grant)
    end.

%% The world's events --------------------------------------------------------

events(#world{core = Core, procs = Procs, now = Now, owed = Owed, sent = Sent}, Grant) ->
    #{requests := Requests} = erx_line_core:facts(Core),
    New = case Sent < ?REQUESTS of
              true -> [{request, {Grant, alias()}, Request}
                       || Request <- [{read, 1}, {write, 0, <<"w">>}, {reset, 0, 5}]];
              false -> []
          end,
    Ends = lists:append([ends(Proc) || Proc <- Procs]),
    New ++
        [{info, ?ERX_FS_FLUSH(Wait)} || {Wait, _, _} <- Requests] ++
        [{info, {erx_console_input, <<"i">>}},
         {info, {erx_console_input, binary:copy(<<"x">>, ?ERX_LINE_RX_MAX + 1)}},
         {info, {erx_console_written, late}}] ++
        [{owed, Owe} || Owe <- Owed] ++
        [{ended, Pid, Reason} || {Pid, Reason} <- Ends] ++
        wake_ups(erx_line_core:next_deadline(Core), Now).

wake_ups(infinity, Now) -> [{wake, Now}];
wake_ups(Deadline, Now) -> [{wake, Now}, {wake, max(Deadline, Now)}].

ends({Pid, _Kind, killed}) -> [{Pid, killed}];
ends({Pid, notifier, live}) -> [{Pid, {notified, ok}}, {Pid, {notified, {error, refused}}}];
ends({Pid, {driver, _}, live}) -> [{Pid, crashed}].

deliver({request, Wait, Request}, #world{sent = Sent, resets = Resets} = W) ->
    Marked = case Request of
                 {reset, _, _} -> [Wait | Resets];
                 _ -> Resets
             end,
    run({info, ?ERX_FS_WAIT(Wait, Request)}, W#world{sent = Sent + 1, resets = Marked});
deliver({owed, {_Driver, Token} = Owe}, #world{owed = Owed} = W) ->
    run({info, {erx_console_written, Token}}, W#world{owed = Owed -- [Owe]});
deliver({ended, Pid, Reason}, #world{procs = Procs, owed = Owed} = W) ->
    %% A process's messages arrive before its end; what it still owed it never sends.
    run({info, {'EXIT', Pid, Reason}},
        W#world{procs = lists:keydelete(Pid, 1, Procs), owed = [O || {D, _} = O <- Owed, D =/= Pid]});
deliver({wake, At}, #world{core = Core} = W) ->
    case At < erx_line_core:next_deadline(Core) of
        true -> ?assertEqual({Core, []}, erx_line_core:step(expired, At, Core)), [W];
        false -> [begin ?assert(erx_line_core:next_deadline(Woken#world.core) > At), Woken end
                  || Woken <- run(expired, W#world{now = At})]
    end;
deliver({info, _} = Event, W) ->
    run(Event, W).

%% The edge -------------------------------------------------------------------

%% One event stepped and its actions performed: every world it can lead to, each checked.
run(Event, W) ->
    [check(Done) || Done <- step(Event, W)].

perform([], W) ->
    [W];
perform([{start, Flow} | Rest], W) ->
    {Pid, Made} = fresh(W),
    Started = step({started, Flow, {ok, Pid}}, add(Pid, {driver, Flow}, Made)) ++
              step({started, Flow, {error, refused}}, W),
    [Done || Next <- Started, Done <- perform(Rest, Next)];
perform([{notify, Phase} | Rest], W) ->
    {Pid, Made} = fresh(W),
    [Done || Next <- step({notifying, Phase, Pid}, add(Pid, notifier, Made)), Done <- perform(Rest, Next)];
perform([{output, Driver, Token, _Bytes} | Rest], #world{core = Core, procs = Procs, owed = Owed} = W) ->
    %% Bytes go only to the core's driver, alive with the grant's flow.
    ?assertMatch(#{driver := Driver, reset := none}, erx_line_core:facts(Core)),
    ?assertMatch({Driver, {driver, grant}, live}, lists:keyfind(Driver, 1, Procs)),
    perform(Rest, W#world{owed = [{Driver, Token} | Owed]});
perform([{kill, Pid} | Rest], #world{procs = Procs} = W) ->
    %% Only a process not yet ended is killed, and killed once, but the driver an expired
    %% write's deadline killed, which a reset kills again.
    {Pid, Kind, State} = lists:keyfind(Pid, 1, Procs),
    ?assert(State =:= live orelse Kind =:= {driver, grant}),
    perform(Rest, W#world{procs = lists:keystore(Pid, 1, Procs, {Pid, Kind, killed})}).

%% The core answers through erx_fs_waits, which sends each answer as it is made, so a
%% step's answers are in the mailbox when it returns, apart from any other branch's. A
%% reset answers ok only at its fresh driver's start, with the buffer empty, and eio only
%% leaving the line broken with no driver, which a reset that begins in the same step keeps.
step(Event, #world{resets = Resets} = W) ->
    {Core, Actions} = erx_line_core:step(Event, W#world.now, W#world.core),
    #{driver := Driver, broken := Broken, rx := Rx} = erx_line_core:facts(Core),
    [answered(Result, Event, {Driver, Broken, Rx})
     || {Alias, Result} <- answers(), lists:keymember(Alias, 2, Resets)],
    perform(Actions, W#world{core = Core}).

fresh(#world{next = Next} = W) ->
    {list_to_pid("<0." ++ integer_to_list(900000 + Next) ++ ".0>"), W#world{next = Next + 1}}.

add(Pid, Kind, #world{procs = Procs} = W) ->
    W#world{procs = [{Pid, Kind, live} | Procs]}.

%% The invariants -------------------------------------------------------------

check(#world{core = Core, procs = Procs, now = Now} = W) ->
    #{driver := Driver, reset := Reset, writing := Writing} = erx_line_core:facts(Core),
    Holding = [Pid || {Pid, {driver, none}, _} <- Procs],
    Grants = [Pid || {Pid, {driver, grant}, live} <- Procs],
    Ending = [Pid || {Pid, {driver, grant}, killed} <- Procs, Pid =:= Driver],
    %% The core's driver is the one grant driver alive, or the one a write's deadline ended,
    %% whose end it awaits.
    ?assertEqual([D || D <- [Driver], D =/= none], Grants ++ Ending),
    %% A write the driver holds ends: its deadline, the line's write deadline on from the
    %% event that handed it out, is still to come, or has ended the driver, which only an
    %% expired write's deadline ends while the core holds it.
    case Writing of
        {expired, _Wait, _Written} -> ?assertEqual([Driver], Ending);
        {held, _Token, Deadline, _Wait, _Written} ->
            ?assertEqual(Now + ?ERX_LINE_WRITE_TIMEOUT_MS, Deadline),
            ?assert(erx_line_core:next_deadline(Core) =< Deadline),
            ?assertEqual([], Ending);
        none -> ?assertEqual([], Ending)
    end,
    case Reset of
        none ->
            ?assertEqual([], Holding);
        {_ResetWait, HoldingPid, Step} ->
            ?assert(length(Holding) =< 1),
            ?assert(awaited(Step, HoldingPid, W))
    end,
    W.

answered(?RESET_DONE, Event, {_Driver, _Broken, Rx}) ->
    ?assertMatch({started, grant, {ok, _}}, Event),
    ?assertEqual(<<>>, Rx);
answered({error, eio}, _Event, {Driver, Broken, _Rx}) ->
    ?assertEqual({none, true}, {Driver, Broken});
answered({error, eintr}, _Event, _Line) ->
    ok.

answers() ->
    receive ?ERX_FS_ANSWER(Alias, Result) -> [{Alias, Result} | answers()]
    after 0 -> []
    end.

%% Whether the world can still send the event a reset's step waits for.
awaited({stopping, Old}, _Holding, #world{procs = Procs}) ->
    lists:keymember(Old, 1, Procs);
awaited({notifying, _Phase, Notifier}, _Holding, #world{procs = Procs}) ->
    lists:member({Notifier, notifier, live}, Procs);
awaited({waiting, Phase, Deadline}, _Holding, #world{core = Core, now = Now, power = Power}) ->
    %% The power line's own off or on time on from the notification, and the edge's
    %% wake-up comes no later.
    Deadline =:= Now + maps:get(Phase, Power) andalso erx_line_core:next_deadline(Core) =< Deadline;
awaited(Ending, Holding, #world{procs = Procs}) when Ending =:= releasing; Ending =:= failing ->
    lists:member({Holding, {driver, none}, killed}, Procs);
awaited(_Transient, _Holding, _W) ->
    false.

%% A state's key: the core's facts, each deadline as the time left to it, and the world,
%% each pid and reference renamed by its first appearance, so states that differ only in
%% names or in when they happen are one.
key(#world{core = Core, procs = Procs, now = Now, owed = Owed, sent = Sent}) ->
    Term = {left(erx_line_core:facts(Core), Now), lists:sort(Procs), lists:sort(Owed), Sent},
    element(1, rename(Term, #{})).

left(#{writing := Writing, reset := Reset} = Facts, Now) ->
    Facts#{writing := left_write(Writing, Now), reset := left_reset(Reset, Now)}.

left_write({held, Token, Deadline, Wait, Written}, Now) -> {held, Token, Deadline - Now, Wait, Written};
left_write(Writing, _Now) -> Writing.

left_reset({Wait, Holding, {waiting, Phase, Deadline}}, Now) -> {Wait, Holding, {waiting, Phase, Deadline - Now}};
left_reset(Reset, _Now) -> Reset.

rename(Name, Names) when is_pid(Name); is_reference(Name) ->
    case Names of
        #{Name := N} -> {{n, N}, Names};
        #{} -> N = map_size(Names), {{n, N}, Names#{Name => N}}
    end;
rename(Tuple, Names) when is_tuple(Tuple) ->
    {List, Renamed} = rename(tuple_to_list(Tuple), Names),
    {list_to_tuple(List), Renamed};
rename([Head | Tail], Names) ->
    {H, N1} = rename(Head, Names),
    {T, N2} = rename(Tail, N1),
    {[H | T], N2};
rename(Map, Names) when is_map(Map) ->
    {List, Renamed} = rename(lists:sort(maps:to_list(Map)), Names),
    {maps:from_list(List), Renamed};
rename(Other, Names) ->
    {Other, Names}.

%% Requests the tree does not make --------------------------------------------

%% The core with its first driver started.
started(Driver) ->
    {Core, [{start, grant}]} = erx_line_core:new(none),
    {Started, []} = erx_line_core:step({started, grant, {ok, Driver}}, ?NOW, Core),
    Started.

%% A request of no kind of erx_line:request(), whether a shape the tree never sends or a
%% known kind with a field of the wrong type, is answered einval in the step that takes
%% it and leaves nothing held; the line goes on.
an_unknown_request_is_refused_test() ->
    Core = started(self()),
    Unknown = [frob, {frob}, {read, 0}, {read, -1}, {read, many}, {write, -1, <<"w">>},
               {write, 0, "w"}, {write, 0, binary:copy(<<"w">>, ?ERX_P9_IO_MAX + 1)},
               {write, 0, <<"w">>, extra}, {reset, 0, 0}, {reset, x, 5}],
    lists:foreach(fun(Request) ->
                          Alias = alias(),
                          {Next, []} = erx_line_core:step({info, ?ERX_FS_WAIT({self(), Alias}, Request)}, ?NOW, Core),
                          ?assertEqual([{Alias, {error, einval}}], answers()),
                          ?assertMatch(#{requests := [], driver := Driver, broken := false}
                                         when Driver =:= self(), erx_line_core:facts(Next))
                  end, Unknown).

%% A wait message whose wait is not a grant's pid and alias names no one to answer, and is
%% dropped as any other message the core does not know.
a_wait_that_names_no_grant_is_dropped_test() ->
    Core = started(self()),
    {Next, []} = erx_line_core:step({info, ?ERX_FS_WAIT(nobody, {read, 1})}, ?NOW, Core),
    ?assertMatch(#{requests := []}, erx_line_core:facts(Next)),
    ?assertEqual([], answers()).

%% A held write's deadline -----------------------------------------------------

%% A write handed to the driver holds its deadline, line_write_timeout_ms on. A wake-up
%% before it changes nothing; one at it, with the write still held, as a controller holding
%% CTS off holds it, ends the driver, and its end leaves the line broken with no driver and
%% answers the write eio, as any driver's end outside a reset does.
a_held_write_ends_at_its_deadline_test() ->
    Driver = spawn(fun() -> ok end),
    Alias = alias(),
    Deadline = ?NOW + ?ERX_LINE_WRITE_TIMEOUT_MS,
    {Writing, Actions} = erx_line_core:step({info, ?ERX_FS_WAIT({self(), Alias}, {write, 0, <<"w">>})},
                                            ?NOW, started(Driver)),
    ?assertEqual([{output, Driver, 0, <<"w">>}], Actions),
    ?assertEqual(Deadline, erx_line_core:next_deadline(Writing)),
    ?assertEqual({Writing, []}, erx_line_core:step(expired, Deadline - 1, Writing)),
    {Ending, [{kill, Driver}]} = erx_line_core:step(expired, Deadline, Writing),
    ?assertEqual(infinity, erx_line_core:next_deadline(Ending)),
    ?assertEqual([], answers()),
    {Ended, []} = erx_line_core:step({info, {'EXIT', Driver, killed}}, Deadline, Ending),
    ?assertEqual([{Alias, {error, eio}}], answers()),
    ?assertMatch(#{driver := none, broken := true, writing := none}, erx_line_core:facts(Ended)).

%% A write the driver has written is answered and drops its deadline, so a wake-up past it
%% ends nothing.
a_written_write_drops_its_deadline_test() ->
    Driver = spawn(fun() -> ok end),
    Alias = alias(),
    {Writing, _} = erx_line_core:step({info, ?ERX_FS_WAIT({self(), Alias}, {write, 0, <<"w">>})},
                                      ?NOW, started(Driver)),
    {Written, []} = erx_line_core:step({info, {erx_console_written, 0}}, ?NOW, Writing),
    ?assertEqual([{Alias, {ok, 1, 0}}], answers()),
    ?assertEqual(infinity, erx_line_core:next_deadline(Written)),
    {Next, []} = erx_line_core:step(expired, ?NOW + ?ERX_LINE_WRITE_TIMEOUT_MS, Written),
    ?assertMatch(#{driver := Driver, broken := false}, erx_line_core:facts(Next)).
