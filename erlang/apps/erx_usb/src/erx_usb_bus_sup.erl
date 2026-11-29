%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_usb_bus_sup).
-moduledoc """
One controller's bus group (docs/design-usb.md, "The process tree"): the
controller process, the bus process, erx_usb_bus, and the function
supervisor, restarted together (`one_for_all`), since the three share the
controller's state: a controller reset ends every device, so the
controller's restart restarts the bus, which enumerates every port again,
and every function.

The function supervisor starts one child per function instance the bus
process asks for, each `temporary`: the bus process alone decides whether
an ended function starts again, after resetting its pipes, within its
restarts (erx_usb_bus_core). An instance is killed when stopped: what it
held lives in the controller and the places, which see it end.

The controller process is the group's driver and lives at least its hold,
`usb_controller_hold_ms` (erx_xhci), whatever ends it, this supervisor's stop
included: its shutdown is the hold and SHUTDOWN_MARGIN_MS more, so the stop
lets the controller's wait finish: a kill comes only after the hold, for a
controller still blocked in a call then. A sibling's
end therefore restarts the group no sooner than the controller's hold, and so
does an operator's `reset` through erx_usb's terminate_child and
restart_child. So a controller that fails at every
reset, a host controller error that comes back after each, restarts the
group at most once per hold, for as long as the domain runs. The group's
intensity is the most such starts that fit in `usb_bus_restart_window_ms`
(erx_driver_hold:starts_within/2), so holds alone never exhaust it; a group
that ends anyway has met a defect rather than a device, and, permanent
under erx_usb, ends the domain, whose restart is the fresh try
(docs/design-recovery.md, "Restarts are paced").
""".
-behaviour(supervisor).

-include("generated/erx_abi.hrl").

-export([start_link/2, start_function/2]).
-export([init/1]).

%% How much longer than the controller's hold its stop may take: the wait's end and
%% terminate/2's return.
-define(SHUTDOWN_MARGIN_MS, 1000).

-doc """
Starts the bus group, serving the domain's places Places, of the
controller process that Controller, a `{Module, Function, Args}` start,
starts linked; the bus process attaches
to it (erx_usb_bus_link).
""".
-spec start_link(pid(), {module(), atom(), [term()]}) -> {ok, pid()}.
start_link(Places, Controller) ->
    supervisor:start_link(?MODULE, {group, Places, Controller}).

-doc "Starts one function instance: its driver's start_link/1 with Args.".
-spec start_function(erx_usb_claim:driver(), erx_usb_bus:start()) -> {ok, pid()} | {error, term()}.
start_function(Driver, Args) ->
    Driver:start_link(Args).

-doc false.
init({group, Places, Controller}) ->
    Period = ?ERX_USB_BUS_RESTART_WINDOW_MS div 1000,
    Flags = #{strategy => one_for_all,
              intensity => erx_driver_hold:starts_within(Period, ?ERX_USB_CONTROLLER_HOLD_MS),
              period => Period},
    {ok, {Flags, [#{id => controller, start => Controller,
                    shutdown => ?ERX_USB_CONTROLLER_HOLD_MS + ?SHUTDOWN_MARGIN_MS},
                  #{id => bus, start => {erx_usb_bus, start_link, [self(), Places]}},
                  #{id => functions, start => {supervisor, start_link, [?MODULE, functions]},
                    type => supervisor}]}};
init(functions) ->
    {ok, {#{strategy => simple_one_for_one},
          [#{id => function, start => {?MODULE, start_function, []}, restart => temporary,
            shutdown => brutal_kill}]}}.
