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

answer/2 decodes that answer, which is the firmware's and untrusted, into
the set's result the driver seam gives: `{ok, Applied}` with the rate to
the nearest megahertz, `unsupported` for a clock the firmware lacks or a
tag it ignored, `{timeout, 1000}` for the mailbox's 1 s deadline, and
`{error, _}` otherwise. An answer of other than exactly 8 bytes, or for
another clock, is `{error, malformed}`, as is any reply the table does not
name. A request the worker never answers is not a reply: the channel's
deadline in erx_cpufreq_core:step/3, erx_firmware_worker:deadline/0, ends
it as `{timeout, 5000}`.
""".

-export([answer/2]).

-doc "The result of a set of the clock whose firmware id is Id, from the firmware's Reply.".
-spec answer(non_neg_integer(), term()) -> erx_cpufreq_core:result().
answer(Id, {ok, <<Id:32/little, 0:32/little>>}) -> unsupported;
answer(Id, {ok, <<Id:32/little, Hz:32/little>>}) -> {ok, (Hz + 500000) div 1000000};
answer(_Id, {error, enotsup}) -> unsupported;
answer(_Id, {error, eproto}) -> {error, malformed};
answer(_Id, {error, etimedout}) -> {timeout, 1000};
answer(_Id, {error, ebusy}) -> {error, busy};
answer(_Id, {error, failed}) -> {error, failed};
answer(_Id, _Malformed) -> {error, malformed}.
