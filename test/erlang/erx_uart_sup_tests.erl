%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

%% The line groups (docs/design-shared-devices.md, "Lines inside a domain";
%% docs/design-bluetooth.md, "The shared line 153"): one group for each interrupt line,
%% so one owner binds each line whichever services' UARTs are on it.
-module(erx_uart_sup_tests).

-include_lib("eunit/include/eunit.hrl").
-include("generated/erx_abi.hrl").

%% The services supervisor of the dynamic cases: erx_uart_sup's own flags and child specs,
%% with the starts the case gives in place of the hardware's.
-export([init/1, start_hostlink/0]).

-define(HOLD, ?ERX_UART_SERVICE_HOLD_MS).

uart(Path, Line) ->
    #{peripheral => pl011, path => Path, window => {physical, 16#9040000, 4096}, lines => [Line], clock => 24000000,
      index => 0}.

%% The Pi 4's line 153: the host link and the line tree share one group, whose one owner
%% starts first, then the line's services, the host link and the tree, neither of which
%% restarts the other.
one_owner_binds_a_shared_line_test() ->
    Hostlink = {hostlink, uart(<<"/soc/serial@7e201a00">>, {shared, 153})},
    Line = {line, uart(<<"/soc/serial@7e201000">>, {shared, 153})},
    ?assertEqual([{153, [Hostlink, Line]}], erx_uart_sup:groups([Line, Hostlink])),
    {ok, {#{strategy := rest_for_one}, Children}} = erx_uart_sup:init({group, [Hostlink, Line]}),
    ?assertEqual([owner, services], [Id || #{id := Id} <- Children]),
    #{start := {supervisor, start_link, [erx_uart_sup, Services]}} = lists:last(Children),
    {ok, {#{strategy := one_for_one}, Served}} = erx_uart_sup:init(Services),
    ?assertEqual([hostlink, {line_tree, <<"/soc/serial@7e201000">>}], [Id || #{id := Id} <- Served]).

%% QEMU virt: UARTs on lines of their own are groups of their own, with no owner.
uarts_on_two_lines_are_two_groups_test() ->
    Hostlink = {hostlink, uart(<<"/pl011@9040000">>, 40)},
    Line = {line, uart(<<"/pl011@9050000">>, 41)},
    ?assertEqual([{40, [Hostlink]}, {41, [Line]}], erx_uart_sup:groups([Hostlink, Line])),
    {ok, {_, Children}} = erx_uart_sup:init({group, [Hostlink]}),
    ?assertEqual([services], [Id || #{id := Id} <- Children]).

%% The line grants are those of the system domain's service named line, the name the
%% manifest check gives the line interface's service, and none of a configured domain's
%% service of that name or of another of the system domain's services.
line_grants_are_the_system_s_line_service_s_test() ->
    Grant = #{device => 3, rate => 115200, flow => <<"rts_cts">>},
    Configured = #{grants => [{1, line, system, Grant}, {1, line, 0, Grant#{device => 4}},
                              {1, uart, system, Grant#{device => 5}}]},
    ?assertEqual(#{3 => Grant}, erx_uart_sup:line_grants(Configured)).

%% QEMU virt's Bluetooth suite: a virtio console's line record, a given record whose
%% line is an object, is a group of its own with no owner, beside the host link's.
a_virtio_console_line_is_a_group_of_its_own_test() ->
    Hostlink = {hostlink, uart(<<"/pl011@9040000">>, 40)},
    Console = {line, #{peripheral => virtio_mmio, path => <<"/virtio_mmio@a000c00">>, index => 7,
                       window => {object, 1, 3072, 512}, lines => [{object, 2}], memory => {object, 3, 262144},
                       clock => 0}},
    ?assertEqual([{40, [Hostlink]}, {{device, <<"/virtio_mmio@a000c00">>}, [Console]}],
                 erx_uart_sup:groups([Hostlink, Console])),
    {ok, {_, Children}} = erx_uart_sup:init({group, [Console]}),
    ?assertEqual([services], [Id || #{id := Id} <- Children]),
    {ok, {_, Served}} = erx_uart_sup:init({services, [Console]}),
    ?assertEqual([{line_tree, <<"/virtio_mmio@a000c00">>}], [Id || #{id := Id} <- Served]).

%% --- Paced restarts (docs/design-recovery.md, "Restarts are paced") ----------------

%% A line tree that ends at once at every start: its line's grants end as its driver
%% starts, so the line stops. It lives its hold each time, so its starts are a hold apart,
%% and the services supervisor, whose intensity the holds bound, keeps it and the host link
%% beside it running past the restarts a fixed intensity of 3 allows.
a_line_tree_crash_loop_leaves_the_host_link_test_() ->
    {timeout, 30, fun line_tree_crash_loop/0}.

line_tree_crash_loop() ->
    process_flag(trap_exit, true),
    Test = self(),
    Hostlink = {hostlink, uart(<<"/pl011@9040000">>, 40)},
    Line = {line, uart(<<"/pl011@9050000">>, 40)},
    Ending = fun(L, _Flow) ->
                     Test ! {line_started, erlang:monotonic_time(millisecond)},
                     _ = spawn(fun() -> exit(maps:get(line, persistent_term:get({erx, serves})), kill) end),
                     {ok, spawn_link(fun() -> receive after infinity -> L end end)}
             end,
    Began = erlang:monotonic_time(millisecond),
    {ok, Sup} = services([Hostlink, Line], #{hostlink => {?MODULE, start_hostlink, []},
                                              line => {erx_line, start_link, [Ending, none]}}),
    Before = child(Sup, hostlink),
    receive after 5 * ?HOLD + ?HOLD div 2 -> ok end,
    ?assert(is_process_alive(Sup)),
    ?assertEqual(Before, child(Sup, hostlink)),
    Starts = starts([]),
    ?assert(length(Starts) >= 4),
    %% A line's hold begins when its init does, after Began, and the next line's init
    %% follows the hold's end, so the K-th start (from 0) is K holds after Began at the
    %% least. A start is reported later than its hold begins, by however long a loaded
    %% host takes to reach it, which only adds to that bound and so cannot break it. The
    %% starts are taken in time order, not in the order their messages arrived.
    ?assert(lists:all(fun({K, At}) -> At - Began >= K * ?HOLD end, lists:enumerate(0, lists:sort(Starts)))),
    stop(Sup),
    persistent_term:erase({erx, serves}).

%% A line whose grant names no device row of its record, or names no rate and flow, or
%% whose grants cannot be read, is left out with its reason logged, so its group starts
%% the host link alone; a line with its grant is started fresh with its rate and flow.
a_line_without_its_grant_is_left_out_test() ->
    Spec = uart(<<"/pl011@9050000">>, 40),
    Grant = fun(Device, Flow) -> {1, line, system, #{device => Device, rate => 115200, flow => Flow}} end,
    ?assertEqual([], erx_uart_sup:fresh([Spec], {ok, #{grants => [Grant(9, <<"none">>)]}})),
    ?assertEqual([], erx_uart_sup:fresh([Spec], {ok, #{grants => [Grant(0, <<"other">>)]}})),
    ?assertEqual([], erx_uart_sup:fresh([Spec], {error, unreadable})),
    ?assertEqual([Spec#{init => fresh, rate => 115200, flow => rts_cts}],
                 erx_uart_sup:fresh([Spec], {ok, #{grants => [Grant(0, <<"rts_cts">>)]}})),
    Hostlink = {hostlink, uart(<<"/pl011@9040000">>, 40)},
    ?assertEqual([{40, [Hostlink]}], erx_uart_sup:groups([Hostlink])).

%% The host link lives its hold even when it cannot run at all: on the host no build
%% record exists and no PL011 answers, so it ends, but no sooner than its hold, and its
%% start does not fail.
the_host_link_lives_its_hold_test_() ->
    {timeout, 10, fun() ->
                          process_flag(trap_exit, true),
                          Started = erlang:monotonic_time(millisecond),
                          {ok, Pid} = erx_hostlink:start_link(uart(<<"/pl011@9040000">>, 40)),
                          receive {'EXIT', Pid, _} -> ok after 5 * ?HOLD -> error(not_ended) end,
                          ?assert(erlang:monotonic_time(millisecond) - Started >= ?HOLD)
                  end}.

%% Runs erx_uart_sup's services supervisor over Members, each child started by the start
%% Starts gives for its role.
services(Members, Starts) ->
    {ok, {Flags, Children}} = erx_uart_sup:init({services, Members}),
    Started = [Child#{start := maps:get(Role, Starts)} || {{Role, _}, Child} <- lists:zip(Members, Children)],
    supervisor:start_link(?MODULE, {Flags, Started}).

init({Flags, Children}) ->
    {ok, {Flags, Children}}.

start_hostlink() ->
    {ok, spawn_link(fun() -> receive after infinity -> ok end end)}.

child(Sup, Id) ->
    hd([Pid || {I, Pid, _, _} <- supervisor:which_children(Sup), I =:= Id]).

starts(Acc) ->
    receive {line_started, At} -> starts([At | Acc]) after 0 -> lists:reverse(Acc) end.

stop(Sup) ->
    unlink(Sup),
    exit(Sup, shutdown),
    Ref = monitor(process, Sup),
    receive {'DOWN', Ref, process, Sup, _} -> ok end.
