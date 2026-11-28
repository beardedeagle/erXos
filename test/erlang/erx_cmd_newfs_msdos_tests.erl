%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

%% newfs_msdos (docs/design-newfs-msdos.md, "Host tests"): the command line, the
%% readers' verdict and the effect, run through run/3 over a fake file whose every
%% effect is logged, and through run/2 over host files, which the FAT server's volume
%% process then mounts and fills, and through the shell, which refuses it in a release
%% without the readers. With ERX_NEWFS_OUT set, the images are left there for
%% the second opinions (fsimg's verify and macOS's fsck_msdos) of
%% test/host/erx_cmd_newfs_msdos_test.rb.
-module(erx_cmd_newfs_msdos_tests).

-include_lib("eunit/include/eunit.hrl").

-define(SECTOR, 512).
-define(MIB, 1048576).
-define(FAILED, {error, {reported, <<"1">>}}).
-define(TIME, <<"315532800">>).

%% ---------------------------------------------------------------------------
%% The command line
%% ---------------------------------------------------------------------------

option_errors_are_refused_by_name_before_any_open_test() ->
    Cases = [{[<<"-F">>, <<"13">>], <<"13: bad FAT type">>},
             {[<<"-F">>, <<"12">>], <<"FAT12 is not supported">>},
             {[<<"-c">>, <<"abc">>], <<"abc: bad sectors/cluster">>},
             {[<<"-c">>, <<"0x">>], <<"0x: bad sectors/cluster">>},
             {[<<"-c">>, <<"256">>], <<"256: bad sectors/cluster">>},
             {[<<"-c">>, <<"128">>], <<"-c 128: clusters over 32 KiB are outside the FAT specification">>},
             {[<<"-b">>, <<"65536">>], <<"-b 65536: clusters over 32 KiB are outside the FAT specification">>},
             {[<<"-S">>, <<"4096">>], <<"-S 4096: erXos drives have 512-byte sectors">>},
             {[<<"-a">>, <<"4">>], <<"-a is not supported">>},
             {[<<"-e">>, <<"224">>], <<"-e is not supported">>},
             {[<<"-f">>, <<"1440">>], <<"-f is not supported">>},
             {[<<"-B">>, <<"/boot">>], <<"-B is not supported">>},
             {[<<"-h">>, <<"16">>], <<"-h is not supported">>},
             {[<<"-@">>, <<"1m">>], <<"-@ is not supported: format the volume's file, /media/raw/diskN/sN.data">>},
             {[<<"-F">>, <<"32">>, <<"-k">>, <<"2">>], <<"-k 2: FSInfo is sector 1 and the backup boot sector 6">>},
             {[<<"-F">>, <<"32">>, <<"-r">>, <<"8">>], <<"too few reserved sectors (need 9 have 8)">>},
             {[<<"-F">>, <<"16">>, <<"-k">>, <<"6">>], <<"-k is not a legal FAT12/16 option">>},
             {[<<"-A">>, <<"-r">>, <<"4">>], <<"align (-A) is incompatible with -r">>},
             {[<<"-m">>, <<"0xf4">>], <<"-m 0xf4: the FAT specification allows">>},
             {[<<"-L">>, <<"A.B">>], <<"A.B: bad volume label">>},
             {[<<"-O">>, <<"TOO-LONG-OEM">>], <<"TOO-LONG-OEM: OEM string too long">>},
             {[<<"-N">>, <<"-C">>, <<"1m">>], <<"create (-C) is incompatible with -N">>},
             {[<<"-C">>, <<"1q">>], <<"1q: bad create size">>},
             {[<<"-C">>, <<"1p">>], <<"1p: not supported yet create size">>},
             {[<<"-C">>, <<"8589934592g">>], <<"8589934592g: bad create size">>},
             {[<<"-T">>, <<"soon">>], <<"Can't parse timestamp 'soon'">>}],
    lists:foreach(fun({Options, Message}) ->
                          {Status, _Out, Err, Log} = newfs(Options ++ [<<"/x">>], fake(8 * ?MIB)),
                          ?assertEqual({Options, ?FAILED}, {Options, Status}),
                          ?assertMatch({Options, {_, _}}, {Options, binary:match(Err, <<"newfs_msdos: ", Message/binary>>)}),
                          ?assertEqual({Options, false}, {Options, lists:member(open, Log)})
                  end, Cases).

operands_are_refused_by_name_test() ->
    {?FAILED, _, Disk, _} = newfs([<<"disk0">>], fake(8 * ?MIB)),
    ?assertEqual(<<"newfs_msdos: disk0: name a file; a drive's sectors are /media/raw/diskN/data or sN.data\n">>, Disk),
    {?FAILED, _, Type, _} = newfs([<<"/x">>, <<"floppy">>], fake(8 * ?MIB)),
    ?assertEqual(<<"newfs_msdos: floppy: erXos has no disktab\n">>, Type),
    Directory = (fake(8 * ?MIB))#{stat := fun(_) -> {ok, #{type => directory, size => 0, mtime => 0}} end},
    {?FAILED, _, Dir, _} = newfs([<<"/tmp">>], Directory),
    ?assertMatch({_, _}, binary:match(Dir, <<"/tmp: name a file">>)),
    Missing = (fake(8 * ?MIB))#{stat := fun(_) -> {error, enoent} end},
    {?FAILED, _, None, _} = newfs([<<"/nothing">>], Missing),
    ?assertEqual(<<"newfs_msdos: /nothing: no such file or directory\n">>, None),
    ?assertEqual({error, usage}, element(1, newfs([], fake(8 * ?MIB)))),
    ?assertEqual({error, usage}, element(1, newfs([<<"-q">>, <<"/x">>], fake(8 * ?MIB)))),
    ?assertEqual({error, usage}, element(1, newfs([<<"/a">>, <<"b">>, <<"c">>], fake(8 * ?MIB)))).

%% ---------------------------------------------------------------------------
%% The readers' verdict
%% ---------------------------------------------------------------------------

the_readers_refuse_these_plans_before_any_open_test_() ->
    {timeout, 120, fun the_readers_refuse_these_plans_before_any_open/0}.

the_readers_refuse_these_plans_before_any_open() ->
    Cases = [{[], 4160, <<"FreeBSD's layout gives FATs of 16 sectors for 4095 clusters, which need 17; erXos does "
                          "not write it (another -s or -c gives another layout)">>},
             {[<<"-F">>, <<"32">>, <<"-c">>, <<"1">>], 131072, <<"FATs of 1008 sectors for 129024 clusters">>},
             {[<<"-F">>, <<"16">>, <<"-c">>, <<"2">>], 131596,
              <<"FreeBSD's layout gives 65525 clusters, too many for FAT16; erXos does not write it "
                "(-F 32, or another -s or -c)">>},
             {[<<"-F">>, <<"16">>, <<"-c">>, <<"2">>, <<"-O">>, <<"EXFAT">>], 16384,
              <<"-O EXFAT: the volume would read as exfat">>},
             {[<<"-F">>, <<"16">>, <<"-c">>, <<"2">>, <<"-s">>, <<"16385">>], 16384,
              <<"-s 16385: larger than /x (16384 sectors)">>},
             {[], 1 bsl 29, <<"8386559 clusters are more than erXos mounts writable (4194304); give -s for a smaller "
                              "volume">>}],
    lists:foreach(fun({Options, Sectors, Message}) ->
                          {Status, _Out, Err, Log} = newfs(Options ++ [<<"/x">>], fake(Sectors * ?SECTOR)),
                          ?assertEqual({Options, ?FAILED}, {Options, Status}),
                          ?assertMatch({Options, {_, _}}, {Options, binary:match(Err, Message)}),
                          ?assertEqual({Options, [stat]}, {Options, Log})
                  end, Cases).

s_up_to_the_file_is_accepted_test() ->
    ?assertMatch({ok, _}, erx_cmd_newfs_msdos:plan(options(#{fat_type => 16, cluster => {c, 2}, size => 16384}), 16384)),
    ?assertMatch({error, {verdict, {longer_than_file, 16385, 16384}}},
                 erx_cmd_newfs_msdos:plan(options(#{fat_type => 16, cluster => {c, 2}, size => 16385}), 16384)).

%% Where FreeBSD would choose FAT12, the refusal names a form that plan/2 accepts.
fat12_by_size_names_a_form_that_is_accepted_test_() ->
    {timeout, 120, fun fat12_by_size_names_a_form_that_is_accepted/0}.

fat12_by_size_names_a_form_that_is_accepted() ->
    {error, {fat12, {cluster, Cluster}}} = erx_cmd_newfs_msdos:plan(options(#{}), 16384),
    ?assertMatch({ok, _}, erx_cmd_newfs_msdos:plan(options(#{fat_type => 16, cluster => {c, Cluster}}), 16384)),
    ?assertMatch({error, _}, erx_cmd_newfs_msdos:plan(options(#{fat_type => 16, cluster => {c, Cluster * 2}}), 16384)),
    {?FAILED, _, Small, [stat]} = newfs([<<"/x">>], fake(3000 * ?SECTOR)),
    ?assertEqual(<<"newfs_msdos: FAT12 is not supported, and 3000 sectors are too few for FAT16: it needs 4150 with "
                   "-F 16 -c 1\n">>, Small),
    One = options(#{fat_type => 16, cluster => {c, 1}}),
    ?assertMatch({ok, _}, erx_cmd_newfs_msdos:plan(One, 4150)),
    ?assertMatch({error, _}, erx_cmd_newfs_msdos:plan(One, 4149)).

%% A medium that held a UFS2 superblock and a littlefs volume reads as FAT alone after
%% the format, since the written set holds every sector the probe reads.
stale_signatures_do_not_outlive_the_format_test() ->
    Size = 8 * ?MIB,
    Stale = #{514 => sector_with(348, <<16#19540119:32/little>>), 8 => sector_with(8, <<"littlefs">>)},
    ?assertMatch({ok, #{format := Format}} when Format =/= unknown,
                 erx_media_probe:format(fun(N) -> {ok, maps:get(N, Stale, zero())} end, Size div ?SECTOR, [fat])),
    Io = fake(Size, Stale),
    {ok, _, _, _} = newfs(args([<<"-F">>, <<"16">>, <<"-c">>, <<"2">>]), Io),
    Medium = medium(),
    Read = fun(N) -> {ok, binary:part(Medium, N * ?SECTOR, ?SECTOR)} end,
    ?assertMatch({ok, #{format := fat, also := []}}, erx_media_probe:format(Read, Size div ?SECTOR, [fat])),
    ?assertMatch(#{format := fat, fat := 16, mount := rw}, mounted(Medium)).

%% ---------------------------------------------------------------------------
%% The effect
%% ---------------------------------------------------------------------------

a_size_changed_at_the_open_writes_nothing_test() ->
    Io = (fake(8 * ?MIB))#{fstat := fun(fd) -> log(fstat), {ok, 9 * ?MIB} end},
    {Status, Out, Err, Log} = newfs(args([<<"-F">>, <<"16">>, <<"-c">>, <<"2">>]), Io),
    ?assertEqual(?FAILED, Status),
    ?assertEqual(<<"newfs_msdos: /x: its size changed from 16384 to 18432 sectors as it was opened; nothing was "
                   "written\n">>, Err),
    ?assertEqual(<<>>, Out),
    ?assertEqual([stat, open, fstat, close], Log).

the_written_set_goes_in_runs_and_sector_0_last_test() ->
    {ok, Out, <<>>, Log} = newfs(args([<<"-F">>, <<"32">>, <<"-c">>, <<"1">>]), fake(40 * ?MIB)),
    ?assertMatch({_, _}, binary:match(Out, <<"FAT32 clusters">>)),
    [stat, open, fstat | Writes] = Log,
    {Runs, [sync, {pwrite, 0, 1}, sync, close]} = lists:splitwith(fun(Step) -> Step =/= sync end, Writes),
    Sectors = lists:append([lists:seq(First, First + Count - 1) || {pwrite, First, Count} <- Runs]),
    ?assertEqual(lists:usort(Sectors), Sectors),
    ?assertNot(lists:member(0, Sectors)),
    ?assert(lists:all(fun({pwrite, _First, Count}) -> Count =< 128 end, Runs)),
    %% The written set is FreeBSD's extent and the probe's sectors, all of them written.
    {ok, #{layout := Layout, written := Written}} =
        erx_cmd_newfs_msdos:plan(options(#{fat_type => 32, cluster => {c, 1}}), 40 * ?MIB div ?SECTOR),
    ?assertEqual(lists:append([lists:seq(F, F + C - 1) || {F, C} <- Written]), [0 | Sectors]),
    ?assertEqual(erx_fat_format:sector(Layout, 0), binary:part(medium(), 0, ?SECTOR)).

a_failed_write_is_reported_and_the_file_closed_test() ->
    Io = (fake(8 * ?MIB))#{pwrite := fun(fd, Offset, _Bytes) -> log({pwrite, Offset div ?SECTOR}), {error, eio} end},
    {?FAILED, _Out, Err, Log} = newfs(args([<<"-F">>, <<"16">>, <<"-c">>, <<"2">>]), Io),
    ?assertMatch({_, _}, binary:match(Err, <<"newfs_msdos: /x: write failed: ">>)),
    ?assertMatch({_, _}, binary:match(Err, <<"; the volume is not formatted\n">>)),
    ?assertEqual([stat, open, fstat, {pwrite, 1}, close], Log).

%% The operand's bytes are printed as the user gave them, UTF-8 or not.
a_path_is_printed_as_its_bytes_test() ->
    Path = <<"/a/", 16#e6, 16#97, 16#a5, ".img">>,
    Io = (fake(8 * ?MIB))#{stat := fun(Named) when Named =:= Path ->
                                           log(stat), {ok, #{type => regular, size => 8 * ?MIB, mtime => 0}};
                                      (_Other) -> {error, enoent}
                                   end},
    {ok, Out, <<>>, [stat]} = newfs([<<"-N">> | args([<<"-F">>, <<"16">>, <<"-c">>, <<"2">>], Path)], Io),
    Size = byte_size(Path),
    ?assertMatch(<<Path:Size/binary, ": ", _/binary>>, Out).

n_prints_the_layout_and_opens_nothing_test() ->
    {ok, Out, <<>>, Log} = newfs([<<"-N">> | args([<<"-F">>, <<"16">>, <<"-c">>, <<"2">>])], fake(8 * ?MIB)),
    ?assertEqual([stat], Log),
    [First, Second, <<>>] = binary:split(Out, <<"\n">>, [global]),
    ?assertMatch(<<"/x: ", _/binary>>, First),
    ?assertMatch({_, _}, binary:match(First, <<"FAT16 clusters (1024 bytes/cluster)">>)),
    ?assertMatch(<<"BytesPerSec=512 SecPerClust=2 ", _/binary>>, Second).

c_creates_the_file_at_its_size_test() ->
    Dir = scratch(),
    Path = list_to_binary(filename:join(Dir, "created.img")),
    ok = file:write_file(Path, binary:copy(<<1>>, 3 * ?MIB)),
    {ok, _Out, <<>>} = command([<<"-C">>, <<"8m">> | args([<<"-F">>, <<"16">>, <<"-c">>, <<"2">>], Path)]),
    {ok, Bytes} = file:read_file(Path),
    ?assertEqual(8 * ?MIB, byte_size(Bytes)),
    %% Created empty: what the format does not write is zero, the old bytes gone.
    ?assertEqual(<<0:(?SECTOR * 8)>>, binary:part(Bytes, 3 * ?MIB - ?SECTOR, ?SECTOR)).

%% ---------------------------------------------------------------------------
%% Format, then mount
%% ---------------------------------------------------------------------------

format_then_mount_test_() ->
    [{Name, {timeout, 300, fun() -> format_then_mount(Name, Size, Options, Type, Label) end}}
     || {Name, Size, Options, Type, Label} <-
            [{"fat16", 8 * ?MIB, [<<"-F">>, <<"16">>, <<"-c">>, <<"2">>, <<"-L">>, <<"STICK16">>], 16, <<"STICK16">>},
             {"fat32", 40 * ?MIB, [<<"-F">>, <<"32">>, <<"-c">>, <<"1">>, <<"-L">>, <<"STICK32">>], 32, <<"STICK32">>}]].

format_then_mount(Name, Size, Options, Type, Label) ->
    Path = list_to_binary(filename:join(out(), Name ++ "-empty.img")),
    ok = file:write_file(Path, <<0:(Size * 8)>>),
    {ok, Out, <<>>} = command(args(Options, Path)),
    ?assertMatch({_, _}, binary:match(Out, iolist_to_binary(io_lib:format("FAT~b clusters", [Type])))),
    {ok, Empty} = file:read_file(Path),
    Proxy = erx_media_volume_write_tests:ram(Empty, infinity),
    Pid = volume(Proxy, Size div ?SECTOR),
    ?assertMatch(#{format := fat, fat := Type, mount := rw, label := Label}, erx_media_volume:outcome(Pid)),
    {ok, dir, Root} = erx_media_volume:root(Pid),
    {ok, dir, Docs} = erx_media_volume:mkdir(Pid, Root, <<"Documents">>),
    {ok, file, Notes} = erx_media_volume:create(Pid, Docs, <<"notes for the stick.txt">>),
    {ok, 6} = erx_media_volume:write(Pid, Notes, 0, <<"hello\n">>),
    finish(Pid),
    {Filled, _Writes, _Log} = erx_media_volume_write_tests:ram_final(Proxy),
    ok = file:write_file(filename:join(out(), Name ++ "-filled.img"), Filled),
    Again = volume(erx_media_volume_write_tests:ram(Filled, infinity), Size div ?SECTOR),
    ?assertMatch(#{format := fat, fat := Type, mount := rw}, erx_media_volume:outcome(Again)),
    finish(Again).

%% ---------------------------------------------------------------------------
%% Through the shell
%% ---------------------------------------------------------------------------

%% The system release and the app template's ship erx_shell without FAT's read core
%% and the drives' readers, so there the shell refuses the command before it runs,
%% naming both; a session's release ships them, and there it runs. A release ships
%% what its boot script loads, here the application specifications loaded by hand,
%% since the host build writes no application files.
the_shell_refuses_it_where_the_release_lacks_the_readers_test() ->
    Shell = {application, erx_shell, [{modules, [erx_cmd_newfs_msdos]}]},
    Readers = [{application, Name, []} || Name <- [erx_fat, erx_media]],
    try
        ok = application:load(Shell),
        {Without, []} = erx_shell_namespace:from_applications([erx_shell]),
        ?assertEqual({<<"not_available">>, <<>>,
                      <<"newfs_msdos: not available in this release: needs erx_fat, erx_media\n">>},
                     through_shell(<<"newfs_msdos -N image">>, Without)),
        [ok = application:load(Spec) || Spec <- Readers],
        {With, []} = erx_shell_namespace:from_applications([erx_shell]),
        ?assertMatch({<<"usage">>, <<>>, <<"usage: newfs_msdos ", _/binary>>},
                     through_shell(<<"newfs_msdos">>, With))
    after
        [application:unload(Name) || Name <- [erx_shell, erx_fat, erx_media]]
    end.

%% ---------------------------------------------------------------------------
%% Helpers
%% ---------------------------------------------------------------------------

%% A line run by the shell over Table, with no facets: its status, standard output
%% and error.
through_shell(Source, Table) ->
    State = erx_shell_runner:state(#{cwd => <<"/">>, fds => #{0 => null, 1 => sink(out), 2 => sink(err)},
                                     table => Table, facets => fun() -> #{} end}),
    {ok, Done} = erx_shell_eval:run_source(Source, erx_shell_eval:new(#{}, erx_shell_runner:runner(), State)),
    {erx_shell_eval:status(Done), shown(out), shown(err)}.

options(Options) -> Options#{time => {315532800, 0}}.

args(Options) -> args(Options, <<"/x">>).
args(Options, Path) -> [<<"-T">>, ?TIME | Options] ++ [Path].

ctx() ->
    #{name => <<"newfs_msdos">>, cwd => <<"/">>, env => #{}, stdin => null,
      stdout => sink(out), stderr => sink(err), facets => #{}}.

sink(Stream) ->
    Me = self(),
    {tty, fun(Bytes) -> Me ! {Stream, iolist_to_binary(Bytes)}, ok end}.

shown(Stream) -> shown(Stream, []).

shown(Stream, Acc) ->
    receive {Stream, Bytes} -> shown(Stream, [Acc, Bytes])
    after 0 -> iolist_to_binary(Acc)
    end.

%% The command over a fake file: its status, standard output and error, and the log
%% of its effects.
newfs(Args, Io) ->
    put(log, []),
    Status = erx_cmd_newfs_msdos:run(Args, ctx(), Io),
    {Status, shown(out), shown(err), lists:reverse(get(log))}.

%% The command over host files, through its own effects.
command(Args) ->
    Status = erx_cmd_newfs_msdos:run(Args, ctx()),
    {Status, shown(out), shown(err)}.

log(Step) -> put(log, [Step | get(log)]).

%% A file of Size bytes whose sectors are zero but those of Old, kept in the process
%% dictionary as a map of the sectors written, beside the log.
fake(Size) -> fake(Size, #{}).

fake(Size, Old) ->
    put(size, Size),
    put(sectors, Old),
    #{stat => fun(Path) when Path =:= <<"/x">>; Path =:= <<"/a">> ->
                      log(stat), {ok, #{type => regular, size => get(size), mtime => 0}};
                 (_Other) -> {error, enoent}
              end,
      open => fun(_Path) -> log(open), {ok, fd} end,
      resize => fun(fd, Bytes) -> log({resize, Bytes}), put(size, Bytes), put(sectors, #{}), ok end,
      fstat => fun(fd) -> log(fstat), {ok, get(size)} end,
      pwrite => fun(fd, Offset, Bytes) ->
                        First = Offset div ?SECTOR,
                        log({pwrite, First, byte_size(Bytes) div ?SECTOR}),
                        Written = maps:from_list([{First + I, S} || {I, S} <- lists:enumerate(0, split(Bytes))]),
                        put(sectors, maps:merge(get(sectors), Written)),
                        ok
                end,
      sync => fun(fd) -> log(sync), ok end,
      close => fun(fd) -> log(close), ok end,
      clock => fun() -> {315532800, 0} end}.

split(<<>>) -> [];
split(<<Sector:?SECTOR/binary, Rest/binary>>) -> [Sector | split(Rest)].

%% The fake file's bytes.
medium() ->
    Sectors = get(sectors),
    << <<(maps:get(N, Sectors, zero()))/binary>> || N <- lists:seq(0, get(size) div ?SECTOR - 1) >>.

zero() -> <<0:(?SECTOR * 8)>>.

sector_with(Offset, Bytes) ->
    <<0:(Offset * 8), Bytes/binary, 0:((?SECTOR - Offset - byte_size(Bytes)) * 8)>>.

%% The media domain's decision for a medium held as one binary.
mounted(Medium) ->
    Read = fun(N) -> {ok, binary:part(Medium, N * ?SECTOR, ?SECTOR)} end,
    Reads = #{read => Read,
              read_run => fun(First, Count) -> {ok, binary:part(Medium, First * ?SECTOR, Count * ?SECTOR)} end,
              run_max => 128, flush => fun() -> ok end},
    element(1, erx_media_volume:reading(Reads, byte_size(Medium) div ?SECTOR)).

volume(Proxy, Sectors) ->
    ok = erx_media_volume:new_mounts(),
    process_flag(trap_exit, true),
    {ok, Pid} = erx_media_volume:start_link(Proxy, #{number => 1, first => 0, length => Sectors}),
    Pid.

finish(Pid) ->
    exit(Pid, shutdown),
    receive {'EXIT', Pid, _} -> ok end.

%% Where the images go: ERX_NEWFS_OUT, or a scratch directory.
out() ->
    case os:getenv("ERX_NEWFS_OUT") of
        false -> scratch();
        Dir -> Dir
    end.

scratch() ->
    Dir = filename:absname("newfs-scratch"),
    ok = filelib:ensure_path(Dir),
    Dir.
