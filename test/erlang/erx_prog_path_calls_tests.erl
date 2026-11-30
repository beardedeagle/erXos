%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

%% EUnit cases of a native program's path calls (docs/design-programs.md, "Descriptors
%% and files"): prim_file:erx_call_at/3, which resolves each over the program's table
%% from its working directory, with erx_file_remote:make_dir/3 beneath it, and
%% erx_file_description:path_call/4, the process that runs one for the handler.
%% test/host/erx_prog_path_calls_test.rb runs them on stock's emulator against erXos's
%% prim_file compiled as erx_prim_file_under_test, since stock's own prim_file is
%% preloaded, and seeds the faults that would resolve a program's path over the
%% runtime's own table.
%%
%% The grants are /tmp's, erx_ramfs under erx_fs. The program's grant holds sub, which
%% the program's table binds at /data read-write and at /ro read-only, and secret beside
%% it, which no entry of the program's table reaches. A second grant is bound at /other,
%% and the release at the root. The runtime's own table, the persistent term erx_ns,
%% binds a third grant read-write at /data, /ro and /other, whose f is of another size
%% and which holds no link, so a path resolved over it gives another answer, not a crash.
-module(erx_prog_path_calls_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("kernel/include/file.hrl").

-define(NOFID, 16#ffffffff).
-define(AT_REMOVEDIR, 16#200).
-define(CAP, 1000000).
-define(REPLY_BOUND, 30000).
-define(PRIM, erx_prim_file_under_test).
%% Within EUnit's own five seconds a case, so a process that does not end fails its
%% assertion.
-define(DOWN_BOUND, 2000).

%% Fixtures --------------------------------------------------------------

grant() ->
    ok = erx_fs_version:init(),
    {ok, Grant, _} = erx_fs:start_link(erx_ramfs, ?CAP, rw),
    unlink(Grant),
    Grant.

call(Grant, Request) ->
    Alias = alias([reply]),
    Grant ! {erx_9p, Alias, self(), Request},
    receive {erx_9p, Alias, Reply} -> Reply
    after ?REPLY_BOUND -> erlang:error({no_reply, Request})
    end.

%% Walks fid 1 to the directory Names, runs Make on it and clunks it.
in(Grant, Names, Make) ->
    {ok, _} = call(Grant, {walk, ?NOFID, 1, Names}),
    Answer = call(Grant, Make(1)),
    ok = call(Grant, {clunk, 1}),
    Answer.

dir(Grant, Names, Name) ->
    {ok, _} = in(Grant, Names, fun(Fid) -> {mkdir, Fid, Name, 8#755, 0} end).

file(Grant, Names, Name, Data) ->
    {ok, _} = call(Grant, {walk, ?NOFID, 2, Names}),
    {ok, _, _} = call(Grant, {lcreate, 2, Name, 2, 8#644, 0}),
    Size = byte_size(Data),
    {ok, Size, _} = call(Grant, {write, 2, 0, Data}),
    ok = call(Grant, {clunk, 2}).

link(Grant, Names, Name, Target) ->
    {ok, _} = in(Grant, Names, fun(Fid) -> {symlink, Fid, Name, Target, 0} end).

entry(Point, Provider, Root, Rights) ->
    #{point => Point, provider => Provider, root => Root, rights => Rights}.

%% The program's table, with the runtime's own put in its place, and the grants ended
%% after Case.
with_tables(Case) ->
    Program = grant(),
    [dir(Program, [], Name) || Name <- [<<"sub">>, <<"secret">>]],
    file(Program, [<<"sub">>], <<"f">>, <<"abc">>),
    [dir(Program, [<<"sub">>], Name) || Name <- [<<"d">>, <<"e">>, <<"full">>]],
    file(Program, [<<"sub">>, <<"full">>], <<"x">>, <<>>),
    link(Program, [<<"sub">>], <<"l">>, <<"/data/f">>),
    Other = grant(),
    Runtime = grant(),
    file(Runtime, [], <<"f">>, <<"runtime">>),
    Table = [entry([], release, [], ro),
             entry([<<"data">>], {grant, Program, <<"tmp">>}, [<<"sub">>], rw),
             entry([<<"ro">>], {grant, Program, <<"tmp">>}, [<<"sub">>], ro),
             entry([<<"other">>], {grant, Other, <<"tmp">>}, [], rw),
             entry([<<"bin">>], {grant, Program, <<"tmp">>}, [<<"sub">>], rx)],
    persistent_term:put(erx_ns, [entry([], release, [], ro),
                                 entry([<<"data">>], {grant, Runtime, <<"tmp">>}, [], rw),
                                 entry([<<"ro">>], {grant, Runtime, <<"tmp">>}, [], rw),
                                 entry([<<"other">>], {grant, Runtime, <<"tmp">>}, [], rw)]),
    try Case(Table)
    after
        persistent_term:erase(erx_ns),
        [exit(Grant, kill) || Grant <- [Program, Other, Runtime]]
    end.

at(Call, Table) -> ?PRIM:erx_call_at(Call, Table, []).

size_at(Path, Table) ->
    {ok, #file_info{size = Size}} = at({stat, Path, follow}, Table),
    Size.

%% Cases ------------------------------------------------------------------

%% A rename between two grants is exdev, as between two UNIX file systems, and leaves
%% the file where it was.
rename_across_two_grants_is_exdev_test() ->
    with_tables(fun(T) ->
                        ?assertEqual({error, exdev}, at({renameat, <<"/data/f">>, <<"/other/f">>}, T)),
                        ?assertEqual(3, size_at(<<"/data/f">>, T)),
                        ?assertEqual({error, enoent}, at({stat, <<"/other/f">>, follow}, T))
                end).

%% A rename onto or from a read-only entry of a grant the program also holds read-write,
%% or onto the release, is erofs.
rename_on_a_read_only_entry_is_erofs_test() ->
    with_tables(fun(T) ->
                        ?assertEqual({error, erofs}, at({renameat, <<"/data/f">>, <<"/ro/g">>}, T)),
                        ?assertEqual({error, erofs}, at({renameat, <<"/ro/f">>, <<"/data/g">>}, T)),
                        ?assertEqual({error, erofs}, at({renameat, <<"/data/f">>, <<"/g">>}, T)),
                        ?assertEqual(3, size_at(<<"/data/f">>, T))
                end).

%% ".." stops at the program's root: /data's ".." is the program's root, never the
%% directory of the grant above the entry's root, whose secret the program cannot reach.
dot_dot_stops_at_the_programs_root_test() ->
    with_tables(fun(T) ->
                        Bare = tl(T),
                        ?assertEqual({error, enoent}, at({stat, <<"/data/../secret">>, follow}, Bare)),
                        ?assertEqual({error, enoent},
                                     ?PRIM:erx_call_at({stat, <<"../../../secret">>, follow}, Bare, [<<"data">>])),
                        ?assertMatch({ok, #file_info{size = 3}},
                                     ?PRIM:erx_call_at({stat, <<"../../data/f">>, follow}, Bare, [<<"data">>])),
                        ?assertEqual({error, enoent}, at({mkdir, <<"/data/../../secret/m">>, 8#755}, Bare))
                end).

%% An absolute link's text resolves over the program's table: /data/l leads to the
%% program's /data/f, never to the runtime's.
absolute_link_resolves_over_the_programs_table_test() ->
    with_tables(fun(T) ->
                        ?assertMatch({ok, #file_info{type = regular, size = 3}}, at({stat, <<"/data/l">>, follow}, T)),
                        ?assertMatch({ok, #file_info{type = symlink}}, at({stat, <<"/data/l">>, nofollow}, T))
                end).

%% unlink(2) as FreeBSD's kern_funlinkat answers it: a directory is eperm, its mount
%% point's too; a last "." is the lookup's einval, which unlink turns into eperm; and
%% "/" is the degenerate name's eisdir, which it keeps.
unlink_answers_as_freebsd_test() ->
    with_tables(fun(T) ->
                        [?assertEqual({Path, Answer}, {Path, at({unlinkat, Path, 0}, T)})
                         || {Path, Answer} <- [{<<"/data/d">>, {error, eperm}},
                                               {<<"/data/d/.">>, {error, eperm}},
                                               {<<"/data">>, {error, eperm}},
                                               {<<"/">>, {error, eisdir}},
                                               {<<"/data/missing">>, {error, enoent}},
                                               {<<"/ro/f">>, {error, erofs}},
                                               {<<"/data/f">>, ok}]],
                        ?assertEqual({error, enoent}, at({stat, <<"/data/f">>, follow}, T))
                end).

%% rmdir(2) as kern_frmdirat answers it: a non-empty directory is enotempty, a file
%% enotdir, a last "." einval, "/" eisdir and a mount point ebusy.
rmdir_answers_as_freebsd_test() ->
    with_tables(fun(T) ->
                        [?assertEqual({Path, Answer}, {Path, at({unlinkat, Path, ?AT_REMOVEDIR}, T)})
                         || {Path, Answer} <- [{<<"/data/full">>, {error, enotempty}},
                                               {<<"/data/f">>, {error, enotdir}},
                                               {<<"/data/e/.">>, {error, einval}},
                                               {<<"/">>, {error, eisdir}},
                                               {<<"/data">>, {error, ebusy}},
                                               {<<"/data/e">>, ok}]],
                        ?assertEqual({error, enoent}, at({stat, <<"/data/e">>, follow}, T))
                end).

%% mkdir(2) makes the directory with the program's mode masked to ACCESSPERMS, as
%% kern_mkdirat does, answers eexist for a name that exists and erofs on a read-only
%% entry.
mkdir_answers_as_freebsd_test() ->
    with_tables(fun(T) ->
                        ?assertEqual(ok, at({mkdir, <<"/data/m">>, 8#7750}, T)),
                        {ok, #file_info{type = directory, mode = Mode}} = at({stat, <<"/data/m">>, follow}, T),
                        ?assertEqual(8#750, Mode band 8#7777),
                        ?assertEqual({error, eexist}, at({mkdir, <<"/data/f">>, 8#755}, T)),
                        ?assertEqual({error, erofs}, at({mkdir, <<"/ro/n">>, 8#755}, T))
                end).

%% access(2) answers as FreeBSD's kern_accessat: a name that is missing is enoent,
%% W_OK through an entry that takes no write erofs, as ufs_access answers on a
%% read-only mount, and X_OK of a file eacces unless its entry allows execution and
%% its mode has an execute bit (design-app-model.md, The execute bit); a directory
%% is searched through any entry.
access_answers_as_freebsd_test() ->
    with_tables(fun(T) ->
                        [?assertEqual({Path, Amode, Answer}, {Path, Amode, at({access, Path, Amode, follow}, T)})
                         || {Path, Amode, Answer} <- [{<<"/data/f">>, 0, ok},
                                                      {<<"/data/f">>, 4 bor 2, ok},
                                                      {<<"/data/nope">>, 0, {error, enoent}},
                                                      {<<"/ro/f">>, 4, ok},
                                                      {<<"/ro/f">>, 2, {error, erofs}},
                                                      {<<"/bin/f">>, 2, {error, erofs}},
                                                      {<<"/bin/f">>, 1, {error, eacces}},
                                                      {<<"/ro/d">>, 1, ok},
                                                      {<<"/bin/d">>, 1, ok},
                                                      {<<"/bin">>, 2, {error, erofs}}]],
                        ok = at({chmod, <<"/data/f">>, 8#755, follow}, T),
                        ?assertEqual(ok, at({access, <<"/bin/f">>, 4 bor 1, follow}, T)),
                        ?assertEqual({error, eacces}, at({access, <<"/data/f">>, 1, follow}, T)),
                        %% The owner's bits gate R_OK, W_OK and a directory's X_OK, as the
                        %% trees' own opens and walks check them (erx_fs:open_permitted/3).
                        ok = at({chmod, <<"/data/f">>, 8#444, follow}, T),
                        ?assertEqual({error, eacces}, at({access, <<"/data/f">>, 2, follow}, T)),
                        ?assertEqual(ok, at({access, <<"/data/f">>, 4, follow}, T)),
                        ok = at({chmod, <<"/data/f">>, 8#200, follow}, T),
                        ?assertEqual({error, eacces}, at({access, <<"/data/f">>, 4, follow}, T)),
                        ?assertEqual(ok, at({access, <<"/data/f">>, 0, follow}, T)),
                        ok = at({chmod, <<"/data/f">>, 8#644, follow}, T),
                        ok = at({mkdir, <<"/data/shut">>, 8#600}, T),
                        ?assertEqual({error, eacces}, at({access, <<"/data/shut">>, 1, follow}, T)),
                        %% A link is followed, or with nofollow answered for itself.
                        ?assertEqual(ok, at({access, <<"/data/l">>, 2, follow}, T)),
                        ?assertEqual(ok, at({access, <<"/data/l">>, 0, nofollow}, T))
                end).

%% chmod(2) sets the mode masked to ALLPERMS, as setfmode does; on an entry that takes
%% no write, an rx entry among them, it is erofs, so a chmod reaches no further than
%% the entry's rights.
chmod_answers_as_freebsd_test() ->
    with_tables(fun(T) ->
                        ?assertEqual(ok, at({chmod, <<"/data/f">>, 8#600, follow}, T)),
                        {ok, #file_info{mode = Mode}} = at({stat, <<"/data/f">>, follow}, T),
                        ?assertEqual(8#600, Mode band 8#7777),
                        ?assertEqual({error, erofs}, at({chmod, <<"/ro/f">>, 8#755, follow}, T)),
                        ?assertEqual({error, erofs}, at({chmod, <<"/bin/f">>, 8#755, follow}, T)),
                        ?assertEqual({error, enoent}, at({chmod, <<"/data/nope">>, 8#755, follow}, T)),
                        ?assertEqual({error, enoent}, at({chmod, <<"/ro/nope">>, 8#755, follow}, T)),
                        {ok, #file_info{mode = Unchanged}} = at({stat, <<"/ro/f">>, follow}, T),
                        ?assertEqual(8#600, Unchanged band 8#7777)
                end).

%% truncate(2) sets the size, as kern_truncate does: a directory is eisdir before
%% the entry's rights are asked, and a read-only entry erofs.
truncate_answers_as_freebsd_test() ->
    with_tables(fun(T) ->
                        ?assertEqual(ok, at({truncate, <<"/data/f">>, 1}, T)),
                        ?assertEqual(1, size_at(<<"/data/f">>, T)),
                        ?assertEqual(ok, at({truncate, <<"/data/f">>, 5}, T)),
                        ?assertEqual(5, size_at(<<"/data/f">>, T)),
                        ?assertEqual({error, eisdir}, at({truncate, <<"/data/d">>, 0}, T)),
                        ?assertEqual({error, eisdir}, at({truncate, <<"/ro/d">>, 0}, T)),
                        ?assertEqual({error, erofs}, at({truncate, <<"/ro/f">>, 0}, T)),
                        ?assertEqual({error, enoent}, at({truncate, <<"/data/nope">>, 0}, T)),
                        ?assertEqual(5, size_at(<<"/ro/f">>, T))
                end).

%% An open's fsync, ftruncate and fchmod: ftruncate needs the open to write, einval
%% otherwise, as kern_ftruncate answers, and moves no offset; fchmod needs the entry
%% to take a write, whatever the open's access; fsync answers once the server has.
open_calls_answer_as_freebsd_test() ->
    with_tables(fun(T) ->
                        {ok, W} = ?PRIM:erx_open_at(<<"/data/f">>, 2, none, T, []),
                        {ok, 2} = file:position(W, 2),
                        ?assertEqual(ok, ?PRIM:erx_open_call(W, {ftruncate, 1})),
                        ?assertEqual({ok, 2}, file:position(W, cur)),
                        ?assertEqual(1, size_at(<<"/data/f">>, T)),
                        ?assertEqual(ok, ?PRIM:erx_open_call(W, fsync)),
                        ok = file:close(W),
                        {ok, R} = ?PRIM:erx_open_at(<<"/data/f">>, 0, none, T, []),
                        ?assertEqual({error, einval}, ?PRIM:erx_open_call(R, {ftruncate, 0})),
                        ?assertEqual(ok, ?PRIM:erx_open_call(R, {fchmod, 8#640})),
                        ok = file:close(R),
                        {ok, #file_info{mode = Mode}} = at({stat, <<"/data/f">>, follow}, T),
                        ?assertEqual(8#640, Mode band 8#7777),
                        {ok, Ro} = ?PRIM:erx_open_at(<<"/ro/f">>, 0, none, T, []),
                        ?assertEqual({error, erofs}, ?PRIM:erx_open_call(Ro, {fchmod, 8#777})),
                        ?assertEqual(ok, ?PRIM:erx_open_call(Ro, fsync)),
                        ok = file:close(Ro)
                end).

%% A directory renamed onto a non-empty one is enotempty, as rename(2) answers; the file
%% module's eexist is rename/2's alone.
rename_onto_a_full_directory_is_enotempty_test() ->
    with_tables(fun(T) ->
                        ?assertEqual({error, enotempty}, at({renameat, <<"/data/e">>, <<"/data/full">>}, T)),
                        ?assertEqual(ok, at({renameat, <<"/data/f">>, <<"/data/g">>}, T)),
                        ?assertEqual(3, size_at(<<"/data/g">>, T))
                end).

%% The handler's runner: one process runs the call over the table it is handed from the
%% working directory, answers the calling process on the call's slot and ends.
path_call_answers_the_handler_on_its_slot_test() ->
    with_tables(fun(T) ->
                        Runner = erx_file_description:path_call(7, {stat, <<"f">>, follow}, T, [<<"data">>]),
                        Monitor = monitor(process, Runner),
                        Answer = receive {erx_file_done, 7, Done} -> Done after ?REPLY_BOUND -> none end,
                        ?assertMatch({ok, #file_info{size = 3}}, Answer),
                        ?assertEqual(normal, receive {'DOWN', Monitor, _, _, Why} -> Why after ?REPLY_BOUND -> none end)
                end).

%% The runner owns every fid it walks, so the handler's end, which ends the runner
%% linked to it, ends those fids too, while the server still withholds the call's
%% answer. A proxy in front of the program's grant tells the test each walk and its
%% owner, and holds back the mkdir.
a_handlers_end_releases_its_path_calls_fids_test() ->
    with_tables(fun([Release, #{provider := {grant, Program, Tree}} = Data | Rest]) ->
                        Test = self(),
                        Proxy = spawn(fun() -> withholding(Program, Test) end),
                        T = [Release, Data#{provider := {grant, Proxy, Tree}} | Rest],
                        Handler = spawn(fun() ->
                                                Test ! {runner, erx_file_description:path_call(7, {mkdir, <<"/data/n">>, 8#755}, T, [])},
                                                receive stop -> ok end
                                        end),
                        Runner = receive {runner, R} -> R after ?REPLY_BOUND -> none end,
                        Walks = withheld_walks(),
                        Monitor = monitor(process, Runner),
                        exit(Handler, kill),
                        Down = receive {'DOWN', Monitor, _, _, Why} -> Why after ?DOWN_BOUND -> none end,
                        exit(Proxy, kill),
                        ?assertNotEqual([], Walks),
                        ?assertEqual([Runner], lists:usort([Owner || {Owner, _} <- Walks])),
                        ?assertEqual(killed, Down),
                        [?assertEqual({error, ebadf}, released(Program, Fid, 50)) || {_, Fid} <- Walks]
                end).

-define(PROBE, 999999).

%% Forwards every request to Grant but a mkdir, which it holds back, telling Test each
%% walk's owner and new fid, and the mkdir held.
withholding(Grant, Test) ->
    receive
        {erx_9p, _, _, Request} = Message when element(1, Request) =:= mkdir ->
            Test ! withheld,
            _ = Message;
        {erx_9p, _, Owner, {walk, _, Fid, _}} = Message ->
            Test ! {walked, Owner, Fid},
            Grant ! Message;
        Message ->
            Grant ! Message
    end,
    withholding(Grant, Test).

%% The walks the proxy told of before it held back the mkdir.
withheld_walks() ->
    receive
        {walked, Owner, Fid} -> [{Owner, Fid} | withheld_walks()];
        withheld -> []
    after ?REPLY_BOUND -> erlang:error(no_mkdir)
    end.

%% A clone of Fid, made and clunked again while Fid lives, Tries times at most, until
%% the grant answers that Fid is gone: the grant ends a fid when it handles its owner's
%% DOWN, which may reach it after the test's.
released(_Grant, _Fid, 0) ->
    still_held;
released(Grant, Fid, Tries) ->
    case call(Grant, {walk, Fid, ?PROBE, []}) of
        {ok, _} ->
            ok = call(Grant, {clunk, ?PROBE}),
            timer:sleep(20),
            released(Grant, Fid, Tries - 1);
        Answer ->
            Answer
    end.
