%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_cpufreq_records).
-moduledoc """
The collector of `[cpufreq]` and `[cpufreq, Clock]`, the CPU clocks'
records (docs/design-frequency.md, "The inspection record"), which
`/proc/cpufreq/CLOCK/status` shows to every scope.

* Each clock's record is the frequency service's state of it, as
  erx_cpufreq:clocks/1 answers it in this runtime, every attribute
  reported by `service`. A value the service holds as a status
  (`unknown` before the clock is described or before the platform's
  first answer, `unsupported`, `{timeout, Ms}`, `{error, Reason}`) is that
  status; any other is the value.
* A runtime with no frequency service, erx_cpufreq absent or not running,
  answers `{error, unsupported}`, and a service that exits or does not
  answer within inspect_agent_wait milliseconds `{error, failed}`, for
  the listing and for every clock alike.
* A machine whose manifest lists no CPU clock has a service with none,
  so `[cpufreq]` lists nothing.

Every value is an integer, an atom or a list or tuple of them, and every
record is checked whole by erx_schema:validate_record/1, so nothing the
platform answered reaches a reader but as a value of the schema's types.
The service is asked in collect/0; the pure core, records/1, takes its
answer as data.
""".

-export([collect/0]).
-export([records/1]).
-export_type([service/0]).

-include("generated/erx_abi.hrl").

%% The frequency service's answer to the collector, or what stands in for it.
-type service() :: {ok, [erx_cpufreq:clock_state()]} | {error, unsupported | failed}.

-doc "Every CPU clock's record, in the manifest's order, from the frequency service of this runtime.".
-spec collect() -> {ok, [erx_schema:record()]} | {error, unsupported | failed}.
collect() ->
    records(service()).

service() ->
    try erx_cpufreq:clocks(?ERX_INSPECT_AGENT_WAIT)
    catch
        error:undef -> {error, unsupported};
        exit:{noproc, _} -> {error, unsupported};
        exit:_ -> {error, failed}
    end.

-doc """
The records of Service's clocks, erx_cpufreq:clocks/1's answer or what
stands in for it, each checked whole by erx_schema:validate_record/1.
""".
-spec records(service()) -> {ok, [erx_schema:record()]} | {error, unsupported | failed}.
records({ok, Clocks}) -> {ok, [record(Clock) || Clock <- Clocks]};
records({error, _Reason} = Error) -> Error.

record(#{name := Name} = Clock) ->
    {ok, Keys} = erx_schema:attributes(cpu_clock),
    Attrs = #{Key => {service, value(maps:get(Key, Clock))} || Key <- Keys},
    {ok, Record} = erx_schema:validate_record(#{schema => erx_schema:schema(), path => [cpufreq, Name],
                                                kind => cpu_clock, id => Name, attrs => Attrs, children => []}),
    Record.

value(unknown) -> unknown;
value(unsupported) -> unsupported;
value({timeout, _Ms} = Status) -> Status;
value({error, _Reason} = Status) -> Status;
value(Value) -> {ok, Value}.
