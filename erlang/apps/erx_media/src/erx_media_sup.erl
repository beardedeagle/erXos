%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_media_sup).
-moduledoc """
The media domain's supervisor (docs/design-drives.md, "Failure handling"): one drive
process, erx_media_drive, for each drive of the registry that has been asked for, each
started at the first ask for it under the id `{drive, N}` and restarted if it ends, so
that the registry's drives, and no name a caller makes up, bound how many there are;
and the mints of the files services `media`, whose tree is erx_media_tree, and
`media_raw`, whose tree is erx_media_raw_tree (erx_fs_mint), and of the system domain's
durability facet, `durability` (erx_media_durability), the three children it starts
with. It makes the domain's mount counter
(erx_media_volume:new_mounts/0) before any volume can start. A mint lives as long as
its domain (erx_facet:provide/2), so each is a temporary, `significant` child and the
supervisor's `auto_shutdown` is `any_significant`: a mint's end ends the supervisor,
and with it the domain, whose restart provides again, rather than starting a mint
whose provide init's ready report has closed. freeze/0 is the media
service's part of the ordered end (docs/design-drives.md, "Finishing a volume"), which
the system domain asks for through the durability facet.
""".

-behaviour(supervisor).

-export([start_link/0, drive/1, freeze/0]).
-export([init/1]).

-doc "Starts the supervisor, registered under its module's name, with no drive process.".
-spec start_link() -> {ok, pid()}.
start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

-doc """
The drive process of the drive `{drive, N}`, started now if none runs. The caller has
found the drive in the registry (erx_media_drive:medium/1).
""".
-spec drive(non_neg_integer()) -> pid().
drive(N) when is_integer(N), N >= 0 ->
    Find = fun() -> erx:cap({drive, N}) end,
    case supervisor:start_child(?MODULE, #{id => {drive, N}, start => {erx_media_drive, start_link, [N, Find]}}) of
        {ok, Pid} -> Pid;
        {error, {already_started, Pid}} -> Pid
    end.

-doc """
Finishes every mounted volume of every drive at once (erx_media_drive:freeze/1): `ok`
once all have, else the first failure.
""".
-spec freeze() -> ok | {error, atom()}.
freeze() ->
    erx_media_drive:freeze(fun() -> [Pid || {{drive, _N}, Pid, _, _} <- supervisor:which_children(?MODULE), is_pid(Pid)] end).

-doc false.
init([]) ->
    ok = erx_media_volume:new_mounts(),
    Mint = #{id => media, start => {erx_fs_mint, start_link, [media, erx_media_tree, fun() -> media end]},
             restart => temporary, significant => true, modules => [erx_fs_mint, erx_media_tree]},
    RawMint = #{id => media_raw,
            start => {erx_fs_mint, start_link, [media_raw, erx_media_raw_tree, fun() -> media_raw end]},
            restart => temporary, significant => true, modules => [erx_fs_mint, erx_media_raw_tree]},
    Durability = #{id => durability, start => {erx_media_durability, start_link, [fun freeze/0]},
                   restart => temporary, significant => true, modules => [erx_media_durability]},
    {ok, {#{strategy => one_for_one, intensity => 5, period => 60, auto_shutdown => any_significant},
          [Mint, RawMint, Durability]}}.
