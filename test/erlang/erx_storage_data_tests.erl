%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

%% The data partition's layout, erx_storage_data, over each file system that can
%% serve it: the trees, where each roots, the subtree rules and the directories the
%% mount step makes. Every case takes a backend, a fun that starts a fresh read-write
%% volume and answers {Module, Volume, Stop}: the erx_fs callback module, the volume
%% the grant arguments name and a fun that ends it. Its EUnit cases run over erXos's
%% F2FS on a RAM window (test/host/erx_storage_data_test.rb); the littlefs runner runs
%% the same cases over erx_lfs and the host NIF (test/fixtures/erx_littlefs_tests.erl).
%% Nodes are opaque here: a node of one grant is compared with another's by its qid
%% path, the identity both grants share.
-module(erx_storage_data_tests).

-export([cases/0, run/2]).
-export([a_tree_reaches_only_its_own/3, a_state_tree_reaches_only_its_own/3,
         a_home_reaches_only_its_own/3, a_grant_without_its_root_is_not_started/3]).

-include_lib("eunit/include/eunit.hrl").
-include("generated/erx_abi.hrl").

-define(RDWR, {file, 8#644, ?ERX_P9_O_RDWR}).
-define(DIRECTORY, {directory, 8#755, self()}).

-doc "The layout's cases, each run by run/2.".
cases() ->
    [a_home_reaches_only_its_own, a_tree_reaches_only_its_own, a_state_tree_reaches_only_its_own,
     a_grant_without_its_root_is_not_started].

-doc "Case over a fresh volume of Start's backend, after the mount step made its layout.".
run(Case, Start) ->
    {Module, Volume, Stop} = Start(),
    try
        ok = erx_storage_data:make_layout(Module, Volume),
        ok = ?MODULE:Case(Module, Volume, Stop)
    after
        Stop()
    end.

%%% erXos's F2FS

a_home_reaches_only_its_own_test() -> run(a_home_reaches_only_its_own, fun f2fs/0).
a_tree_reaches_only_its_own_test() -> run(a_tree_reaches_only_its_own, fun f2fs/0).
a_state_tree_reaches_only_its_own_test() -> run(a_state_tree_reaches_only_its_own, fun f2fs/0).
a_grant_without_its_root_is_not_started_test() -> run(a_grant_without_its_root_is_not_started, fun f2fs/0).

f2fs() ->
    {Volume, _Device} = erx_f2fs_volume_tests:start_on(erx_f2fs_volume_tests:fresh(), read_write),
    {erx_f2fs, Volume, fun() -> true = erx_f2fs_volume_tests:stop(Volume), ok end}.

%%% The cases

%% A grant of the packages tree reaches the volume's packages/ directory, which the
%% mount step made, and nothing beside or above it: no name walks, makes, removes or
%% renames out of it. The data tree, as root's session holds it at /data, sees what
%% the grant wrote. A grant rooted at installed/, as the app template's row states,
%% reaches installed/ alone, neither new/ beside it, where an upload in progress
%% lies, nor anything above, and no other row's tree roots a grant of either tree.
a_tree_reaches_only_its_own(Module, Volume, _Stop) ->
    Data = grant(Module, Volume, data),
    Packages = grant(Module, Volume, packages),
    {ok, <<"data">>, Top, _} = Module:root(Data),
    {ok, <<"data">>, Root, {?ERX_P9_QTDIR, _, RootPath}} = Module:root(Packages),
    {ok, Seen, {?ERX_P9_QTDIR, _, RootPath}} = Module:walk(Top, <<"packages">>, Data),
    ok = made(Module, Top, <<"secret">>, Data),
    {error, enoent} = Module:walk(Root, <<"secret">>, Packages),
    [{error, einval}] = lists:usort(escapes(Module, Root, <<"x">>, Packages)),
    ok = made(Module, Root, <<"a.app">>, Packages),
    [<<"a.app">>, <<"installed">>] = listed(Module, Root, Packages),
    {ok, _, _} = Module:walk(Top, <<"secret">>, Data),
    {ok, _, {0, _, _}} = Module:walk(Seen, <<"a.app">>, Data),
    Installed = rooted(Module, Volume, packages, installed, <<"clock">>),
    {ok, <<"data">>, Under, {?ERX_P9_QTDIR, _, UnderPath}} = Module:root(Installed),
    {ok, Accepting, {?ERX_P9_QTDIR, _, UnderPath}} = Module:walk(Root, <<"installed">>, Packages),
    {ok, New, _} = Module:make(Root, <<"new">>, ?DIRECTORY, Packages),
    ok = made(Module, New, <<"tmp.1">>, Packages),
    ok = made(Module, Accepting, <<"b.app">>, Packages),
    {ok, _, {0, _, _}} = Module:walk(Under, <<"b.app">>, Installed),
    [{error, enoent}] = lists:usort([Module:walk(Under, Name, Installed) || Name <- [<<"new">>, <<"a.app">>]]),
    {error, einval} = Module:walk(Under, <<"..">>, Installed),
    [{error, einval}] = lists:usort([subtree(Module, Volume, data, installed, <<"clock">>),
                                     subtree(Module, Volume, packages, apps, <<"clock">>),
                                     subtree(Module, Volume, packages, packages, <<"clock">>),
                                     subtree(Module, Volume, packages, home, <<"clock">>)]),
    %% A grant rooted by a rule carries no rules: nothing roots within it.
    {ok, InstalledArgs} = Module:subtree(erx_storage_data:args(Module, Volume, packages), installed, grantee(<<"clock">>)),
    {error, einval} = Module:subtree(InstalledArgs, installed, grantee(<<"clock">>)),
    ok.

%% A grant of a development state tree, bt_state or ssh_state, reaches the volume's
%% bt/ or ssh/ directory, which the mount step made, and nothing beside or above it:
%% neither the other state tree's files nor the data tree's, and no name walks, makes,
%% removes or renames out of it. The data tree sees what the grant wrote. No row's
%% tree roots a state grant anywhere else.
a_state_tree_reaches_only_its_own(Module, Volume, _Stop) ->
    Data = grant(Module, Volume, data),
    {ok, <<"data">>, Top, _} = Module:root(Data),
    ok = made(Module, Top, <<"secret">>, Data),
    Trees = [{bt_state, <<"bt">>, <<"bonds.1">>}, {ssh_state, <<"ssh">>, <<"ssh_host_ed25519_key">>}],
    Grants = [begin
                  Grant = grant(Module, Volume, Tree),
                  {ok, <<"data">>, Root, {?ERX_P9_QTDIR, _, RootPath}} = Module:root(Grant),
                  {ok, Seen, {?ERX_P9_QTDIR, _, RootPath}} = Module:walk(Top, Dir, Data),
                  [] = listed(Module, Root, Grant),
                  ok = made(Module, Root, Name, Grant),
                  {ok, _, {0, _, _}} = Module:walk(Seen, Name, Data),
                  [{error, einval}] = lists:usort(escapes(Module, Root, Name, Grant)),
                  [{error, einval}] = lists:usort([subtree(Module, Volume, Tree, Sub, <<"root">>)
                                                   || Sub <- [installed, home, bt_state, ssh_state]]),
                  {Grant, Root, Name}
              end || {Tree, Dir, Name} <- Trees],
    [{BtGrant, BtRoot, BtName}, {SshGrant, SshRoot, SshName}] = Grants,
    [{error, enoent}] = lists:usort([Module:walk(BtRoot, Other, BtGrant) || Other <- [SshName, <<"secret">>, <<"ssh">>]] ++
                                    [Module:walk(SshRoot, Other, SshGrant) || Other <- [BtName, <<"secret">>, <<"bt">>]]),
    ok.

%% A home grant (docs/design-files.md, "A user's home") is rooted at its user's home
%% alone: root's at /root and any other user's at /home/NAME, each made by the grant's
%% start, so the grant sees neither the volume's other files nor another user's home,
%% and a name that is not one path name, a tree other than home, or a home grant with
%% no tree roots nothing.
a_home_reaches_only_its_own(Module, Volume, _Stop) ->
    Data = grant(Module, Volume, data),
    {ok, <<"data">>, Top, _} = Module:root(Data),
    ok = made(Module, Top, <<"secret">>, Data),
    Home = fun(User) ->
                   Grant = rooted(Module, Volume, home, home, User),
                   {ok, <<"data">>, Root, {?ERX_P9_QTDIR, _, RootPath}} = Module:root(Grant),
                   {Grant, Root, RootPath}
           end,
    {RootHome, RootRoot, RootPath} = Home(<<"root">>),
    {Alice, AliceRoot, AlicePath} = Home(<<"alice">>),
    {ok, RootSeen, {?ERX_P9_QTDIR, _, RootPath}} = Module:walk(Top, <<"root">>, Data),
    {ok, Homes, _} = Module:walk(Top, <<"home">>, Data),
    {ok, _, {?ERX_P9_QTDIR, _, AlicePath}} = Module:walk(Homes, <<"alice">>, Data),
    ok = made(Module, AliceRoot, <<"note">>, Alice),
    %% The data grant and root's home grant overlap: both answer the tree data, and
    %% /root/notes through the data grant and notes through the home grant are one
    %% file, one qid path of that tree's numbering.
    {ok, _, {_, _, NotesPath}, Notes} = Module:make(RootRoot, <<"notes">>, ?RDWR, RootHome),
    ok = Module:clunk(Notes, RootHome),
    {ok, _, {0, _, NotesPath}} = Module:walk(RootSeen, <<"notes">>, Data),
    ok = Module:unlink(RootRoot, <<"notes">>, file, RootHome),
    [] = listed(Module, RootRoot, RootHome),
    [{error, enoent}] = lists:usort([Module:walk(RootRoot, Name, RootHome)
                                     || Name <- [<<"secret">>, <<"note">>, <<"home">>, <<"alice">>]]),
    [{error, einval}] = lists:usort(escapes(Module, RootRoot, <<"x">>, RootHome) ++
                                    [Module:walk(AliceRoot, <<"..">>, Alice)]),
    {Again, AgainRoot, AlicePath} = Home(<<"alice">>),
    {ok, _, {0, _, _}} = Module:walk(AgainRoot, <<"note">>, Again),
    Refused = [subtree(Module, Volume, home, home, Bad)
               || Bad <- [<<>>, <<".">>, <<"..">>, <<"a/b">>, <<"../root">>, <<"a", 0, "b">>]] ++
              [subtree(Module, Volume, data, home, <<"root">>),
               subtree(Module, Volume, packages, home, <<"root">>),
               subtree(Module, Volume, home, installed, <<"root">>),
               Module:subtree(erx_storage_data:args(Module, Volume, home), home, #{client => 5})],
    [{error, einval}] = lists:usort(Refused),
    ok = try Module:init(erx_storage_data:args(Module, Volume, home)) of
             Started -> error({home_grant_started, Started})
         catch
             error:function_clause -> ok
         end,
    ok.

%% A grant whose root the volume lacks fails its start at root/1 rather than fixing a
%% made-up root, and a grant of a volume that has ended answers eio.
a_grant_without_its_root_is_not_started(Module, Volume, Stop) ->
    Data = grant(Module, Volume, data),
    {ok, <<"data">>, Top, _} = Module:root(Data),
    {ok, Packages, _} = Module:walk(Top, <<"packages">>, Data),
    ok = Module:unlink(Packages, <<"installed">>, directory, Data),
    Installed = rooted(Module, Volume, packages, installed, <<"clock">>),
    {error, enoent} = Module:root(Installed),
    ok = Stop(),
    {error, eio} = Module:root(Data),
    ok.

%%% Helpers

grantee(User) -> #{client => 5, principal => User}.

%% A grant of Tree as its mint starts one: the tree's arguments, with no row's tree.
grant(Module, Volume, Tree) ->
    {ok, Fs} = Module:init(erx_storage_data:args(Module, Volume, Tree)),
    Fs.

%% A grant of Tree rooted at Sub, as a facet row stating the tree Sub starts one for User.
rooted(Module, Volume, Tree, Sub, User) ->
    {ok, Args} = subtree(Module, Volume, Tree, Sub, User),
    {ok, Fs} = Module:init(Args),
    Fs.

subtree(Module, Volume, Tree, Sub, User) ->
    Module:subtree(erx_storage_data:args(Module, Volume, Tree), Sub, grantee(User)).

%% A file Name made in Dir, its handle clunked.
made(Module, Dir, Name, Fs) ->
    {ok, _, _, Handle} = Module:make(Dir, Name, ?RDWR, Fs),
    ok = Module:clunk(Handle, Fs).

%% The names Dir lists, less `.` and `..`, sorted.
listed(Module, Dir, Fs) ->
    {ok, Handle} = Module:open(Dir, 0, Fs),
    {ok, Entries} = Module:readdir(Handle, 0, 16, Fs),
    ok = Module:clunk(Handle, Fs),
    lists:sort([Name || {_, _, _, Name} <- Entries, Name =/= <<".">>, Name =/= <<"..">>]).

%% Every way out of Root through `.` or `..`, each of which must answer einval: a
%% walk, a make, a remove and a rename each way. Name names an entry of Root or none.
escapes(Module, Root, Name, Fs) ->
    [Module:walk(Root, <<"..">>, Fs),
     Module:make(Root, <<"..">>, ?DIRECTORY, Fs),
     Module:make(Root, <<"..">>, ?RDWR, Fs),
     Module:unlink(Root, <<"..">>, directory, Fs),
     Module:unlink(Root, <<".">>, directory, Fs),
     Module:rename(Root, <<"..">>, Root, <<"moved">>, Fs),
     Module:rename(Root, Name, Root, <<"..">>, Fs)].
