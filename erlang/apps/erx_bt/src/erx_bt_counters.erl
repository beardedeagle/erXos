%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_bt_counters).
-moduledoc """
The Bluetooth domain's counters (docs/design-bluetooth.md, "Inspection", "Where the
counters live"): one `counters` array whose life is the domain's incarnation.

* `erx_bt_sup` makes it, with start/0, before its first child starts, and publishes it in
  this runtime with itself as its keeper, so a link that ends, or a controller process
  that restarts within the incarnation, loses none of the counts. The end of
  `erx_bt_sup` ends the domain, so the next incarnation starts every counter at zero.
* A counter is one of counter(): the framing errors the controller process meets, the
  events it drops, the frames a link drops, the answers a link refuses at a full queue,
  and the failed pairings by reason. Each counts at its event with add/1, in the process
  that sees it: the controller process before a framing error stops it, a link performing
  its core's `{count, Counter}` action, the pairing window's process performing its
  core's. A process run outside the stack, as in its own tests, has no array and counts
  nowhere.
* Each counter's index is derived from the schema: a scalar counter's is its attribute's
  position in the `bt` kind (erx_schema:attributes/1), and a failed pairing's reason
  follows every attribute, at its position in the reasons of the `failed_pairings`
  attribute's type, abi/formats/bluetooth.txt's bt_pair_reason.
* A `counters` value is signed 64-bit and wraps. read/0 shows one that has passed 2^63 - 1,
  and so reads below zero, as `{partial, 2^63 - 1}`, at least that many (attrs/1); a
  `failed_pairings` list holding such a count is partial the same way. Nothing a peer
  sends can make a count fail: add/1 is one atomic add, and wrapping back to zero would
  take 2^64 events.
""".

-export([start/0, add/1, read/0, attrs/1, names/0]).
-export_type([counter/0]).

-type reason() :: erx_bt_pair:reason().
-type counter() :: framing_errors | dropped_events | dropped_frames | refused_pdus
                 | {failed_pairings, reason()}.
%% The published array: its keeper, the array and each counter's index in it.
-type published() :: #{keeper := pid(), counters := counters:counters_ref(), layout := #{counter() => pos_integer()}}.

-define(SCALARS, [framing_errors, dropped_events, dropped_frames, refused_pdus]).
-define(MAX, 16#7FFFFFFFFFFFFFFF).

-doc """
Makes this incarnation's counters, every one zero, kept by the calling process, which is
`erx_bt_sup`, and publishes them in this runtime for add/1 and read/0.
""".
-spec start() -> ok.
start() ->
    Layout = layout(),
    Published = #{keeper => self(), counters => counters:new(lists:max(maps:values(Layout)), [write_concurrency]),
                  layout => Layout},
    persistent_term:put(?MODULE, Published).

%% The array this runtime publishes, or none.
-spec published() -> published() | none.
published() -> persistent_term:get(?MODULE, none).

-doc "Counts one Counter's event; nothing where no array is published.".
-spec add(counter()) -> ok.
add(Counter) ->
    case published() of
        #{counters := Counters, layout := #{Counter := Index}} -> counters:add(Counters, Index, 1);
        none -> ok
    end.

-doc """
The keeper and the counters' attributes of the `bt` kind, read once, or `none` where no
array is published.
""".
-spec read() -> {ok, pid(), #{atom() => erx_schema:value()}} | none.
read() ->
    case published() of
        #{keeper := Keeper, counters := Counters, layout := Layout} ->
            {ok, Keeper, attrs(#{Counter => counters:get(Counters, Index) || Counter := Index <- Layout})};
        none ->
            none
    end.

-doc """
The counters' attributes from Raw, each counter's value as the array holds it: a scalar
as `{ok, N}`, or `{partial, 2^63 - 1}` once it has wrapped below zero, and
`failed_pairings` as the reasons that have a count, in the schema's order, partial when
one of them has wrapped.
""".
-spec attrs(#{counter() => integer()}) -> #{atom() => erx_schema:value()}.
attrs(Raw) ->
    Failures = [{Reason, shown(maps:get({failed_pairings, Reason}, Raw))} || Reason <- reasons(),
                                                                            maps:get({failed_pairings, Reason}, Raw) =/= 0],
    Status = case lists:any(fun({_Reason, {Shown, _N}}) -> Shown =:= partial end, Failures) of
                 true -> partial;
                 false -> ok
             end,
    Scalars = #{Counter => shown(maps:get(Counter, Raw)) || Counter <- ?SCALARS},
    Scalars#{failed_pairings => {Status, [{Reason, N} || {Reason, {_Shown, N}} <- Failures]}}.

-doc "The counters' attributes of the `bt` kind.".
-spec names() -> [atom()].
names() -> ?SCALARS ++ [failed_pairings].

shown(N) when N < 0 -> {partial, ?MAX};
shown(N) -> {ok, N}.

layout() ->
    {ok, Attrs} = erx_schema:attributes(bt),
    Base = length(Attrs),
    Scalars = #{Counter => index(Counter, Attrs) || Counter <- ?SCALARS},
    Reasons = lists:enumerate(Base + 1, reasons()),
    maps:merge(Scalars, #{{failed_pairings, Reason} => Index || {Index, Reason} <- Reasons}).

index(Counter, Attrs) ->
    {Index, Counter} = lists:keyfind(Counter, 2, lists:enumerate(Attrs)),
    Index.

reasons() ->
    {ok, #{type := {type, Failures}}} = erx_schema:attribute(bt, failed_pairings),
    {ok, {list, {type, Failure}, _Max}} = erx_schema:type(Failures),
    {ok, {tuple, [{atoms, Reasons}, _Count]}} = erx_schema:type(Failure),
    Reasons.
