%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_cpufreq_keeper).
-moduledoc """
The keeper of the CPU frequency service's table (docs/design-frequency.md,
"Bounds", "What outlives the service process"): the one ETS table that
holds what a restarted service must find, each channel's pacing state
(erx_cpufreq_core:pacing/1) and the bounds whose holders outlive the
service. The keeper creates the table and is its heir. take/0 gives it to
the service, and the runtime gives it back to the keeper when the service
ends, however it ends.

The keeper has no other job and reads no input: take/0 is answered only
for the process registered as erx_cpufreq, so no other process of the
system domain can take the table from the service or read it out of the
keeper's hands, and the table is private, so none reads it in place. A
take that comes while the table is still with an ended service's process,
before the runtime handed it back, is answered when it comes back.

The keeper is never restarted (erx_cpufreq:child_specs/1): its end ends
the machine, so any other call is refused and any other message dropped,
and no call, cast or message ends it.
""".
-behaviour(gen_server).

-export([start_link/0, take/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-doc "Starts the keeper, with an empty table.".
-spec start_link() -> {ok, pid()} | {error, term()}.
start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

-doc """
Gives the table to the calling process, which must be the one registered
as erx_cpufreq: `{ok, Table}`, or `{error, refused}` for any other.
""".
-spec take() -> {ok, ets:tid()} | {error, refused}.
take() ->
    gen_server:call(?MODULE, take).

init([]) ->
    Table = ets:new(erx_cpufreq, [set, private, {heir, self(), returned}]),
    {ok, #{table => Table, waiting => none}}.

handle_call(take, {Pid, _Tag} = From, State) ->
    case whereis(erx_cpufreq) =:= Pid of
        false -> {reply, {error, refused}, State};
        true -> {noreply, given(State#{waiting := From})}
    end;
handle_call(_Unknown, _From, State) ->
    {reply, {error, refused}, State}.

handle_cast(_Ignored, State) ->
    {noreply, State}.

handle_info({'ETS-TRANSFER', Table, _From, returned}, #{table := Table} = State) ->
    {noreply, given(State)};
handle_info(_Ignored, State) ->
    {noreply, State}.

%% The table to the waiting service once the keeper holds it. A transfer message can
%% come after the table was given again, so ownership is read here, every time; a
%% service that ended before the table reached it leaves it with the keeper.
given(#{waiting := none} = State) ->
    State;
given(#{table := Table, waiting := {Pid, _Tag} = From} = State) ->
    case ets:info(Table, owner) =:= self() of
        false ->
            State;
        true ->
            try ets:give_away(Table, Pid, taken) of
                true -> gen_server:reply(From, {ok, Table})
            catch
                error:badarg -> ok
            end,
            State#{waiting := none}
    end.
