%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_uart_sup).
-moduledoc """
The system domain's UARTs that the console does not drive, the host link's
and the line trees', and a line tree's virtio console
(docs/design-shared-devices.md, "Lines inside a domain";
docs/design-bluetooth.md, "The shared line 153", "The line on QEMU `virt`").

`erx_uart_sup` is `one_for_one` over **line groups**, one for each
interrupt line those UARTs use, so a line has one binder whichever services
drive it, and a failure on one line restarts nothing on another. A group is
a `rest_for_one` supervisor of, in order:

1. the line's owner, when the line is shared, which erx_irq_line:owners/1
   computes from the records of the group's UARTs;
2. the line's services, a `one_for_one` supervisor of the host link
   (erx_hostlink), when its UART is on the line, and the line tree of each
   line UART on it (erx_line), which starts its own driver, erx_pl011
   started fresh from the record.

A line tree's virtio console (record role `line`, peripheral
`virtio_mmio`, a given record whose line is an object, not a number) is a
group of its own with no owner, whose line tree starts erx_virtio_console.

So an owner's end restarts exactly the services on its line, a new owner
binds the line before any driver joins it, and one service's failure
restarts no other.

**Restarts are paced** (docs/design-recovery.md, "Restarts are paced"). Once
started, each service, the host link or a line tree, lives at least its
hold, `uart_service_hold_ms` (abi/formats/uart.txt), whatever ends it but
its supervisor's stop: a crash sooner waits out the rest in its
terminate/2 (hold/1). The services supervisor takes its intensity from the
holds, the starts every service can make within the restart window
(starts_within/1), so a service that fails at every start restarts once a
hold for ever and never ends the supervisor, the host link beside it or
anything above. A UART line's grant is read once, as the groups are made
(fresh/2): a grant that cannot be read, or that names no rate and flow,
leaves the line with no tree, the reason logged, beside a running host
link, and a tree's start reads nothing that could fail.

The UARTs are the root's device records of role
`hostlink` and `line` (erx_device_record): the root writes the host link's
when the boot asks for the host link and the line's for the device the line
grant's `device` names, a UART's physical record or a virtio console's given
one, at most one of each. A machine with neither starts no group.
""".
-behaviour(supervisor).

-export([start_link/0, groups/1, line_grants/1, fresh/2, hold/1]).
-export([init/1]).

-export_type([member/0]).

-include("generated/erx_abi.hrl").

%% The window every supervisor here counts restarts over, in seconds.
-define(PERIOD_S, ?ERX_UART_RESTART_WINDOW_S).

%% A device a group starts a service on: the host link's UART, or a line tree's
%% UART or virtio console.
-type member() :: {hostlink | line, erx_device_record:spec()}.

-doc "Starts the line groups of the root's host link and line records.".
-spec start_link() -> supervisor:startlink_ret().
start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, top).

-doc """
The line groups of Members, in the order their lines first appear, each its
line's number and its members, the host link's before the line trees'. A
physical record's line is its one interrupt line, whether it is marked shared
or direct, so two members on one line are always one group; a given record,
a virtio console's, is a group of its own, keyed by its path. Pure.
""".
-spec groups([member()]) -> [{non_neg_integer() | {device, binary()}, [member()]}].
groups(Members) ->
    [{Line, on(Line, hostlink, Members) ++ on(Line, line, Members)}
     || Line <- lists:uniq([line(Spec) || {_Role, Spec} <- Members])].

on(Line, Role, Members) ->
    [Member || {R, Spec} = Member <- Members, R =:= Role, line(Spec) =:= Line].

-doc false.
init(top) ->
    case members() of
        {ok, Members} ->
            {ok, {#{strategy => one_for_one, intensity => 3, period => ?PERIOD_S},
                  [group(Line, Group) || {Line, Group} <- groups(Members)]}};
        {error, Reason} ->
            {stop, Reason}
    end;
init({group, Members}) ->
    Owners = erx_irq_line:owners([{erx_pl011, [Spec || {_Role, #{peripheral := pl011} = Spec} <- Members]}]),
    {ok, {#{strategy => rest_for_one, intensity => 3, period => ?PERIOD_S},
          [owner(Spec, Index) || {Spec, Index} <- Owners] ++ [services(Members)]}};
init({services, Members}) ->
    {ok, {#{strategy => one_for_one, intensity => length(Members) * starts_within(?PERIOD_S),
            period => ?PERIOD_S},
          [service(Member) || Member <- Members]}}.

%% The most starts of one held service that a supervisor counting restarts over Period
%% seconds can see, as an intensity such starts never exceed (erx_net_driver:starts_within/1
%% derives the network links' the same way). OTP's supervisor keeps a restart while its
%% whole second is within Period of the latest one's, so the restarts it counts at once
%% span less than Period + 1 seconds; two starts of a service are a hold apart at the
%% least, so at most ceil((Period + 1) s / hold) of them fit, and the supervisor gives up
%% only at one more than its intensity.
starts_within(Period) ->
    ((Period + 1) * 1000 + ?ERX_UART_SERVICE_HOLD_MS - 1) div ?ERX_UART_SERVICE_HOLD_MS.

-doc """
Waits out the rest of the hold of a service started at Started, a time of
`erlang:monotonic_time()`: what erx_hostlink's and erx_line's terminate/2 do on
every end but their supervisor's stop, so each lives at least
`uart_service_hold_ms` once started. The rest is rounded up to the millisecond, so
a wait never ends short of the hold.
""".
-spec hold(integer()) -> ok.
hold(Started) ->
    Lived = erlang:convert_time_unit(erlang:monotonic_time() - Started, native, microsecond),
    receive after max((?ERX_UART_SERVICE_HOLD_MS * 1000 - Lived + 999) div 1000, 0) -> ok end.

%% The host link's record and the line's, a UART's or a virtio console's, each at most
%% one.
members() ->
    maybe
        {ok, Hostlink} ?= one(hostlink, pl011),
        {ok, Line} ?= one(line, pl011),
        {ok, Console} ?= one(line, virtio_mmio),
        {ok, [{hostlink, Spec} || Spec <- Hostlink] ++ [{line, Spec} || Spec <- fresh(Line) ++ Console]}
    end.

%% The UART line records with their grants, which only they need: a virtio console's
%% grant states nothing its driver takes.
fresh([]) ->
    [];
fresh(Lines) ->
    fresh(Lines, erx_domain_lib:configured()).

%% A line record as erx_pl011 starts it fresh: the device record with its grant's rate
%% and flow.
-type fresh_line() :: #{init := fresh, rate := term(), flow := term(), path := binary(),
                        index := non_neg_integer(), atom() => term()}.

-doc """
The UART line records Lines as erx_pl011 starts them fresh, each with the rate and the
flow of the grant Configured, what erx_domain_lib:configured/0 answers, holds for the
record's device row, the one row the root wrote the record for. A record whose grant
Configured does not hold, or every record when Configured is a refusal, is left out
with the reason logged: its line gets no tree, and the host link beside it runs. Pure
but for the log.
""".
-spec fresh([erx_device_record:spec()], {ok, map()} | {error, term()}) -> [fresh_line()].
fresh(Lines, Configured) ->
    [Fresh || #{path := Path, index := Index} = Spec <- Lines,
              Fresh <- case grant(Index, Configured) of
                           {ok, Rate, Flow} ->
                               [Spec#{init => fresh, rate => Rate, flow => Flow}];
                           {error, Reason} ->
                               logger:error("line ~ts has no tree: ~ts", [Path, Reason]),
                               []
                       end].

%% The rate and the flow of the line grant of the device row Index among Configured's,
%% or why there is none.
grant(Index, {ok, Configured}) ->
    case line_grants(Configured) of
        #{Index := #{rate := Rate, flow := <<"none">>}} when is_integer(Rate), Rate > 0 -> {ok, Rate, none};
        #{Index := #{rate := Rate, flow := <<"rts_cts">>}} when is_integer(Rate), Rate > 0 -> {ok, Rate, rts_cts};
        #{Index := _} -> {error, io_lib:format("the line grant of device ~b names no rate and flow", [Index])};
        #{} -> {error, io_lib:format("no line grant names device ~b", [Index])}
    end;
grant(_Index, {error, Reason}) ->
    {error, ["the system manifest's grants cannot be read: ", atom_to_list(erx_report:reason_name(Reason))]}.

-doc """
The grants of Configured, what erx_domain_lib:configured/0 reads of the
system manifest, of the system domain's service named line, by the device
row their device names: the manifest check names the line interface's service
line, the one name of its lookup, its serve call and its grantees' mount
(docs/design-system.md, property 8). Pure.
""".
-spec line_grants(#{grants := [{term(), atom(), non_neg_integer() | system, map()}], atom() => term()}) ->
          #{non_neg_integer() => map()}.
line_grants(#{grants := Grants}) ->
    #{Device => Grant || {_Grantee, line, system, #{device := Device} = Grant} <- Grants}.

one(Role, Peripheral) ->
    case erx_device_record:find(Role, Peripheral) of
        {ok, [_, _ | _]} -> {error, {Role, "more than one device record of role " ++ atom_to_list(Role)}};
        Found -> Found
    end.

%% A physical record's one interrupt line, the receive line erx_pl011 attaches; a given
%% record's line is an object of its own, so its group is its device's.
line(#{lines := [{shared, Line}]}) when is_integer(Line) -> Line;
line(#{lines := [Line]}) when is_integer(Line) -> Line;
line(#{peripheral := virtio_mmio, path := Path}) -> {device, Path}.

group(Line, Members) ->
    #{id => {line, Line},
      start => {supervisor, start_link, [?MODULE, {group, Members}]},
      restart => permanent,
      type => supervisor}.

services(Members) ->
    #{id => services,
      start => {supervisor, start_link, [?MODULE, {services, Members}]},
      restart => permanent,
      type => supervisor}.

owner(Spec, Index) ->
    #{id => owner,
      start => {erx_irq_line, start_owner, [Spec, Index]},
      restart => permanent,
      shutdown => 2000,
      type => worker,
      modules => [erx_irq_line]}.

service({hostlink, Spec}) ->
    #{id => hostlink,
      start => {erx_hostlink, start_link, [Spec]},
      restart => permanent,
      shutdown => 2000,
      type => worker,
      modules => [erx_hostlink]};
service({line, Spec}) ->
    #{id => {line_tree, maps:get(path, Spec)},
      start => {erx_line, start_link, [fun(Line, Flow) -> driver(Spec, Line, Flow) end, power(Spec)]},
      restart => permanent,
      shutdown => 2000,
      type => worker,
      modules => [erx_line]}.

%% The line's driver, by its record's peripheral: with the grant's flow, the record's, or
%% with flow none, holding the UART's RTS deasserted (docs/design-bluetooth.md, "A
%% reset"). A virtio port has no flow and its device no power line, so its driver starts
%% only with the grant's.
driver(#{peripheral := pl011} = Spec, Line, grant) -> erx_pl011:start_link(Spec, Line);
driver(#{peripheral := pl011} = Spec, Line, none) -> erx_pl011:start_link(Spec#{flow => none}, Line);
driver(#{peripheral := virtio_mmio} = Spec, Line, grant) -> erx_virtio_console:start_link(Spec, Line).

%% The power line of the line's device (docs/design-bluetooth.md, "The power line"): a
%% line's record carries the off and on times, in milliseconds, when the platform names a
%% power line for its device, and the device service makes its notifications for the
%% device's row, the record's index; a record without them, as QEMU virt's, names none.
%% Only a UART's record has a power line, since only its driver starts with flow none.
power(#{peripheral := pl011, power := {Off, On}, index := Device}) ->
    #{notify => fun(Phase) -> erx_devices:power(Device, Phase) end, off => Off, on => On};
power(#{}) ->
    none.
