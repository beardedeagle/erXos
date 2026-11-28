%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

%% A stand-in for erx_domain_lib and for the connection agent, erx_connections,
%% in erx_domain_tests: it logs every call to the queue start_log/0 starts,
%% which next_call/0 takes from in order, and a stop sends the service the end
%% the library's fault thread would. The agent refuses the side of a domain
%% named noside or nostop, as the lane driver refuses an open it cannot map;
%% noside's end comes only when the test sends it, and nostop's stop is
%% refused, so it never ends. It also
%% stands in for the export table (erx_dist:export/3). A started domain's init
%% reports ready to its domain pid at once, in its envelope from the domain,
%% naming an agent of the domain's node, unless the domain is named silent
%% or late, whose init never reports (a test sends late's report itself), or
%% slow, whose first start of the service's life never reports and every later
%% one does, or
%% overtaken, which ends at its start and whose report its side hands the
%% domain pid only at close_side, as the lane
%% driver's finish reads the lane to its end, or behind, which ends at its start
%% and whose report reaches the domain pid behind the service's domain_down, the
%% pid suspended from close_side until retire, which the service calls after it
%% sends domain_down, has sent the report. Principal 1 has a session template, which
%% the boot never starts and which makes one session at a time: another is refused
%% with elimit, as the library refuses a principal's domain past its quota, until
%% the session is retired. A session's teardown takes a while, as the library's
%% does: its end comes ?SESSION_TEARDOWN_MS after its stop. Every end goes to the service
%% process that made the call, so an end that trails a case never reaches a later case's service. A domain named lost has a side that has
%% ended by the time open_side answers, so its pid has no port to write a record
%% into. Retire, as the library's, releases the domain whatever connections to other
%% domains stand, but refuses with ebusy while its system connection stands, and a configured row has room for one domain until the retire of the
%% last, as a principal with room for one does; connect refuses with einval a domain named ending, as the library
%% does a domain whose end the service has not heard of yet, and each domain reads
%% rings of a size of its own. The service makes every call here in its own process,
%% so the process dictionary keeps each domain's pid and node and each connection.
-module(erx_domain_fake_lib).
-export([start_log/0, start_ns/0, stop_ns/0, next_call/0, kill_and_await/1]).
-export([register/0, configured/0, configured/3, templates/0, apps/0, devices/0, session/5, app_session/6, create/1, start/1, stop/2, retire/1, crash/1,
         connect/6, disconnect/1]).
-export([open_side/2, close_side/2, become_installer/0, grant/1, export/3]).
-export([agent/2, reader/1]).
%% The device service's calls the domain service makes (erx_devices).
-export([held_at_boot/1, domain_ended/2]).

-include("generated/erx_abi.hrl").

-define(SESSION_TEARDOWN_MS, 100).

start_log() ->
    Pid = spawn(fun() -> queue([], []) end),
    register(erx_domain_fake_log, Pid),
    Pid.

%% Starts the system domain's namespace over erx_ns_prim_stub, unlinked, as the service's
%% boot needs it: a booted service mounts /svc and its granted facets there
%% (erx_ns:mount_facets/1). stop_ns/0 ends it, so the next fixture starts a fresh one.
start_ns() ->
    ok = stop_ns(),
    {ok, Ns} = erx_ns:start_link(erx_ns_prim_stub),
    unlink(Ns),
    ok.

stop_ns() ->
    kill_and_await([Ns || Ns <- [whereis(erx_ns)], is_pid(Ns)]),
    persistent_term:erase(erx_ns),
    ok.

%% Kills each of Pids and returns once every one has ended. exit/2 only sends the
%% signal; a process's registered name is gone before its monitors get 'DOWN'. So a
%% fixture ends what it registered (the service, the call log) here, and the next
%% fixture can register the same names.
kill_and_await(Pids) ->
    Monitors = [monitor(process, Pid) || Pid <- Pids],
    _ = [exit(Pid, kill) || Pid <- Pids],
    _ = [receive {'DOWN', Monitor, process, _, _} -> ok end || Monitor <- Monitors],
    ok.

next_call() ->
    erx_domain_fake_log ! {next, self()},
    receive {call, Call} -> Call after 5000 -> timeout end.

queue(Calls, Waiting) ->
    case {Calls, Waiting} of
        {[Call | Rest], [Pid | More]} -> Pid ! {call, Call}, queue(Rest, More);
        _ -> receive {lib, Call} -> queue(Calls ++ [Call], Waiting); {next, Pid} -> queue(Calls, Waiting ++ [Pid]) end
    end.

log(Call) -> erx_domain_fake_log ! {lib, Call}, ok.

register() -> ok.
%% The boot's configured rows, and anything the persistent term {?MODULE, boot} sets
%% over them: erx_domain_mints_srv_tests' service and facet rows and restarts.
configured() ->
    {ok, maps:merge(#{host => <<"erxos">>, boot_timeout_s => 60,
                      domains => [#{row => 0, place => 1, name => <<"b">>, principal => 1, kind => service,
                                    restarts => 1, restart_period_s => 60, drives => []},
                                  #{row => 1, place => 0, name => <<"a">>, principal => 1, kind => service,
                                    restarts => 1, restart_period_s => 60, drives => []}]},
                    persistent_term:get({?MODULE, boot}, #{}))}.
%% Principal 1's template, or the templates the persistent term {?MODULE, templates} sets.
templates() -> {ok, persistent_term:get({?MODULE, templates}, [#{template => 0, principal => 1}])}.

%% No apps row, or the app entries the persistent term {?MODULE, apps} sets.
apps() -> {ok, persistent_term:get({?MODULE, apps}, none)}.
%% No device, or the device rows the persistent term {?MODULE, devices} sets, each with
%% its index, its configured row and its place, as erx_domain_lib:devices/0 answers them.
devices() -> {ok, persistent_term:get({?MODULE, devices}, [])}.

%% The device service's stand-in, for a fixture that names it: the rows held at boot
%% are the fixture's {Held, Fallback}, or its failed call's error; each call and each
%% forwarded end is logged.
held_at_boot(Rows) ->
    log({held_at_boot, Rows}),
    case persistent_term:get({?MODULE, held}) of
        {error, _} = Error -> Error;
        {Held, Fallback} -> {ok, Held, Fallback}
    end.

domain_ended(Id, Origin) -> log({domain_ended, Id, Origin}).
session(Id, Template, Name, Display, DomainPid) when is_pid(DomainPid), is_atom(Display) ->
    session_made(get(session), Id, Template, Name, Display, DomainPid).

session_made(undefined, Id, Template, Name, Display, DomainPid) ->
    put({domain, Id}, {DomainPid, Name}),
    put(session, Id),
    log({session, Id, Template, Name, Display}), {ok, created(Id, 4)};
session_made(_Live, _Id, Template, Name, _Display, DomainPid) ->
    log({refused, Template, Name, DomainPid}), {error, elimit}.
%% A session of an app's entry, as the library plans the app template under it with
%% the app's declared memory; any number may stand at once.
app_session(Id, Entry, Memory, Name, Display, DomainPid) when is_pid(DomainPid), is_atom(Display) ->
    put({domain, Id}, {DomainPid, Name}),
    log({app_session, Id, Entry, Memory, Name, Display}), {ok, created(Id, 4)}.
%% The persistent term {?MODULE, refuse_configured}, a count, has that many configures
%% refused with elimit, as the library refuses a principal's domain past its quota.
configured(Id, Row, DomainPid) when is_pid(DomainPid) ->
    {ok, #{domains := Rows}} = configured(),
    [Name] = [Name || #{row := R, name := Name} <- Rows, R =:= Row],
    Refusals = persistent_term:get({?MODULE, refuse_configured}, 0),
    case get({row, Row}) of
        undefined when Refusals > 0 ->
            persistent_term:put({?MODULE, refuse_configured}, Refusals - 1),
            log({configured, Id, Row, elimit}), {error, elimit};
        undefined ->
            put({domain, Id}, {DomainPid, Name}),
            put({row, Row}, Id),
            log({configured, Id, Row}), {ok, created(Id, 4)};
        _Held ->
            log({configured, Id, Row, elimit}), {error, elimit}
    end.
create(#{memory := 1, domain_pid := DomainPid}) -> log({refused, DomainPid}), {error, enomem};
create(#{id := Id, name := Name, domain_pid := DomainPid} = Spec) ->
    put({domain, Id}, {DomainPid, Name}),
    log({create, Spec}), {ok, created(Id, maps:get(connections, Spec, 4))}.
start(Id) ->
    case get({domain, Id}) of
        {_, Quiet} when Quiet =:= <<"silent">>; Quiet =:= <<"late">> -> ok;
        {DomainPid, <<"slow">> = Name} ->
            case put(slow_started, true) of
                undefined -> ok;
                true -> DomainPid ! {erx_origin, Id, {erx_ready, ready_report(Name, Id)}}
            end;
        {_, Ends} when Ends =:= <<"overtaken">>; Ends =:= <<"behind">> ->
            self() ! {domain_ended, Id, {halt, 0}, #{}};
        {DomainPid, Name} -> DomainPid ! {erx_origin, Id, {erx_ready, ready_report(Name, Id)}}
    end,
    log({start, Id}).
stop(Id, _Status) ->
    log({stop, Id}),
    End = {domain_ended, Id, {stopped, 0}, #{}},
    case {get({domain, Id}), get(session)} of
        {{_, <<"noside">>}, _} -> ok;
        {{_, <<"nostop">>}, _} -> {error, einval};
        {_, Id} -> _ = erlang:send_after(?SESSION_TEARDOWN_MS, self(), End), ok;
        _ -> self() ! End, ok
    end.
retire(Id) ->
    case get({system, Id * 10}) of
        undefined -> retired(Id);
        Id -> log({retire, Id, ebusy}), {error, ebusy}
    end.

%% As the library's retire once the system connection is gone.
retired(Id) ->
    case get({domain, Id}) of
        {DomainPid, <<"behind">> = Name} ->
            DomainPid ! report(Name, Id),
            true = erlang:resume_process(DomainPid);
        _ ->
            ok
    end,
    _ = [erase({row, Row}) || {{row, Row}, Held} <- get(), Held =:= Id],
    _ = [erase(session) || get(session) =:= Id],
    log({retire, Id}).
crash(Id) -> log({crash, Id}), {ok, <<"boom">>, <<"=erl_crash_dump">>, false}.
disconnect(Number) -> erase({connection, Number}), erase({system, Number}), log({disconnect, Number}).
%% Each party's values as the library's connect returns them, in its own table. A
%% pixel area is checked as the library checks it (docs/design-system.md, "The domain
%% library", erx_dom_connect): a whole number of pages, read by one of the two parties,
%% and no reader without an area; a connection with one is logged with its bytes and
%% reader, so a test sees who reads it, and each party's area slot is 9.
connect(A, B, AReads, BReads, Area, AreaReader) ->
    log(case Area of
            0 -> {connect, A, B, AReads, BReads};
            _ -> {connect, A, B, AReads, BReads, Area, AreaReader}
        end),
    Ending = [Id || Id <- [A, B], element(2, get({domain, Id})) =:= <<"ending">>],
    case area_valid(A, B, Area, AreaReader) of
        true when Ending =:= [] ->
            Number = A * 100 + B,
            put({connection, Number}, {A, B}),
            {ok, #{number => Number, a => #{side => 1, peer_side => 2, peer_bell => 3, label => 7,
                                            area => party_area(A, Area, AreaReader)},
                   b => #{side => 4, peer_side => 5, peer_bell => 6, label => 8,
                          area => party_area(B, Area, AreaReader)}}};
        _ ->
            {error, einval}
    end.

area_valid(_A, _B, 0, 0) -> true;
area_valid(A, B, Area, AreaReader) ->
    is_integer(Area) andalso Area > 0 andalso Area rem ?ERX_PAGE_SIZE =:= 0
        andalso (AreaReader =:= A orelse AreaReader =:= B).

party_area(_Id, 0, _AreaReader) -> none;
party_area(Id, Bytes, Id) -> {9, Bytes, read};
party_area(_Id, Bytes, _AreaReader) -> {9, Bytes, write}.

%% A created domain whose control table has Slots slots, one per connection, and whose
%% rings it reads have reader(Id) bytes of data; its system connection, Id * 10, stands
%% until its disconnect, and a retire before that is refused, as the library refuses it.
created(Id, Slots) -> put({system, Id * 10}, Id), #{id => Id, connection => Id * 10, ctl_slots => Slots, reader => reader(Id)}.

%% The data size of the rings domain Id reads, each domain's its own.
reader(Id) -> 1024 * Id.

open_side(Id, #{node := Node, connection := Connection}) ->
    log({open_side, Id, Node, Connection}),
    case Node of
        Refused when Refused =:= 'noside@erxos'; Refused =:= 'nostop@erxos' ->
            {error, enomem};
        'lost@erxos' ->
            Port = open_port({spawn_driver, "udp_inet"}, [binary]),
            true = port_close(Port),
            {ok, Port};
        _ ->
            {ok, open_port({spawn_driver, "udp_inet"}, [binary])}
    end.
close_side(Id, Reason) ->
    case get({domain, Id}) of
        {DomainPid, <<"overtaken">> = Name} ->
            DomainPid ! report(Name, Id);
        {DomainPid, <<"behind">>} ->
            true = erlang:suspend_process(DomainPid);
        _ ->
            ok
    end,
    log({close_side, Id, Reason}).
%% The agent's installation in the system domain's registry (erx_connections:grant/1),
%% written as the agent writes it, each facet with its service's interface number, which
%% the domain service must give it and in the shape that interface takes
%% (erx_facets:is_facet/2); no process of a host test waits on it.
grant(Facets) ->
    true = lists:all(fun({Interface, Facet}) -> erx_facets:is_interface(Interface) andalso erx_facets:is_facet(Interface, Facet) end,
                     maps:values(Facets)),
    erx_facets:install(Facets).
%% The service as the agent's installer: a host test's service is the only installer.
become_installer() -> ok.
export(Pid, Rights, Peer) when is_pid(Pid) -> log({export, Peer, Rights}).

%% Init's ready report from domain Id, in its envelope.
report(Name, Id) -> {erx_origin, Id, {erx_ready, #{connections => agent(Name, Id), inspect => agent(Name, Id)}}}.

%% A started domain's report: its agent, and the provides that the persistent term
%% {?MODULE, provides} makes for its name and id, if any.
ready_report(Name, Id) ->
    case persistent_term:get({?MODULE, provides}, #{}) of
        #{Name := Provides} -> #{connections => agent(Name, Id), inspect => agent(Name, Id), provides => Provides(Id)};
        #{} -> #{connections => agent(Name, Id), inspect => agent(Name, Id)}
    end.

%% A pid of domain Id's node, Name@erxos, as a frame from the domain carries one:
%% NEW_PID_EXT, its node a SMALL_ATOM_UTF8_EXT, its creation the domain's id.
agent(Name, Id) ->
    Node = <<Name/binary, "@erxos">>,
    binary_to_term(<<131, 88, 119, (byte_size(Node)), Node/binary, 1:32, 0:32, Id:32>>).
