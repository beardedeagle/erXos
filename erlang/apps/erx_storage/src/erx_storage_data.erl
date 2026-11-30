%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_storage_data).
-moduledoc """
The data partition (docs/design-storage.md, "Interfaces"): its layout, which
the storage domain decides and no file system knows, and the supervisor that
serves it. The file system is erXos's F2FS, one `erx_fs` callback module,
`erx_f2fs`, and its volume process, `erx_f2fs_volume`, on the block service's
data window (docs/design-f2fs.md, "The layout and the mount").

**The layout.** The partition holds the trees the storage domain serves,
each a files service of its name (trees/0): `data`, the whole volume;
`packages`, the volume's `packages/` directory of installed app packages
(docs/design-packaging.md, "Where a package lies"), which holds `installed/`,
the packages whose checks passed, apart from any upload in progress; `home`,
the users' homes, `root/` and `home/NAME/` (docs/design-files.md, "A user's
home"); and the development state trees, `bt_state`, the volume's `bt/`, the
Bluetooth domain's store (docs/design-bluetooth.md, "Bonds and the store"),
and `ssh_state`, its `ssh/`, the SSH domain's host key (docs/design-ssh.md,
"Host keys"), each a directory of its own, so the one domain the build grants
it reaches that directory and no principal's files. place/1 is the one table
of where each lies.

**A grant's arguments** (args/3) are the volume, the path of the grant's root
within it and the tree's subtree rules: a map from a facet row's `tree`
(abi/services/files.txt) to a function of the grantee that answers the path
the grant roots at, or `{error, einval}`. The file system's `subtree/3`
applies the map and roots a grant nowhere else; the rooted grant's arguments
carry no rules, so nothing roots within it. The rules: `installed` within
`packages`, the same root for every grantee, where the app template's grant
roots; and `home` within `home`, the home of the grantee's user
(erx_ns:home_place/1), refused for a name that is not one path name, and made
when the volume lacks it, so a user's first login creates the home. The home
tree has no root of its own (root `none`, which the file system's init
refuses), so a home grant whose row states no tree is not started.

**The mount step** (mount/3, docs/design-storage.md, "The first boot") asks
the window whether its partition is fresh, its first boot's flag set over the
stamp the packer wrote. A fresh window is formatted (erx_f2fs:format/2), then
mounted, and only then is its flag cleared, so a cut before the clear leaves a
volume no client has written, which the next boot mounts since its block 0 is
no longer the stamp. Any other window is mounted and never formatted: blocks
that hold no volume, or a volume that fails its checks, fail the mount with
`eintegrity` and stay as they are. The one exception is the recovery option,
`erx.data=format` (docs/design-storage.md, "The recovery option"): a boot that
carries it formats the data window whose blocks the mount reader refuses,
{refused, eintegrity} (erx_f2fs_volume:start_link/2), after a warning line, and mounts the new volume, growing nothing and clearing no flag. Only this
module reads the option, once, in start_volume/0, and the mount step applies it
to the data window alone. The volume mounts read-write, but read-only
on a trial boot (mode/1), whose mount writes nothing: a trial meets a fresh
window only if the medium was written again after its update, and refuses it
with erofs before any write, so the trial is unhealthy and the committed slot
formats it (docs/design-storage.md, "Trial boots and concurrency"). After a read-write mount
the step makes each directory of made/0 the volume lacks, each after the one
it lies within; one it cannot make is logged and costs only the grants rooted
there, whose starts then fail at the file system's root/1, never the volume or
the `data` tree. A read-only mount makes nothing.

**The supervisor.** The volume, the grant that mounts its `data` tree at
`/data` in this domain, and, for each tree this domain's declaration names a
files service (erx_serves, docs/design-system.md, "The declaration"), the
mint of the files service of the tree's name, which hands other domains
grants of that tree alone (erx_fs_mint). A tree the declaration does not name
gets no mint, since the domain service refuses a ready report that names more
mints than the row declares services. The volume starts once it has mounted,
so a mount that fails fails the domain's boot before it reports ready, and
each mint names itself its service's mint before that report. Every child is
permanent and the restart intensity is 0: when any ends, as the volume does
when it fails, this supervisor ends, and through erx_storage_sup the storage
domain. Nothing is restarted here: the domain's restart mounts the volume
afresh, so no later write races one the failed volume left outstanding. A
machine without a data window starts none of them.
""".

-behaviour(supervisor).

-include("generated/erx_abi.hrl").

-export([start_link/0, start_volume/0, start_grant/0, start_mint/1]).
-export([mount/3, mode/1, trees/0, minted/1, args/3, make_layout/2]).
-export([init/1]).
-export_type([recovery/0]).

%% Whether the boot carries the recovery option, erx.data=format: format, or none.
-type recovery() :: format | none.

%% The file system of the partition and the name its volume is registered as.
-define(FS, erx_f2fs).
-define(NAME, erx_storage_volume).
%% What the volume's mount may hold of its tables, a fixed share of the storage
%% domain's memory (docs/design-f2fs.md, "The mount's allowance"): the SIT of a
%% 32 GiB card, about 2.6 MiB, with room for a chain erXos writes.
-define(ALLOWANCE, (8 bsl 20)).
-define(MIB_SECTORS, ((1 bsl 20) div ?ERX_VIRTIO_BLK_SECTOR_SIZE)).
-define(ROOT, <<"/">>).
-define(POINT, <<"/data">>).

-doc "Starts the volume on the data window, its `data` tree mounted at `/data`.".
-spec start_link() -> supervisor:startlink_ret().
start_link() ->
    supervisor:start_link(?MODULE, []).

-doc false.
init([]) ->
    Flags = #{strategy => one_for_all, intensity => 0, period => 1},
    Volume = #{id => volume, start => {?MODULE, start_volume, []},
               restart => permanent, shutdown => brutal_kill, type => worker,
               modules => [?FS]},
    Grant = #{id => grant, start => {?MODULE, start_grant, []},
              restart => permanent, shutdown => brutal_kill, type => worker,
              modules => [erx_fs]},
    Mints = [#{id => {mint, Tree}, start => {?MODULE, start_mint, [Tree]},
               restart => permanent, shutdown => brutal_kill, type => worker,
               modules => [erx_fs_mint]}
             || Tree <- minted(erx_serves:declared())],
    {ok, {Flags, [Volume, Grant | Mints]}}.

-doc false.
-spec start_volume() -> {ok, pid()} | ignore | {error, term()}.
start_volume() ->
    case erx_blk_service:window(data) of
        {ok, Window} ->
            case mount(Window, mode(erx_device_record:records()), boot_option()) of
                {ok, Volume} = Mounted ->
                    true = register(?NAME, Volume),
                    Mounted;
                {error, _} = Refused ->
                    Refused
            end;
        {error, {refused, no_device}} ->
            %% No block driver: a machine without a disk, which has no line, or a disk
            %% erx_blk refused and has already logged. No second line either way.
            ignore;
        {error, Reason} ->
            logger:notice("storage: no volume on the data window: ~0p", [Reason]),
            ignore
    end.

%% The recovery option as the domain library handed it to this domain, read here
%% alone (the chokepoint data-format-reader), so no other mount step has it.
boot_option() ->
    case erx_dist:data_format() of
        true -> format;
        false -> none
    end.

-doc false.
-spec start_grant() -> {ok, pid()} | ignore | {error, term()}.
start_grant() ->
    case whereis(?NAME) of
        undefined ->
            ignore;
        Volume ->
            ok = code:ensure_modules_loaded([erx_fs, erx_fs_grant, ?FS]),
            erx_fs:start_mounted(?FS, args(?FS, Volume, data), rw, ?POINT)
    end.

-doc false.
-spec start_mint(atom()) -> {ok, pid()} | ignore.
start_mint(Tree) ->
    case whereis(?NAME) of
        undefined -> ignore;
        %% The volume has mounted, so the mint's mount answers its arguments.
        Volume -> erx_fs_mint:start_link(Tree, ?FS, fun() -> args(?FS, Volume, Tree) end)
    end.

-doc """
The mount step on Window in Mode under Recovery: {ok, Volume}, the volume
process mounted on it, linked to the caller, or {error, Reason}, with no
volume left running: the window's eio, the format's refusal or eio, the
volume's errno, its mount reader's or its start's (eintegrity for blocks that
hold no volume or fail a check, enomem, enospc, eio, einval) or the clear's. A fresh window is formatted, mounted and then
cleared; any other is mounted alone, except that under Recovery `format`,
the recovery option, a read-write mount of a data window whose blocks the
mount reader refuses, {refused, eintegrity}, is followed by one warning line, a format and a mount, which clear
no flag; every other failure is answered as without it
(docs/design-storage.md, "The recovery option"). start_volume/0 reads the
option and hands it here, the one place that reads it.
""".
-spec mount(pid(), read_only | read_write, recovery()) -> {ok, pid()} | {error, term()}.
mount(Window, Mode, Recovery) ->
    try
        #{role := Role, fresh := Fresh, sectors := Sectors} = step(erx_blk_window:info(Window)),
        Volume = case {Fresh, Mode} of
                     {true, read_write} -> first_mount(Window, Sectors);
                     %% A trial writes nothing, so it formats nothing (design-storage's U4).
                     {true, read_only} -> refused(erofs);
                     {false, _} -> mount_or_recover(Window, Mode, Sectors, recovery(Role, Mode, Recovery))
                 end,
        logger:notice("storage: data partition mounted, f2fs, ~b MiB", [Sectors div ?MIB_SECTORS]),
        ok = case Mode of
                 read_write -> make_layout(?FS, Volume);
                 read_only -> ok
             end,
        {ok, Volume}
    catch
        throw:{?MODULE, Reason} -> {error, Reason}
    end.

%% A fresh window's first boot: formatted, mounted, and only then cleared.
first_mount(Window, Sectors) ->
    logger:notice("storage: data partition fresh; formatting f2fs, ~b MiB", [Sectors div ?MIB_SECTORS]),
    ok = formatted(Window),
    Volume = volume(started(Window, read_write)),
    ok = cleared(erx_blk_window:clear_fresh(Window), Volume),
    Volume.

%% A window that is not fresh, mounted. Under Recovery format a volume the
%% mount reader refuses, its verdict {refused, eintegrity} on blocks read
%% from the medium, is formatted after the warning line, which is logged
%% before the format's first write, and the new volume mounted. Every other
%% failure fails the mount as without the option, and the domain's paced
%% restart asks again: a read's, the allowance's, one unforeseen, and any
%% failure after the reader's verdict, eintegrity included, which comes from
%% work over state erXos's own writer may have changed, such as the orphans'
%% freeing or the mount checkpoint (docs/design-storage.md, "The recovery
%% option").
mount_or_recover(Window, Mode, Sectors, Recovery) ->
    case {started(Window, Mode), Recovery} of
        {{error, {refused, eintegrity}}, format} ->
            logger:warning("storage: data partition does not mount (eintegrity); erx.data=format: formatting it, "
                           "~b MiB, its files are lost", [Sectors div ?MIB_SECTORS]),
            ok = formatted(Window),
            volume(started(Window, Mode));
        {Started, _} ->
            volume(Started)
    end.

%% The recovery option reaches a read-write mount of the data window alone: a
%% trial writes nothing, and the vault, or any other window, is never formatted
%% by it.
recovery(data, read_write, format) -> format;
recovery(_Role, _Mode, _Recovery) -> none.

started(Window, Mode) ->
    erx_f2fs_volume:start_link(Window, #{allowance => ?ALLOWANCE, mode => Mode}).

%% The volume a start answered, or the mount step's failure, its errno
%% whether the mount reader refused the medium or the start failed after it.
volume({ok, Volume}) -> Volume;
volume({error, {refused, Errno}}) -> refused(Errno);
volume({error, Errno}) -> refused(Errno).

%% The format of Window, the whole of it, with a version, UUID and times of its
%% own, so every card's volume differs (docs/design-storage.md, "Formatting").
formatted(Window) ->
    Began = erlang:monotonic_time(millisecond),
    Options = #{start => ?ERX_MEDIUM_DATA_START, version => rand:uniform(1 bsl 30) * 2 - 1,
                uuid => rand:bytes(16), time => os:system_time(second)},
    ok = step(erx_f2fs:format(Window, Options)),
    logger:notice("storage: data partition formatted in ~.1f s",
                  [(erlang:monotonic_time(millisecond) - Began) / 1000]).

%% The flag cleared once the volume has mounted; a clear that fails ends the
%% volume, whose window stays fresh, so the domain's restart asks again.
cleared(ok, _Volume) ->
    ok;
cleared({error, Reason}, Volume) ->
    unlink(Volume),
    exit(Volume, kill),
    refused(Reason).

%% A step's answer, or the mount step's failure.
step(ok) -> ok;
step({ok, Value}) -> Value;
step({error, Reason}) -> refused(Reason).

%% The mount step's failure, Reason, which mount/3 answers.
-spec refused(term()) -> no_return().
refused(Reason) -> throw({?MODULE, Reason}).

-doc """
The mode the data volume mounts in on a boot of Records, the domain library's
`-erx_record` word lists (erx_device_record:records/0): read_only on a trial
boot, `boot trial SLOT`, whose mount writes nothing (docs/design-f2fs.md,
F2-R5), and read_write on any other.
""".
-spec mode([[string()]]) -> read_only | read_write.
mode(Records) ->
    case [Slot || ["boot", "trial", Slot] <- Records] of
        [] -> read_write;
        [_ | _] -> read_only
    end.

%% ---------------------------------------------------------------------------
%% The layout
%% ---------------------------------------------------------------------------

-doc "The trees of the partition, each served as the files service of its name.".
-spec trees() -> [atom()].
trees() -> [data, packages, home, bt_state, ssh_state].

-doc "The trees of the partition Declaration (erx_serves:declared/0) names as files services.".
-spec minted(erx_serves:declaration()) -> [atom()].
minted(Declaration) ->
    [Tree || Tree <- trees(), lists:member({atom_to_binary(Tree), ?ERX_SERVICE_FILES}, Declaration)].

-doc """
The arguments of a grant of Tree over Volume, a volume of the file system
Module: the volume, the path of the tree's root, or `none` for the home tree,
and the tree's subtree rules.
""".
-spec args(module(), term(), atom()) -> {term(), binary() | none, erx_fs_grants:rules()}.
args(Module, Volume, Tree) -> {Volume, place(Tree), rules(Module, Volume, Tree)}.

%% Where each tree's root, and installed/, lies in the volume; the home tree has none.
place(data) -> ?ROOT;
place(packages) -> <<"/packages">>;
place(installed) -> <<"/packages/installed">>;
place(home) -> none;
place(bt_state) -> <<"/bt">>;
place(ssh_state) -> <<"/ssh">>.

%% Every directory the mount makes: each tree's root but the volume's, and installed/,
%% the one place a rule roots the same for every grantee.
made() -> [Path || Place <- trees() ++ [installed], Path <- [place(Place)], is_binary(Path), Path =/= ?ROOT].

rules(_Module, _Volume, packages) -> #{installed => fun(_Grantee) -> {ok, place(installed)} end};
rules(Module, Volume, home) -> #{home => fun(Grantee) -> home(Module, Volume, Grantee) end};
rules(_Module, _Volume, _Tree) -> #{}.

%% The home of Grantee's user, made when the volume lacks it.
home(Module, Volume, #{principal := User}) ->
    case erx_ns:home_place(User) of
        {ok, {Home, _Options}} ->
            ok = made(make_path(Module, Volume, Home), Home),
            {ok, Home};
        {error, einval} = Refused ->
            Refused
    end;
home(_Module, _Volume, _Grantee) ->
    {error, einval}.

-doc """
The mount step's directories: each of made/0 that Volume, a read-write volume
of Module, lacks. One that cannot be made is logged, and its grants fail
their starts.
""".
-spec make_layout(module(), term()) -> ok.
make_layout(Module, Volume) ->
    lists:foreach(fun(Path) -> ok = made(make_path(Module, Volume, Path), Path) end, made()).

%% A directory that cannot be made is logged; its grants then fail their starts at root/1.
made(ok, _Path) ->
    ok;
made({error, Reason}, Path) ->
    _ = erx_log:debug(io_lib:format("erx_storage_data: cannot make ~s: ~p; its grants fail their starts",
                                    [Path, Reason])),
    ok.

%% Each directory on Path that the volume lacks, made through Module's own
%% callbacks on a grant of the whole volume, whose every walk and make the
%% calling process forgets before it answers. The callers, the storage domain's
%% supervisors, hold no node of the volume, so the forgets drop no hold of theirs.
make_path(Module, Volume, Path) ->
    {ok, Fs} = Module:init({Volume, ?ROOT, #{}}),
    case Module:root(Fs) of
        {ok, _Tree, Top, _Qid} -> make_under(Module, Fs, Top, binary:split(Path, <<"/">>, [global, trim_all]), []);
        {error, _} = Error -> Error
    end.

make_under(Module, Fs, _Dir, [], Held) ->
    forget(Module, Fs, Held);
make_under(Module, Fs, Dir, [Name | Rest], Held) ->
    Reply = case Module:walk(Dir, Name, Fs) of
                {error, enoent} -> Module:make(Dir, Name, {directory, 8#755, self()}, Fs);
                Walked -> Walked
            end,
    case Reply of
        {ok, Node, _Qid} ->
            make_under(Module, Fs, Node, Rest, [Node | Held]);
        {error, _} = Error ->
            ok = forget(Module, Fs, Held),
            Error
    end.

%% The holds a walk or make placed for this process, for a module that keeps them.
forget(Module, Fs, Held) ->
    case erlang:function_exported(Module, forget, 2) of
        true -> lists:foreach(fun(Node) -> Module:forget(Node, Fs) end, Held);
        false -> ok
    end.
