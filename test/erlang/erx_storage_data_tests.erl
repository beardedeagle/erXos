%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

%% The data partition's layout, erx_storage_data, over each file system that can
%% serve it: the trees, where each roots, the subtree rules and the directories the
%% mount step makes. Every case takes a backend, a fun that starts a fresh read-write
%% volume and answers {Module, Volume, Stop}: the erx_fs callback module, the volume
%% the grant arguments name and a fun that ends it. Its EUnit cases run over erXos's
%% F2FS on a RAM window (test/host/erx_storage_data_test.rb); the littlefs runner runs
%% the same cases over erx_lfs and the host NIF (test/fixtures/erx_littlefs_tests.erl).
%% The mount step's cases, F2FS's alone, run over a window of the partition process
%% that this module stands in, which names its partition fresh and clears the flag.
%% Nodes are opaque here: a node of one grant is compared with another's by its qid
%% path, the identity both grants share.
-module(erx_storage_data_tests).

-export([cases/0, run/2]).
-export([log/2]).
-export([a_tree_reaches_only_its_own/3, a_state_tree_reaches_only_its_own/3,
         a_home_reaches_only_its_own/3, a_grant_without_its_root_is_not_started/3]).

-include_lib("eunit/include/eunit.hrl").
-include("generated/erx_abi.hrl").

-define(RDWR, {file, 8#644, ?ERX_P9_O_RDWR}).
-define(BLOCK, 4096).
-define(SECTOR, 512).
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

%%% The mount step (docs/design-storage.md, "The first boot")

%% A partition whose blocks 0 and 1 carry littlefs's superblock name at byte
%% 8, the probe's test image, over a window that fails every write: the mount
%% step refuses it, eintegrity, and sends no write and no flush, whether its
%% fresh flag is clear or set, since block 0 is not the stamp.
a_partition_without_a_volume_is_refused_and_written_nothing_test() ->
    Littlefs = <<0:64, "littlefs", 0:((?BLOCK - 16) * 8)>>,
    Medium = {partition(), #{0 => Littlefs, 1 => Littlefs}},
    [begin
         Window = window(Medium, #{flag => Flag, failing => true}),
         ?assertEqual({error, eintegrity}, erx_storage_data:mount(Window, read_write, none)),
         ?assertEqual([], journal(Window))
     end || Flag <- [false, true]].

%% The first mount of a fresh partition, its flag set and its block 0 the
%% stamp the packer wrote, formats it, mounts it and only then clears the
%% flag, and the layout's every directory is there; a second mount of what
%% the first left neither formats nor makes a directory: each has the qid
%% path the first mount made it with.
a_fresh_partition_is_formatted_mounted_and_laid_out_once_test() ->
    Stamp = binary:copy(?ERX_MEDIUM_PARTITION_STAMP_BYTES, ?BLOCK div ?ERX_MEDIUM_PARTITION_STAMP_SIZE),
    First = window({partition(), #{0 => Stamp, 1 => Stamp}}, #{flag => true, failing => false}),
    {ok, Volume} = erx_storage_data:mount(First, read_write, none),
    Made = layout_qids(Volume),
    ok = erx_f2fs_volume:unmount(Volume),
    %% Before the clear, the format's last write, the superblock's first copy
    %% in block 0, its flush, and then the mount's checkpoint.
    {Cleared, [clear | _]} = lists:splitwith(fun(Entry) -> Entry =/= clear end, journal(First)),
    %% The second copy, in block 1, is flushed before the first is written.
    {MountedLastFirst, [{write, 0, Super}, flush, {write, 1, Super} | _]} =
        lists:splitwith(fun(Entry) -> not is_tuple(Entry) orelse element(2, Entry) =/= 0 end,
                        lists:reverse(Cleared)),
    ?assertMatch(<<_:1024/binary, ?ERX_F2FS_MAGIC:32/little, _/binary>>, Super),
    [flush | Mounted] = lists:reverse(MountedLastFirst),
    ?assertMatch([{write, _, _} | _], Mounted),
    Second = window(medium(First), #{flag => true, failing => false}),
    {ok, Again} = erx_storage_data:mount(Second, read_write, none),
    ?assertEqual(Made, layout_qids(Again)),
    ?assertEqual([], [Entry || {write, Block, _} = Entry <- journal(Second), Block < 2] ++
                     [clear || clear <- journal(Second)]),
    ok = erx_f2fs_volume:unmount(Again).

%% The data volume mounts read-only on a trial boot, whose mount writes
%% nothing (docs/design-f2fs.md, F2-R5), and read-write on any other; a
%% trial's mount step refuses a fresh partition, erofs, writing nothing.
a_trial_boot_mounts_read_only_test() ->
    ?assertEqual([read_only, read_write, read_write, read_write],
                 [erx_storage_data:mode(Records)
                  || Records <- [[["build", "7"], ["boot", "trial", "b"]], [["boot", "normal", "a"]],
                                 [["boot", "unknown", "none"]], []]]),
    Stamp = binary:copy(?ERX_MEDIUM_PARTITION_STAMP_BYTES, ?BLOCK div ?ERX_MEDIUM_PARTITION_STAMP_SIZE),
    Window = window({partition(), #{0 => Stamp, 1 => Stamp}}, #{flag => true, failing => false}),
    ?assertEqual({error, erofs}, erx_storage_data:mount(Window, read_only, none)),
    ?assertEqual([], journal(Window)).

%% A clear that fails after the format and the mount ends the volume and
%% answers the failure, the flag kept, so the domain's restart asks again.
a_failed_clear_ends_the_volume_test() ->
    Stamp = binary:copy(?ERX_MEDIUM_PARTITION_STAMP_BYTES, ?BLOCK div ?ERX_MEDIUM_PARTITION_STAMP_SIZE),
    Window = window({partition(), #{0 => Stamp, 1 => Stamp}}, #{flag => true, failing => clear}),
    Volumes = fun() -> [P || P <- processes(), proc_lib:translate_initial_call(P) =:= {erx_f2fs_volume, init, 1}] end,
    Before = Volumes(),
    ?assertEqual({error, eio}, erx_storage_data:mount(Window, read_write, none)),
    timer:sleep(100),
    ?assertEqual([], Volumes() -- Before),
    ?assertEqual([], [clear || clear <- journal(Window)]).

%% Under the recovery option, erx.data=format, a data partition whose mount
%% fails, its flag clear or set over blocks that are not the stamp, is
%% formatted and mounted after one warning line, logged before the first
%% write; nothing is cleared, so the flag stays as it was, and the new volume
%% has its layout.
a_data_partition_that_fails_its_mount_is_formatted_under_the_option_test() ->
    Littlefs = <<0:64, "littlefs", 0:((?BLOCK - 16) * 8)>>,
    [begin
         Window = window({partition(), #{0 => Littlefs, 1 => Littlefs}}, #{flag => Flag, failing => false}),
         {ok, Volume} = logged(Window, fun() -> erx_storage_data:mount(Window, read_write, format) end),
         ?assertEqual(4, map_size(layout_qids(Volume))),
         ok = erx_f2fs_volume:unmount(Volume),
         [{logged, Line}, {write, _, _} | _] = Journal = journal(Window),
         ?assertEqual("storage: data partition does not mount (eintegrity); erx.data=format: formatting it, "
                      "128 MiB, its files are lost", Line),
         ?assertEqual([], [clear || clear <- Journal]),
         %% The format ends at the superblock written over block 0.
         ?assertMatch(<<_:1024/binary, ?ERX_F2FS_MAGIC:32/little, _/binary>>,
                      lists:last([Super || {write, 0, Super} <- Journal]))
     end || Flag <- [false, true]].

%% Under the option a data partition whose volume mounts is mounted, never
%% formatted: no write reaches the superblocks and its directories keep the
%% qid paths they were made with.
a_volume_that_mounts_is_not_formatted_under_the_option_test() ->
    Stamp = binary:copy(?ERX_MEDIUM_PARTITION_STAMP_BYTES, ?BLOCK div ?ERX_MEDIUM_PARTITION_STAMP_SIZE),
    First = window({partition(), #{0 => Stamp, 1 => Stamp}}, #{flag => true, failing => false}),
    {ok, Volume} = erx_storage_data:mount(First, read_write, none),
    Made = layout_qids(Volume),
    ok = erx_f2fs_volume:unmount(Volume),
    Second = window(medium(First), #{flag => false, failing => false}),
    {ok, Again} = logged(Second, fun() -> erx_storage_data:mount(Second, read_write, format) end),
    ?assertEqual(Made, layout_qids(Again)),
    ok = erx_f2fs_volume:unmount(Again),
    ?assertEqual([], [Entry || {Kind, Block, _} = Entry <- journal(Second), Kind =:= write, Block < 2] ++
                     [Line || {logged, Line} <- journal(Second)]).

%% The option formats only a read-write mount of the data window: the vault's
%% window, and a trial's mount, whose mount writes nothing, answer the mount's
%% eintegrity with no write and no warning.
the_option_formats_only_the_data_window_read_write_test() ->
    Littlefs = <<0:64, "littlefs", 0:((?BLOCK - 16) * 8)>>,
    [begin
         Window = window({partition(), #{0 => Littlefs, 1 => Littlefs}},
                         #{role => Role, flag => false, failing => false}),
         ?assertEqual({error, eintegrity},
                      logged(Window, fun() -> erx_storage_data:mount(Window, Mode, format) end)),
         ?assertEqual([], journal(Window))
     end || {Role, Mode} <- [{vault, read_write}, {data, read_only}]].

%% Under the option a volume whose checkpoint its checks refuse, a superblock
%% that holds a volume and both packs zeros, is formatted as one whose
%% superblock they refuse is.
a_volume_whose_checkpoint_is_refused_is_formatted_under_the_option_test() ->
    {Partition, Blocks} = unmounted(),
    {ok, #{cp_blkaddr := Pack}} = erx_f2fs_codec:superblock(maps:get(0, Blocks)),
    Zero = <<0:(?BLOCK * 8)>>,
    Window = window({Partition, Blocks#{Pack => Zero, Pack + 512 => Zero}}, #{flag => false, failing => false}),
    {ok, Volume} = logged(Window, fun() -> erx_storage_data:mount(Window, read_write, format) end),
    ok = erx_f2fs_volume:unmount(Volume),
    ?assertMatch([{logged, "storage: data partition does not mount (eintegrity)" ++ _}, {write, _, _} | _],
                 journal(Window)).

%% Under the option a mount that fails for any cause but a volume its checks
%% refuse answers that cause as without the option, with no write and no
%% warning, and the domain's paced restart asks again: a window whose every
%% read fails, eio; a read-write mount whose orphan's freeing reads a block
%% the window refuses, eio. (A volume whose SIT passes the allowance answers
%% enomem, erx_f2fs_volume_tests' the_mount_refuses_what_it_cannot_serve_test.)
%% A window failing reread refuses no block the
%% mount reads, as its need loops read each block once, but each the
%% orphan's freeing reads again, as the mount caches none.
a_mount_that_fails_its_reads_is_not_formatted_under_the_option_test() ->
    unformatted(eio, unmounted(), #{failing => read}).

an_orphan_whose_freeing_fails_a_read_is_not_formatted_under_the_option_test() ->
    unformatted(eio, orphaned(), #{failing => reread}).

%% Only the mount reader's verdict on what the medium holds formats: a check
%% named for the medium that fails after it, over state erXos's own writer
%% changed, answers its eintegrity as without the option, with no write and
%% no warning. Here an orphan the writer left with a link fails its freeing's
%% {orphan, links}, and a mount checkpoint's plan fails {sit, valid_blocks},
%% answered through the volume's test hook.
an_orphan_whose_freeing_fails_a_check_is_not_formatted_under_the_option_test() ->
    unformatted(eintegrity, linked_orphan(), #{failing => false}).

a_check_the_mount_checkpoint_fails_is_not_formatted_under_the_option_test() ->
    Medium = unmounted(),
    persistent_term:put({erx_f2fs_volume, plan}, fun(_Core, _Kind, _Blocks) -> {error, {sit, valid_blocks}} end),
    try unformatted(eintegrity, Medium, #{failing => false})
    after persistent_term:erase({erx_f2fs_volume, plan})
    end.

%% A rule of erXos's own writer that its mount checkpoint's plan breaks, here
%% {sit, summary}, says nothing of the medium: under the option the mount
%% answers eio, as without it, with no write and no warning. No medium leads
%% a correct plan there, so the volume's test hook answers it for the plan.
a_writer_rule_the_mount_checkpoint_breaks_is_not_formatted_under_the_option_test() ->
    Medium = unmounted(),
    persistent_term:put({erx_f2fs_volume, plan}, fun(_Core, _Kind, _Blocks) -> {error, {sit, summary}} end),
    try unformatted(eio, Medium, #{failing => false})
    after persistent_term:erase({erx_f2fs_volume, plan})
    end.

%% A window shorter than the volume its superblocks describe is a question of
%% the partition table, not proof that the medium is corrupt: under the
%% option the mount answers eio, with no write and no warning.
a_window_shorter_than_its_volume_is_not_formatted_under_the_option_test() ->
    {Partition, Blocks} = unmounted(),
    unformatted(eio, {Partition div 2, Blocks}, #{failing => false}).

%% A read-write mount of Medium under the option, over a data window failing
%% as Options says, answers Reason and writes and logs nothing.
unformatted(Reason, Medium, Options) ->
    Window = window(Medium, Options#{flag => false}),
    ?assertEqual({error, Reason}, logged(Window, fun() -> erx_storage_data:mount(Window, read_write, format) end)),
    ?assertEqual([], journal(Window)).

%% The medium a fresh partition's first mount and its unmount leave.
unmounted() ->
    Stamp = binary:copy(?ERX_MEDIUM_PARTITION_STAMP_BYTES, ?BLOCK div ?ERX_MEDIUM_PARTITION_STAMP_SIZE),
    Window = window({partition(), #{0 => Stamp, 1 => Stamp}}, #{flag => true, failing => false}),
    {ok, Volume} = erx_storage_data:mount(Window, read_write, none),
    ok = erx_f2fs_volume:unmount(Volume),
    medium(Window).

%% The medium a volume leaves that ended after an ordinary checkpoint listing
%% an orphan, a file unlinked while it is open.
orphaned() ->
    Window = window(unmounted(), #{flag => false, failing => false}),
    {ok, Volume} = erx_storage_data:mount(Window, read_write, none),
    {ok, Fs} = erx_f2fs:init({Volume, <<"/">>, #{}}),
    {ok, _, Root, _} = erx_f2fs:root(Fs),
    {ok, _Node, _Qid, _Handle} = erx_f2fs:make(Root, <<"orphan">>, ?RDWR, Fs),
    ok = erx_f2fs:unlink(Root, <<"orphan">>, file, Fs),
    ok = erx_f2fs_volume:checkpoint(Volume, #{freeze => false}),
    unlink(Volume),
    exit(Volume, kill),
    medium(Window).

%% The medium of orphaned/0 with its orphan's inode given a link again by the
%% writer's own state, as a writer's bug would leave it: the checkpoint lists
%% an orphan whose freeing fails its check, {orphan, links}.
linked_orphan() ->
    Window = window(unmounted(), #{flag => false, failing => false}),
    {ok, Volume} = erx_storage_data:mount(Window, read_write, none),
    {ok, Fs} = erx_f2fs:init({Volume, <<"/">>, #{}}),
    {ok, _, Root, _} = erx_f2fs:root(Fs),
    {ok, Node, _Qid, _Handle} = erx_f2fs:make(Root, <<"orphan">>, ?RDWR, Fs),
    ok = erx_f2fs:unlink(Root, <<"orphan">>, file, Fs),
    Ino = erx_f2fs_core:ref_nid(Node),
    sys:replace_state(Volume, fun(#{core := Core} = State) ->
                                      {ok, Inode} = erx_f2fs_core:inode(erx_f2fs_core:view(Core), Ino, #{}),
                                      State#{core := erx_f2fs_core:put_node(Core, Ino, {inode, Inode#{i_links := 1}})}
                              end),
    ok = erx_f2fs_volume:checkpoint(Volume, #{freeze => false}),
    unlink(Volume),
    exit(Volume, kill),
    medium(Window).

%% The qid path of each directory the layout makes, by its path.
layout_qids(Volume) ->
    {ok, Fs} = erx_f2fs:init({Volume, <<"/">>, #{}}),
    {ok, _, Top, _} = erx_f2fs:root(Fs),
    maps:from_list([{Path, walked(Fs, Top, binary:split(Path, <<"/">>, [global, trim_all]))}
                    || Path <- [<<"/packages">>, <<"/packages/installed">>, <<"/bt">>, <<"/ssh">>]]).

walked(_Fs, _Dir, []) -> error(empty_path);
walked(Fs, Dir, [Name]) ->
    {ok, _, {?ERX_P9_QTDIR, _, Path}} = erx_f2fs:walk(Dir, Name, Fs),
    Path;
walked(Fs, Dir, [Name | Rest]) ->
    {ok, Next, {?ERX_P9_QTDIR, _, _}} = erx_f2fs:walk(Dir, Name, Fs),
    walked(Fs, Next, Rest).

%%% A window of the partition process, over a medium in memory

%% The data partition's least length in blocks.
partition() -> ?ERX_MEDIUM_DATA_SECTORS_MIN * ?SECTOR div ?BLOCK.

%% A window over Medium, {Partition, Blocks}, zeros where Blocks has none, as
%% erx_blk_window answers its client: a window of the role Options names, data
%% unless it names one, whose info names it fresh
%% while its flag is set and its block 0 is the stamp, read anew at each info,
%% as the partition process decides, and whose clear_fresh clears the flag.
%% Failing true, it answers every write, flush and clear eio; failing clear,
%% only every clear; failing read, every read and clear; failing reread,
%% every read of a block it was asked for before, as a medium does that
%% fails once read, and every clear. It journals, in order, every write and
%% flush asked for, a write by its first block, every clear it answered ok
%% and every warning logged/2 hands it.
window(Medium, #{flag := Flag, failing := Failing} = Options) ->
    Role = maps:get(role, Options, data),
    Mode = case Failing of
               reread -> {reread, #{}};
               _ -> Failing
           end,
    spawn_link(fun() -> window_loop(Medium, {Role, Flag}, Mode, []) end).

%% A read of Addresses on a window failing reread, of Read the blocks read
%% before.
reread(Addresses, Read) ->
    case [A || A <- Addresses, is_map_key(A, Read)] of
        [] -> ok;
        [_ | _] -> {error, eio}
    end.

window_loop({Partition, Blocks} = Medium, {Role, Flag}, Failing, Journal) ->
    Stamp = binary:copy(?ERX_MEDIUM_PARTITION_STAMP_BYTES, ?BLOCK div ?ERX_MEDIUM_PARTITION_STAMP_SIZE),
    receive
        {'$gen_call', From, info} ->
            Fresh = Flag andalso maps:get(0, Blocks, none) =:= Stamp,
            gen_server:reply(From, {ok, #{role => Role, sectors => Partition * ?BLOCK div ?SECTOR,
                                          max_sectors => 64, fresh => Fresh}}),
            window_loop(Medium, {Role, Flag}, Failing, Journal);
        {'$gen_call', From, {read, Sector, Count}} ->
            First = Sector * ?SECTOR div ?BLOCK,
            Addresses = lists:seq(First, First + Count * ?SECTOR div ?BLOCK - 1),
            Answer = case Failing of
                         read -> {error, eio};
                         {reread, Read} -> reread(Addresses, Read);
                         _ -> ok
                     end,
            gen_server:reply(From, case Answer of
                                       ok -> {ok, << <<(maps:get(A, Blocks, <<0:(?BLOCK * 8)>>))/binary>>
                                                     || A <- Addresses >>};
                                       {error, eio} -> Answer
                                   end),
            Failing1 = case Failing of
                           {reread, Before} -> {reread, maps:merge(Before, maps:from_keys(Addresses, true))};
                           _ -> Failing
                       end,
            window_loop(Medium, {Role, Flag}, Failing1, Journal);
        {'$gen_call', From, {write, Sector, Bytes}} when Failing =:= true ->
            gen_server:reply(From, {error, eio}),
            window_loop(Medium, {Role, Flag}, Failing, [{write, Sector * ?SECTOR div ?BLOCK, Bytes} | Journal]);
        {'$gen_call', From, {write, Sector, Bytes}} ->
            gen_server:reply(From, ok),
            First = Sector * ?SECTOR div ?BLOCK,
            Written = maps:from_list([{First + I, binary:part(Bytes, I * ?BLOCK, ?BLOCK)}
                                      || I <- lists:seq(0, byte_size(Bytes) div ?BLOCK - 1)]),
            window_loop({Partition, maps:merge(Blocks, Written)}, {Role, Flag}, Failing,
                        [{write, First, Bytes} | Journal]);
        {'$gen_call', From, flush} when Failing =:= true ->
            gen_server:reply(From, {error, eio}),
            window_loop(Medium, {Role, Flag}, Failing, [flush | Journal]);
        {'$gen_call', From, flush} ->
            gen_server:reply(From, ok),
            window_loop(Medium, {Role, Flag}, Failing, [flush | Journal]);
        {'$gen_call', From, clear_fresh} when Failing =/= false ->
            gen_server:reply(From, {error, eio}),
            window_loop(Medium, {Role, Flag}, Failing, Journal);
        {'$gen_call', From, clear_fresh} when Flag ->
            gen_server:reply(From, ok),
            window_loop(Medium, {Role, false}, Failing, [clear | Journal]);
        {'$gen_call', From, clear_fresh} ->
            gen_server:reply(From, {error, einval}),
            window_loop(Medium, {Role, Flag}, Failing, Journal);
        {'$gen_call', From, journal} ->
            gen_server:reply(From, lists:reverse(Journal)),
            window_loop(Medium, {Role, Flag}, Failing, Journal);
        {'$gen_call', From, medium} ->
            gen_server:reply(From, Medium),
            window_loop(Medium, {Role, Flag}, Failing, Journal);
        {logged, Line} ->
            window_loop(Medium, {Role, Flag}, Failing, [{logged, Line} | Journal])
    end.

%% The logger handler logged/2 installs: each warning the mount step logs,
%% journalled by the window in its order among the requests, since a handler
%% runs in the logging process, the one that sends the window its requests.
-doc false.
log(#{level := warning, msg := {Format, Args}}, #{config := #{window := Window}}) ->
    Window ! {logged, lists:flatten(io_lib:format(Format, Args))};
log(_Event, _Config) ->
    ok.

%% Fun's answer, with every warning logged meanwhile journalled by Window.
logged(Window, Fun) ->
    ok = logger:add_handler(?MODULE, ?MODULE, #{config => #{window => Window}}),
    try Fun() after ok = logger:remove_handler(?MODULE) end.

journal(Window) -> gen_server:call(Window, journal).

medium(Window) -> gen_server:call(Window, medium).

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
