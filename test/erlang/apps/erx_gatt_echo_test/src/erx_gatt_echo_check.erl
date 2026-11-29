%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_gatt_echo_check).
-moduledoc """
Test only: the handler of the exchange's test service, `gattcheck` (abi/gatt/gattcheck.txt;
docs/design-bluetooth.md, "On QEMU against Bumble", "The exchange check"), an
erx_gatt_service the echo's supervisor starts beside the echo.

* A write of `slow` is answered `ok` only after HOLD_MS, half the registry's
  `bt_handler_timeout_ms`, so its answer always comes before the registry's own and a
  second request the peer sends at once arrives while the first still waits on it,
  unless it takes longer than HOLD_MS to reach the link.
* A write of `indicated` indicates the value written back on `indicated` to the writer's
  link and is answered `ok` once the phone has confirmed the indication, or the
  Application Error NOT_CONFIRMED when the indication is refused or not confirmed, so the
  write's answer tells the peer whether its confirmation reached the handler.
""".

-behaviour(erx_gatt_service).

-include("generated/erx_abi.hrl").

-export([start_link/0]).
-export([init/2, handle_write/4, handle_event/2, handle_call/3, handle_info/2]).

-define(SERVICE, gattcheck).
-define(HOLD_MS, (?ERX_BT_HANDLER_TIMEOUT_MS div 2)).
-define(NOT_CONFIRMED, ?ERX_ATT_APPLICATION_ERROR_MIN).

-doc "Starts the handler of `gattcheck`, linked to the caller.".
-spec start_link() -> gen_server:start_ret().
start_link() ->
    erx_gatt_service:start_link({local, ?MODULE}, ?SERVICE, ?MODULE, []).

-doc false.
init([], _Table) ->
    {ok, #{}, none}.

-doc false.
handle_write(_Conn, slow, _Value, State) ->
    timer:sleep(?HOLD_MS),
    {ok, State};
handle_write(Conn, indicated, Value, State) ->
    case erx_gatt:indicate(Conn, ?SERVICE, indicated, Value) of
        ok -> {ok, State};
        {error, _} -> {{error, ?NOT_CONFIRMED}, State}
    end.

-doc false.
handle_event(_Event, State) ->
    {ok, State}.

-doc false.
handle_call(_Request, _From, State) ->
    {reply, {error, badarg}, State}.

-doc false.
handle_info(_Info, State) ->
    {ok, State}.
