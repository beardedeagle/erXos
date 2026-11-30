%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_cpufreq_core_tests).
-moduledoc """
The pure core's rows of docs/design-frequency.md's "Verification": resolve/2
over every small clock and set of bounds, a bound's level, the request,
step/3 over every sequence of up to eight events on a channel of two clocks
of two levels each, checked against a model of the channel kept here, and
each row of verdict/2's table with the seven readings it must not confuse.
""".

-include_lib("eunit/include/eunit.hrl").

-define(PI, {list, [600, 1500]}).
-define(LOW, {600, 600}).
-define(HIGH, {1500, 1500}).
-define(CLOCKS, [a, b]).
-define(DEADLINE_MS, 5000).
-define(CONFIG, #{clocks => ?CLOCKS, deadline_ms => ?DEADLINE_MS, gap_ms => 0}).
%% The service's constants (abi/formats/cpufreq.txt), as the design states them.
-define(SET_GAP_MS, 10).
-define(RETRY_MS, 5000).
%% The walk: its depth, and the time each event other than a tick takes after the last.
-define(DEPTH, 8).
-define(DELTA, 100).

%% resolve/2.

resolve_exhaustive_test_() ->
    {timeout, 120, fun() -> lists:foreach(fun resolve_holds/1, resolve_cases()) end}.

%% Every list of up to four levels out of five, every range of up to eight, and every
%% sequence of up to three bounds at their levels.
resolve_cases() ->
    Lists = [{list, Levels} || Levels <- ascending([1, 2, 3, 4, 5]), Levels =/= [], length(Levels) =< 4],
    Ranges = [{range, 1, High} || High <- lists:seq(1, 8)],
    [{Levels, Bounds} || Levels <- Lists ++ Ranges, Bounds <- up_to_three(bounds_of(Levels))].

ascending([]) -> [[]];
ascending([First | Rest]) -> Tails = ascending(Rest), [[First | Tail] || Tail <- Tails] ++ Tails.

members({list, Levels}) -> Levels;
members({range, Low, High}) -> lists:seq(Low, High).

bounds_of(Levels) -> [{Kind, Level} || Kind <- [floor, cap], Level <- members(Levels)].

up_to_three(Bounds) ->
    [[]] ++ [[A] || A <- Bounds] ++ [[A, B] || A <- Bounds, B <- Bounds]
        ++ [[A, B, C] || A <- Bounds, B <- Bounds, C <- Bounds].

resolve_holds({Levels, Bounds}) ->
    #{low := Low, high := High} = Range = erx_cpufreq_core:resolve(Levels, Bounds),
    Low =< High orelse error({low_above_high, Levels, Bounds, Range}),
    Range =:= formula(Levels, Bounds) orelse error({not_the_rule, Levels, Bounds, Range}),
    [error({cap_raised, Levels, Bounds, Cap})
     || Cap <- members(Levels),
        #{low := Low2, high := High2} <- [erx_cpufreq_core:resolve(Levels, [{cap, Cap} | Bounds])],
        Low2 > Low orelse High2 > High],
    [error({floor_lowered, Levels, Bounds, Floor})
     || Floor <- members(Levels),
        #{low := Low2, high := High2} <- [erx_cpufreq_core:resolve(Levels, [{floor, Floor} | Bounds])],
        Low2 < Low orelse High2 =/= High],
    [error({removal, Levels, Bounds, Bound})
     || Bound <- Bounds, Rest <- [Bounds -- [Bound]],
        erx_cpufreq_core:resolve(Levels, Rest) =/= formula(Levels, Rest)],
    ok.

%% The rule as the design writes it: high is the lowest cap, or the highest level; low
%% the lower of high and the highest floor.
formula(Levels, Bounds) ->
    All = members(Levels),
    High = lists:min([lists:last(All) | [Level || {cap, Level} <- Bounds]]),
    Floor = lists:max([hd(All) | [Level || {floor, Level} <- Bounds]]),
    #{floor => Floor, cap => High, high => High, low => min(Floor, High)}.

%% A bound's level, and the request.

bound_level_test() ->
    ?assertEqual({ok, 600}, erx_cpufreq_core:bound_level(cap, ?PI, 1400)),
    ?assertEqual({ok, 1500}, erx_cpufreq_core:bound_level(floor, ?PI, 700)),
    ?assertEqual({error, below_lowest}, erx_cpufreq_core:bound_level(cap, ?PI, 500)),
    ?assertEqual({ok, 600}, erx_cpufreq_core:bound_level(cap, ?PI, 600)),
    ?assertEqual({ok, 1500}, erx_cpufreq_core:bound_level(cap, ?PI, 99999)),
    ?assertEqual({ok, 1500}, erx_cpufreq_core:bound_level(floor, ?PI, 99999)),
    ?assertEqual({ok, 600}, erx_cpufreq_core:bound_level(floor, ?PI, 0)),
    Range = {range, 10, 20},
    [?assertEqual({ok, Level}, erx_cpufreq_core:bound_level(Kind, Range, Level))
     || Kind <- [floor, cap], Level <- lists:seq(10, 20)],
    ?assertEqual({ok, 20}, erx_cpufreq_core:bound_level(cap, Range, 25)),
    ?assertEqual({ok, 20}, erx_cpufreq_core:bound_level(floor, Range, 25)),
    ?assertEqual({ok, 10}, erx_cpufreq_core:bound_level(floor, Range, 5)),
    ?assertEqual({error, below_lowest}, erx_cpufreq_core:bound_level(cap, Range, 9)).

request_test() ->
    Range = #{floor => 600, cap => 1500, low => 600, high => 1500},
    ?assertEqual({600, 600}, erx_cpufreq_core:request(service, Range)),
    ?assertEqual({600, 1500}, erx_cpufreq_core:request(platform, Range)).

%% step/3, case by case.

first_set_and_standing_clock_test() ->
    {Sent, none, {set, a, ?HIGH, 0}} = erx_cpufreq_core:step({request, a, ?HIGH}, 0, new()),
    ?assertEqual(?DEADLINE_MS, erx_cpufreq_core:next_deadline(Sent)),
    {Standing, #{clock := a, request := ?HIGH, result := ok}, none} = erx_cpufreq_core:step({ack, 0, ok}, 1, Sent),
    ?assertEqual(infinity, erx_cpufreq_core:next_deadline(Standing)),
    ?assertMatch({_, none, none}, erx_cpufreq_core:step({request, a, ?HIGH}, 2, Standing)).

wait_is_the_constant_after_a_quick_set_test() ->
    Channel = acked_at(1, ?CONFIG),
    {Waiting, none, none} = erx_cpufreq_core:step({request, b, ?HIGH}, 2, Channel),
    ?assertEqual(1 + ?SET_GAP_MS, erx_cpufreq_core:next_deadline(Waiting)),
    ?assertMatch({_, none, none}, erx_cpufreq_core:step(tick, ?SET_GAP_MS, Waiting)),
    ?assertMatch({_, none, {set, b, ?HIGH, 1}}, erx_cpufreq_core:step(tick, 1 + ?SET_GAP_MS, Waiting)).

wait_is_nine_times_a_set_of_100_ms_test() ->
    {Waiting, none, none} = erx_cpufreq_core:step({request, b, ?HIGH}, 101, acked_at(100, ?CONFIG)),
    ?assertEqual(1000, erx_cpufreq_core:next_deadline(Waiting)),
    ?assertMatch({_, none, none}, erx_cpufreq_core:step(tick, 999, Waiting)),
    ?assertMatch({_, none, {set, b, ?HIGH, 1}}, erx_cpufreq_core:step(tick, 1000, Waiting)).

wait_is_the_platforms_gap_test() ->
    {Waiting, none, none} = erx_cpufreq_core:step({request, b, ?HIGH}, 2, acked_at(1, with_gap(50))),
    ?assertEqual(51, erx_cpufreq_core:next_deadline(Waiting)).

applied_in_the_acknowledgement_test() ->
    {Sent, none, _} = erx_cpufreq_core:step({request, a, ?HIGH}, 0, new()),
    {Standing, #{clock := a, request := ?HIGH, result := {ok, {1200, 1200}}}, none} = erx_cpufreq_core:step({ack, 0, {ok, 1200}}, 1, Sent),
    ?assertEqual(infinity, erx_cpufreq_core:next_deadline(Standing)).

failure_is_tried_again_after_the_retry_time_test() ->
    {Sent, none, _} = erx_cpufreq_core:step({request, a, ?HIGH}, 0, new()),
    {Failed, #{clock := a, request := ?HIGH, result := {timeout, 1000}}, none} = erx_cpufreq_core:step({ack, 0, {timeout, 1000}}, 100, Sent),
    ?assertEqual(100 + ?RETRY_MS, erx_cpufreq_core:next_deadline(Failed)),
    ?assertMatch({_, none, none}, erx_cpufreq_core:step({request, a, ?HIGH}, 2000, Failed)),
    ?assertMatch({_, none, {set, a, ?HIGH, 1}}, erx_cpufreq_core:step(tick, 100 + ?RETRY_MS, Failed)).

deadline_ends_an_unanswered_set_test() ->
    {Sent, none, _} = erx_cpufreq_core:step({request, a, ?HIGH}, 0, new()),
    {Ended, #{clock := a, request := ?HIGH, result := {timeout, ?DEADLINE_MS}}, none} = erx_cpufreq_core:step(tick, ?DEADLINE_MS, Sent),
    %% The wait after a set the deadline ended is the retry period, not nine times the deadline.
    ?assertEqual(?DEADLINE_MS + ?RETRY_MS, erx_cpufreq_core:next_deadline(Ended)),
    Late = 1 + ?DEADLINE_MS,
    ?assertEqual(erx_cpufreq_core:step(tick, Late, Ended), erx_cpufreq_core:step({ack, 0, ok}, Late, Ended)).

again_sets_the_request_again_test() ->
    {Again, none, none} = erx_cpufreq_core:step({again, a}, 5, acked_at(1, ?CONFIG)),
    ?assertMatch({_, none, {set, a, ?HIGH, 1}}, erx_cpufreq_core:step(tick, 1 + ?SET_GAP_MS, Again)).

%% A set that failed may still be carried out (a timed-out Pi set stays queued), so a
%% request back to what was acknowledged before it is still sent at the retry time.
failed_set_leaves_nothing_known_test() ->
    {ToLow, none, {set, a, ?LOW, 1}} = erx_cpufreq_core:step({request, a, ?LOW}, 100, acked_at(1, ?CONFIG)),
    {TimedOut, #{result := {timeout, ?DEADLINE_MS}}, none} = erx_cpufreq_core:step(tick, 100 + ?DEADLINE_MS, ToLow),
    {Back, none, none} = erx_cpufreq_core:step({request, a, ?HIGH}, 200 + ?DEADLINE_MS, TimedOut),
    ?assertEqual(100 + ?DEADLINE_MS + ?RETRY_MS, erx_cpufreq_core:next_deadline(Back)),
    ?assertMatch({_, none, {set, a, ?HIGH, 2}}, erx_cpufreq_core:step(tick, 100 + ?DEADLINE_MS + ?RETRY_MS, Back)).

%% An answer the seam does not name is {error, malformed}, a failure tried again a retry
%% period later; the one classification turns a level into its range.
malformed_answers_are_failures_test() ->
    {Sent, none, _} = erx_cpufreq_core:step({request, a, ?HIGH}, 0, new()),
    [begin
         {Failed, #{result := {error, malformed}}, none} = erx_cpufreq_core:step({ack, 0, Answer}, 1, Sent),
         ?assertEqual(1 + ?RETRY_MS, erx_cpufreq_core:next_deadline(Failed))
     end || Answer <- [{ok}, {ok, foo}, {ok, -1}, {ok, {1500, 600}}, error, {error, "text"}, {timeout, x}]],
    ?assertMatch({_, #{result := {ok, {1200, 1500}}}, none},
                 erx_cpufreq_core:step({ack, 0, {ok, {1200, 1500}}}, 1, Sent)).

%% The notes of "Log lines": a new request, a clamp, a run of failures told at its
%% first failure and its end, the verdict, and a resend that is no new request.
notes_test() ->
    {Sent, none, _} = erx_cpufreq_core:step({request, a, ?HIGH}, 0, new()),
    ?assertMatch({_, #{notes := [{acknowledged, ?HIGH}, {clamped, ?HIGH, {1200, 1200}}]}, none},
                 erx_cpufreq_core:step({ack, 0, {ok, 1200}}, 1, Sent)),
    {Failed, #{notes := [{failed, {error, busy}}]}, none} = erx_cpufreq_core:step({ack, 0, {error, busy}}, 1, Sent),
    {Again, none, {set, a, ?HIGH, 1}} = erx_cpufreq_core:step(tick, 1 + ?RETRY_MS, Failed),
    {Twice, #{notes := []}, none} = erx_cpufreq_core:step({ack, 1, {error, busy}}, 2 + ?RETRY_MS, Again),
    {Third, none, {set, a, ?HIGH, 2}} = erx_cpufreq_core:step(tick, 2 + 2 * ?RETRY_MS, Twice),
    ?assertMatch({_, #{notes := [{recovered, ?HIGH, 2}]}, none},
                 erx_cpufreq_core:step({ack, 2, ok}, 3 + 2 * ?RETRY_MS, Third)),
    ?assertMatch({_, #{notes := [unsupported]}, none}, erx_cpufreq_core:step({ack, 0, unsupported}, 1, Sent)),
    {Resent, none, {set, a, ?HIGH, 1}} = erx_cpufreq_core:step({again, a}, 1000, acked_at(1, ?CONFIG)),
    ?assertMatch({_, #{notes := [], took := 7}, none}, erx_cpufreq_core:step({ack, 1, ok}, 1007, Resent)).

%% A lost setting: the first reading that shows it opens a run and is told, the readings
%% while it is sent again are not, the resend's acknowledgement is no new request, and a
%% reading that agrees closes the run, so the next loss is told again.
lost_settings_are_told_once_a_run_test() ->
    Standing = acked_at(1, ?CONFIG),
    ?assertEqual(lost, lost_verdict(erx_cpufreq_core:check(a, 100, Standing))),
    {Again, none, {set, a, ?HIGH, 1}} = erx_cpufreq_core:step({again, a}, 100, Standing),
    {Resent, #{notes := []}, none} = erx_cpufreq_core:step({ack, 1, ok}, 101, Again),
    ?assertMatch(#{request := ?HIGH, lost := true}, erx_cpufreq_core:check(a, 2000, Resent)),
    ?assertEqual(send, lost_verdict(erx_cpufreq_core:check(a, 2000, Resent))),
    ?assertEqual(holds, holds_verdict(erx_cpufreq_core:check(a, 2000, Resent))),
    {Held, none, none} = erx_cpufreq_core:step({holds, a}, 2000, Resent),
    ?assertEqual(nothing, holds_verdict(erx_cpufreq_core:check(a, 3000, Held))),
    ?assertEqual(lost, lost_verdict(erx_cpufreq_core:check(a, 3000, Held))).

lost_verdict(Check) -> verdict(Check, reading(#{applied => unsupported, delivered => 600})).
holds_verdict(Check) -> verdict(Check, reading(#{applied => unsupported, delivered => 1500})).

unsupported_is_final_test() ->
    {Sent, none, _} = erx_cpufreq_core:step({request, a, ?HIGH}, 0, new()),
    {Final, #{clock := a, request := ?HIGH, result := unsupported}, none} = erx_cpufreq_core:step({ack, 0, unsupported}, 1, Sent),
    {Asked, none, none} = erx_cpufreq_core:step({request, a, ?LOW}, 100, Final),
    {Again, none, none} = erx_cpufreq_core:step({again, a}, 200, Asked),
    ?assertEqual(infinity, erx_cpufreq_core:next_deadline(Again)),
    ?assertMatch(#{unsupported := true}, erx_cpufreq_core:check(a, 300, Again)).

request_changed_in_flight_is_sent_next_test() ->
    {Sent, none, _} = erx_cpufreq_core:step({request, a, ?HIGH}, 0, new()),
    {Changed, none, none} = erx_cpufreq_core:step({request, a, ?LOW}, 1, Sent),
    {Acked, #{clock := a, request := ?HIGH, result := ok}, none} = erx_cpufreq_core:step({ack, 0, ok}, 1, Changed),
    ?assertMatch({_, none, {set, a, ?LOW, 1}}, erx_cpufreq_core:step(tick, 1 + ?SET_GAP_MS, Acked)).

longest_waiting_goes_first_test() ->
    {Sent, none, _} = erx_cpufreq_core:step({request, a, ?HIGH}, 0, new()),
    {WaitsB, none, none} = erx_cpufreq_core:step({request, b, ?HIGH}, 1, Sent),
    {WaitsA, none, none} = erx_cpufreq_core:step({request, a, ?LOW}, 2, WaitsB),
    {Acked, _, none} = erx_cpufreq_core:step({ack, 0, ok}, 3, WaitsA),
    {Next, none, {set, b, ?HIGH, 1}} = erx_cpufreq_core:step(tick, erx_cpufreq_core:next_deadline(Acked), Acked),
    {Then, #{clock := b, request := ?HIGH, result := ok}, none} = erx_cpufreq_core:step({ack, 1, ok}, 20, Next),
    ?assertMatch({_, none, {set, a, ?LOW, 2}}, erx_cpufreq_core:step(tick, erx_cpufreq_core:next_deadline(Then), Then)).

rebuilt_channel_waits_for_an_unanswered_set_test() ->
    {Sent, none, _} = erx_cpufreq_core:step({request, a, ?HIGH}, 0, new()),
    Pacing = erx_cpufreq_core:pacing(Sent),
    ?assertEqual(#{attempt => 1, sent => 0, ended => none, expired => false, retries => #{}}, Pacing),
    {Asked, none, none} = erx_cpufreq_core:step({request, a, ?HIGH}, 100, erx_cpufreq_core:rebuild(?CONFIG, Pacing)),
    ?assertEqual(?DEADLINE_MS, erx_cpufreq_core:next_deadline(Asked)),
    {Expired, none, none} = erx_cpufreq_core:step(tick, ?DEADLINE_MS, Asked),
    ?assertEqual(?DEADLINE_MS + ?RETRY_MS, erx_cpufreq_core:next_deadline(Expired)),
    ?assertMatch({_, none, {set, a, ?HIGH, 1}}, erx_cpufreq_core:step(tick, ?DEADLINE_MS + ?RETRY_MS, Expired)).

rebuilt_channel_owes_the_wait_test() ->
    Pacing = erx_cpufreq_core:pacing(acked_at(100, ?CONFIG)),
    ?assertEqual(#{attempt => 1, sent => 0, ended => 100, expired => false, retries => #{}}, Pacing),
    {Asked, none, none} = erx_cpufreq_core:step({request, a, ?LOW}, 101, erx_cpufreq_core:rebuild(?CONFIG, Pacing)),
    ?assertEqual(1000, erx_cpufreq_core:next_deadline(Asked)).

rebuilt_channel_keeps_the_retry_time_test() ->
    {Sent, none, _} = erx_cpufreq_core:step({request, a, ?HIGH}, 0, new()),
    {Failed, #{clock := a, request := ?HIGH, result := {timeout, 1000}}, none} = erx_cpufreq_core:step({ack, 0, {timeout, 1000}}, 100, Sent),
    Rebuilt = erx_cpufreq_core:rebuild(?CONFIG, erx_cpufreq_core:pacing(Failed)),
    {Asked, none, none} = erx_cpufreq_core:step({request, a, ?HIGH}, 200, Rebuilt),
    ?assertEqual(100 + ?RETRY_MS, erx_cpufreq_core:next_deadline(Asked)),
    ?assertMatch({_, none, {set, a, ?HIGH, 1}}, erx_cpufreq_core:step(tick, 100 + ?RETRY_MS, Asked)).

check_reports_pending_test() ->
    {Sent, none, _} = erx_cpufreq_core:step({request, a, ?HIGH}, 0, new()),
    ?assertEqual(#{unsupported => false, pending => true, retry_at => none, request => none, lost => false,
                   now => 1},
                 erx_cpufreq_core:check(a, 1, Sent)),
    ?assertMatch(#{pending := true}, erx_cpufreq_core:check(b, 5, acked_at(1, ?CONFIG))),
    ?assertMatch(#{pending := false}, erx_cpufreq_core:check(b, 11, acked_at(1, ?CONFIG))).

new() -> erx_cpufreq_core:new(?CONFIG).

with_gap(Ms) -> maps:put(gap_ms, Ms, ?CONFIG).

%% A channel whose set of ?HIGH on a, sent at 0, was acknowledged at Ack.
acked_at(Ack, Config) ->
    {Sent, none, _} = erx_cpufreq_core:step({request, a, ?HIGH}, 0, erx_cpufreq_core:new(Config)),
    {Acked, #{clock := a, request := ?HIGH, result := ok}, none} = erx_cpufreq_core:step({ack, 0, ok}, Ack, Sent),
    Acked.

%% step/3, every sequence of up to eight events.
%%
%% The model keeps what the channel owes by the design's rules, apart from the core:
%% the set in flight and its deadline, when the last set was sent and ended, and for
%% each clock the request wanted, the request of its last acknowledged set, its
%% verdict, its retry time and since when it has been owed a set. Each event other
%% than a tick comes ?DELTA after the last; a tick comes at next_deadline/1. At every
%% node the core's ended attempt and set are checked against the model, and a channel
%% rebuilt from the node's pacing is checked to owe what the model owes.

step_exhaustive_test_() ->
    {timeout, 600, fun walk_all/0}.

walk_all() ->
    Root = #{now => 0, core => new(), flight => none, last => none, retired => none, attempt => -1,
             clocks => maps:from_list([{Clock, fresh()} || Clock <- ?CLOCKS]), trace => []},
    %% Each subtree under the first two events runs in a process of its own.
    First = [apply_event(Event, Root) || Event <- events(Root)],
    Second = [apply_event(Event, Node) || Node <- First, Event <- events(Node)],
    Walkers = [spawn_monitor(fun() -> exit({walked, walk(Node, ?DEPTH - 2)}) end) || Node <- Second],
    Ends = [receive {'DOWN', Ref, process, _, Why} -> Why end || {_Pid, Ref} <- Walkers],
    %% A walker that found a violation ended with it, and the first is the case's error.
    case [Why || Why <- Ends, element(1, Why) =/= walked] of
        [] -> ok;
        [{Violation, _Stack} | _] -> error(Violation)
    end,
    io:format(user, "step/3: ~p sequences of up to ~p events~n",
              [length(First) + length(Second) + lists:sum([Nodes || {walked, Nodes} <- Ends]), ?DEPTH]).

fresh() -> #{wanted => none, acked => none, unsupported => false, retry_at => none, since => none}.

%% The number of sequences walked below Node.
walk(_Node, 0) -> 0;
walk(Node, Depth) -> lists:sum([1 + walk(apply_event(Event, Node), Depth - 1) || Event <- events(Node)]).

events(#{core := Core, flight := Flight, retired := Retired}) ->
    Requests = [{request, Clock, Request} || Clock <- ?CLOCKS, Request <- [?LOW, ?HIGH]],
    Agains = [{again, Clock} || Clock <- ?CLOCKS],
    Acks = case Flight of
               #{attempt := Attempt} -> [{ack, Attempt, Result} || Result <- [ok, unsupported, {error, busy}]];
               _ -> []
           end,
    Stale = [{ack, Retired, ok} || Retired =/= none],
    Ticks = [tick || erx_cpufreq_core:next_deadline(Core) =/= infinity],
    Requests ++ Agains ++ Acks ++ Stale ++ Ticks.

apply_event(Event, #{now := Now, core := Core, trace := Trace} = Node) ->
    At = case Event of
             tick -> max(Now, erx_cpufreq_core:next_deadline(Core));
             _ -> Now + ?DELTA
         end,
    Traced = Node#{trace := [{At, Event} | Trace]},
    {Expired, Ending} = model_expire(At, Traced),
    {Handled, Acknowledged} = model_handle(Event, At, Expired),
    {Next, Ended, Set} = erx_cpufreq_core:step(Event, At, Core),
    brief(Ended) =:= one_of(Ending, Acknowledged) orelse violation(ended, Traced, {Ended, Ending, Acknowledged}),
    stale_changes_nothing(Event, At, Core, Expired),
    holds(sent(Set, At, Handled#{now := At, core := Next})).

%% The core's ended attempt as the model gives it: its clock, its request and its result.
brief(none) -> none;
brief(#{clock := Clock, request := Request, result := Result}) -> {Clock, Request, Result}.

one_of(none, Other) -> Other;
one_of(Other, none) -> Other.

%% An acknowledgement of an attempt the model no longer has in flight is a tick.
stale_changes_nothing({ack, Attempt, _} = Event, At, Core, #{flight := Flight} = Node) ->
    case Flight of
        #{attempt := Attempt} -> ok;
        _ ->
            erx_cpufreq_core:step(Event, At, Core) =:= erx_cpufreq_core:step(tick, At, Core)
                orelse violation(stale_acknowledgement, Node, Event)
    end;
stale_changes_nothing(_Event, _At, _Core, _Node) ->
    ok.

model_expire(At, #{flight := #{deadline := Deadline} = Flight} = Node) when At >= Deadline ->
    finish(Flight, {timeout, ?DEADLINE_MS}, Deadline, expired, Node);
model_expire(_At, Node) ->
    {Node, none}.

model_handle({request, Clock, Request}, At, Node) ->
    {change(Clock, fun(State) -> State#{wanted := Request} end, At, Node), none};
model_handle({again, Clock}, At, Node) ->
    {change(Clock, fun(State) -> State#{acked := none} end, At, Node), none};
model_handle({ack, Attempt, Result}, At, #{flight := #{attempt := Attempt} = Flight} = Node) ->
    finish(Flight, Result, At, answered, Node);
model_handle(_StaleOrTick, _At, Node) ->
    {Node, none}.

change(Clock, Change, At, #{clocks := Clocks} = Node) ->
    case maps:get(Clock, Clocks) of
        #{unsupported := true} -> Node;
        State -> owed_since(Node, Node#{clocks := Clocks#{Clock := Change(State)}}, At)
    end.

finish(#{attempt := Attempt, clock := Clock, request := Request, sent := Sent}, Result, At, EndedBy,
       #{clocks := Clocks} = Node) ->
    State = maps:get(Clock, Clocks),
    Outcome = case Result of
                  ok -> State#{acked := Request, retry_at := none};
                  unsupported -> State#{unsupported := true};
                  _Failure -> State#{acked := none, retry_at := At + ?RETRY_MS}
              end,
    Freed = Node#{flight := none, last := {Sent, At, EndedBy}, retired := Attempt, clocks := Clocks#{Clock := Outcome}},
    {owed_since(Node, Freed, At), {Clock, Request, Result}}.

%% A clock is owed a set while it is supported and wants a request that is neither in
%% flight for it nor its last acknowledged one; it has been owed since the moment it
%% last became so.
owed(Clock, #{clocks := Clocks, flight := Flight}) ->
    #{wanted := Wanted, acked := Acked, unsupported := Unsupported} = maps:get(Clock, Clocks),
    Target = case Flight of
                 #{clock := Clock, request := Request} -> Request;
                 _ -> Acked
             end,
    not Unsupported andalso Wanted =/= none andalso Wanted =/= Target.

owed_since(Before, #{clocks := Clocks} = After, At) ->
    Since = fun(Clock, State) ->
                    case {owed(Clock, Before), owed(Clock, After)} of
                        {_, false} -> State#{since := none};
                        {false, true} -> State#{since := At};
                        {true, true} -> State
                    end
            end,
    After#{clocks := maps:map(Since, Clocks)}.

eligible(Clock, At, #{clocks := Clocks} = Node) ->
    #{retry_at := RetryAt} = maps:get(Clock, Clocks),
    owed(Clock, Node) andalso (RetryAt =:= none orelse At >= RetryAt).

wait_over(#{last := none}, _At) -> true;
wait_over(#{last := Last}, At) -> At >= ready(Last).

%% A set its deadline ended waits the retry period; any other, nine times what it took.
ready({_Sent, Ended, expired}) -> Ended + max(?SET_GAP_MS, ?RETRY_MS);
ready({Sent, Ended, answered}) -> Ended + lists:max([?SET_GAP_MS, 9 * (Ended - Sent)]).

sendable(At, #{flight := Flight} = Node) ->
    Flight =:= none andalso wait_over(Node, At) andalso lists:any(fun(Clock) -> eligible(Clock, At, Node) end, ?CLOCKS).

%% The set the core sent, or that it sent none, against the model.
sent(none, At, Node) ->
    sendable(At, Node) andalso violation(no_set_when_one_was_owed, Node, At),
    Node;
sent({set, Clock, Request, Attempt}, At, #{clocks := Clocks, flight := Flight, attempt := Last} = Node) ->
    #{wanted := Wanted, unsupported := Unsupported, retry_at := RetryAt, since := Since} = maps:get(Clock, Clocks),
    Flight =:= none orelse violation(two_sets_in_flight, Node, Clock),
    Unsupported andalso violation(set_after_unsupported, Node, Clock),
    RetryAt =:= none orelse At >= RetryAt orelse violation(set_before_the_retry_time, Node, {Clock, RetryAt}),
    wait_over(Node, At) orelse violation(set_before_the_wait, Node, maps:get(last, Node)),
    Request =:= Wanted orelse violation(not_the_request_wanted, Node, {Clock, Request, Wanted}),
    owed(Clock, Node) orelse violation(set_not_owed, Node, Clock),
    Attempt > Last orelse violation(attempt_reused, Node, Attempt),
    [violation(not_the_longest_waiting, Node, {Clock, Other})
     || Other <- ?CLOCKS -- [Clock], eligible(Other, At, Node),
        #{since := OtherSince} <- [maps:get(Other, Clocks)],
        OtherSince < Since orelse (OtherSince =:= Since andalso Other < Clock)],
    InFlight = #{attempt => Attempt, clock => Clock, request => Request, sent => At,
                 deadline => At + ?DEADLINE_MS},
    owed_since(Node, Node#{flight := InFlight, attempt := Attempt}, At).

%% The properties of a node: an attempt in flight is never waited past its deadline;
%% a channel with nothing to do owes no clock its request; and a channel rebuilt from
%% the node's pacing owes the same wait and waits for the set in flight.
holds(#{core := Core, flight := Flight, clocks := Clocks, now := Now} = Node) ->
    Next = erx_cpufreq_core:next_deadline(Core),
    case Flight of
        #{deadline := Deadline} ->
            is_integer(Next) andalso Next =< Deadline orelse violation(deadline_not_kept, Node, Next);
        none ->
            ok
    end,
    Next =/= infinity
        orelse lists:all(fun(#{wanted := Wanted, acked := Acked, unsupported := Unsupported}) ->
                                 Unsupported orelse Wanted =:= none orelse Wanted =:= Acked
                         end, maps:values(Clocks))
        orelse violation(idle_with_a_request_owed, Node, Clocks),
    rebuilt_owes_the_same(Now, Node),
    Node.

%% A rebuilt channel's clocks keep their retry times, so the first clock asked whose
%% retry time has come is the one sent; with none, the channel owes the later of the
%% wait and the earliest retry time.
rebuilt_owes_the_same(Now, #{core := Core, flight := Flight, last := Last, clocks := Clocks} = Node) ->
    Rebuilt = erx_cpufreq_core:rebuild(?CONFIG, erx_cpufreq_core:pacing(Core)),
    {AskedA, none, SetA} = erx_cpufreq_core:step({request, a, ?HIGH}, Now, Rebuilt),
    {AskedB, none, SetB} = erx_cpufreq_core:step({request, b, ?HIGH}, Now, AskedA),
    Dues = [case maps:get(retry_at, maps:get(Clock, Clocks)) of
                none -> Now;
                RetryAt -> max(Now, RetryAt)
            end || Clock <- ?CLOCKS],
    Due = [Clock || {Clock, At} <- lists:zip(?CLOCKS, Dues), At =:= Now],
    Free = Flight =:= none andalso wait_over(Node, Now) andalso Due =/= [],
    case {Free, SetA, SetB} of
        {true, {set, a, ?HIGH, _}, none} when hd(Due) =:= a ->
            ok;
        {true, none, {set, b, ?HIGH, _}} when hd(Due) =:= b ->
            ok;
        {false, none, none} ->
            Owed = case {Flight, Last} of
                       {#{deadline := Deadline}, _} -> Deadline;
                       {none, none} -> lists:min(Dues);
                       {none, _} -> max(lists:min(Dues), ready(Last))
                   end,
            erx_cpufreq_core:next_deadline(AskedB) =:= Owed
                orelse violation(rebuilt_owes_another_wait, Node, {Owed, erx_cpufreq_core:next_deadline(AskedB)});
        _ ->
            violation(rebuilt_sets_otherwise, Node, {Free, SetA, SetB})
    end.

violation(Rule, #{trace := Trace}, Detail) ->
    error({Rule, Detail, lists:reverse(Trace)}).

%% verdict/2: each row, one state each, then the seven readings it must not confuse.

verdict_rows_test() ->
    Lost = reading(#{applied => ?LOW, delivered => 600}),
    ?assertEqual(nothing, verdict(#{unsupported => true}, Lost)),
    ?assertEqual(nothing, verdict(#{pending => true}, Lost)),
    ?assertEqual(send, verdict(#{retry_at => 9000}, reading(#{}))),
    ?assertEqual(nothing, verdict(#{retry_at => 11000}, reading(#{}))),
    ?assertEqual(nothing, verdict(#{settles_at => 6000}, Lost)),
    ?assertEqual({settle, {1200, 1200}}, verdict(#{settled => none}, reading(#{applied => {1200, 1200}}))),
    ?assertEqual(nothing, verdict(#{}, reading(#{applied => ?LOW, delivered => 600, limited => true}))),
    ?assertEqual(lost, verdict(#{}, reading(#{applied => ?LOW, delivered => 1500}))),
    ?assertEqual(lost, verdict(#{}, reading(#{applied => unsupported, delivered => 1400}))),
    ?assertEqual(nothing, verdict(#{}, reading(#{}))),
    %% Statuses are not values: neither {timeout, Ms} for applied nor unknown for delivered.
    ?assertEqual(nothing, verdict(#{settled => none}, reading(#{applied => {timeout, 1000}}))),
    ?assertEqual(nothing, verdict(#{}, reading(#{applied => {error, failed}, delivered => unknown}))),
    %% 2 percent of 1500 is 30.
    ?assertEqual(nothing, verdict(#{}, reading(#{applied => unsupported, delivered => 1530}))),
    ?assertEqual(lost, verdict(#{}, reading(#{applied => unsupported, delivered => 1531}))),
    ?assertEqual(nothing, verdict(#{}, reading(#{applied => unsupported, delivered => 1470}))),
    ?assertEqual(lost, verdict(#{}, reading(#{applied => unsupported, delivered => 1469}))).

clamp_acknowledged_test() ->
    ?assertEqual(nothing, verdict(#{request => ?HIGH, settled => {1200, 1200}},
                                  reading(#{applied => {1200, 1200}, delivered => 1200}))).

reading_before_the_transition_test() ->
    ?assertEqual(nothing, verdict(#{settled => none, settles_at => 6000},
                                  reading(#{taken => 5900, applied => ?LOW, delivered => 600}))).

first_applied_after_the_transition_test() ->
    ?assertEqual({settle, ?HIGH}, verdict(#{settled => none, settles_at => 6000},
                                          reading(#{taken => 6000, applied => ?HIGH}))).

limited_at_the_settled_level_test() ->
    ?assertEqual(nothing, verdict(#{}, reading(#{applied => unsupported, delivered => 1500, limited => true}))).

limited_far_off_test() ->
    ?assertEqual(nothing, verdict(#{}, reading(#{applied => unsupported, delivered => 600, limited => true}))).

limited_unknown_test() ->
    ?assertEqual(nothing, verdict(#{}, reading(#{applied => unsupported, delivered => 600, limited => unknown}))).

platform_chooses_test() ->
    Check = #{chooser => platform, request => {600, 1500}, settled => {600, 1500}},
    [?assertEqual(nothing, verdict(Check, reading(#{applied => {600, 1500}, delivered => Delivered})))
     || Delivered <- [300, 600, 1000, 1500, 2000]].

lost_after_a_failed_set_test() ->
    ?assertEqual(nothing, verdict(#{retry_at => 11000}, reading(#{applied => ?LOW, delivered => 600}))).

%% A clock that is standing at 1500, set and settled, checked at 10000.
verdict(Check, Reading) ->
    Standing = #{unsupported => false, pending => false, retry_at => none, now => 10000, request => ?HIGH, lost => false,
                 settled => ?HIGH, settles_at => 1000, chooser => service},
    erx_cpufreq_core:verdict(maps:merge(Standing, Check), Reading).

%% A reading taken at 5000 of a clock running as set.
reading(Values) ->
    maps:merge(#{taken => 5000, applied => ?HIGH, delivered => 1500, limited => false}, Values).
