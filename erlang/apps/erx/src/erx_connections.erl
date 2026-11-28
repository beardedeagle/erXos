%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

%% The connection agent, erx_dist's acceptor (docs/design-runtime.md, "Connections in
%% ERTS"), registered in its domain under its module's name. In a domain, it opens the
%% domain's system connection from the boot page, on the lane driver, and hands it to
%% net_kernel as an accepted connection; erx_dist's owner then brings the system domain's
%% entry up. The system domain has no system connection, so its agent opens nothing at
%% start: it opens the system domain's side of each domain's system connection when the
%% domain service asks, closes it at the domain's end, and tells the service when a side
%% ends by itself. A domain's agent also maps each connection the system domain introduces
%% it to, on the connection_up its domain pid writes, finishes and ends it on
%% connection_down, and tells the domain pid when one ends by itself (records/3); it hands
%% init the domain's facets, the domain service's answer to init's ready report, and, in
%% an app's session, answers erx_app with the app's record once it has come (app/0) and
%% erx_ns with the record it holds, never waiting (app_held/0). Each agent is its
%% domain's facet registry's one writer, the system domain's installing what the domain
%% service asks (grant/1), and answers each process of its runtime waiting for an
%% installation (erx_facets:changed/1) after every one. Each
%% agent counts the messages it drops (dropped/0). The agent and net_kernel live as long
%% as the runtime: the agent halts it on net_kernel's end other than an ordered stop, and
%% erx_dist:accept/1 on the agent's.
-module(erx_connections).
-moduledoc false.

-export([start/2, open_side/2, close_side/2, become_installer/0, grant/1, dropped/0, connection/1, area/1, app/0,
         app_held/0]).
%% A domain's agent past its system connection's hand-over, and the system domain's agent,
%% which start/2 runs and the host test (test/erlang/erx_connections_tests.erl) runs with
%% a stand-in opener.
-export([introduced/5, system_sides/2]).

%% The lane driver's port_control command that finishes the port (erx_lane_drv.c).
-define(CONTROL_FINISH, 2).
-define(U64_MAX, 16#ffffffffffffffff).
%% A capability's slot, as erx_area:map/4 decodes it.
-define(IS_SLOT(Slot), (is_integer(Slot) andalso Slot >= 0 andalso Slot =< ?U64_MAX)).

%% What erx_domain_lib:create/1 returned for a domain's system connection, with the
%% domain's node: the slots of the two sides and of the domain's bell, the connection's
%% number, which labels the system domain's bell, and the two lanes' data areas.
-type side_values() :: #{node := node(), connection := pos_integer(), side := non_neg_integer(),
                         peer_side := non_neg_integer(), bell := non_neg_integer(),
                         reader := pos_integer(), system_lane := pos_integer(),
                         ctl_slots := non_neg_integer(), domain_pid_number := non_neg_integer(),
                         domain_pid_serial := non_neg_integer(), atom() => term()}.

%% The acceptor, linked to net_kernel as OTP's carriers start theirs.
-spec start(pid(), {pos_integer(), node(), pid()} | none) -> pid().
start(Kernel, System) ->
    spawn_opt(fun() -> init(Kernel, System) end, [link, {priority, max}]).

%% In the system domain: opens the system side of domain Id's system connection and hands
%% it to net_kernel as an accepted connection to the domain's node, before the domain's
%% first thread runs, and answers once erx_dist's owner has brought the domain's entry up,
%% so the caller finds the connection to the domain's node there: erx_dist:export/3 to
%% the domain succeeds from the answer on. The caller is then sent {system_side_ended, Id,
%% Reason}, Reason the port's exit reason, if the side ends before close_side/2 closes
%% it. {error, noconnection} for a side that ends before its entry is up; {error, noproc}
%% where no agent runs, the runtime being no node; the lane driver's or net_kernel's
%% refusal otherwise, and badarg for a domain whose side is open or opening already, or
%% asked by any process but the agent's installer (become_installer/0), as grant/1 is.
-spec open_side(pos_integer(), side_values()) -> {ok, port()} | {error, term()}.
open_side(Id, Values) ->
    call({open_side, Id, Values}).

%% In the system domain: finishes the system side of domain Id's system connection, so
%% every whole frame the domain published is delivered, then ends it with Reason, which takes
%% the domain's entry down, and answers once the port has ended, so the connection's objects
%% may be destroyed then. ok for a domain whose side is not open; {error, badarg} asked
%% by any process but the agent's installer, as grant/1 is, so no slip ends a domain's
%% system connection, and with it the domain. Reason is not normal, which would end nothing.
-spec close_side(pos_integer(), term()) -> ok | {error, noproc | badarg}.
close_side(Id, Reason) when Reason =/= normal ->
    call({close_side, Id, Reason}).

%% In the system domain: installs Facets in the system domain's facet registry, as
%% erx_facets:install/1 does, answers every process waiting for an installation
%% (erx_facets:changed/1), and then answers ok, so the agent is the registry's one writer
%% in every domain and no installation goes unanswered (docs/design-system.md, "Waiting
%% for a grant"). The agent takes it only from its installer (become_installer/0);
%% {error, badarg} asked by any other process, and asked of a domain's agent, whose
%% installations come from the system domain over its connection.
-spec grant(#{atom() => {erx_facets:interface(), erx_facets:facet()}}) -> ok | {error, noproc | badarg}.
grant(Facets) when is_map(Facets) ->
    call({grant, Facets}).

%% In the system domain: makes the caller the agent's installer, the one process whose
%% grant/1 it takes, for the runtime's life. The domain service calls it as it starts,
%% and installs only the grants the manifest gives; it is never restarted, its end ending
%% the system domain, so the first claim is the only one. ok when no process is the
%% installer, or the caller is; {error, badarg} when another process is or was, and
%% asked of a domain's agent.
-spec become_installer() -> ok | {error, noproc | badarg}.
become_installer() ->
    call(become_installer).

%% How many messages this runtime's agent has dropped, each one it does not act on:
%% in a domain, a record that did not come from the system connection among them
%% (docs/design-domains.md, "Messages between the domain service and a runtime").
-spec dropped() -> non_neg_integer() | {error, noproc}.
dropped() ->
    call(dropped).

%% In a domain: the port of this domain's connection to domain Peer, which the system
%% domain introduced, once the peer's entry is up. The port lives exactly as long as the
%% connection, so a process that must end with it, such as a grant the network service
%% minted for Peer, monitors the port. {error, noconnection} while the agent holds no such
%% connection, or the agent's own refusal where it serves no introductions.
-spec connection(pos_integer()) -> {ok, port()} | {error, noconnection | noproc | badarg}.
connection(Peer) when is_integer(Peer), Peer > 0 ->
    call({connection, Peer}).

%% In a domain: the pixel area of this domain's connection to domain Peer, as
%% erx_area:open/1 answers it, from the connection's open until its end.
-spec area(pos_integer()) -> {ok, term(), pos_integer()} | {error, none | noproc | badarg}.
area(Peer) when is_integer(Peer), Peer > 0 ->
    call({area, Peer}).

%% In an app's session: the app's record (docs/design-packaging.md, "An app's session"),
%% which the domain service sends once the session's namespace is in place. The agent
%% keeps it and answers with it, at once if it holds it and else once it comes, so the
%% asker finds it whichever comes first. {error, badarg} in the system domain, whose
%% agent holds none.
-spec app() -> {ok, erx:app_record()} | {error, noproc | badarg}.
app() ->
    call(app).

%% The app's record if the agent holds it, else {error, enoent}: before it comes, in a
%% domain that is no app's session, and in the system domain. It never waits for the
%% record, so erx_ns's process, which mounts /app from it, is never held up by it.
-spec app_held() -> {ok, erx:app_record()} | {error, enoent}.
app_held() ->
    case call(app_held) of
        {ok, _} = Held -> Held;
        {error, _} -> {error, enoent}
    end.

call(Request) ->
    try gen:call(?MODULE, '$gen_call', Request, infinity) of
        {ok, Reply} -> Reply
    catch
        exit:noproc -> {error, noproc}
    end.

init(Kernel, System) ->
    process_flag(trap_exit, true),
    true = register(?MODULE, self()),
    serve(Kernel, System).

%% Any process handed this pid can reach it, and what arrives from another domain comes as
%% {erx_origin, D, Msg}, D the sending domain's id, since the runtime wraps every message
%% from another domain so (docs/design-runtime.md, "The edits outside sys/erxos"): the
%% only such messages either loop acts on are a
%% domain's records, facets answer, installations and app's record from the system
%% domain, so no peer steers it. Both
%% loops act on net_kernel's end, which the agent's link brings as 'EXIT'
%% (kernel_ended/1), answer dropped/0 with the count of what they dropped, and answer any
%% other call badarg.
serve(Kernel, none) ->
    system_sides(Kernel, fun lane_open/1);
serve(Kernel, {PeerId, PeerNode, DomainPid}) ->
    try
        Port = open_port({spawn_driver, "erx_lane system"}, [binary]),
        case hand_over(Kernel, #{port => Port, node => PeerNode, id => PeerId, system => true}) of
            ok -> ok;
            {error, Refusal} -> erx_dist:unavailable(system_connection, Refusal)
        end
    catch
        %% net_kernel's shutdown during the hand-over (kernel_ended/1) ends the agent
        %% quietly, as it does after the hand-over.
        exit:shutdown -> exit(shutdown);
        Class:Reason -> erx_dist:unavailable(system_connection, {Class, Reason})
    end,
    introduced(Kernel, PeerId, DomainPid, fun lane_open/1, fun erx_area:map/4).

%% A domain's agent serving the records of the system domain SystemId's domain pid
%% DomainPid (records/3), with net_kernel Kernel taking each introduced connection's
%% port, which Open opens from its open command. The domain pid is also where the
%% domain's mints reply (erx_facet:minted/2), so the agent names it in the persistent
%% term {erx, domain_pid} before it serves anything.
-spec introduced(pid(), pos_integer(), pid(), fun((string()) -> port()),
                 fun((non_neg_integer(), pos_integer(), write | read, reference()) -> {ok, term()} | {error, term()})) ->
          no_return().
introduced(Kernel, SystemId, DomainPid, Open, MapArea) ->
    persistent_term:put({erx, domain_pid}, DomainPid),
    records(#{kernel => Kernel, system => SystemId, domain_pid => DomainPid, open => Open, map_area => MapArea,
              app => {waiting, []}, waiters => #{}}, #{}, 0).

%% An introduced connection's port, on the lane driver.
lane_open(Command) ->
    open_port({spawn_driver, Command}, [binary]).

%% The system domain's agent, with net_kernel Kernel taking each side's port, which Open
%% opens from its open command.
-spec system_sides(pid(), fun((string()) -> port())) -> no_return().
system_sides(Kernel, Open) ->
    sides(#{kernel => Kernel, open => Open, waiters => #{}, installer => none}, #{}, 0).

%% The installer claimed by Caller: taken when none is, kept when Caller is it, and
%% refused when another process is or was.
claim(Caller, #{installer := none} = Env) -> {ok, Env#{installer := Caller}};
claim(Caller, #{installer := Caller} = Env) -> {ok, Env};
claim(_Caller, #{} = Env) -> {{error, badarg}, Env}.

%% The system domain's agent: the domain service's calls, with each side by domain id
%% as {Port, Monitor, Phase}: its port, the monitor on it, and {opening, From}, the
%% open_side call still to answer, until erx_dist's owner says the side's entry is up,
%% then {open, Service}, the process that made the call, the domain service. The answer
%% waits for the entry, so the export to the domain that follows it finds the connection
%% (open_side/2); a side that ends before then answers noconnection and was never open.
%% No close comes while a side is opening, since the installer, the one caller of the
%% service's three calls (below), waits in open_side then.
%% A side's port ends with its owner (erx_dist), each linked to the other, so its monitor
%% fires on every end of either: the agent then tells the service, which stops the domain
%% (docs/design-system.md, "A lost system connection ends the domain"). A side the
%% service closes is no longer monitored, so its ordered end tells no one. The owner's
%% word for a side no longer opening, one closed or ended first, is ignored, and anything
%% else dropped and counted in Dropped, a call whose From is no pair among them. The
%% service's installations in the system domain's registry (grant/1) and the waits for
%% them (asked/3) are served as in records/3. Env's installer is none or the pid of the
%% process that made itself the installer (become_installer/0), and any other caller of
%% the service's three calls is answered badarg, as for any call the agent does not take,
%% so no slip of another process installs a facet whose rights the manifest did not give
%% or ends a domain's system connection, and a slip's claim before the domain service's
%% ends the service's start. The caller's pid is what its
%% call says it is: a message forged with the installer's pid installs, as a direct write
%% of the registry would, and neither is a slip.
sides(#{kernel := Kernel, open := Open, installer := Installer} = Env, Sides, Dropped) ->
    receive
        %% A caller that is no pid, none among them, is never the installer.
        {'$gen_call', {Installer, _} = From, {open_side, Id, Values}}
          when is_pid(Installer), not is_map_key(Id, Sides) ->
            case open(Kernel, Open, Id, Values) of
                {ok, Port} ->
                    Monitor = erlang:monitor(port, Port, [{tag, {side_ended, Id}}]),
                    sides(Env, Sides#{Id => {Port, Monitor, {opening, From}}}, Dropped);
                {error, _} = Refused ->
                    gen:reply(From, Refused),
                    sides(Env, Sides, Dropped)
            end;
        {erx_connection_inserted, Id, Port} ->
            case Sides of
                #{Id := {Port, Monitor, {opening, {Service, _} = From}}} ->
                    gen:reply(From, {ok, Port}),
                    sides(Env, Sides#{Id := {Port, Monitor, {open, Service}}}, Dropped);
                #{} ->
                    sides(Env, Sides, Dropped)
            end;
        %% The side is open: the installer, the one caller, waits in open_side while it opens.
        {'$gen_call', {Installer, _} = From, {close_side, Id, Reason}} when is_pid(Installer) ->
            case maps:take(Id, Sides) of
                {{Port, Monitor, _Open}, Rest} ->
                    erlang:demonitor(Monitor, [flush]),
                    finish(Port, Reason),
                    gen:reply(From, ok),
                    sides(Env, Rest, Dropped);
                error ->
                    gen:reply(From, ok),
                    sides(Env, Sides, Dropped)
            end;
        {'$gen_call', {Installer, _} = From, {grant, Facets}} when is_pid(Installer), is_map(Facets) ->
            Next = write(Facets, Env),
            gen:reply(From, ok),
            sides(Next, Sides, Dropped);
        {'$gen_call', {Caller, _} = From, become_installer} when is_pid(Caller) ->
            {Reply, Next} = claim(Caller, Env),
            gen:reply(From, Reply),
            sides(Next, Sides, Dropped);
        {'$gen_call', {Pid, _} = From, {changed, Seen}} when is_pid(Pid), is_integer(Seen), Seen >= 0 ->
            sides(asked(From, Seen, Env), Sides, Dropped);
        {waiter_ended, Monitor, process, Pid, _Reason} ->
            sides(waiter_ended(Monitor, Pid, Env), Sides, Dropped);
        {'$gen_call', {_, _} = From, dropped} ->
            gen:reply(From, Dropped),
            sides(Env, Sides, Dropped);
        {'$gen_call', {_, _} = From, _Request} ->
            gen:reply(From, {error, badarg}),
            sides(Env, Sides, Dropped);
        {{side_ended, Id}, Monitor, port, Port, Reason} ->
            case maps:take(Id, Sides) of
                {{Port, Monitor, {open, Service}}, Rest} ->
                    Service ! {system_side_ended, Id, Reason},
                    sides(Env, Rest, Dropped);
                {{Port, Monitor, {opening, _} = Phase}, Rest} ->
                    answer_unopened(Phase),
                    sides(Env, Rest, Dropped);
                _ ->
                    sides(Env, Sides, Dropped)
            end;
        {'EXIT', Kernel, Reason} ->
            kernel_ended(Reason);
        _ ->
            sides(Env, Sides, Dropped + 1)
    end.

%% A side that ends, or is closed, while opening answers its open_side noconnection; an
%% open side's call was answered already.
answer_unopened({opening, From}) -> gen:reply(From, {error, noconnection}).

%% The port's open command, "erx_lane table" and its words, names the system domain's own
%% side first, the one it writes and whose control table it ends in, then the domain's, the
%% domain's bell, the label, the data areas of the lanes it writes and reads, the peer, the
%% domain, by id, the number and serial of the domain pid, the one process whose control
%% records the port writes, the table's slots, and the domain's node (erx_lane_drv.c,
%% lane_open_parse).
%% The library names the sides and the bell from the domain's view: side and bell are the
%% domain's, peer_side the system domain's; reader is the lane the system domain writes,
%% system_lane the one it reads. A port that net_kernel did not take is ended before the
%% answer, so no refused open leaves a port mapping the connection's objects.
open(Kernel, Open, Id, #{node := Node, connection := Label, side := DomainSide, peer_side := OwnSide,
                   bell := Bell, reader := Reader, system_lane := SystemLane, ctl_slots := CtlSlots,
                   domain_pid_number := PidNumber, domain_pid_serial := PidSerial})
  when is_atom(Node), is_integer(Label), is_integer(DomainSide), is_integer(OwnSide),
       is_integer(Bell), is_integer(Reader), is_integer(SystemLane), is_integer(CtlSlots),
       is_integer(PidNumber), is_integer(PidSerial) ->
    Words = [integer_to_list(Word) || Word <- [OwnSide, DomainSide, Bell, Label, Reader, SystemLane, Id,
                                               PidNumber, PidSerial, CtlSlots]],
    Command = lists:join($\s, ["erx_lane", "table" | Words] ++ [atom_to_list(Node)]),
    try Open(lists:flatten(Command)) of
        Port -> accepted(Kernel, Port, #{port => Port, node => Node, id => Id, system => false})
    catch
        error:Reason -> {error, Reason}
    end;
open(_Kernel, _Open, _Id, _Values) ->
    {error, badarg}.

%% The port is linked to the agent until hand_over gives it to its owner, so a refused one
%% is unlinked first, or its end would leave an 'EXIT' in the agent's queue.
accepted(Kernel, Port, Connection) ->
    try hand_over(Kernel, Connection) of
        ok ->
            {ok, Port};
        {error, _} = Refused ->
            refuse(Port),
            Refused
    catch
        error:Reason ->
            refuse(Port),
            {error, Reason}
    end.

refuse(Port) ->
    unlink(Port),
    close(Port, refused).

%% The finish (erx_lane_drv.c, port_control 2): the port takes every whole record the peer
%% published before the write position it reads once, through the funnel as always, and says
%% erx_lane_finished; then the port is ended with Reason, behind everything the peer
%% published. A port that ends by itself first, on a malformed record, has ended as such a
%% port always does, and one already gone has nothing to finish.
finish(Port, Reason) ->
    Ref = erlang:monitor(port, Port),
    case finished(Port, Ref) of
        ended ->
            ok;
        Live when Live =:= finished; Live =:= refused ->
            erlang:demonitor(Ref, [flush]),
            close(Port, Reason)
    end.

%% How the finish went: finished, once the port took every record before its position;
%% ended, once the port ended during it; refused, for a port gone before it was asked or
%% finished already, which close/2 ends if it lives and finds gone otherwise, so the agent
%% never waits on a port that will not end.
finished(Port, Ref) ->
    try erlang:port_control(Port, ?CONTROL_FINISH, []) of
        _ ->
            receive
                {Port, erx_lane_finished} -> finished;
                {'DOWN', Ref, port, Port, _} -> ended
            end
    catch
        error:badarg -> refused
    end.

%% The port's end, awaited: once this returns no driver callback runs on the port. The
%% driver's stop, which unmaps the sides, may still be running on another scheduler when
%% the monitor fires, so every answer sent after it, close_side's and records/3's
%% connection_unmapped and connection_lost, may precede the unmap (TODO.md).
close(Port, Reason) ->
    Ref = erlang:monitor(port, Port),
    exit(Port, Reason),
    receive {'DOWN', Ref, port, Port, _} -> ok end.

%% net_kernel's accept protocol, as inet_tcp_dist's acceptor follows it: net_kernel names
%% the connection's owner, which then owns the port and is told so. net_kernel's end
%% while the agent waits is acted on here, as in the agent's loops.
hand_over(Kernel, #{port := Port} = Connection) ->
    Kernel ! {accept, self(), Connection, erx, erx},
    receive
        {Kernel, controller, Owner} ->
            true = erlang:port_connect(Port, Owner),
            unlink(Port),
            Owner ! {self(), controller},
            ok;
        {Kernel, unsupported_protocol} ->
            {error, unsupported_protocol};
        {'EXIT', Kernel, Reason} ->
            kernel_ended(Reason)
    end.

%% A domain's agent, once its system connection is up. It acts on
%% * the connection-control records the system domain's domain pid writes into the
%%   control table, only as they arrive in the envelope of the system connection,
%%   {erx_origin, SystemId, Record}, so a peer handed the agent's pid can reach it but
%%   not steer it;
%% * in the same envelope, the domain service's answer to init's ready report, the
%%   domain's facets by name, which the agent hands init (edit 65), with the names and
%%   interfaces of the facets of configured domains the manifest grants it, which the agent keeps for
%%   erx:granted/0 (docs/design-system.md, "Facets a configured domain serves"), and each later
%%   installation of a facet a configured domain minted for this one (minted_install/4);
%% * a request of its own runtime's to hear of the next installation, after either of
%%   those installations, and the asker's end (asked/3);
%% * erx_dist's word that an introduced connection's entry is up;
%% * each introduced port's end, and net_kernel's end;
%% * a pixel area's unmap, and erx_area:open/1's question for a peer's area;
%% * in an app's session, the app's record, from the system connection once, and
%%   erx_app's question for it (app/0).
%% What else arrives is dropped and counted in Dropped, so its queue stays empty
%% (docs/design-domains.md, "Messages between the domain service and a runtime"). Held is
%% each introduced connection by the peer's domain id, as {Phase, Port, Monitor, Area}:
%% mapping from the port's open until erx_dist's owner says the peer's entry is up, then
%% up; Monitor watches the port, so a port that ends by itself is answered; Area is the
%% connection's pixel area (map_area/2). Once the agent holds no port for the peer, a
%% connection whose area is still mapped stays as {letting_go, Tag, Answer} until its
%% area is unmapped (let_go/5). The system domain sends one record about a peer at a
%% time, each once the last is answered, so a connection_up names a peer the agent holds
%% nothing for; one that does not is the system domain's fault and is dropped, its
%% capabilities left in their slots.
%% Env is what the agent works with, as introduced/5 gives it, with, as app,
%% {waiting, Askers} until the app's record comes and {record, App} from then on
%% (app/0); the system domain sends the record once, so a second is dropped.
records(#{kernel := Kernel, system := SystemId} = Env, Held, Dropped) ->
    receive
        {erx_origin, SystemId,
         {erx_connection_up, Peer, PeerNode, Side, PeerSide, PeerBell, Label, OutSize, InSize, Area}}
          when is_integer(Peer), is_atom(PeerNode), not is_map_key(Peer, Held) ->
            Values = [Side, PeerSide, PeerBell, Label, OutSize, InSize],
            records(Env, connection_up(Env, Peer, PeerNode, Values, Area, Held), Dropped);
        {erx_origin, SystemId, {erx_connection_down, Peer, Reason}} when is_integer(Peer) ->
            records(Env, connection_down(Env, Peer, Reason, Held), Dropped);
        {erx_origin, SystemId, {erx_facets, Facets, Granted}} when is_map(Facets) ->
            %% Each facet comes with its service's interface number, which the system
            %% domain takes from the manifest (erx_facets:program_table/1).
            Valid = #{Name => {Interface, Facet} || Name := {Interface, Facet} <- Facets,
                                                    is_atom(Name), erx_facets:is_interface(Interface),
                                                    erx_facets:is_facet(Interface, Facet)},
            %% One installation, an empty one included: the granted names first, which
            %% erx:granted/0,1 read, then the facets, whose installation raises the
            %% generation, so a waiter that finds it past the one it read finds the names
            %% in place. Both are kept before init hears of the facets, so the
            %% applications init then starts find them.
            persistent_term:put({erx, granted}, lists:usort(grants(Granted))),
            Next = write(Valid, Env),
            init ! {erx_facets, Valid},
            records(Next, Held, Dropped);
        {erx_origin, SystemId, {erx_app, App}} when is_map(App), element(1, map_get(app, Env)) =:= waiting ->
            records(app_came(App, Env), Held, Dropped);
        {erx_origin, SystemId, {erx_facets_install, Tag, Name, Interface, Facet}} when is_integer(Tag) ->
            case erx_facets:is_name(Name) andalso erx_facets:is_interface(Interface)
                andalso erx_facets:is_facet(Interface, Facet) of
                true ->
                    records(minted_install(Env, Tag, Name, {Interface, Facet}), Held, Dropped);
                false ->
                    records(Env, Held, Dropped + 1)
            end;
        {erx_connection_inserted, Peer, Port} ->
            records(Env, inserted(Env, Peer, Port, Held), Dropped);
        {{connection_ended, Peer}, Monitor, port, Port, Reason} ->
            records(Env, ended_itself(Env, Peer, Monitor, Port, Reason, Held), Dropped);
        {erx_area_unmapped, Tag} when is_reference(Tag) ->
            records(Env, area_unmapped(Env, Tag, Held), Dropped);
        erx_area_collect ->
            %% Here, between records, the loop's arguments are the agent's only live
            %% terms, so an area it let go is no longer among them.
            erlang:garbage_collect(),
            records(Env, Held, Dropped);
        {'$gen_call', {Pid, _} = From, {changed, Seen}} when is_pid(Pid), is_integer(Seen), Seen >= 0 ->
            records(asked(From, Seen, Env), Held, Dropped);
        {waiter_ended, Monitor, process, Pid, _Reason} ->
            records(waiter_ended(Monitor, Pid, Env), Held, Dropped);
        {'$gen_call', {_, _} = From, dropped} ->
            gen:reply(From, Dropped),
            records(Env, Held, Dropped);
        {'$gen_call', {_, _} = From, {connection, Peer}} ->
            gen:reply(From, case Held of
                                #{Peer := {up, Port, _Monitor, _Area}} -> {ok, Port};
                                #{} -> {error, noconnection}
                            end),
            records(Env, Held, Dropped);
        {'$gen_call', {_, _} = From, {area, Peer}} ->
            gen:reply(From, case Held of
                                #{Peer := {_Phase, _Port, _Monitor, {Area, Bytes, _Tag}}} -> {ok, Area, Bytes};
                                #{} -> {error, none}
                            end),
            records(Env, Held, Dropped);
        {'$gen_call', {_, _} = From, app} ->
            records(app_asked(From, Env), Held, Dropped);
        {'$gen_call', {_, _} = From, app_held} ->
            gen:reply(From, case Env of
                                #{app := {record, App}} -> {ok, App};
                                #{app := {waiting, _}} -> {error, enoent}
                            end),
            records(Env, Held, Dropped);
        {'$gen_call', {_, _} = From, _Request} ->
            gen:reply(From, {error, badarg}),
            records(Env, Held, Dropped);
        {'EXIT', Kernel, Reason} ->
            kernel_ended(Reason);
        _ ->
            records(Env, Held, Dropped + 1)
    end.

%% A facet a configured domain minted for this domain, {Interface, Facet}, installed under
%% Name in the domain's registry with its service's interface number, which the system
%% domain took from the manifest, replacing an older facet of that name, and acknowledged
%% to the domain
%% pid with the installation's tag (docs/design-system.md, "Facets a configured domain
%% serves").
minted_install(#{domain_pid := DomainPid} = Env, Tag, Name, Facet) ->
    Next = write(#{Name => Facet}, Env),
    DomainPid ! {erx_facets_installed, Tag},
    Next.

%% The processes waiting for an installation (erx_facets:changed/1; docs/design-system.md,
%% "Waiting for a grant"), Env's waiters: each asking pid's {From, Monitor}, the request to
%% answer and a monitor of the asker. A request naming a generation the registry is past
%% is answered at once, since an installation came after the asker's read; a pid's second
%% request answers its first; and an entry goes at its asker's end. So the map holds at
%% most one entry for each living process that asked since the last installation. A
%% request comes only from this runtime: one from another domain arrives in its
%% {erx_origin, D, Msg} envelope, which is no call either loop takes.
asked({Pid, _} = From, Seen, #{waiters := Waiters} = Env) ->
    Others = case maps:take(Pid, Waiters) of
                 {Older, Rest} -> answer_waiter(Older), Rest;
                 error -> Waiters
             end,
    case erx_facets:generation() > Seen of
        true ->
            gen:reply(From, ok),
            Env#{waiters := Others};
        false ->
            Monitor = erlang:monitor(process, Pid, [{tag, waiter_ended}]),
            Env#{waiters := Others#{Pid => {From, Monitor}}}
    end.

%% The one installation in the registry, which every path of either loop takes: writes
%% Facets (erx_facets:install/1, which raises the generation, an empty map included) and
%% then answers every waiter, no longer monitored. The agent is the registry's one
%% writer, so no installation is lost to a write that read the registry before it.
write(Facets, #{waiters := Waiters} = Env) ->
    ok = erx_facets:install(Facets),
    maps:foreach(fun(_Pid, Waiter) -> answer_waiter(Waiter) end, Waiters),
    Env#{waiters := #{}}.

answer_waiter({From, Monitor}) ->
    erlang:demonitor(Monitor, [flush]),
    gen:reply(From, ok).

%% A waiter ended unanswered: its entry goes, if the monitor is still its entry's.
waiter_ended(Monitor, Pid, #{waiters := Waiters} = Env) ->
    case Waiters of
        #{Pid := {_From, Monitor}} -> Env#{waiters := maps:remove(Pid, Waiters)};
        #{} -> Env
    end.

%% The {Name, Interface} pairs of List, the ready answer's names and interface numbers of
%% the facets the manifest grants the domain, ignoring any other element and an improper
%% tail.
grants([{Name, Interface} | Rest]) when is_atom(Name), is_integer(Interface) -> [{Name, Interface} | grants(Rest)];
grants([_ | Rest]) -> grants(Rest);
grants(_) -> [].

%% The app's record has come: each asker waiting for it is answered, and it is kept for
%% those who ask later (app/0).
app_came(App, #{app := {waiting, Askers}} = Env) ->
    lists:foreach(fun(From) -> gen:reply(From, {ok, App}) end, Askers),
    Env#{app := {record, App}}.

%% A question for the app's record: answered with it if it has come, else kept until it
%% does.
app_asked(From, #{app := {record, App}} = Env) ->
    gen:reply(From, {ok, App}),
    Env;
app_asked(From, #{app := {waiting, Askers}} = Env) ->
    Env#{app := {waiting, [From | Askers]}}.

%% connection_up: the port opens, on the lane driver (lane_open/1), with the record's
%% words, "erx_lane Side PeerSide PeerBell Label OutSize InSize Peer PeerNode"
%% (erx_lane_drv.c, lane_open_parse),
%% whose open maps both sides and registers the label as the connection's sink, and goes to
%% net_kernel; erx_dist's owner then brings the peer's entry up with the system domain's id
%% and flags, as for the system connection, but with system := false, so the connection's
%% end ends only it, and says so (inserted/4). The agent answers connection_mapped only
%% then, so the system domain hears ok for an introduction once both entries are up
%% (docs/design-runtime.md, "Connections in ERTS"). An open the driver refuses, a port
%% net_kernel does not take, or an area map/4 refuses is answered connection_lost with
%% {map, refused} alone, the port gone by then.
%%
%% Each capability the record names has one owner from here on, which closes it on every
%% path: the port's open takes the three lane capabilities, whatever it answers, and
%% map/4 the area's (map_area/2). Each owner decides alone what it takes, so the agent
%% always does both, the open first, and neither depends on what the other answered: a
%% refused area ends the opened port, and a refused open lets the mapped area go.
connection_up(Env, Peer, PeerNode, Values, AreaGrant, Held) ->
    Port = open_introduced(Env, Peer, PeerNode, Values),
    Area = map_area(Env, AreaGrant),
    introduce(Env, Peer, PeerNode, Area, Port, {erx_connection_lost, Peer, {map, refused}}, Held).

%% The connection once its area and its port each answered: handed to net_kernel when
%% both are in hand, else refused, the opened port ended and the mapped area let go.
introduce(#{kernel := Kernel} = Env, Peer, PeerNode, {ok, Area}, {ok, Port}, Refused, Held) ->
    Monitor = erlang:monitor(port, Port, [{tag, {connection_ended, Peer}}]),
    case accepted(Kernel, Port, #{port => Port, node => PeerNode, id => Peer, system => false}) of
        {ok, Port} ->
            Held#{Peer => {mapping, Port, Monitor, Area}};
        {error, _Refusal} ->
            erlang:demonitor(Monitor, [flush]),
            let_go(Env, Peer, Area, Refused, Held)
    end;
introduce(Env, Peer, _PeerNode, {ok, Area}, {error, _Refusal}, Refused, Held) ->
    let_go(Env, Peer, Area, Refused, Held);
introduce(Env, Peer, _PeerNode, error, {ok, Port}, Refused, Held) ->
    refuse(Port),
    let_go(Env, Peer, none, Refused, Held);
introduce(Env, Peer, _PeerNode, error, {error, _Refusal}, Refused, Held) ->
    let_go(Env, Peer, none, Refused, Held).

%% The pixel area of connection_up (docs/design-display.md, "The pixel area"): none, or
%% the area mapped as {Area, Bytes, Tag}, read-write for write and read-only for read,
%% where Area is erx_area's resource for the mapping and Tag the agent's name for it,
%% which the resource's destructor sends back once the area is unmapped. error for one
%% the NIF refuses, which closed the area's capability before it answered, and for a
%% grant whose slot is no slot, which names no capability to take.
map_area(_Env, none) ->
    {ok, none};
map_area(#{map_area := MapArea}, {Slot, Bytes, Mode}) when ?IS_SLOT(Slot) ->
    Tag = make_ref(),
    case MapArea(Slot, Bytes, Mode, Tag) of
        {ok, Area} -> {ok, {Area, Bytes, Tag}};
        {error, _} -> error
    end;
map_area(_Env, _Grant) ->
    error.

%% The agent lets Peer's connection go with Answer, connection_lost or connection_unmapped,
%% once it holds no port for it. Without a pixel area that is at once. With one, Answer
%% waits in Held as {letting_go, Tag, Answer} until the area's destructor has unmapped it
%% (area_unmapped/3), which is once every image and term over it is gone, the agent's own
%% among them, which the next collection between records drops; so the system domain
%% deletes the area only once nothing in this runtime can read or write it.
let_go(#{domain_pid := DomainPid}, _Peer, none, Answer, Held) ->
    DomainPid ! Answer,
    Held;
let_go(_Env, Peer, {_Area, _Bytes, Tag}, Answer, Held) ->
    self() ! erx_area_collect,
    Held#{Peer => {letting_go, Tag, Answer}}.

%% The area named Tag is unmapped: the answer that waited for it goes.
area_unmapped(#{domain_pid := DomainPid}, Tag, Held) ->
    case [Peer || Peer := {letting_go, Waiting, _Answer} <- Held, Waiting =:= Tag] of
        [Peer] ->
            {{letting_go, Tag, Answer}, Rest} = maps:take(Peer, Held),
            DomainPid ! Answer,
            Rest;
        [] ->
            Held
    end.

%% The introduced port, opened from the record's words whatever they hold, so that every
%% record reaches the driver, the three capabilities' one owner. The driver takes the
%% three handle words once all three parse, and closes what they name on its refusal
%% (lane_open_parse), so the command always holds three: a handle that is no capability
%% value is 0, ERX_CAP_NULL, which names none and which caps_close skips. Every later
%% word that is no non-negative integer is "-", which the driver refuses after reading
%% the handles, and so is the label of a record with a handle of 0, since the driver's
%% open needs no peer bell and would otherwise accept one that never rings. ERTS raises
%% when it refuses the open, the driver's refusal among them; a refusal before the
%% driver's open leaves them (docs/todo-runtime.md).
open_introduced(#{open := Open}, Peer, PeerNode, [Side, PeerSide, PeerBell, Label | Rest]) ->
    Handles = [handle_word(Handle) || Handle <- [Side, PeerSide, PeerBell]],
    Named = not lists:member("0", Handles),
    Words = Handles ++ [if Named -> word(Label); true -> "-" end | [word(Word) || Word <- Rest ++ [Peer]]],
    Command = lists:flatten(lists:join($\s, ["erx_lane" | Words] ++ [atom_to_list(PeerNode)])),
    try {ok, Open(Command)}
    catch error:Reason -> {error, Reason}
    end.

handle_word(Handle) when is_integer(Handle), Handle > 0, Handle < 1 bsl 64 -> integer_to_list(Handle);
handle_word(_) -> "0".

word(Word) when is_integer(Word), Word >= 0 -> integer_to_list(Word);
word(_) -> "-".

%% erx_dist's owner of an introduced port has its peer's entry up: the agent answers
%% connection_mapped. A port the agent holds no mapping connection for, one that ended
%% first and was answered connection_lost, is nothing.
inserted(#{domain_pid := DomainPid}, Peer, Port, Held) ->
    case Held of
        #{Peer := {mapping, Port, Monitor, Area}} ->
            DomainPid ! {erx_connection_mapped, Peer},
            Held#{Peer := {up, Port, Monitor, Area}};
        #{} ->
            Held
    end.

%% An introduced port ended by itself: a malformed frame or position, a signal past
%% peer_held, erlang:disconnect_node/1, or its owner's end. ERTS has taken down the entry,
%% if the port controlled one yet, and the driver's stop unmaps both sides and closes the
%% three capabilities the open took (close/2 says when), so the agent tells the domain pid
%% connection_lost with what ended it (lost_reason/1), in {map, Lost} while the entry was
%% not yet up, once the connection's pixel area, if it has one, is unmapped too (let_go/5).
%% A port the agent ended itself is no longer monitored, so it is never answered here.
ended_itself(Env, Peer, Monitor, Port, Reason, Held) ->
    case Held of
        #{Peer := {Phase, Port, Monitor, Area}} ->
            Lost = case Phase of
                       mapping -> {map, lost_reason(Reason)};
                       up -> lost_reason(Reason)
                   end,
            let_go(Env, Peer, Area, {erx_connection_lost, Peer, Lost}, maps:remove(Peer, Held));
        #{} ->
            Held
    end.

%% What a port's end tells the domain pid, one of the reasons of design-domains' table of
%% messages, all atoms the system domain's code holds, so its safe decoder takes the
%% answer (edit 9 of docs/design-runtime.md), which a raw exit reason could fail: the lane
%% driver's end for a peer's malformed frame, position or record, or for a peer that does
%% not read its answers; its allocation failure; net_kernel's exit of the port, its
%% distribution controller, for erlang:disconnect_node/1; and noconnection for any other end.
lost_reason(erx_lane_malformed) -> malformed;
lost_reason(erx_lane_answers_unread) -> malformed;
lost_reason(erx_lane_no_memory) -> no_memory;
lost_reason(disconnect) -> disconnect;
lost_reason(_Reason) -> noconnection.

%% connection_down: the port finishes, so every whole frame the peer published before the
%% position it reads then is delivered, and then ends with the record's reason, which takes
%% the peer's entry down and fires its links and monitors with it (edit 56); the driver's
%% stop unmaps both sides and closes the three capabilities the open took; then the agent
%% answers connection_unmapped, once the pixel area is unmapped too (let_go/5). About a
%% peer it holds nothing for, one it never mapped or already lost, it answers at once,
%% having nothing mapped. A port that ended by itself as
%% the record came is gone already: its end is not answered connection_lost, since
%% connection_unmapped answers the record, and so does a connection whose connection_lost
%% still waits for its area: the record's answer replaces it.
connection_down(#{domain_pid := DomainPid} = Env, Peer, Reason, Held) ->
    case maps:take(Peer, Held) of
        {{letting_go, Tag, _Lost}, Rest} ->
            Rest#{Peer => {letting_go, Tag, {erx_connection_unmapped, Peer}}};
        {{_Phase, Port, Monitor, Area}, Rest} ->
            erlang:demonitor(Monitor, [flush]),
            finish(Port, down_reason(Reason)),
            let_go(Env, Peer, Area, {erx_connection_unmapped, Peer}, Rest);
        error ->
            DomainPid ! {erx_connection_unmapped, Peer},
            Held
    end.

%% A port ended with normal would not end, so normal ends it as noconnection.
down_reason(normal) -> noconnection;
down_reason(Reason) -> Reason.

%% net_kernel's end. net_kernel traps exits, so only its supervisor ends it with shutdown:
%% in the runtime's ordered end, or after a sibling's crash in net_sup or kernel_sup. Both
%% are one_for_all with intensity 0 (erl_distribution.erl, kernel.erl), so after a crash
%% kernel_sup gives up and the runtime ends too, and a restart of net_kernel halts at its
%% first erx_dist:accept/1. The agent follows a shutdown quietly, so an ordered end ends as
%% it was told; this rests on that supervision tree, and only a local terminate_child with
%% no restart would leave the runtime running without its agent. Any other end halts the
%% runtime.
-spec kernel_ended(term()) -> no_return().
kernel_ended(shutdown) -> exit(shutdown);
kernel_ended(Reason) -> erx_dist:unavailable(net_kernel, Reason).
