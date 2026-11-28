%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_login_core).
-moduledoc """
The login service's decisions (docs/design-login.md, "A row's states"), pure:
the table of logins, one row per owner, the front end's process a request
came from, and the transitions of the design's table for root_line, the
interface's one operation, each answering the next table and the effects
erx_login carries out. The core reads no clock, makes no reference and sends
nothing.

A row is in one of two states:

* pending, whose one outstanding step, the mint of the line of the console's
  root session, is named by its step id; it keeps the facet's reply address;
* logged in, which is final: the row goes only with its owner.

The session a row's line is minted of is the console's, which the row borrows
and never stops, so no row starts or stops a session.

Every row belongs to the grant it was taken under, and only its owner's
request reaches it: any request of an owner that holds a row, through its own
grant or another's, answers `badarg` and changes nothing, so no grant reaches
another's rows (G1), an owner has at most one call in progress and is answered
a line once in its life. A grant holds at most its `logins` rows: a row is
taken before any effect and refused past the bound (G3).

Each mint is named by a step id, `{step, N}`, from the table's own counter, so
an answer whose id no row holds is dropped: a late answer for an owner that
has gone.
""".

-export([new/0, step/2, rows/1, count/2]).
-export_type([table/0, grant/0, event/0, effect/0, step_id/0]).

-doc """
A grant, as erx_login_facet forwards it: the facet, which names the grant and
which the line is minted with as its opening; the grantee's domain id, for
whom the line is minted; the line the grant mints; and its bound on rows.
""".
-type grant() :: #{facet := pid(), grantee := pos_integer(), line := atom(), logins := pos_integer()}.

-opaque step_id() :: {step, non_neg_integer()}.

-type from() :: term().

-doc """
A request the facet admitted: root_line, with the console's root session as the
service read it before the request reached the core, or none.
""".
-type request() :: {root_line, {ok, Console :: pos_integer()} | none}.

-doc """
What the core reacts to: a request of an owner through a grant, the answer to a
mint, `{ok, Line}` or `{error, Reason}`, and an owner's end.
""".
-type event() :: {request, Owner :: pid(), grant(), from(), request()}
               | {answer, step_id(), term()}
               | {down, Owner :: pid()}.

-doc """
What erx_login carries out: a reply to the facet; a monitor or its removal for
an owner; the mint of a line of the console's root session `Console` for the
grantee, with the facet as its opening; and a log line of a refused mint.
""".
-type effect() :: {reply, from(), term()}
                | {monitor, pid()}
                | {demonitor, pid()}
                | {mint, step_id(), Line :: atom(), Console :: pos_integer(), Grantee :: pos_integer(),
                   Facet :: pid()}
                | {log, mint_refused, Reason :: term()}.

-type row() :: #{state := pending, grant := grant(), step := step_id(), from := from()}
             | #{state := logged_in, grant := grant()}.

-opaque table() :: #{rows := #{pid() => row()}, counts := #{pid() => pos_integer()},
                     next := non_neg_integer()}.

-doc "An empty table.".
-spec new() -> table().
new() -> #{rows => #{}, counts => #{}, next => 0}.

-doc "Each owner's row by its state, for the service's status view and the tests.".
-spec rows(table()) -> #{pid() => pending | logged_in}.
rows(#{rows := Rows}) -> maps:map(fun(_Owner, #{state := State}) -> State end, Rows).

-doc "How many rows the grant of Facet holds.".
-spec count(pid(), table()) -> non_neg_integer().
count(Facet, #{counts := Counts}) -> maps:get(Facet, Counts, 0).

-doc "The next table and the effects of Event, in the order they are carried out.".
-spec step(event(), table()) -> {table(), [effect()]}.
step({request, Owner, Grant, From, Request}, #{rows := Rows} = T) ->
    case Rows of
        #{Owner := _Row} -> {T, [{reply, From, {error, badarg}}]};
        #{} -> request(Owner, Grant, From, Request, T)
    end;
step({answer, Step, Answer}, #{rows := Rows} = T) ->
    case [{Owner, Row} || Owner := #{state := pending, step := S} = Row <- Rows, S =:= Step] of
        [{Owner, Row}] -> answer(Owner, Row, Answer, T);
        [] -> {T, []}
    end;
step({down, Owner}, #{rows := Rows} = T) ->
    case Rows of
        %% A pending row answers its facet, which frees the forward's slot in flight;
        %% the answer goes to a caller that has ended.
        #{Owner := #{state := pending, from := From}} -> {free(Owner, T), [{reply, From, {error, unavailable}}]};
        #{Owner := _Row} -> {free(Owner, T), []};
        #{} -> {T, []}
    end.

%% root_line (docs/design-login.md, "Operations") of an owner that holds no row: the line
%% of the session the console logged root in to, minted for the grantee with the facet as
%% its opening, so it ends with the grant. With no console session it keeps no row, so
%% the owner's next call is answered.
request(Owner, Grant, From, {root_line, {ok, Console}}, T) ->
    case taken(Grant, T) of
        {ok, T1} ->
            #{line := Line, grantee := Grantee, facet := Facet} = Grant,
            {Step, T2} = next_step(T1),
            {put_row(Owner, #{state => pending, grant => Grant, step => Step, from => From}, T2),
             [{monitor, Owner}, {mint, Step, Line, Console, Grantee, Facet}]};
        full ->
            {T, [{reply, From, {error, unavailable}}]}
    end;
request(_Owner, _Grant, From, {root_line, none}, T) ->
    {T, [{reply, From, {error, unavailable}}]}.

%% The answer to a pending row's mint. A refused mint stops nothing: the session is the
%% console's.
answer(Owner, #{from := From, grant := Grant}, {ok, Line}, T) ->
    {put_row(Owner, #{state => logged_in, grant => Grant}, T), [{reply, From, {ok, Line}}]};
answer(Owner, #{from := From}, Refused, T) ->
    {free(Owner, T), [{log, mint_refused, Refused}, {demonitor, Owner}, {reply, From, {error, unavailable}}]}.

%% A new row's place under Grant, within the grant's bound; full past it.
taken(#{facet := Facet, logins := Logins}, #{counts := Counts} = T) ->
    case maps:get(Facet, Counts, 0) of
        Held when Held < Logins -> {ok, T#{counts := Counts#{Facet => Held + 1}}};
        _Full -> full
    end.

put_row(Owner, Row, #{rows := Rows} = T) -> T#{rows := Rows#{Owner => Row}}.

free(Owner, #{rows := Rows, counts := Counts} = T) ->
    #{Owner := #{grant := #{facet := Facet}}} = Rows,
    Counts1 = case maps:get(Facet, Counts) of
                  1 -> maps:remove(Facet, Counts);
                  N -> Counts#{Facet := N - 1}
              end,
    T#{rows := maps:remove(Owner, Rows), counts := Counts1}.

next_step(#{next := N} = T) -> {{step, N}, T#{next := N + 1}}.
