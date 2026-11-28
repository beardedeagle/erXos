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
user's name, answers `ok`, runs the ordered end's freeze and asks init to
stop. Every later request, whatever its source, is answered `busy` and logs
nothing. The request it accepted stands in for the ending record until
erx_dom_end_begin keeps one (TODO.md, the ordered end).

**The freeze** is step 2 of "Shutting down": the coordinator asks every
durability facet the system domain holds (erx:caps/1), each a service that
keeps written bytes, for a freezing checkpoint, `{checkpoint, #{freeze =>
true}}`, all at once, and waits at most 5 s for them all. It logs each
outcome: `notice` for `ok`, `error` for any other answer, for no answer by
the deadline and for a facet that ended first. No outcome selects anything:
the end goes on whatever each service answered, as a service that does not
answer cannot prevent it.

The decisions are pure, decide/3 and outcome/2; the log lines, the answer,
the checkpoints and init's stop are the effects, and a test hands
start_link/1 a stand-in for the stop and for the facets the freeze asks.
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

-doc "An end a request asks for: a reset or a power-off.".
-type 'end'() :: reset | off.
-doc "Who asked: the user name a grant carries.".
-type principal() :: binary().
-doc "The request the coordinator accepted, or none yet.".
-type ending() :: none | {'end'(), binary()}.
-doc """
What a freezing checkpoint came to, as gen_server:receive_response/2 gives it: an
answer, no answer by the deadline, or the facet's end first.
""".
-type response() :: {reply, term()} | timeout | {error, {term(), term()}}.

-doc "Starts the coordinator, registered as erx_machine, linked to the caller.".
-spec start_link() -> {ok, pid()}.
start_link() ->
    start_link(#{}).

-doc """
As start_link/0, with a test's stand-ins: for init's stop under `stop`, a fun
of the accepted end, and for the facets the freeze asks under `durability`,
a fun answering them by name, as erx:caps/1 does.
""".
-spec start_link(#{stop => fun(('end'()) -> ok), durability => fun(() -> #{atom() => pid()})}) -> {ok, pid()}.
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
    {error, io_lib:format("~ts ended before it froze", [Name])}.

-doc false.
init(Args) ->
    {ok, #{ending => none, stop => maps:get(stop, Args, fun stop/1),
           durability => maps:get(durability, Args, fun durability/0)}}.

%% The answer goes before the freeze and init's stop, which returns at once while init
%% shuts the node down, so the requester hears ok even as the machine starts to end. The
%% log line is written by the system domain whoever asked; a principal name came from the
%% domain service's own records, so no text a session wrote reaches the log.
-doc false.
handle_call({request, End, Principal}, From, #{ending := Ending, stop := Stop, durability := Durability} = State) ->
    case decide(Ending, End, Principal) of
        busy ->
            {reply, busy, State};
        {accept, Accepted, Line} ->
            logger:critical("~ts", [Line]),
            gen_server:reply(From, ok),
            %% The stop runs whatever the freeze came to, an exception included.
            try freeze(Durability()) after ok = Stop(End) end,
            {noreply, State#{ending := Accepted}}
    end.

-doc false.
handle_cast(_Message, State) ->
    {noreply, State}.

%% A checkpoint's answer or monitor message that came after the freeze's deadline.
-doc false.
handle_info(_Message, State) ->
    {noreply, State}.

%% Step 2: every facet's freezing checkpoint sent at once, then each answer taken by the
%% one deadline, in the facets' name order, and logged.
freeze(Facets) ->
    Deadline = erlang:monotonic_time(millisecond) + ?FREEZE_TIMEOUT,
    Sent = lists:sort([{Name, gen_server:send_request(Facet, {checkpoint, #{freeze => true}})} || Name := Facet <- Facets]),
    lists:foreach(fun({Name, Request}) -> log(outcome(Name, gen_server:receive_response(Request, {abs, Deadline}))) end, Sent).

log({notice, Line}) -> logger:notice("~ts", [Line]);
log({error, Line}) -> logger:error("~ts", [Line]).

durability() -> erx:caps(?ERX_SERVICE_DURABILITY).

stop(reset) -> init:reboot();
stop(off) -> init:stop().
