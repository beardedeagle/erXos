%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_cmd_mount_tests).
-moduledoc """
EUnit cases of the command shell's `mount` (erx_cmd_mount,
docs/design-files.md, "Building, binding and mounting"): FreeBSD's layout
`SOURCE on POINT (TYPE, OPTIONS)` for each kind of provider and each right,
a bind's root in the source, the type name of each `p9_magic` member of
abi/protocols/9p.txt, a number no member names in hex and a missing type as
`-`, names with control characters through the field escape, the type each
of erXos's file servers answers statfs with as `mount` names it, and, on
stock's emulator, which has no namespace table, `enotsup`
(test/host/erx_cmd_mount_test.rb).
""".

-include_lib("eunit/include/eunit.hrl").
-include("generated/erx_abi.hrl").

line(Entry, Type) -> iolist_to_binary(erx_cmd_mount:line(Entry, Type)).

entry(Provider, Point, Root, Rights) ->
    #{point => Point, provider => Provider, root => Root, rights => Rights}.

%% A pid of this node, printed as pid_to_list/1 prints it.
server() -> list_to_pid("<0.88.0>").

%%% Layout

release_line_test() ->
    ?assertEqual(<<"release on / (release, local, read-only)\n">>,
                 line(entry(release, [], [], ro), release)).

erofs_line_test() ->
    ?assertEqual(<<"erofs on /usr/share (erofs, local, read-only)\n">>,
                 line(entry({erofs, image}, [<<"usr">>, <<"share">>], [], ro), erofs)).

%% /media, the media tree, answers its own type whatever its drives hold
%% (docs/design-drives.md, "Mounting it").
media_grant_line_test() ->
    ?assertEqual(<<"<0.88.0>:/media on /media (media)\n">>,
                 line(entry({grant, server(), <<"media">>}, [<<"media">>], [], rw),
                      {magic, ?ERX_P9_MAGIC_MEDIA})).

%% The case the user met: /data, a facet's grant on the SD card's littlefs volume.
littlefs_grant_line_test() ->
    ?assertEqual(<<"<0.88.0>:/data on /data (littlefs)\n">>,
                 line(entry({grant, server(), <<"data">>}, [<<"data">>], [], rw),
                      {magic, ?ERX_P9_MAGIC_LITTLEFS})).

read_only_and_runnable_grants_are_read_only_test() ->
    [?assertEqual(<<"<0.88.0>:/bin on /usr/local/bin (littlefs, read-only)\n">>,
                  line(entry({grant, server(), <<"bin">>}, [<<"usr">>, <<"local">>, <<"bin">>], [], Rights),
                       {magic, ?ERX_P9_MAGIC_LITTLEFS}))
     || Rights <- [ro, rx]].

bind_root_follows_the_source_test() ->
    ?assertEqual(<<"<0.88.0>:/data/a/b on /x (littlefs)\n">>,
                 line(entry({grant, server(), <<"data">>}, [<<"x">>], [<<"a">>, <<"b">>], rw),
                      {magic, ?ERX_P9_MAGIC_LITTLEFS})),
    ?assertEqual(<<"release:/lib on /l (release, local, read-only)\n">>,
                 line(entry(release, [<<"l">>], [<<"lib">>], ro), release)).

ended_grant_has_no_type_test() ->
    ?assertEqual(<<"ended on /data (-)\n">>, line(entry(ended, [<<"data">>], [], rw), unknown)).

%%% Types

each_magic_has_its_name_test() ->
    ?assertEqual([<<"littlefs">>, <<"tmpfs">>, <<"procfs">>, <<"devfs">>, <<"ramfs">>],
                 [erx_cmd_mount:type_name({magic, Magic})
                  || Magic <- [?ERX_P9_MAGIC_LITTLEFS, ?ERX_P9_MAGIC_TMPFS, ?ERX_P9_MAGIC_PROCFS,
                               ?ERX_P9_MAGIC_DEVFS, ?ERX_P9_MAGIC_RAMFS]]).

%% A number no member names prints as the server sent it, at most ten characters.
unknown_magic_prints_in_hex_test() ->
    ?assertEqual(<<"0x0">>, erx_cmd_mount:type_name({magic, 0})),
    ?assertEqual(<<"0xffffffff">>, erx_cmd_mount:type_name({magic, 16#ffffffff})),
    ?assertEqual(<<"-">>, erx_cmd_mount:type_name(unknown)).

%% The type each server answers statfs with is the one `mount` names for it. erx_lfs
%% answers its type even when its volume's process has ended.
servers_answer_their_type_test() ->
    {ok, #{type := Proc}} = erx_procfs:statfs(undefined),
    Dead = spawn(fun() -> ok end),
    Monitor = monitor(process, Dead),
    receive {'DOWN', Monitor, process, Dead, _} -> ok end,
    {ok, #{type := Littlefs}} = erx_lfs:statfs({Dead, make_ref(), data}),
    ?assertEqual([<<"procfs">>, <<"littlefs">>],
                 [erx_cmd_mount:type_name({magic, Type}) || Type <- [Proc, Littlefs]]).

%%% Escaping

%% A tree's and a point's names are text another domain may have chosen: each control
%% character, tab and newline included, leaves the line escaped.
names_are_escaped_test() ->
    Line = line(entry({grant, server(), <<"d\e]0;x\a">>}, [<<"a\nb">>], [<<"t\tu">>], rw),
                {magic, ?ERX_P9_MAGIC_TMPFS}),
    ?assertEqual(nomatch, re:run(binary:part(Line, 0, byte_size(Line) - 1), "[\\x00-\\x1f\\x7f]")),
    ?assertMatch({_, _}, binary:match(Line, <<" on /a\\nb (tmpfs)\n">>)).

%%% Running

run_line(Source) ->
    {Table, []} = erx_shell_namespace:build(
                    [{Module, Module:module_info(attributes), Module:module_info(exports)}
                     || Module <- [erx_cmd_mount, erx_cmd_umount]]),
    State = erx_shell_runner:state(#{cwd => <<"/">>, fds => #{0 => null, 1 => sink(out), 2 => sink(err)},
                                     table => Table, facets => fun() -> #{} end}),
    Shell = erx_shell_eval:new(#{}, erx_shell_runner:runner(), State),
    {ok, Done} = erx_shell_eval:run_source(Source, Shell),
    {erx_shell_eval:status(Done), shown(out), shown(err)}.

sink(Stream) ->
    Me = self(),
    {tty, fun(Bytes) -> Me ! {Stream, iolist_to_binary(Bytes)}, ok end}.

shown(Stream) -> shown(Stream, []).

shown(Stream, Acc) ->
    receive {Stream, Bytes} -> shown(Stream, [Acc, Bytes])
    after 0 -> iolist_to_binary(Acc)
    end.

%% Stock's prim_file has no namespace table, so the command answers enotsup and prints
%% no line; an argument is a usage error.
stock_has_no_table_test() ->
    {Status, Out, _Err} = run_line(<<"mount">>),
    ?assertNotEqual(<<>>, Status),
    ?assertEqual(<<>>, Out),
    {Usage, <<>>, _} = run_line(<<"mount /data">>),
    ?assertNotEqual(<<>>, Usage).

%%% Placing a tree (docs/design-drives.md, "Placing a volume")

%% Each case runs over erx_ns on erx_ns_prim_stub, as erx_ns_tests do, with a
%% writable grant of erx_fs_test_tree named media mounted at /media, standing in for
%% the media tree: its directory /a stands for a volume, /media/disk0/s1, and its file
%% /a/f for a file on it. The grant's received requests are traced, so a case shows
%% what reached the server.
placing_test_() ->
    {foreach, fun start_media/0, fun stop_media/1,
     [fun mount_places_the_tree_at_dir/1,
      fun mount_r_is_a_read_only_view/1,
      fun umount_removes_the_entry_and_sends_the_server_nothing/1,
      fun a_dev_source_and_t_are_refused_naming_the_working_form/1,
      fun umount_of_no_entry_names_eject/1,
      fun a_source_that_is_not_a_directory_is_refused/1,
      fun every_bind_refuses_a_source_that_is_not_a_directory/1,
      fun usage/1]}.

start_media() ->
    persistent_term:erase(erx_ns),
    persistent_term:put(erx_ns_prim_stub_walk, true),
    {ok, Ns} = erx_ns:start_link(erx_ns_prim_stub),
    unlink(Ns),
    {ok, Grant, Handle} = erx_fs:start_link(erx_fs_test_tree, [{name, <<"media">>}], rw),
    unlink(Grant),
    ok = erx_ns:mount(Handle, <<"/media">>, [rw]),
    ok = erx_ns:mount_facets([]),
    1 = erlang:trace(Grant, true, ['receive']),
    {Ns, Grant}.

stop_media({Ns, Grant}) ->
    [begin
         Ref = monitor(process, Pid),
         exit(Pid, kill),
         receive {'DOWN', Ref, process, Pid, _} -> ok end
     end || Pid <- [Ns, Grant]],
    persistent_term:erase(erx_ns),
    persistent_term:erase(erx_ns_prim_stub_walk),
    flush().

flush() ->
    receive _ -> flush() after 0 -> ok end.

table() -> erx_ns_prim_stub:erx_mounts().

points() -> [Point || #{point := Point} <- table()].

%% A model of the resolver, kept to what these cases need: the grant and target a
%% path reaches through the table, as prim_file resolves it on erXos: its longest-prefix entry, and the names below that entry's point added
%% to the entry's root.
reach(Path) ->
    Names = [Name || Name <- binary:split(Path, <<"/">>, [global]), Name =/= <<>>],
    Holders = [{length(Point), Entry} || #{point := Point} = Entry <- table(), lists:prefix(Point, Names)],
    [{Length, #{provider := {grant, Pid, Tree}, root := Root, rights := Rights}} | _] =
        lists:reverse(lists:keysort(1, Holders)),
    {{Pid, Tree, Rights}, {target, Root ++ lists:nthtail(Length, Names)}}.

read_at(Path) ->
    {Grant, Where} = reach(Path),
    erx_file_remote:read_file(Grant, Where).

write_at(Path, Bytes) ->
    {Grant, Where} = reach(Path),
    case erx_file_remote:open(Grant, Where, [write, binary]) of
        {ok, Fd} ->
            Written = erx_file_remote:write(Fd, Bytes),
            ok = erx_file_remote:close(Fd),
            Written;
        {error, _} = Refused ->
            Refused;
        %% A refusal at the walk comes back as the walk's reply, for prim_file to resume
        %% from; the resolver answers its error.
        {resume, 1, {_Walked, {error, _} = Refused}} ->
            Refused
    end.

%% The requests the grant received since the last call.
received(Grant) ->
    Ref = erlang:trace_delivered(Grant),
    receive {trace_delivered, Grant, Ref} -> ok end,
    received_now(Grant, []).

received_now(Grant, Acc) ->
    receive {trace, Grant, 'receive', Message} -> received_now(Grant, [Message | Acc])
    after 0 -> lists:reverse(Acc)
    end.

%% mount SOURCE DIR is a bind: the entry at /mnt is the same grant rooted at the
%% source's place, so a write through /mnt reads back through /media and the other
%% way round, and mount prints nothing.
mount_places_the_tree_at_dir({_Ns, Grant}) ->
    fun() ->
        ?assertEqual({<<>>, <<>>, <<>>}, run_line(<<"mount /media/a /mnt">>)),
        ?assertMatch([#{provider := {grant, Grant, <<"media">>}, root := [<<"a">>], rights := rw}],
                     [Entry || #{point := [<<"mnt">>]} = Entry <- table()]),
        ?assertEqual(ok, write_at(<<"/mnt/f">>, <<"through mnt">>)),
        ?assertEqual({ok, <<"through mnt">>}, read_at(<<"/media/a/f">>)),
        ?assertEqual(ok, write_at(<<"/media/a/f">>, <<"through media">>)),
        ?assertEqual({ok, <<"through media">>}, read_at(<<"/mnt/f">>))
    end.

%% mount -r makes a read-only view: a write through /ro answers erofs while the
%% volume still writes through /media, and /ro reads what that wrote.
mount_r_is_a_read_only_view(_) ->
    fun() ->
        ?assertEqual({<<>>, <<>>, <<>>}, run_line(<<"mount -r /media/a /ro">>)),
        ?assertMatch([#{rights := ro}], [Entry || #{point := [<<"ro">>]} = Entry <- table()]),
        ?assertEqual({error, erofs}, write_at(<<"/ro/f">>, <<"x">>)),
        ?assertEqual(ok, write_at(<<"/media/a/f">>, <<"y">>)),
        ?assertEqual({ok, <<"y">>}, read_at(<<"/ro/f">>))
    end.

%% umount removes the entry alone: nothing is flushed or ejected, so the server
%% receives no request, and /media still reads.
umount_removes_the_entry_and_sends_the_server_nothing({_Ns, Grant}) ->
    fun() ->
        {<<>>, <<>>, <<>>} = run_line(<<"mount /media/a /mnt">>),
        _ = received(Grant),
        ?assertEqual({<<>>, <<>>, <<>>}, run_line(<<"umount /mnt">>)),
        ?assertEqual([], received(Grant)),
        ?assertNot(lists:member([<<"mnt">>], points())),
        ?assert(lists:member([<<"media">>], points())),
        ?assertMatch({ok, _}, read_at(<<"/media/a/f">>))
    end.

%% No device argument and no type: a SOURCE under /dev, however it is spelled, and
%% -t are refused with the form that works, and the table does not change.
a_dev_source_and_t_are_refused_naming_the_working_form(_) ->
    fun() ->
        Before = table(),
        [begin
             {Status, Out, Err} = run_line(Line),
             ?assertEqual(<<"invalid argument">>, Status),
             ?assertEqual(<<>>, Out),
             ?assertMatch({_, _}, binary:match(Err, <<"mount [-r] /media/diskN/sN DIR">>)),
             ?assertEqual(Before, table())
         end || Line <- [<<"mount /dev/disk0 /mnt">>, <<"mount -r /dev /mnt">>,
                         <<"mount /media/../dev/disk0 /mnt">>, <<"mount dev/disk0 /mnt">>,
                         <<"mount -t msdosfs /media/a /mnt">>, <<"mount -r -tmsdosfs /media/a /mnt">>]]
    end.

%% umount of a path that is no entry names the step that makes a stick safe to pull.
umount_of_no_entry_names_eject(_) ->
    fun() ->
        Before = table(),
        {Status, <<>>, Err} = run_line(<<"umount /media/a">>),
        ?assertEqual(<<"invalid argument">>, Status),
        ?assertMatch({_, _}, binary:match(Err, <<"echo eject > /media/diskN/ctl">>)),
        ?assertEqual(Before, table())
    end.

%% A SOURCE that is not a directory the session reaches is refused with the error of
%% reading its file info, and the table is as it was: nothing is bound for a place
%% that answers enoent or enotdir at each use (design-shell.md, mount).
a_source_that_is_not_a_directory_is_refused(_) ->
    fun() ->
        Before = table(),
        [begin
             {Status, <<>>, Err} = run_line(Line),
             ?assertEqual(Reason, Status),
             ?assertMatch({_, _}, binary:match(Err, Source)),
             ?assertEqual(Before, table())
         end || {Line, Source, Reason} <-
                    [{<<"mount /media/none /mnt">>, <<"/media/none">>, <<"no such file or directory">>},
                     {<<"mount -r /media/a/none /mnt">>, <<"/media/a/none">>, <<"no such file or directory">>},
                     {<<"mount /media/a/f /mnt">>, <<"/media/a/f">>, <<"not a directory">>}]]
    end.

%% The check is erx_ns's own, so a bind from any caller is refused alike, and a
%% directory still binds.
every_bind_refuses_a_source_that_is_not_a_directory(_) ->
    fun() ->
        Before = table(),
        ?assertEqual({error, enoent}, erx_ns:bind(<<"/media/none">>, <<"/mnt">>)),
        ?assertEqual({error, enotdir}, erx_ns:bind(<<"/media/a/f">>, <<"/mnt">>, [ro])),
        ?assertEqual({error, enotdir}, erx_ns:bind(<<"/media/a/f/x">>, <<"/mnt">>)),
        ?assertEqual(Before, table()),
        ?assertEqual(ok, erx_ns:bind(<<"/media/a/b">>, <<"/mnt">>)),
        %% /svc, with no facet held or many, and a holder's own root are directories by
        %% construction, and walk nothing.
        ?assertEqual(ok, erx_ns:bind(<<"/svc">>, <<"/s">>)),
        ?assertEqual(ok, erx_ns:bind(<<"/media">>, <<"/m">>))
    end.

usage(_) ->
    fun() ->
        Before = table(),
        [begin
             {Status, <<>>, Err} = run_line(Line),
             ?assertNotEqual(<<>>, Status),
             ?assertMatch({_, _}, binary:match(Err, <<"usage:">>))
         end || Line <- [<<"mount -r">>, <<"mount /media/a">>, <<"mount /media/a /mnt /x">>,
                         <<"mount -w /media/a /mnt">>, <<"umount">>, <<"umount /a /b">>, <<"umount -f /mnt">>]],
        ?assertEqual(Before, table())
    end.
