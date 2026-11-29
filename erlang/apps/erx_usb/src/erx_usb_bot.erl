%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_usb_bot).
-moduledoc """
The mass-storage function (docs/design-usb.md, "The BOT engine", "The
SCSI subset", "Media and drives"): the process that drives one claimed
Bulk-Only interface, its logical units and their media. Its decisions are
the pure `erx_usb_bot_core`, the engine, and unit/2 below, each unit's
course from INQUIRY to a ready medium; this module is their effects:
transfers and pipe resets through `erx_usb_pipe`, the CBW and the data
phase of a write through `erx_blk_write`, the class requests on EP0, the
timers, and one block transport, `erx_blk_usb`, for each ready medium.

**Start.** The bus process starts one per claimed interface, with its
bulk-IN and bulk-OUT pipes in the claim's order and its run number, on a
device just enumerated: the first instance after the device's
configuration, every other after its port's reset (erx_usb_bus_core, "A
function's end"). Once told to go, it starts the engine, made for that
run, whose first request is Get Max LUN; then each unit the answer names
begins.

**A unit.** Its INQUIRY decides whether it is served: a connected
direct-access device (qualifier 0, type 0) is; another qualifier or type
is refused, as is a fixed unit whose READ CAPACITY names blocks of other
than 512 bytes, and an INQUIRY that fails leaves the unit unserved, as a
device that fails safe. Once every unit is refused the function ends
unusable (docs/design-usb.md, "An interface of another shape"). A
removable unit's block length is its medium's: a medium of other than
512-byte blocks is unserved, the unit polled with TEST UNIT READY alone until a poll
fails, as a medium taken out makes it fail, and then for its next medium.
A unit logs its first medium's ready and ended lines alone and counts the
rest, and logs its first medium of another block length alone and counts
those too ("A unit's medium lines"). A served unit is asked TEST UNIT
READY at once, then every usb_bot_poll_ms until it answers; then READ CAPACITY(10),
and (16) when (10) answers all ones, gives the capacity, served only in
512-byte blocks; then the readiness SYNCHRONIZE CACHE, the engine's
`ready` request under a fresh reference, makes the medium, and its
transport starts. A removable unit's medium is polled on, so a medium
taken out ends there. Any failure on the way leaves the unit to be polled
again. When the engine ends a medium, its transport is stopped and the
unit polls again for the next. A transport that ends on its own ends only
its medium: the function monitors each transport and hands its end to the
engine as the medium's end, so the unit's readiness sequence finds the
medium again under a fresh reference, and the function and its other
units run on.

**Requests.** A transport hands each block request to request/5 as its
call arrives, with that call's reply address and the acceptance its caller
stamped as it made the call (erx_blk), and goes on to its next call, so the
engine's deadlines count from the call however long it waited on the way. The engine
queues it, and the function answers the caller itself with the engine's
answer. The function's own requests are accepted as it makes them.

**End.** A rung of the recovery ladder that fails, or an operation that
needs recovery twice, ends the function with
`{shutdown, {reset_port, Rung, Reason}}`, logged with its rung, which
asks the bus for a port reset (docs/design-usb.md, "Recovery"); the bus
resets the device's port and starts the function again on a device that
comes back the same, within the function's restart bound
(erx_usb_bus_core, "A function's end"), as it does after any other end
of the function but an unusable one, a crash included. A Get
Max LUN answer above usb_bot_lun_max ends it unusable, as every unit
refused does. The device's
detach has the bus stop the function; a transfer answered `gone` before
that climbs the ladder as any failure does. Each transport monitors the
function, so it ends with the function.

**Breaks.** Before each class reset the function tells every serving
unit's window of a break (erx_blk_window:break/1), so a window holding a
write no flush has covered ends, and with it only its medium
(docs/design-usb.md, "Recovery").

**Recovery steps.** A pipe reset or class request is posted, not
awaited, and its answer is fed to the engine only under the reference of
the one step posted last; the engine bounds the wait itself, so the late
answer of a step it gave up on, or none at all from a controller that
ended, changes nothing.

**The block service.** A ready medium's block service is its transport
and the one window over the whole medium that the transport starts
(erx_blk_usb). A drive grant asked again for that window sends the
function `{erx_blk_drive, end_medium, {Lun, Ref}}`, and the function ends
the medium as a UNIT ATTENTION does: the transport and window stop, the
engine answers every request of the old reference `gone` unsent, and the
unit becomes ready again only through commands queued behind any already
issued (erx_blk_drive).

**Drives.** A medium that becomes ready takes the lowest free drive of
the domain's places (erx_usb_places_sup:occupy_drive/2), the function
its occupant, and its transport starts with that drive's grant alone, so
a medium reaches no other drive's grant. The drive is free again when the
medium's window ends, or when the function ends first
(erx_blk_drive:occupy/2). A medium that finds every drive taken, or none
at all, is not served: the engine ends its reference unused, and the unit
stays `{unserved, no_drive}`, logged as `no drive`, until its device is
attached again.

Everything the device sends reaches only the engine's decoders, which
bound what they take; the INQUIRY's text is kept as bytes in the
transport's `detail`, escaped wherever it is shown.
""".

-behaviour(gen_server).

-export([start_link/1, request/5]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, format_status/1]).

-include("generated/erx_abi.hrl").

-define(TRACE_STEPS, 24).

%% A unit's course: asked its INQUIRY; served by none; refused by its shape; waiting to
%% poll; polled; asked its capacity by READ CAPACITY(10) or (16); becoming ready;
%% serving a medium through its transport and window; or, removable, holding a medium of
%% another block length, polled until it goes. `poll` is the unit's one poll timer, which
%% arming replaces; `media` counts the media the unit has served and `other_media` the
%% media of another block length it has held; only the first of each kind is logged.
-type unit() :: inquiring
              | {unserved, term()}
              | {refused, shape()}
              | #{state := waiting | polling | capacity_10 | capacity_16 | readying | serving | other_length,
                  removable := boolean(), detail := map(), media := non_neg_integer(),
                  other_media := non_neg_integer(), poll => reference(),
                  capacity => pos_integer(), ref => reference(), flush => boolean(),
                  transport => {pid(), reference()}, window => pid()}.

%% A unit of a shape the function does not serve (docs/design-usb.md, "An interface of
%% another shape"), named as the unusable end gives it.
-type shape() :: {qualifier, 1..7} | {not_direct_access, 1..31} | {block_length, non_neg_integer()}.

-record(bot, {interface :: byte(),
              control :: erx_usb_pipe:pipe(),
              in :: erx_usb_pipe:pipe(),
              out :: erx_usb_pipe:pipe(),
              places :: pid(),
              engine :: erx_usb_bot_core:state(),
              units = #{} :: #{erx_usb_bot_core:lun() => unit()},
              tick = none :: none | reference(),
              %% The one recovery step the engine waits on, a pipe reset or a class request,
              %% by the reference its answer will carry; an answer under any other reference
              %% is a step the engine has given up on, and is dropped.
              step = none :: none | {reference(), reset_pipe | control},
              %% The engine's last ?TRACE_STEPS steps, newest first, each by kind alone (no
              %% sector's bytes): the time, the event and the actions it gave. Logged when
              %% recovery fails, so a board run shows which phase never finished.
              trace = [] :: [{integer(), term(), [term()]}]}).

-doc "Starts a function on Start, linked to the caller.".
-spec start_link(erx_usb_bus:start()) -> {ok, pid()} | {error, term()}.
start_link(Start) ->
    gen_server:start_link(?MODULE, Start, []).

-doc "Hands Request for the medium Ref, accepted at Accepted, to Function's engine, and returns at once; Function answers From with the engine's answer, by gen_server:reply/2.".
-spec request(pid(), gen_server:from(), erx_usb_bot_core:medium_ref(), erx_usb_bot_core:request(),
              integer()) -> ok.
request(Function, From, Ref, Request, Accepted) ->
    gen_server:cast(Function, {request, From, Ref, Request, Accepted}).

%% ---------------------------------------------------------------------------
%% gen_server callbacks
%% ---------------------------------------------------------------------------

-doc false.
init(#{function := #{interface := Interface, quirks := Quirks}, control := Control, pipes := [In, Out],
       places := Places, run := Run}) ->
    {ok, #bot{interface = Interface, control = Control, in = In, out = Out, places = Places,
              engine = erx_usb_bot_core:new(Quirks, Run)}}.

%% The function answers no call: a transport hands it requests by request/5.
-doc false.
handle_call(_Request, _From, B) ->
    {reply, {error, einval}, B}.

-doc false.
handle_cast({request, From, Ref, Request, Accepted}, B) ->
    run([{request, {call, From}, Ref, Request, Accepted}], B);
handle_cast(_Request, B) ->
    {noreply, B}.

%% The bus process's go: the engine starts here, never in init/1.
-doc false.
handle_info({erx_usb_bus, go}, B) ->
    run([start], B);
handle_info({usb, Pipe, Tag, Result}, B = #bot{in = In, out = Out}) when Pipe =:= In; Pipe =:= Out ->
    run([{transfer, Tag, Result}], B);
handle_info({Ref, Answer}, B = #bot{step = {Ref, Kind}}) ->
    run([{Kind, Answer}], B#bot{step = none});
handle_info({timeout, Tick, tick}, B = #bot{tick = Tick}) ->
    run([tick], B#bot{tick = none});
handle_info({timeout, Timer, {poll, Lun}}, B = #bot{units = Units}) ->
    case Units of
        #{Lun := #{poll := Timer}} -> poll(Lun, B);
        #{} -> {noreply, B}
    end;
%% A transport's end is its medium's; a transport already stopped was demonitored then.
handle_info({'DOWN', Monitor, process, _Transport, Reason}, B = #bot{units = Units}) ->
    %% A generator's pattern shadows Monitor rather than matching it, hence the filter.
    case [{Lun, Ref} || Lun := #{transport := {_Pid, Watch}, ref := Ref} <- Units, Watch =:= Monitor] of
        [{Lun, Ref}] ->
            %% The transport is gone: its medium's end is logged here, and the unit holds it no more.
            log_medium_ended(Lun, maps:get(Lun, Units), erx_report:reason_name(Reason)),
            run([{end_medium, Lun, Ref}], B#bot{units = Units#{Lun := maps:remove(transport, maps:get(Lun, Units))}});
        [] -> {noreply, B}
    end;
%% A drive grant asked again for the medium's window: the medium ends as a UNIT ATTENTION
%% ends it, here at once, so its transport and window end and the engine refuses every
%% request of the old reference; the unit's readiness sequence, behind any command
%% already issued, makes the next medium. A reference that is not the unit's current
%% medium ends nothing.
handle_info({erx_blk_drive, end_medium, {Lun, Ref}}, B = #bot{units = Units}) ->
    case Units of
        #{Lun := Unit = #{ref := Ref}} ->
            log_medium_ended(Lun, Unit, restart),
            Stopped = stop_transport(Unit, maps:remove(transport, Unit)),
            run([{end_medium, Lun, Ref}], B#bot{units = Units#{Lun := Stopped}});
        #{} -> {noreply, B}
    end;
handle_info(_Message, B) ->
    {noreply, B}.

%% A crash report shows the function's interface, its units' states and a message's kind;
%% never the engine's data, a unit's INQUIRY text or a message's bytes, which are a
%% medium's sectors or what the device sent. erx_report:status/2 hides the log and cuts
%% the reason to its leading atom (docs/design-log.md, "Reports carry no term").
-doc false.
format_status(Status) ->
    erx_report:status(Status, #{state => fun bot_facts/1, message => fun message_kind/1}).

bot_facts(#bot{interface = Interface, units = Units}) ->
    #{interface => Interface, units => maps:map(fun(_Lun, Unit) -> course(Unit) end, Units),
      media => #{Lun => Media || Lun := #{media := Media} <- Units},
      other_media => #{Lun => Others || Lun := #{other_media := Others} <- Units}};
bot_facts(_State) ->
    hidden.

course(#{state := State}) -> State;
course({unserved, Reason}) -> {unserved, erx_report:reason_name(Reason)};
course({refused, Why}) -> {refused, Why};
course(inquiring) -> inquiring;
course(_Unit) -> hidden.

message_kind({'$gen_cast', {request, _From, _Ref, Request, _Accepted}}) -> {request, erx_report:reason_name(Request)};
message_kind(Message) -> erx_report:reason_name(Message).

%% ---------------------------------------------------------------------------
%% The engine's events and actions
%% ---------------------------------------------------------------------------

%% Steps the engine through Events in order. An action that adds an event (a unit's next
%% request) adds it behind the rest, so every event is stepped once the actions before it
%% are done.
run([], B = #bot{engine = Engine}) ->
    {noreply, schedule(erx_usb_bot_core:deadline(Engine), B)};
run([Event | Events], B = #bot{engine = Engine, trace = Trace}) ->
    Now = monotonic_ms(),
    {Next, Actions} = erx_usb_bot_core:step(Event, Now, Engine),
    perform(Actions, Events, B#bot{engine = Next, trace = traced(Now, Event, Actions, Trace)}).

%% A tick that gives nothing is left out, so the trace holds the steps that did something.
traced(_Now, tick, [], Trace) ->
    Trace;
traced(Now, Event, Actions, Trace) ->
    lists:sublist([{Now, event_kind(Event), [action_kind(A) || A <- Actions]} | Trace], ?TRACE_STEPS).

%% Each step by kind: atoms, integers, tags and sizes alone, never a binary, a sector number
%% or what the device sent, as format_status/1 and erx_blk_usb's view hide them.
event_kind({request, _From, _Ref, Request, _Accepted}) -> {request, request_kind(Request)};
event_kind({transfer, Tag, {ok, Moved}}) when is_binary(Moved) -> {transfer, Tag, ok, byte_size(Moved)};
event_kind({transfer, Tag, {ok, Moved}}) when is_integer(Moved) -> {transfer, Tag, ok, Moved};
event_kind({transfer, Tag, {error, Reason}}) -> {transfer, Tag, error, erx_report:reason_name(Reason)};
event_kind({Kind, {ok, _}}) when Kind =:= reset_pipe; Kind =:= control -> {Kind, ok};
event_kind({Kind, ok}) when Kind =:= reset_pipe; Kind =:= control -> {Kind, ok};
event_kind({Kind, {error, Reason}}) when Kind =:= reset_pipe; Kind =:= control ->
    {Kind, error, erx_report:reason_name(Reason)};
event_kind(Event) -> erx_report:reason_name(Event).

request_kind({write, _Lun, _Sector, Data}) -> {write, byte_size(Data)};
request_kind({read, _Lun, _Sector, Count}) -> {read, Count};
request_kind(Request) -> erx_report:reason_name(Request).

action_kind({command, Tag, Command}) -> {command, Tag, request_kind(Command)};
action_kind({data_out, Tag, {write, _Lun, _Sector, Data}}) -> {data_out, Tag, byte_size(Data)};
action_kind({data_in, Tag, Length}) -> {data_in, Tag, Length};
action_kind({status, Tag}) -> {status, Tag};
action_kind({reset_pipe, Pipe}) -> {reset_pipe, Pipe};
action_kind({answer, _To, {error, {device, Reason}}}) -> {answer, error, erx_report:reason_name(Reason)};
action_kind({answer, _To, Reply}) -> {answer, erx_report:reason_name(Reply)};
action_kind(Action) -> erx_report:reason_name(Action).

perform([], Events, B) ->
    run(Events, B);
%% A stop is the last action of its step (erx_usb_bot_core); one followed by another
%% reaches act/2, which has no clause for it, and crashes the function. act/2 itself
%% answers {stop, Reason, B} when a unit's answer refuses the last unit, ending the
%% function with that step's other actions undone: no unit then serves a caller.
perform([{stop, Reason}], _Events, B = #bot{trace = Trace}) ->
    {stop, stop_reason(Reason, Trace), B};
perform([Action | Actions], Events, B) ->
    case act(Action, B) of
        {stop, Reason, Next} -> {stop, Reason, Next};
        {More, Next} -> perform(Actions, Events ++ More, Next)
    end.

stop_reason({max_lun, Max}, _Trace) -> erx_usb_bus_core:unusable({max_lun, Max});
stop_reason(Ladder = {reset_port, Rung, Reason}, Trace) ->
    logger:warning("erx_usb_bot: recovery failed at ~ts: ~ts; asking for a port reset",
                   [Rung, erx_report:reason_name(Reason)]),
    %% One record per step, oldest first, timed in ms from the oldest: a log record holds one line.
    case lists:reverse(Trace) of
        [] -> ok;
        Steps = [{Oldest, _, _} | _] ->
            [logger:warning("erx_usb_bot: step at ~b ms: ~0p -> ~0p", [At - Oldest, Event, Actions])
             || {At, Event, Actions} <- Steps]
    end,
    {shutdown, Ladder}.

act({command, Tag, Command}, B = #bot{out = Out}) ->
    ok = erx_blk_write:bot_command(Out, Tag, Command),
    {[], B};
act({data_out, Tag, Command}, B = #bot{out = Out}) ->
    ok = erx_blk_write:bot_data_out(Out, Tag, Command),
    {[], B};
act({data_in, Tag, Length}, B = #bot{in = In}) ->
    ok = erx_usb_pipe:bulk_in(In, Tag, Length),
    {[], B};
act({status, Tag}, B = #bot{in = In}) ->
    ok = erx_usb_pipe:bulk_in(In, Tag, ?ERX_USB_BOT_CSW_SIZE),
    {[], B};
act({reset_pipe, in}, B = #bot{in = In}) ->
    {[], B#bot{step = {erx_usb_pipe:post_reset_pipe(In), reset_pipe}}};
act({reset_pipe, out}, B = #bot{out = Out}) ->
    {[], B#bot{step = {erx_usb_pipe:post_reset_pipe(Out), reset_pipe}}};
act(class_reset, B = #bot{control = Control, interface = Interface, units = Units}) ->
    %% A class reset is a break of every unit's medium, told to each window before the
    %% reset, so before any answer it precedes (docs/design-usb.md, "Recovery").
    _ = [erx_blk_window:break(Window) || _Lun := #{window := Window} <- Units],
    Setup = erx_usb_setup:packet(?ERX_USB_REQUEST_TYPE_CLASS bor ?ERX_USB_RECIPIENT_INTERFACE,
                                 ?ERX_USB_BOT_REQUEST_RESET, 0, Interface, 0),
    {[], B#bot{step = {erx_usb_pipe:post_control(Control, Setup, none), control}}};
act(get_max_lun, B = #bot{control = Control, interface = Interface}) ->
    Setup = erx_usb_setup:packet(?ERX_USB_REQUEST_DIR_IN bor ?ERX_USB_REQUEST_TYPE_CLASS
                                 bor ?ERX_USB_RECIPIENT_INTERFACE, ?ERX_USB_BOT_REQUEST_GET_MAX_LUN, 0, Interface, 1),
    {[], B#bot{step = {erx_usb_pipe:post_control(Control, Setup, {in, 1}), control}}};
act({answer, {call, From}, Reply}, B) ->
    gen_server:reply(From, Reply),
    {[], B};
act({answer, {unit, Lun}, Reply}, B = #bot{units = Units}) ->
    case advance(Lun, unit(maps:get(Lun, Units), Reply), B) of
        {More, Next = #bot{units = #{Lun := {refused, Why}}}} -> refused(Why, More, Next);
        Advanced -> Advanced
    end;
act({units, Count}, B) ->
    Luns = lists:seq(0, Count - 1),
    {[own(Lun, none, {inquiry, Lun}) || Lun <- Luns],
     B#bot{units = maps:from_keys(Luns, inquiring)}};
act({medium_ended, Lun, Ref}, B = #bot{units = Units}) ->
    case maps:get(Lun, Units) of
        Unit = #{ref := Ref} ->
            is_map_key(transport, Unit) andalso log_medium_ended(Lun, Unit, device),
            advance(Lun, {ended(Unit), wait}, B);
        _Other -> {[], B}
    end.

%% ---------------------------------------------------------------------------
%% A unit's course
%% ---------------------------------------------------------------------------

%% A unit's next state on the Reply to its last request, and what it does next: ask the
%% engine, wait to poll, start its medium's transport, or nothing.
-spec unit(unit(), erx_usb_bot_core:reply()) ->
          {unit(), {ask, test_unit_ready | read_capacity_10 | read_capacity_16 | ready}
                   | {not_served, non_neg_integer()} | wait | serve | none}.
unit(inquiring, {ok, Inquiry = #{type := 0, qualifier := 0, removable := Removable}}) ->
    {#{state => polling, removable => Removable, detail => maps:with([vendor, product], Inquiry), media => 0,
       other_media => 0},
     {ask, test_unit_ready}};
unit(inquiring, {ok, #{qualifier := Qualifier}}) when Qualifier =/= 0 ->
    {{refused, {qualifier, Qualifier}}, none};
unit(inquiring, {ok, #{type := Type}}) ->
    {{refused, {not_direct_access, Type}}, none};
unit(inquiring, {error, Reason}) ->
    {{unserved, Reason}, none};
unit(Unit = #{state := polling}, ok) ->
    {Unit#{state := capacity_10}, {ask, read_capacity_10}};
unit(Unit = #{state := capacity_10}, {ok, #{last_block := 16#ffffffff}}) ->
    {Unit#{state := capacity_16}, {ask, read_capacity_16}};
unit(Unit = #{state := State}, {ok, #{last_block := Last, block_length := ?ERX_SCSI_BLOCK_LENGTH}})
  when State =:= capacity_10; State =:= capacity_16 ->
    {Unit#{state := readying, capacity => Last + 1, ref => make_ref()}, {ask, ready}};
%% A removable unit's block length is its medium's: another one leaves the medium
%% unserved, and the unit polls on (docs/design-usb.md, "An interface of another shape").
unit(Unit = #{state := State, removable := true, other_media := Others}, {ok, #{block_length := Length}})
  when State =:= capacity_10; State =:= capacity_16 ->
    {Unit#{state := other_length, other_media := Others + 1}, {not_served, Length}};
unit(#{state := State}, {ok, #{block_length := Length}}) when State =:= capacity_10; State =:= capacity_16 ->
    {{refused, {block_length, Length}}, none};
unit(Unit = #{state := readying}, {ok, #{flush := Flush}}) ->
    {Unit#{state := serving, flush => Flush}, serve};
unit(Unit = #{state := serving}, _PollAnswer) ->
    {Unit, wait};
unit(Unit = #{state := other_length}, ok) ->
    {Unit, wait};
unit(Unit = #{state := _OnTheWay}, _Failure) ->
    {ended(Unit), wait}.

%% A unit just refused by its shape: once every unit is, the function ends unusable with
%% this one's reason; until then it runs on for the others.
refused(Why, More, B = #bot{units = Units}) ->
    case lists:all(fun({refused, _}) -> true; (_) -> false end, maps:values(Units)) of
        true ->
            logger:notice("erx_usb_bot: interface ~b unusable: ~w", [B#bot.interface, Why]),
            {stop, erx_usb_bus_core:unusable(Why), B};
        false -> {More, B}
    end.

ended(Unit) ->
    maps:without([capacity, ref, flush, transport, window], Unit#{state := waiting}).

advance(Lun, {Unit, Next}, B = #bot{units = Units}) ->
    effect(Lun, Next, B#bot{units = Units#{Lun := stop_transport(maps:get(Lun, Units), Unit)}}).

%% A transport that served a medium the unit no longer holds is stopped.
stop_transport(#{transport := {Transport, Monitor}}, Unit) when not is_map_key(transport, Unit) ->
    demonitor(Monitor, [flush]),
    exit(Transport, shutdown),
    Unit;
stop_transport(_Old, Unit) ->
    Unit.

effect(_Lun, none, B) ->
    {[], B};
effect(Lun, wait, B = #bot{units = Units}) ->
    Unit = maps:get(Lun, Units),
    _ = maps:is_key(poll, Unit) andalso erlang:cancel_timer(maps:get(poll, Unit)),
    Timer = erlang:start_timer(?ERX_USB_BOT_POLL_MS, self(), {poll, Lun}),
    {[], B#bot{units = Units#{Lun := Unit#{poll => Timer}}}};
effect(Lun, {not_served, Length}, B = #bot{units = Units}) ->
    first_other_medium(maps:get(Lun, Units)) andalso
        logger:notice("erx_usb_bot: medium LUN ~b not served: blocks of ~b bytes", [Lun, Length]),
    effect(Lun, wait, B);
effect(Lun, {ask, ready}, B = #bot{units = Units}) ->
    #{Lun := #{ref := Ref}} = Units,
    {[own(Lun, none, {ready, Lun, Ref})], B};
effect(Lun, {ask, Command}, B) ->
    {[own(Lun, none, {Command, Lun})], B};
effect(Lun, serve, B = #bot{units = Units, places = Places}) ->
    Unit = #{ref := Ref} = maps:get(Lun, Units),
    case erx_usb_places_sup:occupy_drive(Places, self()) of
        {ok, Drive, Grant} ->
            serve(Lun, Unit, Drive, Grant, B);
        {error, no_drive} ->
            logger:notice("erx_usb_bot: medium LUN ~b ready: no drive", [Lun]),
            {[{end_medium, Lun, Ref}], B#bot{units = Units#{Lun := {unserved, no_drive}}}}
    end.

%% The medium's block service, started with the grant of the drive it took.
serve(Lun, Unit, Drive, Grant, B = #bot{units = Units}) ->
    #{ref := Ref, capacity := Capacity, flush := Flush, detail := Detail, removable := Removable, media := Media} = Unit,
    {ok, Transport, Window} = erx_blk_usb:start_monitor(#{function => self(), lun => Lun, ref => Ref,
                                                          capacity => Capacity, flush => Flush, detail => Detail,
                                                          drive => Grant}),
    Served = Unit#{transport => Transport, window => Window, media := Media + 1},
    Serving = B#bot{units = Units#{Lun := Served}},
    first_medium(Served) andalso
        logger:notice("erx_usb_bot: medium LUN ~b ready: ~b blocks of ~b bytes as disk~b",
                      [Lun, Capacity, ?ERX_SCSI_BLOCK_LENGTH, Drive]),
    case Removable of
        true -> effect(Lun, wait, Serving);
        false -> {[], Serving}
    end.

%% A served medium's end, logged where the function sees it: its transport's end (the
%% transport's reason) or the engine's (`device'), for the unit's first medium alone
%% (docs/design-usb.md, "A unit's medium lines"). The function's own end logs none.
%% Integers and atoms only: the unit's INQUIRY text is the device's and never reaches the log.
log_medium_ended(Lun, Unit, Reason) ->
    first_medium(Unit) andalso logger:notice("erx_usb_bot: medium LUN ~b ended: ~w", [Lun, Reason]).

%% Whether the medium a unit serves, or served last, is its first.
first_medium(#{media := Media}) -> Media =:= 1.

%% Whether the medium of another block length a unit holds is its first such.
first_other_medium(#{other_media := Others}) -> Others =:= 1.

%% A unit still without a medium is polled for one; a removable unit's medium is polled
%% under its reference, so the poll is answered gone, unsent, once the medium has ended;
%% a medium of another block length has no reference, so it is polled under none until
%% a poll fails.
poll(Lun, B = #bot{units = Units}) ->
    case maps:get(Lun, Units) of
        Unit = #{state := waiting} ->
            run([own(Lun, none, {test_unit_ready, Lun})],
                B#bot{units = Units#{Lun := Unit#{state := polling}}});
        #{state := other_length} ->
            run([own(Lun, none, {test_unit_ready, Lun})], B);
        #{state := serving, ref := Ref} ->
            run([own(Lun, Ref, {test_unit_ready, Lun})], B)
    end.

%% ---------------------------------------------------------------------------
%% Time
%% ---------------------------------------------------------------------------

monotonic_ms() -> erlang:monotonic_time(millisecond).

%% A request of the function's own, for its unit Lun, accepted as it is made.
own(Lun, Medium, Request) -> {request, {unit, Lun}, Medium, Request, monotonic_ms()}.

%% One tick timer, at the engine's next deadline.
schedule(Deadline, B = #bot{tick = Old}) ->
    _ = Old =/= none andalso erlang:cancel_timer(Old),
    case Deadline of
        infinity -> B#bot{tick = none};
        At -> B#bot{tick = erlang:start_timer(At, self(), tick, [{abs, true}])}
    end.
