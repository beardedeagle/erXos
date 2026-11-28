%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_driver_hold).
-moduledoc """
A driver's hold (docs/design-recovery.md, "Restarts are paced"): once its start has
returned, a driver process lives at least its hold, whatever ends it but its
supervisor's own stop, so a device that fails at every bring-up restarts its driver at
most once per hold. A driver notes when its start returned with started/0 and, ending
sooner, waits out the rest with wait/2, in `terminate/2` for a crash; the supervisor
above takes its intensity from starts_within/2, so that holds alone never exhaust it.

The hold is on the host's monotonic clock, since what it paces is the supervisor's,
which counts the host's seconds.
""".

-export([started/0, left/2, wait/2, starts_within/2]).

-export_type([started/0]).

-doc "When a driver's start returned, on the host's monotonic clock.".
-opaque started() :: integer().

-doc "The time now, as the moment a driver's start returned.".
-spec started() -> started().
started() ->
    erlang:monotonic_time().

-doc """
Milliseconds until a driver started at Started has lived HoldMs, rounded up so that a
wait of that long never ends short of it; zero or less once it has.
""".
-spec left(started(), pos_integer()) -> integer().
left(Started, HoldMs) ->
    Lived = erlang:convert_time_unit(erlang:monotonic_time() - Started, native, microsecond),
    (HoldMs * 1000 - Lived + 999) div 1000.

-doc "Waits until a driver started at Started has lived HoldMs; at once if it has.".
-spec wait(started(), pos_integer()) -> ok.
wait(Started, HoldMs) ->
    receive after max(left(Started, HoldMs), 0) -> ok end.

-doc """
The most starts of one driver living HoldMs that a supervisor counting restarts over
Period seconds can see, as an intensity that such starts never exceed. OTP's
supervisor keeps a restart while its whole second is within Period of the latest
one's, so the restarts it counts at once span less than `Period + 1` seconds; two
starts are a hold apart at the least, so at most `ceil((Period + 1) s / hold)` of them
fit, and the supervisor gives up only at one more than its intensity.
""".
-spec starts_within(pos_integer(), pos_integer()) -> pos_integer().
starts_within(Period, HoldMs) ->
    ((Period + 1) * 1000 + HoldMs - 1) div HoldMs.
