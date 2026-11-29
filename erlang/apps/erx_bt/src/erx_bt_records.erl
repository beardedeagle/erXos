%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_bt_records).
-moduledoc """
The collector of `/proc/bt` in the Bluetooth domain's runtime (docs/design-bluetooth.md,
"Inspection"; docs/design-live.md, "A path a configured domain serves"), which the domain's
inspection agent calls through erx_inspector for the paths the schema marks `served_by bt`.

* `[bt]` is the controller and the counters. The controller's attributes are what
  `erx_bt_hci:facts/1` tells: the stage, the versions Read Local Version Information gave,
  the address Read BD_ADDR gave, and the patch the row names once the bring-up is ready;
  `identity` is the store's identity address; `keeper` and the counters are
  erx_bt_counters's. A value the domain does not know, such as a version before the
  bring-up read it or anything of a controller process that is restarting, is `unknown`;
  one that misses its wait is `{timeout, Wait}`. With no counters published every counter
  and `keeper` read `{error, unavailable}`.
* `[bt, bonds]` and `[bt, bonds, Id]` are the store's bonds: id, identity address and
  level, never a key. A store that cannot read them answers `{error, unavailable}`.
* `[bt, connections]` and the paths below it are `{error, unsupported}`: a connection's
  number, the path's id, is not yet defined (docs/todo-bluetooth.md).

Each source is asked once per answer, the counters first, and each of the two processes
within a third of inspect_agent_wait, so the agent answers within the worker's wait. Every record is checked whole by
erx_schema:validate_record/1; the pure cores, controller/3 and bond/1, take the sources'
answers as data.
""".

-export([collect/1, entries/1]).
-export([controller/3, bond/1]).
-export_type([hci_facts/0]).

-include("generated/erx_abi.hrl").

-define(WAIT, (?ERX_INSPECT_AGENT_WAIT div 3)).

%% The controller process's answer, or what stands in for it.
-type hci_facts() :: {ok, #{core := map(), ready := none | map()}} | unknown | {timeout, pos_integer()}.
-type store_address() :: {ok, <<_:48>>} | unknown | {timeout, pos_integer()}.

-doc "The record of Path, a path below `[bt]` the schema declares.".
-spec collect([erx_schema:segment()]) -> {ok, erx_schema:record()} | {error, scope | unsupported | unavailable}.
collect([bt]) ->
    Counters = erx_bt_counters:read(),
    Hci = ask(fun() -> {ok, erx_bt_hci:facts(?WAIT)} end),
    controller(Hci, ask(fun() -> {ok, erx_bt_store:address(?WAIT)} end), Counters);
collect([bt, bonds] = Path) ->
    erx_inspector:listing(Path, entries(Path));
collect([bt, bonds, Id]) ->
    case entries([bt, bonds]) of
        {ok, Records} ->
            case [Record || #{id := Found} = Record <- Records, Found =:= Id] of
                [Record | _] -> {ok, Record};
                [] -> {error, scope}
            end;
        Error ->
            Error
    end;
collect([bt, connections | _]) ->
    {error, unsupported}.

-doc "The records of the entries of the listing at Path.".
-spec entries([erx_schema:segment()]) -> {ok, [erx_schema:record()]} | {error, unsupported | unavailable}.
entries([bt, bonds]) ->
    case ask(fun() -> erx_bt_store:bonds(?WAIT) end) of
        {ok, Bonds} -> {ok, [bond(Bond) || Bond <- Bonds]};
        _Missed -> {error, unavailable}
    end;
entries(_Path) ->
    {error, unsupported}.

-doc """
The record of `[bt]` from the controller process's facts Hci, the store's identity address
Identity and the counters as erx_bt_counters:read/0 gives them.
""".
-spec controller(hci_facts(), store_address(), {ok, pid(), map()} | none) -> {ok, erx_schema:record()}.
controller(Hci, Identity, Counters) ->
    {Keeper, Counted} = counted(Counters),
    Attrs = maps:merge(hci(Hci), Counted#{identity => address(Identity), keeper => Keeper}),
    {ok, #{children := {literals, Children}}} = erx_schema:resolve([bt]),
    {ok, _} = erx_schema:validate_record(#{schema => erx_schema:schema(), path => [bt], kind => bt, id => bt,
                                           attrs => #{Key => {runtime, Value} || Key := Value <- Attrs},
                                           children => Children}).

-doc "The record of a bond the store keeps: its id, identity address and level, never a key.".
-spec bond(erx_bt_pair:bond()) -> erx_schema:record().
bond(#{id := Id, address := Address, level := Level}) ->
    Attrs = #{id => {ok, Id}, identity => address({ok, Address}), level => {ok, Level}},
    {ok, Record} = erx_schema:validate_record(#{schema => erx_schema:schema(), path => [bt, bonds, Id],
                                                kind => bt_bond, id => Id,
                                                attrs => #{Key => {runtime, Value} || Key := Value <- Attrs},
                                                children => []}),
    Record.

%% The controller's attributes. Before `ready` the stage is `bringup`, the patch not yet
%% applied is unknown, and a fact the bring-up has not read is unknown. The core keeps
%% each fact it read as the bare value the command returned (erx_bt_hci_core:facts/1).
hci({ok, #{core := Core, ready := Ready}}) ->
    Version = maps:get(read_local_version, Core, unknown),
    #{state => {ok, stage(Ready)},
      manufacturer => version(company, Version), hci_version => version(hci_version, Version),
      hci_subversion => version(hci_subversion, Version), lmp_version => version(lmp_version, Version),
      lmp_subversion => version(lmp_subversion, Version),
      patch => patch(Ready, application:get_env(erx_bt, patch)),
      address => address(maps:get(read_bd_addr, Core, unknown))};
hci(Missed) ->
    #{Key => Missed || Key <- [state, manufacturer, hci_version, hci_subversion, lmp_version, lmp_subversion,
                               patch, address]}.

stage(none) -> bringup;
stage(_Ready) -> ready.

version(Key, #{} = Version) -> {ok, maps:get(Key, Version)};
version(_Key, _Unread) -> unknown.

%% The patch file the row names, applied once the bring-up is ready; with no `patch` the
%% controller runs its ROM, and there is no patch to name.
patch(none, _Row) -> unknown;
patch(_Ready, {ok, File}) -> {ok, unicode:characters_to_binary(filename:basename(File))};
patch(_Ready, undefined) -> unsupported.

%% An address the bring-up read, as the core keeps it, or the store's answer.
address(<<_:48>> = Octets) -> {ok, erx_bt_pair:address_text(Octets)};
address({ok, <<_:48>> = Octets}) -> address(Octets);
address(Unknown) -> Unknown.

counted({ok, Keeper, Counted}) ->
    {{ok, erx_inspector:proc_id(Keeper)}, Counted};
counted(none) ->
    {ok, Attrs} = erx_schema:attributes(bt),
    Counters = erx_bt_counters:names(),
    {{error, unavailable}, #{Key => {error, unavailable} || Key <- Attrs, lists:member(Key, Counters)}}.

%% One source's answer within ?WAIT: a process that is not running, as a controller
%% process restarting within the incarnation, is unknown.
ask(Fun) ->
    try Fun()
    catch
        exit:{timeout, _} -> {timeout, ?WAIT};
        exit:_ -> unknown
    end.
