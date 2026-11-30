%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_cpufreq_core).
-moduledoc """
The pure decisions of the CPU frequency service (docs/design-frequency.md):
which level a bound holds, the range a clock's bounds give, the request
the driver is handed, when a channel sends its next set, and what a
check of a clock's reading decides. Nothing here reads a clock, a timer
or a process; the service hands in the time and the platform's answers,
so every decision is tested with made-up clocks and channels.

* **A bound's level.** bound_level/3 holds a cap at the highest level not
  above the number asked, and refuses a number below the lowest level; a
  floor at the lowest level not below it, and at the highest for a number
  above every level. On a range every whole number in it is a level
  ("Bounds").
* **The range.** resolve/2 takes a clock's levels and the bounds held on
  it: `high` is the lowest cap, or the highest level with none; `low` the
  lower of `high` and the highest floor. A cap wins because `low` is
  taken after `high` ("The construction").
* **The request.** request/2 is `low..low` where the service chooses the
  level and `low..high` where the platform does.
* **A channel's sets.** step/3 is the state machine of one channel, the
  one path the sets of its clocks share ("Setting a level"). It takes an
  event and the time and returns the next state, the attempt that ended
  in that step, if any, and at most one set to send. At most one set is
  in flight on the channel; a clock's request that changes while it
  cannot be sent is remembered and the latest wins; of the clocks that
  wait, the one that has waited longest goes first. The next set starts
  no sooner after the last one ended than the longest of
  `cpufreq_set_gap_ms`, nine times what the last set took and the
  platform's least gap. A set unanswered at its deadline ends then as
  `{timeout, DeadlineMs}`, its late acknowledgement is dropped by its
  attempt number, and the wait after it is `cpufreq_retry_ms` in place of
  nine times what it took. `unsupported` ends the clock's sets for the
  life of the state; any other failure is tried again `cpufreq_retry_ms`
  after it, never sooner. next_deadline/1 is when the service steps the
  channel again with `tick`; `infinity` while nothing is owed.
* **What an attempt's end says.** A driver's result is classified once,
  here, into result(): a level or a range of whole numbers, `ok`,
  `unsupported`, `{timeout, Ms}` or `{error, Reason}` with an atom; any
  other answer is `{error, malformed}`, a failure like any other. The
  attempt that ended comes back with its result, how long it took, and
  the notes of "Log lines" it calls for, which the core decides from the
  clock's last acknowledged request, its run of failed sets and its run
  of lost settings; the service only prints them.
* **What outlives the service.** pacing/1 is the channel's entry of the
  keeper's table: the next attempt's number, when the last set was sent
  and ended and whether its deadline ended it, and each failed clock's
  retry time. rebuild/2 makes a channel from it that owes the same wait
  and the same retry times, and waits for a set it finds unanswered until
  that set's deadline. A rebuilt channel's clocks start with nothing
  requested or acknowledged; the service requests each clock again.
* **The check.** verdict/2 decides what a reading of a clock calls for,
  by the first row of "What the platform delivers" that applies:
  `nothing`; `send`, or `lost` where the reading shows the platform lost
  the setting and no run of lost settings is open (the service then
  steps the channel with `{again, Clock}`, and for `lost` prints the
  first line of the run); `holds`, a reading that agrees with the
  setting while a run is open (the service steps `{holds, Clock}`, which
  closes it); or `{settle, Controls}`, the reading's `applied` becoming
  the clock's settled controls. check/3 gives the part of its argument
  the channel holds.

The service's constants are abi/formats/cpufreq.txt's, from the generated
header.
""".

-export([bound_level/3, resolve/2, request/2]).
-export([new/1, rebuild/2, pacing/1, step/3, next_deadline/1, check/3]).
-export([verdict/2]).
-export_type([level/0, levels/0, bound/0, range/0, controls/0, chooser/0, config/0, channel/0,
              pacing/0, event/0, result/0, ended/0, note/0, set/0, check/0, reading/0, verdict/0]).

%% The constants are abi/formats/cpufreq.txt's: cpufreq_set_gap_ms, cpufreq_retry_ms and
%% cpufreq_tolerance (design-frequency.md, "Setting a level" and "What the platform
%% delivers").
-include("generated/erx_abi.hrl").

%% A value of the platform's, as against a status (unknown, unsupported, {timeout, Ms}
%% or {error, _}): a range of two levels.
-define(IS_CONTROLS(C), (is_tuple(C) andalso tuple_size(C) =:= 2 andalso
                         is_integer(element(1, C)) andalso is_integer(element(2, C)))).

-type level() :: non_neg_integer().
-doc "A clock's levels: a short ascending list, or every whole number between two ends.".
-type levels() :: {list, [level(), ...]} | {range, level(), level()}.
-doc "A floor or a cap, at a level of its clock (bound_level/3 gives it).".
-type bound() :: {floor | cap, level()}.
-doc "What resolve/2 gives: the highest floor, the lowest cap, and the range between.".
-type range() :: #{floor := level(), cap := level(), low := level(), high := level()}.
-doc "A request, or what the platform says it put in force: Low..High.".
-type controls() :: {level(), level()}.
-doc "Who chooses the level inside the request.".
-type chooser() :: service | platform.
-type time() :: integer().
-type clock() :: term().
-type attempt() :: non_neg_integer().

-doc """
A channel's clocks, in the order that breaks a tie between two that have
waited as long; how long a set may go unanswered; and the least time the
platform asks for between two sets.
""".
-type config() :: #{clocks := [clock(), ...], deadline_ms := pos_integer(),
                    gap_ms := non_neg_integer()}.

-doc """
The channel's entry of the keeper's table: the next attempt's number; when the
last set was sent and ended, `ended` `none` for a set still unanswered, and
whether its deadline ended it; and the retry time of each clock whose last set
failed.
""".
-type pacing() :: #{attempt := attempt(), sent := none | time(), ended := none | time(),
                    expired := boolean(), retries := #{clock() => time()}}.

-doc """
The events of step/3. `{request, Clock, Controls}`: the clock's request is
now Controls. `{again, Clock}`: the platform lost the setting, so the clock
wants its request set again. `{holds, Clock}`: a reading agrees with the
setting, which ends a run of lost settings. `{ack, Attempt, Answer}`: the
driver's acknowledgement of a set, any term. `tick`: next_deadline/1 has
come.
""".
-type event() :: {request, clock(), controls()} | {again, clock()} | {holds, clock()}
               | {ack, attempt(), term()} | tick.
-doc """
A set's result as the core classifies the driver's answer: what the
platform put in force (a level is the range of that level alone) or only
that it acknowledged, or a status.
""".
-type result() :: ok | {ok, controls()} | unsupported | {timeout, non_neg_integer()} | {error, atom()}.
-doc """
The attempt that ended in a step: its clock, its request, its result, how
many milliseconds passed from its sending to its end, and the notes of "Log
lines" it calls for. A set a rebuilt channel found unanswered has no clock,
and its end is none.
""".
-type ended() :: none | #{clock := clock(), request := controls(), result := result(),
                          took := non_neg_integer(), notes := [note()]}.
-doc """
A line of "Log lines" an attempt's end calls for: a request acknowledged
that differs from the last acknowledged one, the first success after a run
of failed sets, a platform that put in force other than the request, the
verdict that it does not set the clock, the first failure of a run.
""".
-type note() :: {acknowledged, controls()} | {recovered, controls(), pos_integer()}
              | {clamped, controls(), controls()} | unsupported | {failed, result()}.
-doc "The set to send: the driver is asked for Controls on Clock, and answers for Attempt.".
-type set() :: none | {set, clock(), controls(), attempt()}.

-doc """
A clock's state at a check. check/3 gives `unsupported`, `pending` (a set in
flight, or the channel's wait not passed), `retry_at` (`none` unless the
last set failed), `request`, the request of the last set acknowledged
(`none` once the platform lost it or a later set failed), `lost`, whether
a run of lost settings is open, and `now`; the service adds `settled`, the settled controls,
`settles_at`, when that set settles (its acknowledgement plus the
platform's transition time), and `chooser`.
""".
-type check() :: #{unsupported := boolean(), pending := boolean(),
                   retry_at := none | time(), now := time(),
                   request := none | controls(), lost := boolean(), settled := none | controls(),
                   settles_at := none | time(), chooser := chooser()}.
-doc "A reading: when it was taken, and each of its values or a status.".
-type reading() :: #{taken := time(), applied := controls() | term(), delivered := level() | term(),
                     limited := boolean() | term()}.
-type verdict() :: nothing | send | lost | holds | {settle, controls()}.

-doc "The channel: its configuration, its clocks, the set in flight and the last one ended.".
-opaque channel() :: #{config := config(), clocks := #{clock() => clock_state()},
                       attempt := attempt(), in_flight := none | in_flight(),
                                              last := none | last()}.
%% The last set ended: when it was sent and ended, and whether its deadline ended it.
-type last() :: #{sent := time(), ended := time(), expired := boolean()}.
%% A set in flight. Its clock is none for a set a rebuilt channel found unanswered.
-type in_flight() :: #{attempt := attempt(), clock := none | clock(), request := none | controls(),
                       sent := time(), deadline := time()}.
%% A clock's part: the request wanted; the request of its last acknowledged set, none
%% once the platform lost it or a later set failed; the setting whose loss opened the
%% run of lost settings, none while no run is open; whether its platform said it does not set it; when a
%% failed set is tried again and how many have failed in a row; and since when it has
%% wanted a set it has not been sent (none while it wants none).
-type clock_state() :: #{wanted := none | controls(), acked := none | controls(),
                         lost := none | controls(), unsupported := boolean(),
                         retry_at := none | time(), failures := non_neg_integer(),
                         since := none | time()}.

%% Levels and bounds.

-doc "The level a bound of Kind asked at Number holds on a clock of Levels.".
-spec bound_level(floor | cap, levels(), non_neg_integer()) ->
          {ok, level()} | {error, below_lowest}.
bound_level(cap, Levels, Number) when is_integer(Number) ->
    case Number < lowest(Levels) of
        true -> {error, below_lowest};
        false -> {ok, at_or_below(Levels, Number)}
    end;
bound_level(floor, Levels, Number) when is_integer(Number) ->
    {ok, at_or_above(Levels, Number)}.

-doc "The range the bounds held on a clock of Levels give.".
-spec resolve(levels(), [bound()]) -> range().
resolve(Levels, Bounds) ->
    Cap = lists:min([highest(Levels) | [Level || {cap, Level} <- Bounds]]),
    Floor = lists:max([lowest(Levels) | [Level || {floor, Level} <- Bounds]]),
    #{floor => Floor, cap => Cap, high => Cap, low => min(Floor, Cap)}.

-doc "The request the driver is handed for Range.".
-spec request(chooser(), range()) -> controls().
request(service, #{low := Low}) -> {Low, Low};
request(platform, #{low := Low, high := High}) -> {Low, High}.

lowest({list, [Lowest | _]}) -> Lowest;
lowest({range, Lowest, _Highest}) -> Lowest.

highest({list, Levels}) -> lists:last(Levels);
highest({range, _Lowest, Highest}) -> Highest.

%% The highest level not above Number, which is not below the lowest.
at_or_below({list, Levels}, Number) -> lists:last([Level || Level <- Levels, Level =< Number]);
at_or_below({range, _Lowest, Highest}, Number) -> min(Number, Highest).

%% The lowest level not below Number, or the highest for a number above every level.
at_or_above({list, Levels}, Number) ->
    case [Level || Level <- Levels, Level >= Number] of
        [Level | _] -> Level;
        [] -> lists:last(Levels)
    end;
at_or_above({range, Lowest, Highest}, Number) -> min(max(Number, Lowest), Highest).

%% The channel.

-doc "A channel that has sent nothing.".
-spec new(config()) -> channel().
new(#{clocks := Clocks} = Config) ->
    Fresh = #{wanted => none, acked => none, lost => none, unsupported => false, retry_at => none,
              failures => 0, since => none},
    #{config => Config, clocks => maps:from_list([{Clock, Fresh} || Clock <- Clocks]), attempt => 0,
      in_flight => none, last => none}.

-doc "A channel rebuilt from its entry of the keeper's table, owing what the ended one did.".
-spec rebuild(config(), pacing()) -> channel().
rebuild(Config, #{attempt := Next, retries := Retries} = Pacing) ->
    #{clocks := Clocks} = Fresh = new(Config),
    Kept = maps:map(fun(Clock, State) -> State#{retry_at := maps:get(Clock, Retries, none)} end, Clocks),
    resumed(Pacing, Fresh#{attempt := Next, clocks := Kept}).

resumed(#{sent := none}, Channel) ->
    Channel;
resumed(#{sent := Sent, ended := none},
        #{config := #{deadline_ms := Deadline}, attempt := Next} = Channel) ->
    Channel#{in_flight := #{attempt => Next - 1, clock => none, request => none, sent => Sent,
                            deadline => Sent + Deadline}};
resumed(#{sent := Sent, ended := Ended, expired := Expired}, Channel) ->
    Channel#{last := #{sent => Sent, ended => Ended, expired => Expired}}.

-doc "The channel's entry of the keeper's table.".
-spec pacing(channel()) -> pacing().
pacing(#{clocks := Clocks} = Channel) ->
    Retries = #{Clock => RetryAt || Clock := #{retry_at := RetryAt} <- Clocks, RetryAt =/= none},
    (last_set(Channel))#{retries => Retries}.

last_set(#{attempt := Next, in_flight := #{sent := Sent}}) ->
    #{attempt => Next, sent => Sent, ended => none, expired => false};
last_set(#{attempt := Next, last := none}) ->
    #{attempt => Next, sent => none, ended => none, expired => false};
last_set(#{attempt := Next, last := #{sent := Sent, ended := Ended, expired := Expired}}) ->
    #{attempt => Next, sent => Sent, ended => Ended, expired => Expired}.

-doc """
The channel after Event at Now: an attempt past its deadline ends first,
then the event is taken, then the set to send, if the channel may send one.
""".
-spec step(event(), time(), channel()) -> {channel(), ended(), set()}.
step(Event, Now, Channel) ->
    {Live, Expired} = expire(Now, Channel),
    {Handled, Acknowledged} = handle(Event, Now, Live),
    {Next, Set} = send(Now, Handled),
    {Next, ended(Expired, Acknowledged), Set}.

%% At most one attempt ends in a step: one that expired is no longer the one an
%% acknowledgement can end.
ended(none, Acknowledged) -> Acknowledged;
ended(Expired, none) -> Expired.

expire(Now, #{in_flight := #{deadline := Deadline} = InFlight,
              config := #{deadline_ms := Ms}} = Channel)
  when Now >= Deadline ->
    finish(InFlight, {timeout, Ms}, Deadline, true, Channel);
expire(_Now, Channel) ->
    {Channel, none}.

handle({request, Clock, Request}, Now, Channel) ->
    {update(Clock, fun(State) -> State#{wanted := Request} end, Now, Channel), none};
handle({again, Clock}, Now, Channel) ->
    {update(Clock, fun(State) -> State#{acked := none, lost := opened(State)} end, Now, Channel), none};
handle({holds, Clock}, Now, Channel) ->
    {update(Clock, fun(State) -> State#{lost := none} end, Now, Channel), none};
handle({ack, Attempt, Answer}, Now, #{in_flight := #{attempt := Attempt} = InFlight} = Channel) ->
    finish(InFlight, classify(Answer), Now, false, Channel);
handle({ack, _Retired, _Result}, _Now, Channel) ->
    {Channel, none};
handle(tick, _Now, Channel) ->
    {Channel, none}.

%% The run of lost settings after a loss: one opens with the setting the platform held,
%% acknowledged and not failed since, unless one is open already.
opened(#{lost := none, acked := Acked, retry_at := none}) -> Acked;
opened(#{lost := Lost}) -> Lost.

%% The one classification of a driver's answer; anything the seam does not name is
%% malformed, a failure like any other.
classify(ok) -> ok;
classify({ok, Level}) when is_integer(Level), Level >= 0 -> {ok, {Level, Level}};
classify({ok, {Low, High}}) when is_integer(Low), is_integer(High), 0 =< Low, Low =< High -> {ok, {Low, High}};
classify(unsupported) -> unsupported;
classify({timeout, Ms}) when is_integer(Ms), Ms >= 0 -> {timeout, Ms};
classify({error, Reason}) when is_atom(Reason) -> {error, Reason};
classify(_Malformed) -> {error, malformed}.

%% A change to a supported clock's wants, with the time it started waiting kept.
update(Clock, Change, Now, #{clocks := Clocks} = Channel) ->
    case maps:get(Clock, Clocks) of
        #{unsupported := true} ->
            Channel;
        State ->
            Changed = Change(State),
            Since = waiting(Changed, target(Clock, Changed, Channel), Now),
            Channel#{clocks := Clocks#{Clock := Changed#{since := Since}}}
    end.

%% What a clock's wanted request is compared with: the request in flight for it, or
%% its last acknowledged one.
target(Clock, _State, #{in_flight := #{clock := Clock, request := Request}}) -> Request;
target(_Clock, #{acked := Acked}, _Channel) -> Acked.

%% Since when a clock has waited: from the moment it first wants what it has not got.
waiting(#{wanted := Same}, Same, _Now) -> none;
waiting(#{wanted := none}, _Target, _Now) -> none;
waiting(#{since := none}, _Target, Now) -> Now;
waiting(#{since := Since}, _Target, _Now) -> Since.

%% The end of InFlight at Ended with Result, by its deadline if Expired: the channel is
%% free, and its wait runs from Ended.
finish(#{clock := Clock, request := Request, sent := Sent}, Result, Ended, Expired,
       #{clocks := Clocks} = Channel) ->
    Freed = Channel#{in_flight := none, last := #{sent => Sent, ended => Ended, expired => Expired}},
    case Clock of
        none ->
            {Freed, none};
        _ ->
            Before = maps:get(Clock, Clocks),
            State = outcome(Result, Request, Ended, Before),
            Since = waiting(State, maps:get(acked, State), Ended),
            {Freed#{clocks := Clocks#{Clock := State#{since := Since}}},
             #{clock => Clock, request => Request, result => Result, took => Ended - Sent,
               notes => notes(Result, Request, Before)}}
    end.

%% The three ends of an attempt a result() gives.
kind(ok) -> acknowledged;
kind({ok, _Applied}) -> acknowledged;
kind(unsupported) -> unsupported;
kind(_Failure) -> failed.

outcome(Result, Request, Ended, #{failures := Failures} = State) ->
    case kind(Result) of
        acknowledged -> State#{acked := Request, retry_at := none, failures := 0};
        unsupported -> State#{unsupported := true, wanted := none};
        %% A set that failed may still be carried out, so the clock holds nothing known.
        failed -> State#{acked := none, retry_at := Ended + ?ERX_CPUFREQ_RETRY_MS,
                         failures := Failures + 1}
    end.

%% The lines of "Log lines" an attempt's end calls for, from the clock's state before it:
%% a resend of a lost setting is not a new request, and only a run's first failure and
%% its end are told.
notes(Result, Request, #{acked := Last, lost := Lost, failures := Failures}) ->
    case kind(Result) of
        acknowledged when Failures > 0 -> [{recovered, Request, Failures}];
        acknowledged when Request =:= Last; Request =:= Lost -> [];
        acknowledged -> [{acknowledged, Request}];
        unsupported -> [unsupported];
        failed -> [{failed, Result} || Failures =:= 0]
    end ++ [{clamped, Request, Applied} || {ok, Applied} <- [Result], Applied =/= Request].

%% The set the channel may send at Now: for the clock that has waited longest, once
%% nothing is in flight and the wait after the last set has passed.
send(Now, #{config := #{clocks := Order}, clocks := Clocks} = Channel) ->
    Waiting = [{Since, Clock}
               || Clock <- Order,
                  #{since := Since, retry_at := RetryAt} <- [maps:get(Clock, Clocks)],
                  Since =/= none, RetryAt =:= none orelse Now >= RetryAt],
    case idle(Channel) andalso wait_over(Now, Channel) andalso Waiting of
        [_ | _] -> start(longest_waiting(Waiting), Now, Channel);
        _Nothing -> {Channel, none}
    end.

%% The channel carries one set at a time.
idle(#{in_flight := InFlight}) -> InFlight =:= none.

%% Of the clocks waiting, the one waiting since the earliest time; the sort is stable,
%% so the configured order breaks a tie.
longest_waiting(Waiting) ->
    {_Since, Clock} = hd(lists:keysort(1, Waiting)),
    Clock.

start(Clock, Now, #{config := #{deadline_ms := Deadline}, clocks := Clocks,
                    attempt := Attempt} = Channel) ->
    #{wanted := Request} = State = maps:get(Clock, Clocks),
    {Channel#{clocks := Clocks#{Clock := State#{since := none}}, attempt := Attempt + 1,
              in_flight := #{attempt => Attempt, clock => Clock, request => Request, sent => Now,
                             deadline => Now + Deadline}},
     {set, Clock, Request, Attempt}}.

wait_over(_Now, #{last := none}) -> true;
wait_over(Now, Channel) -> Now >= ready_at(Channel).

%% When the wait after the last set ends: so a channel's sets hold its worker for at
%% most a tenth of the time between them. A set its deadline ended waits the retry
%% period instead of nine times its deadline: the platform did not answer, so how
%% long it held the worker is unknown, and the retry period paces what follows.
ready_at(#{last := #{sent := Sent, ended := Ended, expired := Expired}, config := #{gap_ms := Gap}}) ->
    Ended + wait(Ended - Sent, Expired, Gap).

wait(_Took, true, Gap) -> lists:max([?ERX_CPUFREQ_SET_GAP_MS, ?ERX_CPUFREQ_RETRY_MS, Gap]);
wait(Took, false, Gap) -> lists:max([?ERX_CPUFREQ_SET_GAP_MS, 9 * Took, Gap]).

-doc "When the service steps the channel next with `tick`, or `infinity` while nothing is owed.".
-spec next_deadline(channel()) -> time() | infinity.
next_deadline(#{in_flight := #{deadline := Deadline}}) ->
    Deadline;
next_deadline(#{clocks := Clocks} = Channel) ->
    case [due(State) || State <- maps:values(Clocks), maps:get(since, State) =/= none] of
        [] -> infinity;
        Dues when map_get(last, Channel) =:= none -> lists:min(Dues);
        Dues -> max(lists:min(Dues), ready_at(Channel))
    end.

due(#{retry_at := none, since := Since}) -> Since;
due(#{retry_at := RetryAt}) -> RetryAt.

-doc "The part of verdict/2's check of Clock at Now that the channel holds.".
-spec check(clock(), time(), channel()) ->
          #{unsupported := boolean(), pending := boolean(), retry_at := none | time(),
            request := none | controls(), lost := boolean(), now := time()}.
check(Clock, Now, #{clocks := Clocks} = Channel) ->
    #{unsupported := Unsupported, retry_at := RetryAt, acked := Acked, lost := Lost} = maps:get(Clock, Clocks),
    #{unsupported => Unsupported, pending => not (idle(Channel) andalso wait_over(Now, Channel)),
      retry_at => RetryAt, request => Acked, lost => Lost =/= none, now => Now}.

%% The check.

-doc "What Reading calls for on a clock in the state Check, by the first row that applies.".
-spec verdict(check(), reading()) -> verdict().
verdict(#{unsupported := true}, _Reading) ->
    nothing;
verdict(#{pending := true}, _Reading) ->
    nothing;
verdict(#{retry_at := RetryAt, now := Now}, _Reading) when RetryAt =/= none ->
    case Now >= RetryAt of
        true -> send;
        false -> nothing
    end;
verdict(#{settles_at := SettlesAt}, #{taken := Taken}) when SettlesAt =/= none, Taken < SettlesAt ->
    nothing;
verdict(#{settled := none}, #{applied := Applied}) when ?IS_CONTROLS(Applied) ->
    {settle, Applied};
verdict(_Check, #{limited := Limited}) when Limited =/= false ->
    nothing;
verdict(#{settled := Settled} = Check, #{applied := Applied})
  when ?IS_CONTROLS(Applied), Applied =/= Settled ->
    lost(Check);
verdict(#{chooser := service, settled := {Level, _}} = Check, #{delivered := Delivered})
  when is_integer(Delivered), abs(Delivered - Level) * 100 > ?ERX_CPUFREQ_TOLERANCE * Level ->
    lost(Check);
verdict(#{lost := true}, _Reading) ->
    holds;
verdict(_Check, _Reading) ->
    nothing.

%% A lost setting is sent again; only the first of a run is told.
lost(#{lost := true}) -> send;
lost(#{lost := false}) -> lost.
