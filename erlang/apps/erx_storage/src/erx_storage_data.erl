%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_storage_data).
-moduledoc """
The data partition (docs/design-storage.md, "Interfaces"): its layout, which
the storage domain decides and no file system knows, and the supervisor that
serves it. The file system is one `erx_fs` callback module, `erx_lfs`, and its
volume, littlefs's owner `erx_lfs` on the block service's data window
(docs/design-stopgap.md#littlefs-in-the-storage-domain).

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

**The mount step** (start_volume/0) starts the volume and then makes each
directory of made/0 the volume lacks, each after the one it lies within. One
it cannot make is logged and costs only the grants rooted there, whose starts
then fail at the file system's root/1, never the volume or the `data` tree.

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
-export([trees/0, minted/1, args/3, make_layout/2]).
-export([init/1]).

%% The file system of the partition and the name its volume is registered as.
-define(FS, erx_lfs).
-define(NAME, erx_lfs).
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
    case erx_lfs:start_link(data, ?NAME) of
        {ok, _Volume} = Started ->
            ok = make_layout(?FS, ?NAME),
            Started;
        Other ->
            Other
    end.

-doc false.
-spec start_grant() -> {ok, pid()} | ignore | {error, term()}.
start_grant() ->
    case whereis(?NAME) of
        undefined ->
            ignore;
        _ ->
            ok = code:ensure_modules_loaded([erx_fs, erx_fs_grant, ?FS, erx_littlefs]),
            erx_fs:start_mounted(?FS, args(?FS, ?NAME, data), rw, ?POINT)
    end.

-doc false.
-spec start_mint(atom()) -> {ok, pid()} | ignore.
start_mint(Tree) ->
    case whereis(?NAME) of
        undefined -> ignore;
        %% The volume has mounted, so the mint's mount answers its arguments.
        _Volume -> erx_fs_mint:start_link(Tree, ?FS, fun() -> args(?FS, ?NAME, Tree) end)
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
