%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_starter_row).
-moduledoc """
The supervisor of one enabled row (docs/design-apps.md, "Keeping a
session"): the row's keeper is its one permanent child, and its intensity
is the row's, so OTP's supervisor is the restart policy and no other
exists. A session that ends, for any reason, and a start the domain
service refuses, end the keeper, which is started again; more than
`restarts` ends within `period` seconds end this supervisor with
`shutdown`, and the row is down (erx_starter_sup).
""".
-behaviour(supervisor).

-export([start_link/1, session/1]).
-export([init/1]).
-export_type([row/0, session/0]).

%% What a row's supervisor keeps: whose session (erx_starter_keeper:who()), the start
%% map its keeper hands the domain service, and the intensity.
-type row() :: #{principal := erx_starter_keeper:who(), start := map(),
                 restarts := non_neg_integer(), period := pos_integer()}.

%% Where a row's session stands, as session/1 reads it.
-type session() :: {running, Domain :: pos_integer(), Ends :: non_neg_integer()}
                 | {starting, Ends :: non_neg_integer()} | down.

-spec start_link(row()) -> supervisor:startlink_ret().
start_link(Row) ->
    supervisor:start_link(?MODULE, Row).

-doc """
Where the session that row supervisor Sup keeps stands, read from the processes
that own each fact, so nothing keeps a copy: `{running, Domain, Ends}` once its
keeper holds the session of domain Domain (erx_starter_keeper:domain/1), and
`{starting, Ends}` while the keeper waits for its session's answer, Ends being
the keeper's restarts within the row's period (supervisor:restarts/1); `down` for
a supervisor that ended while it was asked.

Sup answers at once while it runs. It ends in one of three ways:

* at its intensity;
* at the table's stop of the row, which the table makes from the process that
  asks, so it never asks a supervisor it is stopping;
* at the shutdown of the keepers' branch, when the branch's records end.

A supervisor that is ending answers, `down`, only once its keeper's session has
ended: the wait the table's own stop of a row makes, and, in the third case, the
wait held/0's read of the keepers' branch makes already.
""".
-spec session(pid()) -> session().
session(Sup) ->
    try {supervisor:which_child(Sup, keeper), supervisor:restarts(Sup)} of
        {{ok, {keeper, Keeper, worker, _Modules}}, Ends} when is_pid(Keeper) ->
            case erx_starter_keeper:domain(Keeper) of
                {ok, Domain} -> {running, Domain, Ends};
                none -> {starting, Ends}
            end;
        %% Defensive: this supervisor restarts its keeper within its handling of the
        %% keeper's end, and only the table, which is the asker, terminates the child.
        {{ok, {keeper, _NoPid, worker, _Modules}}, Ends} ->
            {starting, Ends}
    catch
        %% The supervisor ended, or crashed, while it was asked: gen_server:call/3
        %% raises every end of the callee in this shape.
        exit:{_Ended, {gen_server, call, _}} -> down
    end.

init(#{principal := Principal, start := Start, restarts := Restarts, period := Period}) ->
    Keeper = #{id => keeper, start => {erx_starter_keeper, start_link, [Principal, Start]},
               %% The keeper ends only once its session has (erx_starter_keeper).
               restart => permanent, shutdown => infinity},
    {ok, {#{strategy => one_for_one, intensity => Restarts, period => Period}, [Keeper]}}.
