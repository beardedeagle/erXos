%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_usb_pace).
-moduledoc """
The window rule that paces the USB cores' recoveries (docs/design-recovery.md,
"Restarts are paced" and "Every break is admitted"): a port's enumeration
attempts and a function's restarts in the bus core, and the BOT engine's
breaks. Each counts its events over a history that no success clears, so a
device that fails, recovers and serves one request in a loop still meets
its pace.
""".

-export([admit/4]).

-doc """
An event at Now, admitted when fewer than Max of Times, the earlier events' times oldest
first, fell in the last Window ms: `{admitted, Kept}`, Kept those of Times and Now, so it
never holds more than Max however often the event recurs. Otherwise `{refused, At}`, At
the time the oldest of them leaves the window, when the event is admitted.
""".
-spec admit([integer()], integer(), pos_integer(), pos_integer()) -> {admitted, [integer()]} | {refused, integer()}.
admit(Times, Now, Max, Window) ->
    Recent = [T || T <- Times, Now - T < Window],
    case length(Recent) < Max of
        true -> {admitted, Recent ++ [Now]};
        false -> {refused, hd(Recent) + Window}
    end.
