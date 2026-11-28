%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_shell_namespace).
-moduledoc """
The command namespace (docs/design-shell.md, "Commands"): a map from a
command's name to what it runs, built when a shell starts from the
metadata of the command modules of the releases it holds.

A name resolves, in order, to a builtin of the runner (`cd`, and the job
builtins `jobs`, `fg`, `bg` and `kill`), then to an
Erlang command, a module that implements erx_cmd and declares
`-erx_command(Name)`. Two modules that declare one name leave it
unresolved: it runs nothing, and whatis names both. A name this table
does not hold, and a path, which holds a `/`, are the runner's to try as
a program command from `/bin` (erx_shell_program:find/1) (the
evaluator's functions and its own builtins come before all of these and
never reach the namespace).

build/2 is the pure core: it takes each module's attributes and exports
and checks them, so a module whose metadata is malformed or that does
not export run/2 is left out with a problem naming it, never half
entered. Each entry keeps the facets its `-erx_needs` declares and, of
the library applications its `-erx_needs_apps` declares, those the
release does not ship, for which the runner refuses it before it runs
(tools/lib/erx/command_needs.rb derives which a command must declare).
from_applications/1 reads the metadata of an application's modules,
loading them but running no command body, with the applications the
release ships.
""".

-export([build/1, build/2, from_applications/1, lookup/2, whatis/2, commands/1]).

-export_type([table/0, entry/0, command/0, problem/0]).

-type entry() :: #{name := binary(), module := module(), usage := binary(),
                   needs := [atom()], absent := [atom()]}.
-type command() :: {builtin, cd | jobs | fg | bg | kill} | {erlang, entry()} | {conflict, [module()]}.
-type table() :: #{binary() => command()}.
-type problem() :: {module(), malformed_metadata | no_run}.

%% The runner's builtins: what acts on the runner's own state.
-define(BUILTINS, #{<<"cd">> => {builtin, cd}, <<"jobs">> => {builtin, jobs},
                    <<"fg">> => {builtin, fg}, <<"bg">> => {builtin, bg},
                    <<"kill">> => {builtin, kill}}).

-doc "The table of build/2 where every declared application ships.".
-spec build([{module(), [{atom(), term()}], [{atom(), arity()}]}]) ->
          {table(), [problem()]}.
build(Modules) ->
    build(Modules, [App || {_Module, Attributes, _Exports} <- Modules,
                           App <- lists:append(proplists:get_all_values(erx_needs_apps, Attributes)),
                           is_atom(App)]).

-doc """
The table of the given modules, each with its attributes and exports, in a
release that ships the applications Shipped, and the problems of the
modules left out.
""".
-spec build([{module(), [{atom(), term()}], [{atom(), arity()}]}],
            [atom()]) -> {table(), [problem()]}.
build(Modules, Shipped) ->
    {Entries, Problems} =
        lists:foldl(fun({Module, Attributes, Exports}, {Found, Bad}) ->
                            case entry(Module, Attributes, Exports, Shipped) of
                                none -> {Found, Bad};
                                {ok, Entry} -> {[Entry | Found], Bad};
                                {error, Problem} -> {Found, [{Module, Problem} | Bad]}
                            end
                    end, {[], []}, Modules),
    Erlang = maps:map(fun(_Name, [Entry]) -> {erlang, Entry};
                         (_Name, Entries1) -> {conflict, lists:sort([M || #{module := M} <- Entries1])}
                      end, maps:groups_from_list(fun(#{name := Name}) -> Name end, Entries)),
    {maps:merge(Erlang, ?BUILTINS), lists:reverse(Problems)}.

%% A module's entry, `none` when it declares no command.
entry(Module, Attributes, Exports, Shipped) ->
    case proplists:get_all_values(erx_command, Attributes) of
        [] -> none;
        Names -> checked_entry(Module, Names, Attributes, Exports, Shipped)
    end.

checked_entry(Module, Names, Attributes, Exports, Shipped) ->
    Usage = proplists:get_all_values(erx_usage, Attributes),
    Needs = lists:append(proplists:get_all_values(erx_needs, Attributes)),
    Apps = lists:append(proplists:get_all_values(erx_needs_apps, Attributes)),
    Atoms = fun(List) -> lists:all(fun is_atom/1, List) end,
    %% The compiler keeps `-erx_command(ps).` as {erx_command, [ps]}, and a
    %% string or a list attribute as written.
    case {Names, Usage} of
        {[[Name]], [Line]} when is_atom(Name), is_list(Line) ->
            case io_lib:printable_latin1_list(Line) andalso Atoms(Needs) andalso Atoms(Apps) of
                false -> {error, malformed_metadata};
                true -> exported_entry(Module, Name, Line, Needs, Apps, Exports, Shipped)
            end;
        _ ->
            {error, malformed_metadata}
    end.

exported_entry(Module, Name, Line, Needs, Apps, Exports, Shipped) ->
    case lists:member({run, 2}, Exports) of
        false -> {error, no_run};
        true -> {ok, #{name => atom_to_binary(Name), module => Module,
                       usage => list_to_binary(Line), needs => Needs,
                       absent => Apps -- Shipped}}
    end.

-doc """
The table of the command modules of the given applications, read from
their loaded metadata, with the problems of the modules left out.
""".
-spec from_applications([atom()]) -> {table(), [problem()]}.
from_applications(Applications) ->
    Modules = lists:append([modules(Application) || Application <- Applications]),
    build([{Module, Module:module_info(attributes), Module:module_info(exports)}
           || Module <- Modules, code:ensure_loaded(Module) =:= {module, Module}],
          %% The release ships what its boot script loads: every application
          %% of it, started or not.
          [App || {App, _Description, _Vsn} <- application:loaded_applications()]).

modules(Application) ->
    _ = application:load(Application),
    case application:get_key(Application, modules) of
        {ok, Modules} -> Modules;
        undefined -> []
    end.

-doc "What a name runs: a builtin, an Erlang command, a conflict, or nothing.".
-spec lookup(binary(), table()) -> command() | not_found.
lookup(Name, Table) ->
    case binary:match(Name, <<"/">>) of
        nomatch -> maps:get(Name, Table, not_found);
        _ -> not_found
    end.

-doc "The line whatis prints for a name, or `not_found`.".
-spec whatis(binary(), table()) -> {found, binary()} | not_found.
whatis(Name, Table) ->
    case lookup(Name, Table) of
        {builtin, _} ->
            {found, <<"builtin ", Name/binary>>};
        {erlang, #{module := Module}} ->
            {found, <<Name/binary, ": Erlang command ", (atom_to_binary(Module))/binary>>};
        {conflict, Modules} ->
            Names = lists:join(<<" and ">>, [atom_to_binary(M) || M <- Modules]),
            {found, iolist_to_binary([Name, <<": unresolved, declared by ">>, Names])};
        not_found ->
            not_found
    end.

-doc """
The names of the table's Erlang commands, sorted: the Erlang commands of what
the session's export lists in `/bin` (docs/design-programs.md, "Starting a
program"). A builtin acts on the shell itself and a conflicting name runs
nothing, so neither is listed.
""".
-spec commands(table()) -> [binary()].
commands(Table) ->
    lists:sort([Name || Name := {erlang, _} <- Table]).
