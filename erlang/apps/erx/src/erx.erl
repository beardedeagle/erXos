%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx).
-moduledoc """
erXos's functions for a person at an Erlang shell in any domain
(docs/design-live.md, "Erlang, in every domain"). Each is a thin entry
to the module that does the work, with that module's authority and no
authority of its own. The exception is call_from/3, the check of a call
from another domain that erx_facet asks, which does its small work itself.
""".

-export([i/0, i/1, inspect/2, source/1, trace/1, trace_stop/1, export/3, exports/1, owner/1,
         limits/0, call_from/3, cap/1, caps/0, caps/1, granted/0, granted/1, app/0]).
-export_type([app_record/0]).

%%% Source lines: erx:source/1.

-doc """
Prints the source lines around a process's current location, or around a
function's first line (erx_source). `{error, unsupported}` when the
module's source cannot be shown, `{error, scope}` for a pid that names no
live process, and `{error, unsupported}` for a pid of another runtime,
whose source only the inspector reaches.
""".
-spec source(pid() | mfa()) -> ok | {error, erx_source:reason()}.
source(Target) ->
    erx_source:print(Target).

%%% The inspector: erx:i/0,1.

-doc """
Prints the machine (erx_inspector:overview/0): the machine's record, the
CPUs, the system domain's group, budget and threads, and the processes,
each value with its reporter, at most 80 columns wide.
""".
-spec i() -> ok.
i() ->
    Sections = erx_inspector:overview(),
    io:put_chars(erx_render:overview(Sections, build(Sections))).

-doc """
Prints the record of Path, a path of abi/inspection.txt such as
`[processes, Pid]` or `[domains, 4, budget]`, each value with its
reporter; a pid alone is its process's path. A pid in Path becomes its
`proc_id()` in this runtime (docs/design-live.md, "Names travel as
data"), so the question holds no name. `{error, scope}` for a path that
names nothing the caller may see, `{error, unsupported}` for one the
inspector cannot collect, `{error, failed}` when the query failed,
`{error, no_facet}` in a domain that holds no inspect facet or whose
facet has ended, and `{error,
badarg}` for a request the facet refuses (erx_inspector:inspect/1).
""".
-spec i([erx_schema:segment() | pid()] | pid()) -> ok | {error, scope | unsupported | invalid | failed | no_facet | badarg}.
i(Pid) when is_pid(Pid) ->
    i([processes, Pid]);
i(Path) ->
    case erx_inspector:inspect(as_data(Path)) of
        {ok, Record} ->
            io:put_chars(erx_render:record(Record, build([{[], erx_inspector:inspect([])}])));
        {error, _Reason} = Error ->
            Error
    end.

-doc """
The record of Path through the caller's inspect facet, as data for a
program to read (docs/design-live.md, "Erlang, in every domain"): what
erx_inspector:inspect/2 answers for Path with each pid in it as its
`proc_id()`, as erx:i/1 asks. Options holds `offset` and `limit`, which
travel with the query, and `timeout`, the caller's own wait in
milliseconds, which is not sent.
""".
-spec inspect([erx_schema:segment() | pid()], map()) -> erx_inspector:answer().
inspect(Path, Options) ->
    erx_inspector:inspect(as_data(Path), Options).

%% Path with each pid in it as its proc_id(), an improper tail kept as it is
%% for the inspector to refuse.
as_data([Pid | Rest]) when is_pid(Pid) -> [erx_inspector:proc_id(Pid) | as_data(Rest)];
as_data([Segment | Rest]) -> [Segment | as_data(Rest)];
as_data(Tail) -> Tail.

%% Which build's projection to show: development only when the kernel
%% reports the machine as a development build.
build(Sections) ->
    case lists:keyfind([], 1, Sections) of
        {[], {ok, #{attrs := #{development := {kernel, {ok, true}}}}}} -> development;
        _ -> release
    end.

%%% The tracer: erx:trace/1 and erx:trace_stop/1.

%% The scope of the caller's trace facet. In Phase 1 every shell runs in the system
%% domain, whose facet is the system shell's, of scope `all`; a session's own facet
%% replaces it when sessions run in their domains.
-define(TRACE_SCOPE, all).

-doc """
Starts a trace of processes, frames or kernel events (erx_trace) that prints one
line per event in the shell, `Spec` as in docs/design-live.md, "Tracing";
`{error, badarg}`, `{error, no_facet}` or `{error, scope}` when it is refused, and
`{error, {failed, Why}}` when the trace process ends before it starts the trace.
""".
-spec trace(term()) -> {ok, reference()} | {error, badarg | no_facet | scope | {failed, term()}}.
trace(Spec) ->
    erx_trace:print(Spec, ?TRACE_SCOPE).

-doc "Ends the trace that erx:trace/1 returned Ref for.".
-spec trace_stop(reference()) -> ok.
trace_stop(Ref) ->
    erx_trace:stop(Ref).

%%% The export table (erx_dist, docs/design-domains.md, "Exports").

-doc """
Sets what the domain `Peer` holds on `Name`, one of this domain's own names
(a live local pid, or the domain's name `{domain, Id}`), to exactly `Rights`:
`send`, `link`, `exit` and `introduce` for a pid, `spawn` for the domain.
`[]` ends the hold. The hold is on the connection the two domains have and
ends with it, so a domain exports again after the two are introduced again.
Returns `{error, badarg}` for any other name, a process that has exited or a
malformed argument, `{error, noconnection}` for a grant to a `Peer` with no
connection with this domain, and `{error, system_limit}` when the export
table is full.
""".
-spec export(pid() | {domain, pos_integer()}, [atom()], pos_integer()) ->
    ok | {error, badarg | noconnection | system_limit}.
export(Name, Rights, Peer) ->
    erx_dist:export(Name, Rights, Peer).

-doc "The peers holding one of this domain's own names, and what each holds.".
-spec exports(pid() | {domain, pos_integer()}) -> [{pos_integer(), [atom()]}].
exports(Name) ->
    erx_dist:exports(Name).

-doc """
The domain id that `Name`, a pid, reference or port, claims: this domain's own
for a local name, and for one from another domain the id its sender wrote into
it, which nothing checks. A message from another domain arrives as
`{erx_origin, D, Msg}`, `D` set by the connection, not by the sender; a message
whose `D` equals the owner of a name the receiver holds came from the domain
that name claims, so a reply sent to a forged name goes to no third domain.
""".
-spec owner(pid() | reference() | port()) -> non_neg_integer().
owner(Name) ->
    erx_dist:owner(Name).

-doc """
The limits the calling domain's runtime applies to every frame from another
domain, as it installed them at its start: a payload of at most `max_frame`
bytes, decoding to at most `max_message_heap` words, nested at most
`funnel_depth` deep.
""".
-spec limits() -> #{max_frame := pos_integer(),
                    max_message_heap := pos_integer(),
                    funnel_depth := pos_integer()}.
limits() ->
    {MaxFrame, MaxMessageHeap, FunnelDepth} = erx_dist:limits(),
    #{max_frame => MaxFrame, max_message_heap => MaxMessageHeap,
      funnel_depth => FunnelDepth}.

-doc """
Whether a call that arrived in domain `D`'s envelope, `{erx_origin, D,
{'$gen_call', From, Request}}`, is `D`'s own: `From` is `{Caller, [alias |
Alias]}`, the reply alias gen:call/3 makes, and `Owner`, `fun owner/1` or a
host test's stand-in for it, gives `D` for both `Caller` and `Alias`.
gen:reply/2 answers at the alias and a server may answer the caller, so a
call either of whose names claims another domain could have a reply go to a
third domain; call_from/3 returns false for such a call, as for a `From` of
any other shape, and calls `Owner` only on a pid and a reference. A true
answer is the caller's guarantee that `From` is `{Pid, [alias | Ref]}`. The
protocol's owner takes the envelope off its own shapes and asks this of the
call it finds inside.
""".
-spec call_from(pos_integer(), term(), fun((pid() | reference()) -> non_neg_integer())) ->
    boolean().
call_from(D, {Caller, [alias | Alias]}, Owner) when is_pid(Caller), is_reference(Alias) ->
    Owner(Caller) =:= D andalso Owner(Alias) =:= D;
call_from(_D, _From, _Owner) ->
    false.

%%% Facets (docs/design-domains.md, "Facets").

-doc """
The facet named `Name` that this domain holds, or `undefined` when it holds
none of that name: one the domain service minted for it when it started, as
its spec's `facets` named it, which init waits for after its ready report,
before any `-eval`, `-s` or `-run` (edit 65), or one a configured domain
minted for it under a facet row of the manifest, installed whenever that
domain is ready and replacing an older pid of the name
(docs/design-system.md, "Facets a configured domain serves"). The system
domain holds only the latter. A facet whose server ended is a dead pid until
the server's next incarnation installs another. The registry, erx_facets,
holds a files facet with its grant's rights (erx_facets:facet/0); this
answers its pid alone. The media domain holds each drive's grant under
`{drive, N}` (erx_facets:name/0; docs/design-drives.md, "The media domain's
drives are its registry's").
""".
-spec cap(erx_facets:name()) -> pid() | undefined.
cap(Name) ->
    true = erx_facets:is_name(Name),
    erx_facets:find(Name).

-doc """
Every facet this domain holds, by name, each as cap/1 finds it. For a
caller that hands on what
the domain holds as a whole, as the command shell builds a session's
facets.
""".
-spec caps() -> #{erx_facets:name() => pid()}.
caps() ->
    erx_facets:pids().

-doc """
The facets caps/0 answers whose service is of the interface numbered
`Interface` in abi/services, such as `?ERX_SERVICE_DURABILITY`: how the
system domain, which has no ready answer and so no granted/1, finds every
grant of one interface it holds, as the ordered end finds each durability
facet (erx_machine).
""".
-spec caps(pos_integer()) -> #{erx_facets:name() => pid()}.
caps(Interface) ->
    erx_facets:pids(Interface).

-doc """
The names of the facets of configured domains the manifest grants this
domain, sorted, as its ready answer named them: each arrives by
installation, so a name here may have no facet yet, and cap/1 finds it once
installed (docs/design-system.md, "Facets a configured domain serves"). A
domain mounts a files facet only where it is granted one
(erx_ns:mount_facets/1). Empty in a domain that has had no ready answer, the
system domain included, which takes its names from the manifest.
""".
-spec granted() -> [atom()].
granted() ->
    [Name || {Name, _Interface} <- grants()].

-doc """
The names granted/0 answers whose service is of the interface numbered
`Interface` in abi/services, such as `?ERX_SERVICE_INPUT`, sorted: how a
domain granted services of several interfaces picks those of one, as a
display picks its input trees from among its grants (docs/design-display.md,
"The display device").
""".
-spec granted(pos_integer()) -> [atom()].
granted(Interface) ->
    [Name || {Name, Of} <- grants(), Of =:= Interface].

%% The ready answer's grants, each {Name, Interface}, as the domain's agent keeps them
%% (erx_connections).
grants() ->
    persistent_term:get({erx, granted}, []).

-doc """
The app's record, as the domain service sends it once the session's namespace
is in place (docs/design-packaging.md, "An app's session"): the place of the
package's file, as the facet whose grant holds it and its names below that
facet's tree, its header's layout, what it starts, as its header declares it,
and whether its program starts with a window, as it does when the app needs a
`windows` service.
""".
-type app_record() :: #{place := {packages | system, [binary()]},
                        layout := erx_verity_tree:layout(),
                        start := erx_pkg_header:start(),
                        window := boolean()}.

-doc """
The app's record, when the domain is an app's session (docs/design-packaging.md,
"An app's session"): its package's place, its header's layout, what it starts
and whether its program has a window, which erx_app reads. The domain service sends it after the ready answer,
once the session's namespace is in place; the connection agent keeps it, and
answers at once if it holds it and else once it comes. `{error, badarg}` in the
system domain; in another domain that is no app's session it never comes.
""".
-spec app() -> {ok, app_record()} | {error, noproc | badarg}.
app() ->
    erx_connections:app().
