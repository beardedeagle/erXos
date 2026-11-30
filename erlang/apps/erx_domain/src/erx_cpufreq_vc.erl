%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_cpufreq_vc).
-moduledoc """
The Raspberry Pi's CPU clock driver (docs/design-frequency.md, "Setting a
level"): the firmware's `arm` clock, set one level at a time through the
device service's firmware worker. A level's set is a row of the manifest's
tables, which the domain library resolves and sends, and its answer is the
tag's 8 bytes: the clock's firmware id and the rate the firmware put in
force, in hertz.

* describe/1 answers from the manifest without asking anything: the
  clock's levels as a list, its sustained level, the service choosing the
  level, the firmware worker as the channel, no least gap, a transition
  time of 0, since the firmware's answer is the result, and the worker's
  deadline, erx_firmware_worker:deadline/0.
* set/3 asks the device service, erx_devices:cpu_clock/2, from a process
  of its own, so the call returns at once, and sends the service
  `{cpufreq_ack, Ref, Result}` with Result answer/2's. A call that times
  out sends nothing: the channel's deadline in erx_cpufreq_core:step/3
  ends that set as `{timeout, DeadlineMs}`. A call that exits otherwise,
  the device service down or ended, is `{error, failed}`.
* read/1 answers `unsupported` for every value: this driver reads no
  sensor, so the record shows what was applied and nothing delivered.

answer/2 decodes the firmware's answer, which is untrusted, into the set's
result the driver seam gives: `{ok, Applied}` with the rate to the nearest
megahertz, `unsupported` for a clock the firmware lacks or a tag it
ignored, `{timeout, 1000}` for the mailbox's 1 s deadline, and `{error, _}`
otherwise. An answer of other than exactly 8 bytes, or for another clock,
is `{error, malformed}`, as is any reply the table does not name.
""".
-behaviour(erx_cpufreq).

-export([describe/1, set/3, read/1]).
-export([answer/2]).

-doc "The clock's description, sent to the caller at once as `{cpufreq_described, Ref, Description}`.".
-spec describe(erx_cpufreq:clock()) -> reference().
describe(#{levels := Levels, sustained := Sustained}) ->
    Ref = make_ref(),
    self() ! {cpufreq_described, Ref,
              #{levels => {list, Levels}, sustained => Sustained, chooser => service,
                channel => firmware_worker, gap_ms => 0, transition_ms => 0,
                deadline_ms => erx_firmware_worker:deadline()}},
    Ref.

-doc "Starts the set of Level on the clock; the result reaches the caller as `{cpufreq_ack, Ref, Result}`.".
-spec set(erx_cpufreq:clock(), erx_cpufreq_core:level(), erx_cpufreq_core:level()) -> reference().
set(#{index := Index, control := Id}, Level, Level) ->
    Service = self(),
    Ref = make_ref(),
    _ = spawn(fun() -> acknowledge(Service, Ref, Id, call(Index, Level)) end),
    Ref.

acknowledge(_Service, _Ref, _Id, no_answer) -> ok;
acknowledge(Service, Ref, Id, Reply) -> Service ! {cpufreq_ack, Ref, answer(Id, Reply)}.

call(Index, Level) ->
    try erx_devices:cpu_clock(Index, Level)
    catch
        exit:{timeout, _} -> no_answer;
        exit:_ -> {error, failed}
    end.

-doc "The clock's reading: nothing this driver can read.".
-spec read(erx_cpufreq:clock()) -> erx_cpufreq:reading().
read(_Clock) ->
    #{taken => unsupported, applied => unsupported, delivered => unsupported, frequency => unsupported,
      limited => unsupported, available => unsupported}.

-doc "The result of a set of the clock whose firmware id is Id, from the firmware's Reply.".
-spec answer(non_neg_integer(), term()) ->
          {ok, erx_cpufreq_core:level()} | unsupported | {timeout, 1000} | {error, malformed | busy | failed}.
answer(Id, {ok, <<Id:32/little, 0:32/little>>}) -> unsupported;
answer(Id, {ok, <<Id:32/little, Hz:32/little>>}) -> {ok, (Hz + 500000) div 1000000};
answer(_Id, {error, enotsup}) -> unsupported;
answer(_Id, {error, eproto}) -> {error, malformed};
answer(_Id, {error, etimedout}) -> {timeout, 1000};
answer(_Id, {error, ebusy}) -> {error, busy};
answer(_Id, {error, failed}) -> {error, failed};
answer(_Id, _Malformed) -> {error, malformed}.
