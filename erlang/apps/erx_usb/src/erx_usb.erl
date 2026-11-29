%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_usb).
-moduledoc """
The USB domain's application, erx_usb, and its top supervisor, registered
under its module's name (docs/design-usb.md, "Who holds a controller", "The
process tree"), in two steps:

* the boot script starts the application, whose supervisor starts the
  domain's places, erx_usb_places_sup, with the input tree's mint as their
  last child, so that the mint names itself the `usb_input` service's mint
  before init's ready report (erx_fs_mint), and then the mint of `usb_ctl`,
  the domain's driver-control facet (erx_driver_ctl), likewise;
* the domain row's `-eval ok=erx_usb:start_controllers()`, which runs once
  init holds the ready answer's facets, `pci` among them, adds the bus group,
  erx_usb_bus_sup, of the controller the domain holds.

The domain holds its controller from its creation, the `usb` function record
of the unit `xhci` the manifest places on it, and nothing gives it another
while it lives, so start_controllers/0 reads the record once
(erx_device_record:find/2). The unit's name, `xhci`, is also the peripheral
the records are found under and the bus group's child id, so the units map
of `usb_ctl`, `#{xhci => {erx_usb, xhci}}`, names the group the domain starts
(docs/design-usb.md, "Restarting a controller"). A record the reader
refuses, or a second record, fails the eval, and so the domain's boot.

`usb_ctl`'s stop is this supervisor's terminate_child of the bus group, its
start restart_child, and its restart both; neither counts toward the
intensity, which counts only restarts after an end. The places, the
`usb_ctl` mint and the bus group are permanent and the intensity is 0, so
the end of any of them ends this supervisor and with it the permanent
application and the domain; the domain service's restart, which gives the
domain its units again and mints the services' grants anew, is the
recovery (docs/design-usb.md, "Failure handling"). A bus group restarts
within itself, paced by its controller's hold: one that ends past its own
intensity has met a defect rather than a device, and ends the domain with
the places.
""".
-behaviour(application).
-behaviour(supervisor).

-export([start/2, stop/1]).
-export([start_link/0, start_controllers/0, start_controllers/1]).
-export([init/1]).

-doc "The application's start, from the boot script: the supervisor and the places below it.".
-spec start(application:start_type(), term()) -> {ok, pid()}.
start(_Type, _Args) ->
    start_link().

-doc "The application's stop: nothing to undo beyond its supervisor.".
-spec stop(term()) -> ok.
stop(_State) ->
    ok.

%% The unit the domain holds: its manifest name, the peripheral its function record
%% names and its bus group's child id.
-define(UNIT, xhci).

-doc "Starts the supervisor, registered under its module's name, with the places and usb_ctl's mint below it.".
-spec start_link() -> {ok, pid()}.
start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

-doc """
Starts the bus group of the xHCI function record the domain holds, if it holds
one, for the domain row's `-eval`; any other answer than `ok` fails the eval
and so the domain's boot.
""".
-spec start_controllers() -> ok.
start_controllers() ->
    {ok, Specs} = erx_device_record:find(usb, ?UNIT),
    start_controllers([{erx_xhci, start_link, [Spec]} || Spec <- Specs]).

-doc """
Starts the bus group below the supervisor, as the child `xhci`, of the one
controller of Controllers, a `{Module, Function, Args}` start of its
controller process given the places, or nothing for none.
""".
-spec start_controllers([] | [{module(), atom(), [term()]}]) -> ok.
start_controllers([]) ->
    %% A domain given no xHCI function, such as a VL805 its PCIe report held back or
    %% never found, drives nothing; the line says so, since nothing else would.
    logger:notice("usb: no xhci function record; no controller started", []),
    ok;
start_controllers([Controller]) ->
    {places, Places, _, _} = lists:keyfind(places, 1, supervisor:which_children(?MODULE)),
    {ok, _} = supervisor:start_child(?MODULE, #{id => ?UNIT,
                                                start => {erx_usb_bus_sup, start_link, [Places, Controller]},
                                                restart => permanent,
                                                shutdown => infinity,
                                                type => supervisor}),
    ok.

-doc false.
init([]) ->
    Units = #{?UNIT => {?MODULE, ?UNIT}},
    {ok, {#{strategy => one_for_one, intensity => 0, period => 1},
          [#{id => places, start => {erx_usb_places_sup, start_link, []}, type => supervisor},
           #{id => usb_ctl, start => {erx_driver_ctl, start_mint, [usb_ctl, Units]}, restart => permanent,
             shutdown => brutal_kill, type => worker}]}}.
