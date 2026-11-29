%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_inspect_worker).
-moduledoc """
A query worker of the system domain (docs/design-live.md, "The query
worker"): one process per inspector query, which collects what its own
runtime knows through erx_inspector's core and asks other domains' agents
(erx_inspect_agent) for what only their runtimes know, then sends the one
answer and exits. A top-level path the schema marks as served by a
configured domain (erx_schema:served_by/1) it asks of that domain's living
incarnation alone (served/4); on a machine whose boot manifest configures
no domain of that name, the path and every path below it name nothing
(absent/2).

* **Who starts it.** A local call in the system domain (call/3), whose
  caller takes the answer at an alias of its own, or an inspect facet
  (serve/3, erx_inspect_facet), which forwards it the one request it
  admitted as a gen_server call and passes the answer to its grantee. It
  monitors the one that started it and ends with it, so a revoked facet
  or a caller gone leaves no worker asking agents on its behalf.
* **Bounds.** It is spawned with `max_heap_size` inspect_worker_heap
  words, shared binaries counted, so OTP ends it past that, and its caller
  answers `{error, failed}`. It lives at most inspect_query_max
  milliseconds: at that deadline it asks no more and answers with what it
  has, a listing `partial` and each runtime attribute it had not collected
  `{timeout, inspect_query_max}`.
* **The agent leg.** It asks one agent at a time, `{erx_inspect_ask,
  Alias, Query}` with a fresh `reply` alias, and waits inspect_agent_wait
  milliseconds for
  `{erx_origin, D, {Alias, Answer}}` from the domain D it asked. Its
  receive takes every message in arrival order and keeps only that one,
  so nothing else stays queued on it. An answer that misses its wait is
  `{timeout, inspect_agent_wait}` and its alias is ended, so a late one is never
  delivered. An answer whose decoded size passes inspect_message_heap_min
  words is dropped as the funnel would drop it, and so reads as a timeout.
* **What it believes** (check/3). An answer is taken only when it agrees
  with the question: for `inspect` its record's path is the path asked,
  for `entries` each record's path is one process of the asked domain;
  each record's id is its path's last segment; every attribute is one the
  schema lets `runtime` report, and the worker marks it `runtime`
  whatever the frame said; and the record passes
  erx_schema:validate_record/1, so it holds no pid, port, reference or fun
  (V10). Anything else is dropped whole and reads
  `{error, invalid}` for each runtime
  attribute it would have given. Of a record it takes, every `proc_id()`
  of another domain is dropped from the attributes (owned/2), so an agent
  can misname only its own processes. Attributes no runtime reports, a
  process's `domain`, and a domain's name, principal and state from the
  domain service's view, it gives itself.
* **The page.** A listing across domains is built by erx_inspector's
  page: the system domain's own entries, then each agent's in id order,
  each answer merged as it arrives and the rest of it dropped once the
  page is full, after which no more agents are asked. So it holds at most
  the page and one agent's answer.

Every answer passes erx_schema:validate_record/1 before it leaves (V10).

The view, which domains a scope covers with their agents and the domain
service's report of each, is injected, so
the host tests stand fake agents for domains; erx_inspector passes the
domain service's (erx_domain:inspect_view/1). So is the collector of
another domain's group and budget, erx_kernel_records by default, whose
calls reach the system domain's own domain library.
""".

-export([call/3, start/3, await/1, serve/3]).
-export([check/3, owned/2]).

-include("generated/erx_abi.hrl").

-type query() :: {inspect, [erx_schema:segment()], map()} | {entries, [erx_schema:segment()]}
               | {literals, [erx_schema:segment()]}.
%% The domain service's view: the domains a scope covers, and the names of the
%% rows the boot manifest configures, the same whatever the scope.
-type view() :: #{domains := [erx_domain_core:inspect_entry()], configured := [binary()]}.
%% view gives the domains a scope covers, `all` or `{principal, P}`;
%% query_max narrows the query's deadline, for a caller's own timeout
%% (erx_inspector:inspect/2) or a test; agent_wait narrows an agent's wait
%% for a test; kernel collects a domain's group or budget, for a test;
%% system gives the domain service's report of the system domain
%% (erx_inspector:system_report/0), for a test.
-type options() :: #{view := fun((all | {principal, pos_integer()}) -> {ok, view()} | unavailable),
                     kernel => fun((group | budget, pos_integer()) -> erx_schema:record()),
                     system => fun(() -> {ok, erx_domain_core:system_report()} | none | unavailable),
                     agent_wait => pos_integer(), query_max => pos_integer()}.
-type answer() :: erx_inspector:answer() | erx_inspector:entries() | erx_inspector:literals().
-type worker() :: {pid(), reference(), reference()}.
-export_type([query/0, view/0, options/0]).

%%% The caller's side.

-doc """
Runs Query in a worker at Scope and returns its answer, `{error, failed}`
when the worker ends without one.
""".
-spec call(query(), erx_inspector:query_scope(), options()) -> answer().
call(Query, Scope, Options) ->
    await(start(Query, Scope, Options)).

-doc """
Starts a worker for Query, monitored, whose answer comes to a `reply`
alias of the caller's: the worker's pid, the monitor and the alias, which
await/1 takes.
""".
-spec start(query(), erx_inspector:query_scope(), options()) -> worker().
start(Query, Scope, Options) ->
    Reply = alias([reply]),
    Caller = self(),
    {Pid, Monitor} = spawn_opt(fun() -> run(Query, Scope, Reply, Caller, Options) end, [monitor | spawn_options()]),
    {Pid, Monitor, Reply}.

-doc """
Starts a worker at Scope for the inspect facet Facet, which forwards it
the one request it admitted, a query, as a gen_server call; the worker
answers that call and exits. The facet monitors the worker as its
forward's service, so a worker that ends without answering, at its heap
limit for one, answers the grantee `{error, failed}` (erx_facet). A
worker that hears no request within inspect_query_max exits.
""".
-spec serve(pid(), erx_inspector:query_scope(), options()) -> pid().
serve(Facet, Scope, Options) ->
    spawn_opt(fun() -> served(Facet, Scope, Options) end, spawn_options()).

%% Every worker's heap bound, which OTP checks at each major collection
%% against the old and new heap, shared binaries counted. fullsweep_after 0
%% makes every collection a major one, so an agent's answer the worker has
%% merged and dropped is gone at its next collection rather than kept in
%% an old generation that only a later major collection would sweep: the
%% heap holds the page and the one answer it is taking, which is what
%% inspect_worker_heap is sized for (docs/design-live.md, "The query
%% worker").
spawn_options() ->
    [{fullsweep_after, 0},
     {max_heap_size, #{size => ?ERX_INSPECT_WORKER_HEAP, kill => true, error_logger => true,
                       include_shared_binaries => true}}].

-doc "The answer of a worker start/3 started; `{error, failed}` if it ended first.".
-spec await(worker()) -> answer().
await({Pid, Monitor, Reply}) ->
    %% The worker's answer precedes its 'DOWN', both being its own signals.
    receive
        {Reply, Answer} ->
            demonitor(Monitor, [flush]),
            Answer;
        {'DOWN', Monitor, process, Pid, _Reason} ->
            unalias(Reply),
            {error, failed}
    end.

%%% The worker.

run(Query, Scope, Reply, Caller, Options) ->
    Context = context(Scope, Options, monitor(process, Caller)),
    Reply ! {Reply, leaving(Query, answer(Query, Context))}.

%% The facet's worker: the first message it takes is the facet's forward of
%% the request it admitted, or the facet's end. Only the facet holds the
%% worker's pid while it waits, so nothing else is queued before the
%% forward; anything that is, it drops as it takes it.
served(Facet, Scope, Options) ->
    Owner = monitor(process, Facet),
    Until = clock() + maps:get(query_max, Options, ?ERX_INSPECT_QUERY_MAX),
    forwarded(Facet, Owner, Until, Scope, Options).

forwarded(Facet, Owner, Until, Scope, Options) ->
    receive
        {'$gen_call', {Facet, _Tag} = From, Query} ->
            gen:reply(From, leaving(Query, answer(Query, context(Scope, Options, Owner))));
        {'DOWN', Owner, process, Facet, _Reason} ->
            ok;
        _Dropped ->
            forwarded(Facet, Owner, Until, Scope, Options)
    after max(Until - clock(), 0) ->
        ok
    end.

%% What the query runs under: its deadline, the scope resolved to domain
%% ids, the domains it may ask with their agents, and whether the view is
%% known; an unknown view makes every listing partial. A principal's scope
%% is its domains in the view, so without the view it is unknown, and the
%% query fails rather than answer as if the principal had no domains. Owner
%% is the monitor of the process that started the worker, whose end ends it.
context(Scope, Options, Owner) ->
    QueryMax = maps:get(query_max, Options, ?ERX_INSPECT_QUERY_MAX),
    Until = clock() + QueryMax,
    #{view := View} = Options,
    ViewScope = view_scope(Scope),
    Answer = View(ViewScope),
    {Resolved, Domains, Known} = resolve(Scope, Answer),
    #{until => Until, query_max => QueryMax, agent_wait => maps:get(agent_wait, Options, ?ERX_INSPECT_AGENT_WAIT),
      owner => Owner, kernel => maps:get(kernel, Options, fun kernel_record/2),
      system => maps:get(system, Options, fun erx_inspector:system_report/0),
      scope => Resolved, domains => Domains, known => Known, configured => configured(Answer),
      machine => machine(ViewScope, Answer, View), self => erx_inspector:runtime_domain()}.

view_scope({principal, _} = Scope) -> Scope;
view_scope(_Scope) -> all.

resolve(all, {ok, #{domains := View}}) -> {all, View, true};
resolve(all, unavailable) -> {all, [], false};
resolve({principal, _}, {ok, #{domains := View}}) -> {[Id || {Id, _Agent, _Service} <- View], View, true};
resolve({principal, _}, unavailable) -> {unknown, [], false};
resolve(Ids, {ok, #{domains := View}}) when is_list(Ids) ->
    {Ids, [Entry || {Id, _, _} = Entry <- View, lists:member(Id, Ids)], true};
resolve(Ids, unavailable) when is_list(Ids) -> {Ids, [], false}.

%% The names of the configured rows, unknown without the view: a served path
%% is absent only where the view says no row configures its domain.
configured({ok, #{configured := Names}}) -> Names;
configured(unavailable) -> unknown.

%% The whole machine's view, which served/4 finds a serving incarnation in:
%% the view the scope asked when that was the machine's, so presence and
%% the incarnation come from one snapshot, or else asked when needed.
machine(all, Answer, _View) -> fun() -> Answer end;
machine(_ViewScope, _Answer, View) -> fun() -> View(all) end.

%% A query of a path absent from this machine names nothing (absent/2),
%% decided here once for every kind of query.
answer(_Query, #{scope := unknown}) ->
    {error, failed};
answer(Query, Context) ->
    case absent(queried(Query), Context) of
        true -> {error, scope};
        false -> present(Query, Context)
    end.

queried({inspect, Path, _Options}) -> Path;
queried({entries, Path}) -> Path;
queried({literals, Path}) -> Path.

%% Whether Path is a path a configured domain serves (erx_schema:served_by/1)
%% on a machine whose boot manifest, as the view gives it, configures no
%% domain of its name, or a path below one (docs/design-live.md, "A path a
%% configured domain serves"). With the view unknown it is never absent. An
%% absent path answers as a path outside the scope does, `{error, scope}`,
%% so a reader the path's visibility refuses learns nothing of what the
%% machine configures.
absent(Path, #{configured := Configured}) ->
    case {erx_schema:served_by(Path), Configured} of
        {none, _Configured} -> false;
        {{ok, _Name}, unknown} -> false;
        {{ok, Name}, Names} -> not lists:member(Name, Names)
    end.

present({entries, [processes]}, Context) ->
    processes(Context);
present({inspect, [processes] = Path, _Options}, Context) ->
    erx_inspector:listing(Path, processes(Context));
present({entries, [domains]}, Context) ->
    domains(Context);
present({inspect, [domains] = Path, _Options}, Context) ->
    erx_inspector:children(Path, listed(Context));
present({inspect, Path, Options}, #{scope := Scope, self := Self} = Context) ->
    case route(Path, Context) of
        {agent, Domain} -> remote(Path, Options, Domain, Context);
        {root_object, Domain, Object} -> root_object(Domain, Object, Context);
        {served, Name} -> served(Path, Options, Name, Context);
        local when Path =:= [domains, Self] -> domain_record(Self, Context);
        local -> erx_inspector:inspect(Path, Scope, Options)
    end;
present({entries, Path}, #{scope := Scope}) ->
    erx_inspector:entries(Path, Scope);
present({literals, Path}, #{scope := Scope} = Context) ->
    erx_inspector:literals(Path, Scope, fun(Child) -> exists(Child, Context) end).

%% Whether the literal path Path, which the scope reaches, names something
%% where the query would answer it, decided before anything is collected:
%% a domain's group or budget while the view holds the domain living
%% (root_object/3), every other path as the core decides it
%% (erx_inspector:collects/1). route/2 sends a domain's agent only a
%% process's or a domain's own record, neither a literal path; one would be
%% the agent's domain's while the view holds it living. A served path names
%% something unless it is absent from this machine (absent/2): its record,
%% or a stand-in's while no agent answers (served/4).
exists(Path, Context) ->
    not absent(Path, Context) andalso
        case route(Path, Context) of
            {root_object, Domain, _Object} -> living(Domain, Context);
            {agent, Domain} -> living(Domain, Context);
            {served, _Name} -> true;
            local -> erx_inspector:collects(Path)
        end.

%% Where Path, within the scope, is answered when another runtime than this
%% one knows it:
%% * {agent, D}: a process or a domain's record, its runtime attributes
%%   from D's agent (remote/4);
%% * {root_object, D, Object}: a domain's group or budget, the root's
%%   objects, collected here (root_object/3);
%% * {served, Name}: a path the configured domain Name serves, from the agent
%%   of its living incarnation (served/4), on a machine where it is not
%%   absent (absent/2, decided before any route);
%% * local: every other path, and every path outside the scope, by the core.
route(Path, #{scope := Scope, self := Self}) ->
    Reachable = erx_inspector:declared_reachable(Path, erx_schema:resolve(Path), Scope),
    case {Path, Reachable, erx_schema:served_by(Path)} of
        {_Path, {ok, _Owner}, {ok, Name}} -> {served, Name};
        {[processes, {pid, Domain, _, _}], {ok, _Owner}, none} when Domain =/= Self -> {agent, Domain};
        {[domains, Domain], {ok, _Owner}, none} when Domain =/= Self -> {agent, Domain};
        {[domains, Domain, Object], {ok, _Owner}, none} when Domain =/= Self, Object =:= group orelse Object =:= budget ->
            {root_object, Domain, Object};
        _ -> local
    end.

%% Domain's group or budget as the scope sees it, while the view holds the
%% domain living; any other domain names nothing. With the view unknown no
%% domain is known to live, so it names nothing either.
root_object(Domain, Object, #{kernel := Kernel} = Context) ->
    case living(Domain, Context) of
        true -> {ok, scoped(Kernel(Object, Domain), Domain, Context)};
        false -> {error, scope}
    end.

%% Whether the view holds Domain living: listed, and not ended.
living(Domain, #{domains := Domains}) ->
    case lists:keyfind(Domain, 1, Domains) of
        {Domain, Agent, _Service} -> Agent =/= ended;
        false -> false
    end.

kernel_record(group, Domain) -> erx_kernel_records:group(Domain);
kernel_record(budget, Domain) -> erx_kernel_records:budget(Domain).

%% The record of Path of another domain: its runtime attributes from the
%% domain's agent, the rest given here. A domain the view does not hold, or
%% one that ended, names nothing; one without an agent, or any domain when
%% the view is unknown, has every runtime attribute unknown.
remote(Path, Options, Domain, #{domains := Domains, known := Known} = Context) ->
    case lists:keyfind(Domain, 1, Domains) of
        false when not Known -> standin(Path, {Domain, none}, unknown, Context);
        false -> {error, scope};
        {Domain, ended, _Service} -> {error, scope};
        {Domain, none, Service} -> standin(Path, {Domain, Service}, unknown, Context);
        {Domain, Agent, Service} ->
            Query = {inspect, Path, maps:with([offset], Options)},
            asked(Path, {Domain, Service}, checked(Query, Domain, ask(Agent, Domain, Query, Context)), Context)
    end.

%% The record of Path, which the configured domain Name serves, from the agent
%% of its living incarnation (docs/design-live.md, "A path a configured domain
%% serves"). That incarnation is found in the whole machine's view whatever
%% the scope, since the path's visibility has already decided that the reader
%% reaches it; a domain of that name started on request or as a session is
%% never asked. With no living incarnation of the configured row, each
%% runtime attribute is unavailable; with no agent yet, or the view
%% unknown, unknown.
served(Path, Options, Name, #{machine := Machine} = Context) ->
    case serving(Name, Machine()) of
        unknown -> standin(Path, {none, served}, unknown, Context);
        none -> standin(Path, {none, served}, {error, unavailable}, Context);
        {Domain, none} -> standin(Path, {Domain, served}, unknown, Context);
        {Domain, Agent} ->
            Query = {inspect, Path, maps:with([offset], Options)},
            asked(Path, {Domain, served}, checked(Query, Domain, ask(Agent, Domain, Query, Context)), Context)
    end.

%% The living incarnation of the configured domain Name in the view, with its
%% agent or none; a configured row runs one domain at a time.
serving(Name, {ok, #{domains := View}}) ->
    case [{Id, Agent} || {Id, Agent, #{name := Named, configured := true}} <- View, Named =:= Name] of
        [Living | _] -> Living;
        [] -> none
    end;
serving(_Name, unavailable) ->
    unknown.

%% An agent's answer for Path of Of, a domain and the service's report of it,
%% or `served` for a path the domain serves.
asked(_Path, Of, {answer, {ok, Record}}, Context) ->
    {ok, of_scoped(given(Record, Of), Of, Context)};
asked(_Path, _Of, {answer, {error, Reason}}, _Context) when Reason =:= scope; Reason =:= unsupported ->
    {error, Reason};
asked(Path, Of, {answer, {error, failed}}, Context) ->
    standin(Path, Of, {error, failed}, Context);
asked(Path, Of, {timeout, Status}, Context) ->
    standin(Path, Of, Status, Context);
asked(Path, Of, invalid, Context) ->
    standin(Path, Of, {error, invalid}, Context).

%% The record of Path with each runtime attribute Status, as when its agent
%% did not answer. Its children are the literals the schema declares, or,
%% where its child is a variable segment, `{partial, []}`: no value of it known.
standin(Path, Of, Status, Context) ->
    {ok, #{kind := Kind, children := Children}} = erx_schema:resolve(Path),
    {ok, Keys} = erx_schema:attributes(Kind),
    Runtime = maps:from_list([{Key, {runtime, Status}} || Key <- Keys, runtime_reports(Kind, Key)]),
    Record = #{schema => erx_schema:schema(), path => Path, kind => Kind, id => lists:last(Path),
               attrs => Runtime, children => standin_children(Children)},
    {ok, of_scoped(given(Record, Of), Of, Context)}.

standin_children({literals, Literals}) -> Literals;
standin_children({variable, _Descriptor}) -> {partial, []}.

%% Record as the scope sees it: a served path is a top-level path, which the
%% machine owns, and any other is its domain's.
of_scoped(Record, {_Domain, served}, #{scope := Scope}) ->
    erx_inspector:scoped(Record, machine, Scope);
of_scoped(Record, {Domain, _Service}, Context) ->
    scoped(Record, Domain, Context).

%% The system domain's own record as this runtime's core collected it, with
%% the name, principal and state of the domain service's report of it
%% (erx_inspector:system_report/0), each unknown when the service did not
%% answer and unsupported where the report has none; with no report, as in
%% a host runtime, the record stays as the core gave it.
own({ok, #{attrs := Attrs} = Record}, #{self := Self, system := System} = Context) ->
    case System() of
        none ->
            {ok, Record};
        Report ->
            Given = maps:from_list([{Key, reported(Key, Report)} || Key <- [name, principal, state]]),
            {ok, scoped(Record#{attrs := maps:merge(Attrs, Given)}, Self, Context)}
    end;
own(Refused, _Context) ->
    Refused.

reported(Key, {ok, Report}) ->
    case maps:find(Key, Report) of
        {ok, Value} -> {service, {ok, Value}};
        error -> {service, unsupported}
    end;
reported(_Key, unavailable) ->
    {service, unknown}.

%% Record with the attributes no runtime reports given here, for Of, the
%% domain and the domain service's report of it, none when the view gives
%% none (an unknown view, or a process's record): a process's domain is the
%% one its proc_id() names, a domain's name, principal and state are the
%% service's, unknown when the view is, and the rest are `unsupported` for
%% another domain (TODO.md, the query worker's `[domains, D]`).
given(#{kind := Kind, attrs := Attrs} = Record, Of) ->
    {ok, Keys} = erx_schema:attributes(Kind),
    Given = maps:from_list([{Key, local(Kind, Key, Of)} || Key <- Keys, not runtime_reports(Kind, Key)]),
    Record#{attrs := maps:merge(Attrs, Given)}.

local(process, domain, {Domain, _Service}) ->
    {service, {ok, Domain}};
local(domain, Key, {_Domain, Service}) when Key =:= name; Key =:= principal; Key =:= state ->
    case Service of
        #{Key := Value} -> {service, {ok, Value}};
        none -> {service, unknown}
    end;
local(Kind, Key, _Of) ->
    {ok, #{reporters := [Reporter | _]}} = erx_schema:attribute(Kind, Key),
    {Reporter, unsupported}.

scoped(Record, Domain, #{scope := Scope}) ->
    erx_inspector:scoped(Record, {domain, Domain}, Scope).

%% The processes listing across the scope: this runtime's own, then each
%% other living domain's from its agent, one at a time, while the page has
%% room. A domain without an agent, an answer not taken, a partial answer
%% and an unknown view each make the listing partial.
processes(#{scope := Scope, domains := Domains, self := Self, known := Known} = Context) ->
    {Status, Local} = erx_inspector:entries([processes], Scope),
    Start = {status(Status =:= ok andalso Known), erx_inspector:page_add(Local, erx_inspector:page())},
    Others = [{Domain, Agent} || {Domain, Agent, _Service} <- Domains, Domain =/= Self, Agent =/= ended],
    {Listing, Page} = lists:foldl(fun(Other, Acc) -> gather(Other, Acc, Context) end, Start, Others),
    erx_inspector:page_entries(Page, Listing).

gather({Domain, Agent}, {Status, Page}, Context) ->
    case erx_inspector:page_full(Page) orelse Agent =:= none of
        true -> {partial, Page};
        false -> merge(Domain, ask(Agent, Domain, {entries, [processes]}, Context), {Status, Page}, Context)
    end.

%% An agent's listing merged into the page record by record as it is taken,
%% each as the scope sees it; what does not fit is dropped with the answer,
%% and an answer with any record not taken leaves the page as it was.
merge(Domain, {answer, Answer}, {Status, Page}, Context) ->
    Seen = fun(Record) -> scoped(given(Record, {Domain, none}), Domain, Context) end,
    case entries_taken(Domain, Answer, Seen, Page) of
        {ok, Answered, Merged} -> {status(Status =:= ok andalso Answered =:= ok), Merged};
        invalid -> {partial, Page}
    end;
merge(_Domain, _Missed, {_Status, Page}, _Context) ->
    {partial, Page}.

status(true) -> ok;
status(false) -> partial.

%% The domains the listing holds, the one source of its ids and its
%% entries: this runtime's own domain when the scope reaches it, then each
%% other living domain of the view in id order, at most a page of them;
%% partial when the view is unknown or the page cut it.
listed(#{scope := Scope, domains := Domains, self := Self, known := Known}) ->
    Path = [domains, Self],
    Own = [Self || {ok, _Owner} <- [erx_inspector:declared_reachable(Path, erx_schema:resolve(Path), Scope)]],
    {Cut, Ids} = first_page(Own ++ [Domain || {Domain, Agent, _Service} <- Domains, Domain =/= Self, Agent =/= ended]),
    {status(Known andalso Cut =:= ok), Ids}.

first_page(Ids) when length(Ids) =< ?ERX_INSPECT_PAGE_MAX -> {ok, Ids};
first_page(Ids) -> {partial, lists:sublist(Ids, ?ERX_INSPECT_PAGE_MAX)}.

%% The records of the domains listing (listed/1) as the scope sees them,
%% each asked as [domains, D] is, while the page has room. A record whose
%% agent did not answer carries that in its runtime attributes' statuses;
%% a full page and a domain whose record is refused make the listing
%% partial.
domains(Context) ->
    {Status, Ids} = listed(Context),
    {Listing, Page} = lists:foldl(fun(Domain, Acc) -> domain_entry(Domain, Acc, Context) end,
                                  {Status, erx_inspector:page()}, Ids),
    erx_inspector:page_entries(Page, Listing).

domain_entry(Domain, {Status, Page}, Context) ->
    case erx_inspector:page_full(Page) of
        true -> {partial, Page};
        false -> domain_taken(domain_record(Domain, Context), {Status, Page})
    end.

%% This runtime's own domain's record from the core, another's as remote/4 gives it.
domain_record(Self, #{self := Self, scope := Scope} = Context) ->
    own(erx_inspector:inspect([domains, Self], Scope, #{}), Context);
domain_record(Domain, Context) ->
    remote([domains, Domain], #{}, Domain, Context).

domain_taken({ok, Record}, {Status, Page}) -> {Status, erx_inspector:page_add([Record], Page)};
domain_taken({error, _Reason}, {_Status, Page}) -> {partial, Page}.

%% Asks Agent of Domain Query and waits for its answer, within the agent's
%% wait and the query's deadline: `{answer, Answer}`, not yet checked, or
%% `{timeout, Status}`, Status the attribute status a missed answer gives.
ask(Agent, Domain, Query, #{until := Until, query_max := QueryMax, agent_wait := Wait, owner := Owner}) ->
    case Until - clock() of
        Left when Left =< 0 ->
            {timeout, {timeout, QueryMax}};
        Left ->
            Alias = alias([reply]),
            Agent ! {erx_inspect_ask, Alias, Query},
            {Bound, Status} = case Left < Wait of
                                  true -> {Left, {timeout, QueryMax}};
                                  false -> {Wait, {timeout, Wait}}
                              end,
            sized(await_answer(Domain, Alias, Owner, clock() + Bound, Status), Status)
    end.

%% Takes the next message whatever it is, and keeps it only when it is the
%% answer of Domain to Alias; so the worker never scans its queue, and holds
%% nothing it does not want. The end of its owner ends the worker.
await_answer(Domain, Alias, Owner, Until, Status) ->
    receive
        {erx_origin, Domain, {Alias, Answer}} ->
            {answer, Answer};
        {'DOWN', Owner, process, _Pid, _Reason} ->
            exit(normal);
        _Dropped ->
            case clock() >= Until of
                true -> unalias(Alias), {timeout, Status};
                false -> await_answer(Domain, Alias, Owner, Until, Status)
            end
    after max(0, Until - clock()) ->
        unalias(Alias),
        {timeout, Status}
    end.

%% An answer past the worker's request limit is dropped as the funnel
%% would drop it, and so reads as a timeout.
sized({answer, Answer} = Answered, Status) ->
    case erts_debug:flat_size(Answer) =< ?ERX_INSPECT_MESSAGE_HEAP_MIN of
        true -> Answered;
        false -> {timeout, Status}
    end;
sized(Timeout, _Status) ->
    Timeout.

%% An answer as check/3 takes it.
checked(Query, Domain, {answer, Answer}) ->
    case check(Query, Domain, Answer) of
        {ok, Taken} -> {answer, Taken};
        invalid -> invalid
    end;
checked(_Query, _Domain, Missed) ->
    Missed.

%%% What the worker believes: a pure check.

-doc """
Answer as the worker takes it from the agent of Domain asked Query, or
`invalid` when it disagrees with the question (docs/design-live.md, "What
the inspector believes"). A record is taken only when its path is the one
asked, or for `entries [processes]` a process of Domain; its id is its
path's last segment; its attributes are ones `runtime` may report, marked
`runtime`; and it passes erx_schema:validate_record/1. Every `proc_id()`
of another domain is dropped from a taken record's attributes (owned/2).
An error answer is taken as `scope`, `unsupported` or `failed`.
""".
-spec check(query(), non_neg_integer(), term()) -> {ok, answer()} | invalid.
check({inspect, Path, _Options}, Domain, {ok, Record}) ->
    case bound(Record, fun(P) -> P =:= Path end, Domain) of
        {ok, Taken} -> {ok, {ok, Taken}};
        invalid -> invalid
    end;
check(_Query, _Domain, {error, Reason}) when Reason =:= scope; Reason =:= unsupported; Reason =:= failed ->
    {ok, {error, Reason}};
check({entries, [processes]}, Domain, Answer) ->
    case entries_taken(Domain, Answer, fun(Record) -> Record end, erx_inspector:page()) of
        {ok, Status, Page} -> {ok, erx_inspector:page_entries(Page, Status)};
        invalid -> invalid
    end;
check(_Query, _Domain, _Answer) ->
    invalid.

%% The `entries [processes]` answer of Domain taken into Page, each record
%% as Seen makes it once it is taken: `{ok, Status, Page1}`, Status what
%% the answer said of itself, or `invalid` when any record is not taken.
%% So the worker holds the page and the one answer, never a second copy.
entries_taken(_Domain, {error, Reason}, _Seen, Page)
  when Reason =:= scope; Reason =:= unsupported; Reason =:= failed ->
    {ok, partial, Page};
entries_taken(Domain, {Status, Records}, Seen, Page) when Status =:= ok; Status =:= partial ->
    IsEntry = fun([processes, {pid, D, _, _}]) -> D =:= Domain;
                 (_Path) -> false
              end,
    case taken_into(Records, IsEntry, Domain, Seen, Page, 0) of
        {ok, Page1} -> {ok, Status, Page1};
        invalid -> invalid
    end;
entries_taken(_Domain, _Answer, _Seen, _Page) ->
    invalid.

%% A listing's records, a proper list of at most a page, each bound and
%% added; a record past the page's room is still checked, then dropped.
taken_into([], _IsPath, _Domain, _Seen, Page, _Count) ->
    {ok, Page};
taken_into([Record | Rest], IsPath, Domain, Seen, Page, Count) when Count < ?ERX_INSPECT_PAGE_MAX ->
    case bound(Record, IsPath, Domain) of
        {ok, Taken} -> taken_into(Rest, IsPath, Domain, Seen, erx_inspector:page_add([Seen(Taken)], Page), Count + 1);
        invalid -> invalid
    end;
taken_into(_Records, _IsPath, _Domain, _Seen, _Page, _Count) ->
    invalid.

bound(#{path := Path, id := Id, attrs := Attrs} = Record, IsPath, Domain) when is_map(Attrs), is_list(Path) ->
    case IsPath(Path) andalso Path =/= [] andalso Id =:= lists:last(Path) of
        true -> validated(Record#{attrs := maps:map(fun runtime/2, Attrs)}, Domain);
        false -> invalid
    end;
bound(_Record, _IsPath, _Domain) ->
    invalid.

%% An attribute as the worker takes it: reported by runtime, whatever the
%% frame says; a value of no reporter's shape is refused by the validation.
runtime(_Key, {_Reporter, Value}) -> {runtime, Value};
runtime(_Key, Malformed) -> Malformed.

validated(Record, Domain) ->
    case erx_schema:validate_record(Record) of
        {ok, #{attrs := Attrs} = Valid} ->
            {ok, Valid#{attrs := maps:map(fun(_Key, {runtime, Value}) -> {runtime, owned(Value, Domain)} end,
                                          Attrs)}};
        {error, _Reason} ->
            invalid
    end.

-doc """
An attribute's value with every `proc_id()` of a domain other than Domain
dropped: from a list, the elements that hold one, leaving the rest
`partial`; any other value that holds one becomes `unknown`.
""".
-spec owned(erx_schema:value(), non_neg_integer()) -> erx_schema:value().
owned({Status, List}, Domain) when (Status =:= ok orelse Status =:= partial), is_list(List) ->
    case [Element || Element <- List, not foreign(Element, Domain)] of
        List -> {Status, List};
        Kept -> {partial, Kept}
    end;
owned({Status, Term} = Value, Domain) when Status =:= ok; Status =:= partial ->
    case foreign(Term, Domain) of
        true -> unknown;
        false -> Value
    end;
owned(Value, _Domain) ->
    Value.

%% Whether Term holds a proc_id() of a domain other than Domain anywhere.
%% A value the schema validated is of bounded depth.
foreign({pid, D, N, S}, Domain) when is_integer(D), is_integer(N), is_integer(S) -> D =/= Domain;
foreign(Tuple, Domain) when is_tuple(Tuple) -> foreign(tuple_to_list(Tuple), Domain);
foreign([Head | Tail], Domain) -> foreign(Head, Domain) orelse foreign(Tail, Domain);
foreign(Map, Domain) when is_map(Map) -> foreign(maps:to_list(Map), Domain);
foreign(_Term, _Domain) -> false.

runtime_reports(Kind, Key) ->
    {ok, #{reporters := Reporters}} = erx_schema:attribute(Kind, Key),
    lists:member(runtime, Reporters).

%% The answer to Query as it leaves: every record validated whole (V10). A
%% record that fails is a fault of the inspector's: a listing drops it and
%% is partial, and a single record is {error, failed}. A literals answer
%% holds no record, only literals the schema declares.
leaving({literals, _Path}, Answer) ->
    Answer;
leaving(_Query, {ok, Record}) when is_map(Record) ->
    case erx_schema:validate_record(Record) of
        {ok, Valid} -> {ok, Valid};
        {error, _Reason} -> {error, failed}
    end;
leaving(_Query, {Status, Records}) when is_list(Records) ->
    Valid = [Record || Record <- Records, element(1, erx_schema:validate_record(Record)) =:= ok],
    case length(Valid) =:= length(Records) of
        true -> {Status, Valid};
        false -> {partial, Valid}
    end;
leaving(_Query, {error, _Reason} = Error) ->
    Error.

clock() ->
    erlang:monotonic_time(millisecond).
