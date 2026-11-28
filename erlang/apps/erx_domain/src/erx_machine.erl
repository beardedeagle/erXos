%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_machine).
-moduledoc """
The coordinator of the machine's end (docs/design-system.md, "Shutting
down" and "A session's request"), a process of the domain service. Every
request for an end reaches it through its one entry, request/2, with the
end, `reset` or `off`, and the user that asked: the user name the `machine`
grant was minted with, root for the system domain's own grant, through
which the system shell's `reboot` and `halt` ask (erx_machine_fs).

The coordinator takes requests one at a time. The first one it accepts is
the machine's end: it writes the one log line, at `critical`, `rebooted
by P` for `reset` or `powered off by P` for `off`, where P is the
user's name, answers `ok`, begins the end at the domain service, runs the
ordered end's freeze and asks init to stop. Every later request, whatever its
source, is answered `busy` and logs nothing.

**The begin** tells the domain service that the end has begun
(erx_domain:end_begin/0), before anything is prepared: from then until the
machine ends it creates and restarts no domain (erx_domain_core:end_begin/1),
so a service the freeze finished cannot come back writable, as a media domain
restarted after the freeze would mount its volumes again. The domain service
keeps that mark, as the domain library's ending record of erx_dom_end_begin
would (TODO.md, the ordered end), and the coordinator waits for its answer at
most 1 s; a domain service that does not answer prevents no end, and the
coordinator logs that a domain may still be restarted.

**The freeze** is step 2 of "Shutting down": the coordinator asks every
durability facet the system domain holds (erx:caps/1), each a service that
keeps written bytes, for a freezing checkpoint, `{checkpoint, #{freeze =>
true}}`, all at once, each sent by a short-lived process of its own so that
no send can hold the coordinator past the deadline, and waits at most 5 s
for them all. It logs each outcome: `notice` for `ok`, `error` for any other
answer, for no answer by the deadline, for a facet that ended first and for
one the manifest grants the system domain (erx_domain:system_granted/1) that
the registry does not hold. That query only reports: it is asked after every
held facet was, against the same deadline, and a domain service that does not
answer leaves one line saying the grants are unknown. No outcome selects anything:
the end goes on whatever each service answered, as a service that does not
answer cannot prevent it.

The decisions are pure, decide/3 and outcome/2; the log lines, the answer,
the checkpoints and init's stop are the effects, and a test hands
start_link/1 stand-ins for the stop, the begin, the facets the freeze asks and the
grants.
""".
-behaviour(gen_server).

-include("generated/erx_abi.hrl").

-export([start_link/0, start_link/1, request/2]).
-export([decide/3, outcome/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).
-export_type(['end'/0, principal/0]).

%% How long the freeze waits for every durability facet's answer (docs/design-system.md,
%% "Shutting down", step 2).
-define(FREEZE_TIMEOUT, 5000).
%% How long the begin waits for the domain service's answer, before the freeze.
-define(BEGIN_TIMEOUT, 1000).

-doc "An end a request asks for: a reset or a power-off.".
-type 'end'() :: reset | off.
-doc "Who asked: the user name a grant carries.".
-type principal() :: binary().
-doc "The request the coordinator accepted, or none yet.".
-type ending() :: none | {'end'(), binary()}.
-doc """
What a freezing checkpoint came to, as gen_server:receive_response/2 gives it: an
answer, no answer by the deadline, or the facet's end first; or not_installed for a
facet the manifest grants that the registry does not hold, which is never asked.
""".
-type response() :: {reply, term()} | timeout | {error, {term(), term()}} | not_installed.

-doc "Starts the coordinator, registered as erx_machine, linked to the caller.".
-spec start_link() -> {ok, pid()}.
start_link() ->
    start_link(#{}).

-doc """
As start_link/0, with a test's stand-ins: for init's stop under `stop`, a fun
of the accepted end; for the begin under `end_begin`, a fun answering `ok`, or
`unknown` for no answer, as the domain service's answer to
erx_domain:end_begin/0 comes to; for the facets the freeze asks under `held`, a fun
answering them by name, as erx:caps/1 does; and for the names the manifest
grants under `granted`, a fun of the freeze's deadline answering them, or
`unknown` for no answer, as erx_domain:system_granted/1 does.
""".
-spec start_link(#{stop => fun(('end'()) -> ok), end_begin => fun(() -> ok | unknown),
                   held => fun(() -> #{atom() => pid()}),
                   granted => fun((integer()) -> [atom()] | unknown)}) ->
          {ok, pid()}.
start_link(Args) when is_map(Args) ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, Args, []).

-doc """
Asks for the machine's end End on behalf of Principal: `ok` once the
request is accepted and the end has begun, which cannot be undone, or
`busy` when an earlier request was accepted. A caller whose coordinator
has ended exits, as any call to an ended process does.
""".
-spec request('end'(), principal()) -> ok | busy.
request(End, Principal) when (End =:= reset orelse End =:= off), is_binary(Principal) ->
    gen_server:call(?MODULE, {request, End, Principal}, infinity).

-doc """
The coordinator's decision on a request for End by Principal, given the
request it accepted before, Ending: `busy` once one was accepted, and
otherwise the request to keep and the log line it writes.
""".
-spec decide(ending(), 'end'(), principal()) -> busy | {accept, {'end'(), binary()}, iodata()}.
decide({_End, _Name}, _Requested, _Principal) ->
    busy;
decide(none, End, Principal) ->
    {accept, {End, Principal}, [verb(End), <<" by ">>, Principal]}.

verb(reset) -> <<"rebooted">>;
verb(off) -> <<"powered off">>.

-doc """
The log line for the freezing checkpoint of the facet Name that came to
Response: `{notice, Line}` for `ok` and `{error, Line}` otherwise. Only an
atom of the answer or of the facet's end reaches the line; any other term,
which another domain chose, is named only by its kind.
""".
-spec outcome(atom(), response()) -> {notice | error, iodata()}.
outcome(Name, {reply, ok}) ->
    {notice, io_lib:format("~ts froze", [Name])};
outcome(Name, {reply, {error, Reason}}) when is_atom(Reason) ->
    {error, io_lib:format("~ts did not freeze: ~ts", [Name, Reason])};
outcome(Name, {reply, _Other}) ->
    {error, io_lib:format("~ts did not freeze: an answer no checkpoint gives", [Name])};
outcome(Name, timeout) ->
    {error, io_lib:format("~ts did not freeze within ~b ms", [Name, ?FREEZE_TIMEOUT])};
outcome(Name, {error, {Reason, _Facet}}) when is_atom(Reason) ->
    {error, io_lib:format("~ts ended before it froze: ~ts", [Name, Reason])};
outcome(Name, {error, _Ended}) ->
    {error, io_lib:format("~ts ended before it froze", [Name])};
outcome(Name, not_installed) ->
    {error, io_lib:format("~ts did not freeze: not installed", [Name])}.

-doc false.
init(Args) ->
    {ok, #{ending => none, stop => maps:get(stop, Args, fun stop/1),
           end_begin => maps:get(end_begin, Args, fun end_begin/0),
           durability => #{held => maps:get(held, Args, fun held/0),
                           granted => maps:get(granted, Args, fun granted/1)}}}.

%% The answer goes before the freeze and init's stop, which returns at once while init
%% shuts the node down, so the requester hears ok even as the machine starts to end. The
%% log line is written by the system domain whoever asked; a principal name came from the
%% domain service's own records, so no text a session wrote reaches the log.
-doc false.
handle_call({request, End, Principal}, From,
            #{ending := Ending, stop := Stop, end_begin := Begin, durability := Durability} = State) ->
    case decide(Ending, End, Principal) of
        busy ->
            {reply, busy, State};
        {accept, Accepted, Line} ->
            logger:critical("~ts", [Line]),
            gen_server:reply(From, ok),
            %% The begin comes first, so no domain the freeze finished starts again; the
            %% stop runs whatever the begin and the freeze came to, an exception included.
            try
                try began(Begin()) after freeze(Durability) end
            after
                ok = Stop(End)
            end,
            {noreply, State#{ending := Accepted}}
    end.

-doc false.
handle_cast(_Message, State) ->
    {noreply, State}.

%% A checkpoint's answer or monitor message that came after the freeze's deadline.
-doc false.
handle_info(_Message, State) ->
    {noreply, State}.

%% The begin's outcome: nothing to log once the domain service holds it, and one error
%% line when it did not answer in time, after which the end goes on; the request stays in
%% the service's queue, so a service that answers late still sets the mark.
began(ok) ->
    ok;
began(unknown) ->
    logger:error("~ts", [<<"the domain service did not answer the end's begin within 1 s">>]).

%% Step 2: every held facet's freezing checkpoint asked at once, each by a process of its
%% own; then the facets the manifest grants read against the same deadline, a query that
%% only reports and so never holds back an ask; then each answer taken by the deadline, in
%% the facets' name order, and logged, and each granted facet the registry does not hold.
freeze(#{held := Held, granted := Granted}) ->
    Deadline = erlang:monotonic_time(millisecond) + ?FREEZE_TIMEOUT,
    Facets = Held(),
    Askers = lists:sort([{Name, ask(Facet, Deadline)} || Name := Facet <- Facets]),
    Missing = missing(Granted(Deadline), Facets),
    lists:foreach(fun({Name, Asker}) -> log(outcome(Name, answer(Asker, Deadline))) end, Askers),
    lists:foreach(fun log/1, Missing).

%% The asker of one facet's freezing checkpoint: a process that sends it and ends with the
%% response, so a send that a busy connection to the facet's domain suspends suspends only
%% the asker (docs/todo-runtime.md, the system domain's queue to a domain), never the
%% coordinator, and the deadline holds whatever the facet's domain does.
ask(Facet, Deadline) ->
    spawn_monitor(fun() ->
                          Request = gen_server:send_request(Facet, {checkpoint, #{freeze => true}}),
                          exit({answered, gen_server:receive_response(Request, {abs, Deadline})})
                  end).

%% The asker's response; its end first, an asker that ended without one; or timeout once
%% the deadline passes, the asker then killed.
answer({Asker, Monitor}, Deadline) ->
    receive
        {'DOWN', Monitor, process, Asker, {answered, Response}} -> Response;
        {'DOWN', Monitor, process, Asker, Reason} -> {error, {asker_ended(Reason), Asker}}
    after max(0, Deadline - erlang:monotonic_time(millisecond)) ->
            exit(Asker, kill),
            demonitor(Monitor, [flush]),
            timeout
    end.

asker_ended(Reason) when is_atom(Reason) -> Reason;
asker_ended(_Reason) -> asker_failed.

%% The log lines of the granted facets the registry does not hold, or the one line that
%% says the grants are unknown when the domain service did not answer by the deadline.
missing(unknown, _Facets) ->
    [{error, <<"the durability facets the manifest grants are unknown: ",
               "the domain service did not answer">>}];
missing(Granted, Facets) ->
    [outcome(Name, not_installed) || Name <- Granted, not is_map_key(Name, Facets)].

log({notice, Line}) -> logger:notice("~ts", [Line]);
log({error, Line}) -> logger:error("~ts", [Line]).

%% The facets the system domain's registry holds of the durability interface.
held() -> erx:caps(?ERX_SERVICE_DURABILITY).

%% The durability services the manifest grants the system domain, as the domain service
%% answers by Deadline (erx_domain:system_granted/1), or unknown.
granted(Deadline) ->
    case gen_server:receive_response(erx_domain:system_granted(?ERX_SERVICE_DURABILITY), {abs, Deadline}) of
        {reply, Names} when is_list(Names) -> Names;
        _NoAnswer -> unknown
    end.

%% The domain service's answer to the end's begin (erx_domain:end_begin/0) within
%% ?BEGIN_TIMEOUT, or unknown.
end_begin() ->
    case gen_server:receive_response(erx_domain:end_begin(), ?BEGIN_TIMEOUT) of
        {reply, ok} -> ok;
        _NoAnswer -> unknown
    end.

stop(reset) -> init:reboot();
stop(off) -> init:stop().
