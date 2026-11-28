%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_cmd_umount).
-moduledoc """
`umount DIR`: removes the entry at `DIR` from the domain's namespace
table, over `erx_ns:unmount/1` (docs/design-shell.md, Interfaces;
docs/design-drives.md, "Placing a volume"). It is the session's act alone:
nothing is flushed and nothing ejected, and every other entry reaching the
same tree still does; the server hears of it only when the entry was the
last to hold an image's fid, which erx_ns then clunks.

The name is FreeBSD's and promises less than FreeBSD's umount(8): it
takes one directory, no device and no flags, and a stick is made safe to
pull by its drive's `ctl`, not here. So a path that is no entry, which
`erx_ns` answers `einval`, is refused with a message naming that step,
`echo eject > /media/diskN/ctl`, for the user who meant FreeBSD's umount
of a stick.
""".

-behaviour(erx_cmd).
-erx_command(umount).
-erx_usage("umount DIR").

-export([run/2]).

run(Args, Ctx) ->
    case erx_cmd:getopt(Args, "") of
        {ok, [], [Dir]} -> unmount(Dir, Ctx);
        _ -> {error, usage}
    end.

unmount(Dir, Ctx) ->
    Path = erx_cmd:path(Ctx, Dir),
    case erx_ns:unmount(Path) of
        ok ->
            ok;
        {error, einval} ->
            erx_cmd:say(Ctx, [<<"umount: ">>, erx_text:escape_field(Path),
                              <<": not a namespace entry; to make a stick safe to pull: "
                                "echo eject > /media/diskN/ctl\n">>]),
            {error, {reported, einval}};
        {error, Reason} ->
            erx_cmd:report(Ctx, erx_text:escape_field(Path), Reason),
            {error, {reported, Reason}}
    end.
