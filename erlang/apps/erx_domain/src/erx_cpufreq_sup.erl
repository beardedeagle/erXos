%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_cpufreq_sup).
-moduledoc """
The CPU frequency service's supervisor (docs/design-frequency.md,
"Concurrency and failure"): the keeper of its table, erx_cpufreq_keeper,
then the service, erx_cpufreq. It restarts the service alone when the
service ends, and both when the keeper does, so a restarted service finds
the table the keeper kept. Its intensity allows each child one restart in
?PERIOD_S seconds; a service that cannot stay up ends the supervisor, as
any system service's does (docs/design-system.md, "System services").
""".
-behaviour(supervisor).

-export([start_link/0, start_link/1, init/1]).

-define(PERIOD_S, 5).

-doc "Starts the keeper and the service on the manifest's clocks.".
-spec start_link() -> supervisor:startlink_ret().
start_link() ->
    start_link(#{driver => erx_cpufreq_vc}).

-doc "Starts the keeper and the service with Args, as erx_cpufreq:start_link/1 takes them.".
-spec start_link(map()) -> supervisor:startlink_ret().
start_link(Args) ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, Args).

init(Args) ->
    Keeper = #{id => erx_cpufreq_keeper, start => {erx_cpufreq_keeper, start_link, []},
               restart => permanent, shutdown => 5000, type => worker, modules => [erx_cpufreq_keeper]},
    Service = #{id => erx_cpufreq, start => {erx_cpufreq, start_link, [Args]},
                restart => permanent, shutdown => 5000, type => worker, modules => [erx_cpufreq]},
    {ok, {#{strategy => rest_for_one, intensity => 2, period => ?PERIOD_S}, [Keeper, Service]}}.
