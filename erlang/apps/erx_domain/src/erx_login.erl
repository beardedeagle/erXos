%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_login).
-moduledoc """
The login service (docs/design-login.md, "The service and its facet"): the
process of the system domain behind every front end's login facet
(erx_login_facet), the owner of the table of logins, whose decisions are
erx_login_core's. Each request the facet forwards, `{login, Request, Caller,
Grant}`, and each answer to a line's mint is handed to the core, and the
service carries out the effects the core answers: replies, the owner's
monitor, and the line's mint as an asynchronous request. It never waits on a
mint, so the requests of a grant in flight wait on their mints together.

Its one operation is root_line, which reads the session the console logged
root in to from `console`'s login_session/0, erx_console unless a test names
a stand-in, and mints that session's line through `domain`, the module whose
line_request/4 sends the mint, erx_domain unless a test names a stand-in.

Secrets (docs/design-login.md, "Secrets"): init/1 marks the process sensitive
before it registers its name or serves the interface, so no request reaches
it before its heap, stack and queue are kept out of a crash dump, and
format_status/1 goes through erx_report:status/2, whose view shows each row by
its state and the counts alone, and every message and reason by its leading
atom.
""".
-behaviour(gen_server).

-export([start_link/0, start_link/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, format_status/1]).

-type options() :: #{domain => module(), console => module()}.

-doc "Starts the service with erx_domain and erx_console as its edges.".
-spec start_link() -> gen_server:start_ret().
start_link() -> start_link(#{}).

-doc "Starts the service with Options, registered as erx_login once it is sensitive.".
-spec start_link(options()) -> gen_server:start_ret().
start_link(Options) -> gen_server:start_link(?MODULE, Options, []).

-doc false.
init(Options) ->
    process_flag(sensitive, true),
    true = register(erx_login, self()),
    ok = erx_facet:serve(login, self()),
    {ok, #{core => erx_login_core:new(),
           domain => maps:get(domain, Options, erx_domain),
           console => maps:get(console, Options, erx_console),
           monitors => #{},
           requests => gen_server:reqids_new()}}.

-doc false.
handle_call({login, root_line, Caller, Grant}, From, #{console := Console} = S) ->
    {noreply, core({request, Caller, Grant, From, {root_line, console_session(Console)}}, S)};
handle_call(_Request, _From, S) ->
    {reply, {error, badarg}, S}.

-doc false.
handle_cast(_Message, S) -> {noreply, S}.

-doc false.
%% An owner's end. Any other 'DOWN', of the domain service a mint asked, goes to
%% check_response/3 below, which answers that mint failed.
handle_info({'DOWN', Monitor, process, Owner, _Reason}, #{monitors := Monitors} = S)
  when map_get(Owner, Monitors) =:= Monitor ->
    {noreply, core({down, Owner}, S#{monitors := maps:remove(Owner, Monitors)})};
handle_info(Message, #{requests := Requests} = S) ->
    case gen_server:check_response(Message, Requests, true) of
        {Response, Step, Rest} -> {noreply, core({answer, Step, answered(Response)}, S#{requests := Rest})};
        _NotOurs -> {noreply, S}
    end.

-doc false.
format_status(Status) ->
    erx_report:status(Status, #{state => fun view/1}).

%% What a report shows of the service: each row's state and how many monitors it
%% holds, never a request or a line.
view(#{core := Core, monitors := Monitors}) ->
    #{rows => maps:values(erx_login_core:rows(Core)), monitors => map_size(Monitors)};
view(_State) ->
    hidden.

%% A mint's answer as the core reads it: the domain service's reply, or failed when
%% it ended before it answered.
answered({reply, Reply}) -> Reply;
answered({error, {_Reason, _Server}}) -> {error, failed}.

%% The session the console logged root in to, or none while it holds none or is not
%% running (docs/design-login.md, "Operations").
console_session(Console) ->
    try Console:login_session()
    catch exit:_ -> none
    end.

core(Event, #{core := Core} = S) ->
    {Core1, Effects} = erx_login_core:step(Event, Core),
    lists:foldl(fun carry/2, S#{core := Core1}, Effects).

carry({reply, From, Answer}, S) ->
    gen_server:reply(From, Answer),
    S;
carry({monitor, Owner}, #{monitors := Monitors} = S) ->
    S#{monitors := Monitors#{Owner => monitor(process, Owner)}};
carry({demonitor, Owner}, #{monitors := Monitors} = S) ->
    demonitor(maps:get(Owner, Monitors), [flush]),
    S#{monitors := maps:remove(Owner, Monitors)};
carry({mint, Step, Line, Console, Grantee, Facet}, #{domain := Domain, requests := Requests} = S) ->
    S#{requests := gen_server:reqids_add(Domain:line_request(Line, Console, Grantee, Facet), Step, Requests)};
carry({log, What, Reason}, S) ->
    logger:error("erx_login: ~ts: ~0P", [What, Reason, 8]),
    S.
