%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_cpufreq).
-moduledoc """
The CPU frequency service (docs/design-frequency.md): the one process that
owns every clock's bounds, turns them into a request through the pure core,
erx_cpufreq_core, and sets each clock through its platform's driver, one
set at a time on each channel.

* **Clocks.** The manifest's CPU clocks, erx_devices:cpu_clocks/0, each
  handed to the driver with its index among them. init/1 takes the
  keeper's table and returns; it sends nothing. The descriptions go out
  from the first thing the service does after it, and once every clock is
  described each channel is built, from the keeper's entry where it has
  one (erx_cpufreq_core:rebuild/2), and each clock is requested. So no
  answer of a platform can fail or delay the service's start.
* **Bounds.** A clock's bounds are `{Kind, Level, Holder}`. The service
  holds one itself on every clock, a floor at the sustained level ("The
  construction"); the operator's cap and a system process's bound are the
  packages that bring their holders, and the keeper's table gains their
  rows with them. resolve/2 gives the range, request/2 the request.
* **Sets.** Every event of a channel goes through erx_cpufreq_core:step/3:
  a clock's request, a driver's acknowledgement, a tick at
  next_deadline/1. The set it returns is handed to the driver, whose
  result reaches the service as `{cpufreq_ack, Ref, Result}`; an
  acknowledgement whose reference is not the channel's set in flight is
  dropped. The channel's entry of the keeper's table is written after
  every step, so a restarted service owes what this one did. One timer
  runs, at the earliest next_deadline/1, and none while no channel owes
  anything.
* **What a set leaves.** An acknowledgement `{ok, Applied}` says what the
  platform put in force: a level, which is the range of that level alone,
  or a range. That is the clock's settled controls and its `applied`. An
  acknowledgement `ok` leaves `applied` to a reading taken once the
  platform's transition time has passed. A failure is shown as `applied`
  in the status it gives, and `unsupported` ends the clock's sets.
* **Readings.** A driver that has a new reading of a clock sends
  `{cpufreq_reading, Name}`; the service reads it with the driver's
  read/1 and acts on erx_cpufreq_core:verdict/2.
* **The record.** clocks/1 answers each described clock's state, the
  attributes of docs/design-frequency.md's "The inspection record",
  values the service decided and the platform's values or statuses as it
  gave them, for erx_cpufreq_records.

Log lines are fixed text around numbers the service computed and the
manifest's clock names; nothing a platform wrote is printed.
""".
-behaviour(gen_server).

-export([start_link/0, start_link/1, clocks/1]).
-export([init/1, handle_continue/2, handle_call/3, handle_cast/2, handle_info/2]).
-export_type([clock/0, description/0, reading/0, clock_state/0]).

-include_lib("kernel/include/logger.hrl").
-include("generated/erx_abi.hrl").

-doc "A clock as the driver is handed it: the manifest's row, and its index among them.".
-type clock() :: #{name := binary(), index := non_neg_integer(), cpus := non_neg_integer(),
                   control := non_neg_integer(), levels := [erx_cpufreq_core:level(), ...],
                   sustained := erx_cpufreq_core:level()}.
-doc """
A driver's description of a clock: its levels and sustained level, who
chooses the level inside the request, the channel its sets share, the
least time the platform asks between two sets, how long a set may go
unanswered, and how long the platform takes to put a set in force after
acknowledging it.
""".
-type description() :: #{levels := erx_cpufreq_core:levels(), sustained := erx_cpufreq_core:level(),
                         chooser := erx_cpufreq_core:chooser(), channel := term(),
                         gap_ms := non_neg_integer(), deadline_ms := pos_integer(),
                         transition_ms := non_neg_integer()}.
-doc "A driver's latest reading of a clock: each a value or a status.".
-type reading() :: #{taken := integer() | status(), applied := erx_cpufreq_core:controls() | status(),
                     delivered := erx_cpufreq_core:level() | status(), frequency := non_neg_integer() | status(),
                     limited := boolean() | status(), available := erx_cpufreq_core:level() | status()}.
-type status() :: unknown | unsupported | {timeout, non_neg_integer()} | {error, term()}.
-doc "A clock's state as clocks/1 answers it.".
-type clock_state() :: #{atom() => term()}.

-callback describe(clock()) -> reference().
-callback set(clock(), erx_cpufreq_core:level(), erx_cpufreq_core:level()) -> reference().
-callback read(clock()) -> reading().

-type bound() :: {floor | cap, erx_cpufreq_core:level(), service}.
-type time() :: integer().

-doc "Starts the service on the manifest's clocks with the Raspberry Pi's driver.".
-spec start_link() -> {ok, pid()} | {error, term()}.
start_link() ->
    start_link(#{driver => erx_cpufreq_vc}).

-doc """
Starts the service with Args' driver, on Args' clocks where it names them
(the hosted tests' model), else on the manifest's.
""".
-spec start_link(#{driver := module(), clocks => [map()]}) -> {ok, pid()} | {error, term()}.
start_link(Args) ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, Args, []).

-doc "Each described clock's state, in the manifest's order; exits past Timeout ms.".
-spec clocks(timeout()) -> {ok, [clock_state()]}.
clocks(Timeout) ->
    gen_server:call(?MODULE, clocks, Timeout).

%%% The server.

init(#{driver := Driver} = Args) ->
    {ok, Table} = erx_cpufreq_keeper:take(),
    Rows = case Args of
               #{clocks := Given} -> Given;
               #{} -> erx_devices:cpu_clocks()
           end,
    Handles = [Row#{index => Index} || {Index, Row} <- lists:enumerate(0, Rows)],
    Clocks = #{Name => fresh(Handle) || #{name := Name} = Handle <- Handles},
    {ok, #{driver => Driver, table => Table, order => [Name || #{name := Name} <- Handles],
           clocks => Clocks, describing => #{}, channels => #{}, flights => #{}, timer => none},
     {continue, describe}}.

%% A clock before its description; once described, its bounds are the service's floor.
-spec fresh(clock()) -> #{bounds := [bound()], atom() => term()}.
fresh(Handle) ->
    #{handle => Handle, description => none, bounds => [], range => none, acked => none,
      settled => none, settles_at => none, applied => unknown, set_duration => unknown,
      sets => 0, failures => 0}.

handle_continue(describe, #{driver := Driver, order := Order, clocks := Clocks} = State) ->
    Describing = #{Driver:describe(maps:get(handle, maps:get(Name, Clocks))) => Name || Name <- Order},
    {noreply, State#{describing := Describing}}.

handle_call(clocks, _From, #{order := Order, clocks := Clocks, driver := Driver} = State) ->
    {reply, {ok, [shown(maps:get(Name, Clocks), Driver)
                  || Name <- Order, maps:get(description, maps:get(Name, Clocks)) =/= none]}, State}.

handle_cast(_Ignored, State) ->
    {noreply, State}.

handle_info({cpufreq_described, Ref, Description}, #{describing := Describing} = State) ->
    case maps:take(Ref, Describing) of
        {Name, Left} -> {noreply, described(Name, Description, State#{describing := Left})};
        error -> {noreply, State}
    end;
handle_info({cpufreq_ack, Ref, Result}, #{flights := Flights} = State) ->
    case [{Key, Attempt} || Key := {Flight, Attempt, _Sent} <- Flights, Flight =:= Ref] of
        [{Key, Attempt}] -> {noreply, step(Key, {ack, Attempt, Result}, State)};
        [] -> {noreply, State}
    end;
handle_info({cpufreq_reading, Name}, #{clocks := Clocks} = State) when is_map_key(Name, Clocks) ->
    {noreply, checked(Name, State)};
handle_info({timeout, Timer, tick}, #{timer := Timer} = State) ->
    {noreply, ticked(State#{timer := none})};
handle_info(_Ignored, State) ->
    %% The keeper's 'ETS-TRANSFER' of the table, a timer cancelled too late, a reading
    %% of a clock this service has not got.
    {noreply, State}.

%%% Start: descriptions, channels and the first requests.

described(Name, Description, #{clocks := Clocks} = State) ->
    #{sustained := Sustained} = Description,
    Clock = (maps:get(Name, Clocks))#{description := Description,
                                      bounds := [{floor, Sustained, service}]},
    Next = State#{clocks := Clocks#{Name := Clock}},
    case Next of
        #{describing := Left} when map_size(Left) =:= 0 -> started(Next);
        #{} -> Next
    end.

%% Every clock is described: each channel is built and each clock requested.
started(#{order := Order, clocks := Clocks, table := Table} = State) ->
    Keys = lists:usort([channel(maps:get(Name, Clocks)) || Name <- Order]),
    Channels = #{Key => built(Key, [Name || Name <- Order, channel(maps:get(Name, Clocks)) =:= Key],
                              Clocks, Table)
                 || Key <- Keys},
    lists:foldl(fun requested/2, State#{channels := Channels}, Order).

channel(#{description := #{channel := Key}}) -> Key.

built(Key, Names, Clocks, Table) ->
    Descriptions = [maps:get(description, maps:get(Name, Clocks)) || Name <- Names],
    Config = #{clocks => Names,
               deadline_ms => lists:max([Ms || #{deadline_ms := Ms} <- Descriptions]),
               gap_ms => lists:max([Ms || #{gap_ms := Ms} <- Descriptions])},
    case ets:lookup(Table, {pacing, Key}) of
        [{_, Pacing}] -> erx_cpufreq_core:rebuild(Config, Pacing);
        [] -> erx_cpufreq_core:new(Config)
    end.

%% The clock's request from its bounds, handed to its channel.
requested(Name, #{clocks := Clocks} = State) ->
    #{description := #{levels := Levels, chooser := Chooser} = Description,
      bounds := Bounds} = Clock = maps:get(Name, Clocks),
    Range = erx_cpufreq_core:resolve(Levels, [{Kind, Level} || {Kind, Level, _Holder} <- Bounds]),
    Next = State#{clocks := Clocks#{Name := Clock#{range := Range}}},
    step(channel(#{description => Description}), {request, Name, erx_cpufreq_core:request(Chooser, Range)}, Next).

%%% A channel's step and its effects.

step(Key, Event, State) ->
    Now = now_ms(),
    #{channels := Channels, table := Table} = State,
    {Channel, Ended, Set} = erx_cpufreq_core:step(Event, Now, maps:get(Key, Channels)),
    true = ets:insert(Table, {{pacing, Key}, erx_cpufreq_core:pacing(Channel)}),
    Stepped = sent(Set, Key, Now, ended(Ended, Key, Now, State#{channels := Channels#{Key := Channel}})),
    armed(Stepped).

ticked(#{channels := Channels} = State) ->
    Now = now_ms(),
    Due = [Key || Key := Channel <- Channels, erx_cpufreq_core:next_deadline(Channel) =< Now],
    armed(lists:foldl(fun(Key, Acc) -> step(Key, tick, Acc) end, State, Due)).

%% One timer, at the earliest time a channel owes a step; none while none does.
armed(#{channels := Channels, timer := Timer} = State) ->
    _ = Timer =:= none orelse erlang:cancel_timer(Timer),
    case [Deadline || _Key := Channel <- Channels,
                      Deadline <- [erx_cpufreq_core:next_deadline(Channel)], Deadline =/= infinity] of
        [] -> State#{timer := none};
        Deadlines -> State#{timer := erlang:start_timer(max(0, lists:min(Deadlines) - now_ms()), self(), tick)}
    end.

sent(none, _Key, _Now, State) ->
    State;
sent({set, Name, {Low, High}, Attempt}, Key, Now,
     #{driver := Driver, clocks := Clocks, flights := Flights} = State) ->
    #{handle := Handle, sets := Sets} = Clock = maps:get(Name, Clocks),
    Ref = Driver:set(Handle, Low, High),
    State#{clocks := Clocks#{Name := Clock#{sets := Sets + 1}},
           flights := Flights#{Key => {Ref, Attempt, Now}}}.

ended(none, _Key, _Now, State) ->
    State;
ended({Name, Request, Result}, Key, Now, #{clocks := Clocks, flights := Flights} = State) ->
    {Sent, Left} = case maps:take(Key, Flights) of
                       {{_Ref, _Attempt, At}, Rest} -> {At, Rest};
                       error -> {none, Flights}
                   end,
    Clock = outcome(Result, Request, Sent, Now, maps:get(Name, Clocks)),
    State#{clocks := Clocks#{Name := Clock}, flights := Left}.

%% What an attempt's end leaves on its clock, with the log line its row of "Log lines" gives.
outcome(Result, Request, Sent, Now, #{handle := #{name := Name}} = Clock)
  when Result =:= ok; element(1, Result) =:= ok ->
    #{description := #{transition_ms := Transition}, acked := Before, failures := Failures} = Clock,
    Acked = Clock#{acked := Request, failures := 0, set_duration := duration(Sent, Now)},
    acknowledged(Name, Request, Before, Failures),
    case Result of
        ok ->
            Acked#{settled := none, settles_at := Now + Transition, applied := unknown};
        {ok, Applied} ->
            Controls = controls(Applied),
            Controls =:= Request orelse
                ?LOG_WARNING("erx_cpufreq: ~ts: asked for ~ts, the platform set ~ts",
                             [Name, range_text(Request), range_text(Controls)]),
            Acked#{settled := Controls, settles_at := none, applied := Controls}
    end;
outcome(unsupported, _Request, _Sent, _Now, #{handle := #{name := Name}} = Clock) ->
    ?LOG_WARNING("erx_cpufreq: ~ts: the platform does not set this clock", [Name]),
    Clock#{applied := unsupported};
outcome(Failure, _Request, _Sent, _Now, #{handle := #{name := Name}, failures := Failures} = Clock) ->
    Failures =:= 0 andalso
        ?LOG_ERROR("erx_cpufreq: ~ts: set failed (~ts); trying again every ~B s",
                   [Name, failure_text(Failure), ?ERX_CPUFREQ_RETRY_MS div 1000]),
    Clock#{applied := Failure, failures := Failures + 1}.

acknowledged(Name, Request, _Before, Failures) when Failures > 0 ->
    ?LOG_NOTICE("erx_cpufreq: ~ts: ~ts after ~B failed sets", [Name, range_text(Request), Failures]);
acknowledged(_Name, Same, Same, 0) ->
    ok;
acknowledged(Name, Request, _Before, 0) ->
    ?LOG_NOTICE("erx_cpufreq: ~ts: ~ts", [Name, range_text(Request)]).

%% What the platform says it put in force: a level is the range of that level alone.
controls(Level) when is_integer(Level) -> {Level, Level};
controls({Low, High} = Range) when is_integer(Low), is_integer(High) -> Range.

duration(none, _Now) -> unknown;
duration(Sent, Now) -> {ok, (Now - Sent) * 1000000}.

range_text({Level, Level}) -> integer_to_binary(Level);
range_text({Low, High}) -> <<(integer_to_binary(Low))/binary, " to ", (integer_to_binary(High))/binary>>.

failure_text({timeout, _Ms}) -> <<"timeout">>;
failure_text({error, Reason}) when is_atom(Reason) -> atom_to_binary(Reason);
failure_text({error, _Reason}) -> <<"error">>.

%%% Readings.

checked(Name, #{driver := Driver, clocks := Clocks, channels := Channels} = State) ->
    case maps:get(Name, Clocks) of
        #{description := none} ->
            State;
        #{handle := Handle, description := #{chooser := Chooser} = Description} = Clock ->
            Key = channel(Clock),
            #{acked := Acked, settled := Settled, settles_at := SettlesAt} = Clock,
            Check = (erx_cpufreq_core:check(Name, now_ms(), maps:get(Key, Channels)))#{
                      request => Acked, settled => Settled, settles_at => SettlesAt, chooser => Chooser},
            Reading = Driver:read(Handle),
            case erx_cpufreq_core:verdict(Check, Reading) of
                nothing -> State;
                {settle, Controls} -> State#{clocks := Clocks#{Name := Clock#{settled := Controls, applied := Controls}}};
                send -> lost(Name, Reading, Settled, Description), step(Key, {again, Name}, State)
            end
    end.

lost(Name, #{delivered := Delivered}, {Level, _}, _Description) when is_integer(Delivered) ->
    ?LOG_WARNING("erx_cpufreq: ~ts: running at ~B, not the ~B set; setting it again", [Name, Delivered, Level]);
lost(_Name, _Reading, _Settled, _Description) ->
    ok.

%%% The record.

shown(#{handle := #{name := Name, cpus := Cpus} = Handle, description := Description,
        range := #{floor := Floor, cap := Cap, low := Low, high := High}} = Clock, Driver) ->
    #{levels := Levels, sustained := Sustained, chooser := Chooser} = Description,
    #{applied := Applied, set_duration := Duration, sets := Sets} = Clock,
    Reading = Driver:read(Handle),
    #{name => Name, cpus => Cpus, scale => element(1, Levels), levels => listed(Levels),
      sustained => Sustained, selects => Chooser, floor => Floor, cap => Cap, low => Low, high => High,
      applied => Applied, delivered => maps:get(delivered, Reading), frequency => maps:get(frequency, Reading),
      limited => maps:get(limited, Reading), available => maps:get(available, Reading),
      sets => Sets, set_duration => Duration}.

listed({list, Levels}) -> Levels;
listed({range, Lowest, Highest}) -> [Lowest, Highest].

-spec now_ms() -> time().
now_ms() -> erlang:monotonic_time(millisecond).
