%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

%% The guest side of the block device suite (tools/lib/erx/block_device.rb, whose header
%% defines the lines printed here) and of the driver domains suite's volume restart
%% (tools/lib/erx/driver_domains.rb, whose header defines data_restart/0's lines). It is
%% test code: the suite's harness compiles it, adds it to a test image's system release
%% under /test/blk and starts it with the kernel
%% command line's `-run erx_blk_check main` in the system domain. The block driver and /data
%% run in the storage domain (docs/design-storage.md, "Read-write storage"), so each
%% entry waits for that domain's node to run erx_storage, loads this module's object code there
%% and runs the step at that node with erpc; the step's lines come back as its answer and
%% the system domain prints them. No production image holds it.
%%
%% It drives the driver only through erx_blk's public calls: it reports the transport
%% version and the capacity, reads each sector of the harness's disk and compares it with
%% the host's pattern, asks for the sector past the end, writes the guest's pattern to two
%% sectors, restarts the driver from the system domain through the storage domain's
%% driver-control facet (erx_driver_ctl), as the system shell does, and reads a sector
%% through the new driver. It ends with "blk: done", on which the harness ends the guest
%% and reads the disk back. A step that does not go as expected prints its "failed" line
%% and the run goes on, so the harness names the first step that went wrong.
%%
%% medium/0 is the second boot's: the harness attaches a medium laid out by the ABI file's
%% medium layout, and the module drives the block service's windows alone
%% (erx_blk_service:window/1, erx_blk_window). It reports each window's length, the medium
%% sector whose host pattern its first and last sectors hold (the vault's and the data window's
%% last only: their first blocks hold the packer's partition stamp), and the refusal of the
%% sector past its end; it rewrites the data window's last sector with the guest's pattern of the
%% medium sector it read there, and is refused a write past the vault's end. It does not
%% know the layout: the harness checks the sectors it names against it.
%%
%% data_write/0 and data_read/0 are the power cut's two boots on one fresh medium, through
%% the file module and /data's F2FS volume. data_write opens /data/unsynced and writes
%% it, then writes /data/synced and syncs it; it neither syncs nor closes either file, and
%% a process that never ends holds both, so no close reaches the volume before the harness
%% kills QEMU on "blk: done". data_read reads both files back and reports the synced one's
%% size and MD5 digest, which the harness compares with its own, and what is left of the
%% unsynced one, which nothing promises.
%%
%% data_restart/0 is the driver domains suite's: it writes and closes /data/restarted at the
%% storage domain's node, kills that node's volume process, sees the node go down, which is
%% the storage domain ending, waits for the domain's next incarnation to run erx_storage, and
%% reads the file back from /data as that incarnation mounted it.
%%
%% blk_kill/0 is the driver domains suite's too: at the storage domain's node it writes and
%% closes KEPT files, starts the transfer, a process that writes /data/transfer piece by piece
%% and syncs it every SYNC_BYTES, and once the transfer's first sync is done kills the block
%% driver, the device process registered as erx_blk, while the transfer writes on. The
%% transfer tells the system domain of each sync that answered ok and of why it stopped,
%% if it did before the domain ended. The domain ends and comes back as for data_restart/0,
%% and the next incarnation reads every kept file back and finds /data/transfer cut at a
%% sync: its bytes the transfer's, a whole number of syncs' worth, at least every byte the
%% syncs that answered ok vouched for, and fewer than TRANSFER_BYTES, with the transfer
%% not stopped by anything but the driver's end.
%%
%% data_corrupt/0 is the driver domains suite's too, on a medium whose populated volume's
%% metadata the harness corrupted: it watches the domain service's records until the storage
%% domain has ended once for its first boot and once for each of its five restarts, each
%% at a mount that failed, and is not made again, which is its death record standing, and sees no incarnation run
%% erx_storage, whose start is /data's mount.
%%
%% Each line goes out in one erlang:display_string/2 call on the system domain's standard
%% output, which reaches the console as one debug log record of its space per line
%% (docs/design-runtime.md, "The console and standard I/O"), so another line the console
%% writes lands between two of these, never inside one.

-module(erx_blk_check).

-export([main/0, medium/0, data_write/0, data_read/0, data_restart/0, data_corrupt/0, blk_kill/0]).
%% Run at the storage domain's node by step/1.
-export([run/1, main_here/0, read_again_here/0, medium_here/0, data_write_here/0,
         data_read_here/0, restart_write_here/0, restart_kill_here/0, restart_read_here/0,
         blk_kill_here/1, blk_read_here/2]).

-define(ROLES, [record, boot_a, boot_b, vault, data]).

%% The disk the harness attaches and the sectors it expects written (BlockDevice::SECTORS
%% and WRITE_SECTORS), and the patterns of tools/lib/erx/block_image.rb: each 512-byte
%% sector is 32 records of an 8-byte tag and the sector's index as a little-endian 64-bit
%% integer.
-define(SECTORS, 16).
-define(WRITE_SECTORS, [3, 7]).
-define(SECTOR_BYTES, 512).
-define(RECORD_BYTES, 16).
-define(HOST_TAG, <<"ERXHOST!">>).
-define(GUEST_TAG, <<"ERXGUEST">>).
%% erx_blk names why it did not start in one kernel log record, which erx_console writes
%% to the line at its next poll of the log, every LOG_POLL_MS (100 ms). The harness ends
%% the guest on "blk: done", so a run without a driver waits for a few polls first and
%% the serial log holds the reason.
-define(LOG_DRAIN_MS, 500).
%% The power cut's files (BlockDevice::DATA_BYTES and data_content): DATA_BYTES bytes, byte
%% I holding (I + Seed) rem 251, seed 0 for the synced file and 1 for the unsynced one.
-define(DATA_BYTES, 10000).
-define(SYNCED, "/data/synced").
-define(UNSYNCED, "/data/unsynced").
%% The storage domain's node (its manifest row's name at the machine's host) and how long
%% an entry waits for it to run erx_storage, polling every POLL_MS, and for its step.
-define(STORAGE_NODE, 'storage@erxos').
-define(STORAGE_WAIT_MS, 90000).
-define(POLL_MS, 200).
-define(STEP_MS, 60000).
%% data_restart's file, data_content(2), and how long it waits for the storage domain to
%% end once its volume process is killed. The kill waits KILL_DELAY_MS, so the kill step's answer
%% leaves the node before the domain's end can overtake it.
-define(RESTARTED, "/data/restarted").
-define(STORAGE_END_MS, 60000).
-define(KILL_DELAY_MS, 200).
%% data_corrupt's storage domain: its manifest row's name, its ends (a first boot and its
%% row's five restarts), the time it has for them and how long none must follow.
-define(STORAGE_NAME, <<"storage">>).
-define(STORAGE_ENDS, 6).
-define(CORRUPT_WAIT_MS, 240000).
-define(SETTLE_MS, 5000).
%% blk_kill's files: KEPT files, file N at kept_path(N) holding data_content(N), and the
%% transfer, TRANSFER_BYTES bytes at most, byte I holding I rem 251, written PIECE_BYTES at
%% a time and synced every SYNC_BYTES. The data window holds more than twice TRANSFER_BYTES
%% (MediumImage::SUITE_DATA_SECTORS); a transfer that ends before the kill fails the read back.
-define(KEPT, 3).
-define(TRANSFER, "/data/transfer").
-define(TRANSFER_BYTES, 64 * 1024 * 1024).
-define(PIECE_BYTES, 16384).
-define(SYNC_BYTES, 65536).

-spec main() -> ok.
main() -> report(at_storage(main_here) ++ control()).

-spec medium() -> ok.
medium() -> report(at_storage(medium_here)).

-spec data_write() -> ok.
data_write() -> report(at_storage(data_write_here)).

-spec data_read() -> ok.
data_read() -> report(at_storage(data_read_here)).

%% Prints Lines, then "blk: done".
report(Lines) ->
    lists:foreach(fun display/1, Lines ++ [text("done", [])]).

%% Runs Step at the storage domain's node once that node runs erx_storage: its lines. A
%% domain that never runs erx_storage, or a step that fails at its node, is the line
%% "no driver".
at_storage(Step) ->
    case wait_storage(?STORAGE_WAIT_MS div ?POLL_MS) of
        ok -> step(Step);
        timeout -> [text("no driver", [])]
    end.

%% Step's lines from the storage domain's node, after loading this module's object code
%% there, which each incarnation of the domain needs anew. A step is a function of this
%% module's that run/1 calls: its name, or its name and arguments.
step(Step) ->
    {Module, Binary, File} = code:get_object_code(?MODULE),
    try
        {module, Module} = erpc:call(?STORAGE_NODE, code, load_binary, [Module, File, Binary], ?STEP_MS),
        erpc:call(?STORAGE_NODE, ?MODULE, run, [Step], ?STEP_MS)
    catch
        Class:Reason -> [text("no driver: ~0p", [{Class, Reason}])]
    end.

%% In the system domain, as the system shell does it: the block driver restarted through
%% the storage domain's driver-control facet, storage_ctl, so erx_blk names a new process;
%% a unit the storage domain does not hold refused; the same restart through /dev (dev/0);
%% and a read through the newest driver.
control() ->
    case wait_cap(storage_ctl, ?STORAGE_WAIT_MS div ?POLL_MS) of
        undefined ->
            [text("control no facet", [])];
        Facet ->
            Before = storage_driver(),
            Restarted = attempt(fun() -> erx_driver_ctl:restart(Facet, block) end),
            After = storage_driver(),
            [case Restarted =:= ok andalso is_pid(Before) andalso is_pid(After) andalso After =/= Before of
                 true -> text("control restart block ok", []);
                 false -> text("control restart block failed: ~0p", [{Restarted, Before, After}])
             end,
             case attempt(fun() -> erx_driver_ctl:restart(Facet, flux) end) of
                 {error, badarg} -> text("control restart flux refused", []);
                 Other -> text("control restart flux failed: ~0p", [Other])
             end
             | dev() ++ at_storage(read_again_here)]
    end.

%% /dev in the system domain's namespace, as the system shell reads and writes it: the
%% one directory among the catalogue's devices whose status names the block unit, its status naming the unit and its holder domain, a
%% write of "reset" and its newline to its ctl, so erx_blk names a new process, and a
%% write of any other word refused with einval.
dev() ->
    case block_dirs(attempt(fun() -> file:list_dir("/dev") end)) of
        {ok, [Name]} ->
            Dir = filename:join("/dev", Name),
            Ctl = filename:join(Dir, "ctl"),
            Before = storage_driver(),
            Reset = attempt(fun() -> file:write_file(Ctl, <<"reset\n">>) end),
            After = storage_driver(),
            [dev_status(attempt(fun() -> file:read_file(filename:join(Dir, "status")) end)),
             case Reset =:= ok andalso is_pid(Before) andalso is_pid(After) andalso After =/= Before of
                 true -> text("dev ctl reset ok", []);
                 false -> text("dev ctl reset failed: ~0p", [{Reset, Before, After}])
             end,
             case attempt(fun() -> file:write_file(Ctl, <<"bogus\n">>) end) of
                 {error, einval} -> text("dev ctl bogus refused", []);
                 Other -> text("dev ctl bogus failed: ~0p", [Other])
             end];
        Other ->
            [text("dev failed: ~0p", [Other])]
    end.

%% The directories of /dev whose status names the block unit, or the listing's failure.
block_dirs({ok, Names}) ->
    {ok, [Name || Name <- lists:sort(Names), is_block(filename:join(["/dev", Name, "status"]))]};
block_dirs(Other) ->
    Other.

is_block(Status) ->
    case attempt(fun() -> file:read_file(Status) end) of
        {ok, <<"unit\tblock\n", _/binary>>} -> true;
        _Other -> false
    end.

dev_status({ok, <<"unit\tblock\ncompatible\tvirtio,mmio\n", _/binary>> = Status}) ->
    case re:run(Status, <<"\nholder\t[0-9]+\n">>) of
        {match, _} -> text("dev status ok", []);
        nomatch -> text("dev status failed: ~0p", [Status])
    end;
dev_status(Other) ->
    text("dev status failed: ~0p", [Other]).

%% The facet Name once the storage domain's ready report has installed it, or undefined.
wait_cap(_Name, 0) ->
    undefined;
wait_cap(Name, Tries) ->
    case erx:cap(Name) of
        Facet when is_pid(Facet) -> Facet;
        undefined -> timer:sleep(?POLL_MS), wait_cap(Name, Tries - 1)
    end.

storage_driver() ->
    attempt(fun() -> erpc:call(?STORAGE_NODE, erlang, whereis, [erx_blk], ?STEP_MS) end).

%% Fun's answer, or the exception it raised as {Class, Reason}.
attempt(Fun) ->
    try Fun() catch Class:Reason -> {Class, Reason} end.

-spec data_restart() -> ok.
data_restart() -> report(across_restart([restart_write_here, restart_kill_here], fun() -> restart_read_here end)).

%% The transfer's messages wait in this process's mailbox until the storage domain's end,
%% when transfer_seen/2 takes them for the read back.
-spec blk_kill() -> ok.
blk_kill() ->
    report(across_restart([{blk_kill_here, [self()]}],
                          fun() -> {blk_read_here, tuple_to_list(transfer_seen(0, running))} end)).

%% Runs Steps at the storage domain's node once it runs erx_storage, the last of them
%% killing a process whose end ends the domain, then sees the domain end and come back
%% and runs the step Read() names at its next incarnation, Read called as the end is
%% seen: the lines of each, in order.
across_restart(Steps, Read) ->
    case wait_storage(?STORAGE_WAIT_MS div ?POLL_MS) of
        ok ->
            true = erlang:monitor_node(?STORAGE_NODE, true),
            lists:append([step(Step) || Step <- Steps]) ++ restarted(Read);
        timeout ->
            [text("no driver", [])]
    end.

-spec data_corrupt() -> ok.
data_corrupt() ->
    Deadline = erlang:monotonic_time(millisecond) + ?CORRUPT_WAIT_MS,
    report(case ended_for_good(Deadline) of
               {mounted, Ends} -> [text("storage domain mounted /data after ~b ends", [Ends])];
               {timeout, Ends, Live} -> [text("storage domain ended ~b times, ~b live", [Ends, Live])];
               {ended, Ends} -> [text("storage domain ended ~b times", [Ends]), text("storage domain not restarted", [])]
           end).

%% Waits until the storage domain has ended STORAGE_ENDS times and has no live
%% incarnation, and none comes for SETTLE_MS: {ended, Ends}. An incarnation that runs
%% erx_storage has mounted /data: {mounted, Ends}. Neither by Deadline, a monotonic time
%% in milliseconds: {timeout, Ends, Live}.
ended_for_good(Deadline) ->
    case {storage_record(), wait_storage(1)} of
        {{Ends, _}, ok} ->
            {mounted, Ends};
        {{Ends, 0}, timeout} when Ends >= ?STORAGE_ENDS ->
            timer:sleep(?SETTLE_MS),
            case storage_record() of
                {Ends, 0} -> {ended, Ends};
                _ -> ended_for_good(Deadline)
            end;
        {{Ends, Live}, timeout} ->
            case erlang:monotonic_time(millisecond) >= Deadline of
                true -> {timeout, Ends, Live};
                false -> timer:sleep(?POLL_MS), ended_for_good(Deadline)
            end
    end.

%% The storage domain's death records and live incarnations, from the domain service's
%% state, which this test reads as the inspector would: the deaths of the storage row's
%% principal, through the core's own API.
storage_record() ->
    #{core := Core, configured := Configured} = sys:get_state(erx_domain_srv),
    Storage = fun(#{name := Name}) -> erx_ident:to_binary(Name) =:= ?STORAGE_NAME end,
    Principals = lists:usort([Principal || #{principal := Principal} <- maps:values(Configured)]),
    Deaths = lists:append([erx_domain_core:deaths(Principal, Core) || Principal <- Principals]),
    {length(lists:filter(Storage, Deaths)), length(lists:filter(Storage, erx_domain_core:domains(Core)))}.

%% The storage domain's end, seen as its node going down, and its next incarnation, seen
%% running erx_storage, with the lines from its /data of the step Read() names.
restarted(Read) ->
    receive
        {nodedown, ?STORAGE_NODE} ->
            Step = Read(),
            case wait_storage(?STORAGE_WAIT_MS div ?POLL_MS) of
                ok -> [text("storage domain ended", []), text("storage domain back", []) | step(Step)];
                timeout -> [text("storage domain ended", []), text("storage domain not back", [])]
            end
    after ?STORAGE_END_MS ->
        [text("storage domain did not end", [])]
    end.

%% The storage domain is asked only for a boolean: the system domain decodes its answers
%% in safe mode and drops one that names an atom it lacks, as the list of the domain's
%% applications from which_applications/0 does (docs/design-runtime.md, edit 9).
wait_storage(0) ->
    timeout;
wait_storage(Tries) ->
    Running = try erpc:call(?STORAGE_NODE, application_controller, is_running, [erx_storage], ?POLL_MS)
              catch
                  _:_ -> false
              end,
    case Running of
        true -> ok;
        false -> timer:sleep(?POLL_MS), wait_storage(Tries - 1)
    end.

%% At the storage domain's node: Step's lines, in order.
-spec run(main_here | read_again_here | medium_here | data_write_here | data_read_here
          | restart_write_here | restart_kill_here | restart_read_here
          | {blk_kill_here | blk_read_here, [term()]}) -> [binary()].
run(Step) ->
    put(lines, []),
    ok = case Step of
             {Name, Arguments} -> apply(?MODULE, Name, Arguments);
             Name -> ?MODULE:Name()
         end,
    lines().

lines() -> lists:reverse(get(lines)).

-spec main_here() -> ok.
main_here() ->
    case call(fun erx_blk:info/0) of
        {ok, #{detail := #{version := Version}, capacity := Capacity}} ->
            line("transport version ~b", [Version]),
            line("capacity ~b sectors", [Capacity]),
            lists:foreach(fun read/1, lists:seq(0, ?SECTORS - 1)),
            refused(?SECTORS),
            lists:foreach(fun write/1, ?WRITE_SECTORS),
            flush();
        _NoDriver ->
            line("no driver", []),
            timer:sleep(?LOG_DRAIN_MS)
    end.

%% At the storage domain's node, after the restart: sector 0 read through the new driver.
-spec read_again_here() -> ok.
read_again_here() ->
    case call(fun() -> erx_blk:read(0, 1) end) =:= {ok, pattern(0, ?HOST_TAG)} of
        true -> line("read sector 0 again ok", []);
        false -> line("read sector 0 again failed", [])
    end.

-spec medium_here() -> ok.
medium_here() ->
    case call(fun erx_blk:info/0) of
        {ok, #{capacity := Capacity}} ->
            line("capacity ~b sectors", [Capacity]),
            Windows = [{Role, call(fun() -> erx_blk_service:window(Role) end)} || Role <- ?ROLES],
            case [{Role, Pid} || {Role, {ok, Pid}} <- Windows] of
                Served when length(Served) =:= length(?ROLES) ->
                    lists:foreach(fun window/1, Served),
                    rewrite_last(proplists:get_value(data, Served)),
                    refused_write(proplists:get_value(vault, Served));
                _Refused ->
                    line("no windows", []),
                    timer:sleep(?LOG_DRAIN_MS)
            end;
        _NoDriver ->
            line("no driver", []),
            timer:sleep(?LOG_DRAIN_MS)
    end.

-spec data_write_here() -> ok.
data_write_here() ->
    Parent = self(),
    {Holder, Monitor} = spawn_monitor(fun() -> hold(Parent) end),
    receive
        {Holder, written, Lines} -> put(lines, lists:reverse(Lines, get(lines)));
        {'DOWN', Monitor, process, Holder, _} -> timer:sleep(?LOG_DRAIN_MS)
    end,
    ok.

%% Writes both files, tells data_write, and then holds them open, without sync or close,
%% until the power cut: the holder's end would close them. It outlives the step's erpc
%% call, at the storage domain's node.
hold(Parent) ->
    put(lines, []),
    write_files(),
    Parent ! {self(), written, lines()},
    receive after infinity -> ok end.

%% A step that fails prints its line and the next one runs, so the harness names it.
write_files() ->
    Unsynced = open_write(?UNSYNCED, 1),
    line(case Unsynced of {ok, _} -> "data unsynced written"; _ -> "data unsynced failed" end, []),
    Synced = case open_write(?SYNCED, 0) of
                 {ok, File} -> file:sync(File);
                 Failed -> Failed
             end,
    case Synced of
        ok -> line("data synced ~b bytes", [?DATA_BYTES]);
        _ -> line("data synced failed", [])
    end.

open_write(Path, Seed) ->
    case file:open(Path, [write, binary]) of
        {ok, File} ->
            case file:write(File, data_content(Seed)) of
                ok -> {ok, File};
                Failed -> Failed
            end;
        Failed ->
            Failed
    end.

-spec data_read_here() -> ok.
data_read_here() ->
    case file:read_file(?SYNCED) of
        {ok, Synced} ->
            line("data synced ~b bytes md5 ~s", [byte_size(Synced), binary:encode_hex(erlang:md5(Synced), lowercase)]);
        _Failed ->
            line("data synced failed", []),
            timer:sleep(?LOG_DRAIN_MS)
    end,
    case file:read_file(?UNSYNCED) of
        {ok, Unsynced} ->
            Kept = byte_size(Unsynced) =< ?DATA_BYTES andalso
                Unsynced =:= binary:part(data_content(1), 0, byte_size(Unsynced)),
            line("data unsynced ~b bytes ~s", [byte_size(Unsynced), case Kept of true -> "prefix"; false -> "other" end]);
        {error, enoent} ->
            line("data unsynced absent", []);
        _Other ->
            line("data unsynced failed", []),
            timer:sleep(?LOG_DRAIN_MS)
    end.

data_content(Seed) ->
    << <<((Index + Seed) rem 251)>> || Index <- lists:seq(0, ?DATA_BYTES - 1) >>.

window({Role, Window}) ->
    Sectors = sectors(Window),
    line("window ~s sectors ~b", [Role, Sectors]),
    %% The vault's and the data window's first blocks hold the packer's stamp, which the
    %% data partition's first boot formats over.
    case Role of
        vault -> ok;
        data -> ok;
        _ -> holds(Role, Window, 0)
    end,
    holds(Role, Window, Sectors - 1),
    case call(fun() -> erx_blk_window:read(Window, Sectors, 1) end) of
        {error, erange} -> line("window ~s sector ~b refused", [Role, Sectors]);
        _Other -> line("window ~s sector ~b failed", [Role, Sectors])
    end.

%% A window's length, or 0 when it does not answer, which fails every later step.
sectors(Window) ->
    case call(fun() -> erx_blk_window:info(Window) end) of
        {ok, #{sectors := Sectors}} -> Sectors;
        _Other -> 0
    end.

%% The medium sector whose host pattern a window's sector holds.
holds(Role, Window, Sector) ->
    case call(fun() -> erx_blk_window:read(Window, Sector, 1) end) of
        {ok, Bytes = <<Tag:8/binary, Index:64/little, _/binary>>} when Tag =:= ?HOST_TAG ->
            case Bytes =:= pattern(Index, ?HOST_TAG) of
                true -> line("window ~s sector ~b holds host ~b", [Role, Sector, Index]);
                false -> line("window ~s sector ~b holds other", [Role, Sector])
            end;
        {ok, _Other} -> line("window ~s sector ~b holds other", [Role, Sector]);
        _Failed -> line("window ~s sector ~b failed", [Role, Sector])
    end.

rewrite_last(Window) ->
    Last = sectors(Window) - 1,
    Written = case call(fun() -> erx_blk_window:read(Window, Last, 1) end) of
                  {ok, <<Tag:8/binary, Index:64/little, _/binary>>} when Tag =:= ?HOST_TAG ->
                      call(fun() -> erx_blk_window:write(Window, Last, pattern(Index, ?GUEST_TAG)) end);
                  Other ->
                      Other
              end,
    case Written of
        ok -> line("window data wrote sector ~b", [Last]);
        _Failed -> line("window data wrote sector ~b failed", [Last])
    end.

refused_write(Window) ->
    Sectors = sectors(Window),
    case call(fun() -> erx_blk_window:write(Window, Sectors, pattern(0, ?GUEST_TAG)) end) of
        {error, erange} -> line("window vault write sector ~b refused", [Sectors]);
        _Other -> line("window vault write sector ~b failed", [Sectors])
    end.

read(Sector) ->
    case call(fun() -> erx_blk:read(Sector, 1) end) =:= {ok, pattern(Sector, ?HOST_TAG)} of
        true -> line("read sector ~b ok", [Sector]);
        false -> line("read sector ~b failed", [Sector])
    end.

refused(Sector) ->
    case call(fun() -> erx_blk:read(Sector, 1) end) of
        {error, out_of_range} -> line("read sector ~b refused", [Sector]);
        _Other -> line("read sector ~b failed", [Sector])
    end.

write(Sector) ->
    case call(fun() -> erx_blk:write(Sector, pattern(Sector, ?GUEST_TAG)) end) of
        ok -> line("wrote sector ~b", [Sector]);
        _Other -> line("wrote sector ~b failed", [Sector])
    end.

flush() ->
    case call(fun erx_blk:flush/0) of
        ok -> line("flushed", []);
        _Other -> line("flush failed", [])
    end.

pattern(Sector, Tag) ->
    binary:copy(<<Tag/binary, Sector:64/little>>, ?SECTOR_BYTES div ?RECORD_BYTES).

-spec restart_write_here() -> ok.
restart_write_here() ->
    case synced_write(?RESTARTED, data_content(2)) of
        ok -> line("data wrote ~b bytes", [?DATA_BYTES]);
        _Failed -> line("data write failed", [])
    end.

%% Bytes written to Path, synced and closed: only a synced file is promised to survive
%% the volume's or the driver's end, since F2FS commits at an fsync or a checkpoint, not
%% at a close.
synced_write(Path, Bytes) ->
    case file:open(Path, [write, binary]) of
        {ok, File} ->
            Written = case file:write(File, Bytes) of
                          ok -> file:sync(File);
                          Failed -> Failed
                      end,
            _ = file:close(File),
            Written;
        Failed ->
            Failed
    end.

%% Kills /data's volume process, erx_f2fs_volume registered by erx_storage_data,
%% KILL_DELAY_MS after its line.
-spec restart_kill_here() -> ok.
restart_kill_here() ->
    case whereis(erx_storage_volume) of
        Volume when is_pid(Volume) ->
            _ = spawn(fun() -> timer:sleep(?KILL_DELAY_MS), exit(Volume, kill) end),
            line("volume found", []);
        undefined ->
            line("volume not found", [])
    end.

-spec restart_read_here() -> ok.
restart_read_here() ->
    Expected = data_content(2),
    case file:read_file(?RESTARTED) of
        {ok, Expected} -> line("data read back ~b bytes", [?DATA_BYTES]);
        {ok, _Other} -> line("data read back other", []);
        _Failed -> line("data read failed", [])
    end.

%% Writes and closes the kept files, starts the transfer, which reports to Watcher in the
%% system domain, and, once its first sync is done, kills the block driver KILL_DELAY_MS
%% after its line, while the transfer writes on.
-spec blk_kill_here(pid()) -> ok.
blk_kill_here(Watcher) ->
    case [N || N <- lists:seq(1, ?KEPT), synced_write(kept_path(N), data_content(N)) =:= ok] of
        Written when length(Written) =:= ?KEPT -> line("data wrote kept files", []);
        Written -> line("data wrote ~b of ~b files", [length(Written), ?KEPT])
    end,
    Parent = self(),
    {Writer, Monitor} = spawn_monitor(fun() -> transfer(Parent, Watcher) end),
    receive
        {Writer, synced} ->
            line("transfer running", []),
            kill_driver();
        {'DOWN', Monitor, process, Writer, _} ->
            line("transfer failed", [])
    end.

%% The transfer, which outlives the step's erpc call. It tells Parent of each sync that
%% answered ok, and Watcher the size that sync vouches for, {transfer_synced, Size}. It
%% stops at TRANSFER_BYTES, {transfer_stopped, done}, or at its first failure,
%% {transfer_stopped, Driver}: driver_gone when no block driver is registered, as after
%% the kill, driver_up when one still is, a failure of something else.
transfer(Parent, Watcher) ->
    {ok, File} = file:open(?TRANSFER, [write, binary]),
    Watcher ! {transfer_stopped, transfer(File, transfer_cycle(), 0, {Parent, Watcher})}.

transfer(File, Cycle, Offset, {Parent, Watcher} = Told) when Offset < ?TRANSFER_BYTES ->
    Next = Offset + ?PIECE_BYTES,
    case file:write(File, piece(Cycle, Offset, ?PIECE_BYTES)) of
        ok when Next rem ?SYNC_BYTES =/= 0 ->
            transfer(File, Cycle, Next, Told);
        ok ->
            case file:sync(File) of
                ok ->
                    Parent ! {self(), synced},
                    Watcher ! {transfer_synced, Next},
                    transfer(File, Cycle, Next, Told);
                _Failed ->
                    transfer_failed()
            end;
        _Failed ->
            transfer_failed()
    end;
transfer(_File, _Cycle, _Offset, _Told) ->
    done.

transfer_failed() ->
    case whereis(erx_blk) of
        undefined -> driver_gone;
        _Driver -> driver_up
    end.

%% In the system domain, once the storage domain has ended: the size the transfer's last
%% sync vouched for, Synced, and how it stopped, running while no stop came before the
%% end. Each message from the storage domain arrives in {erx_origin, D, Msg}.
transfer_seen(Synced, Stopped) ->
    receive
        {erx_origin, _, {transfer_synced, Size}} -> transfer_seen(max(Size, Synced), Stopped);
        {erx_origin, _, {transfer_stopped, How}} -> transfer_seen(Synced, How)
    after 0 ->
        {Synced, Stopped}
    end.

%% The block driver is the device process registered as erx_blk (erx_blk_sup).
kill_driver() ->
    case whereis(erx_blk) of
        undefined ->
            line("block driver not found", []);
        Driver ->
            _ = spawn(fun() -> timer:sleep(?KILL_DELAY_MS), exit(Driver, kill) end),
            line("block driver found", [])
    end.

%% At the next incarnation: every kept file whole, and the transfer cut at a sync, with
%% at least the Synced bytes the syncs that answered ok vouched for, of which the system
%% domain must have heard at least the first, and fewer than all, while Stopped
%% (transfer_seen/2) says the driver's end stopped it, or nothing did before the domain
%% ended.
-spec blk_read_here(non_neg_integer(), running | done | driver_gone | driver_up) -> ok.
blk_read_here(Synced, Stopped) ->
    case [N || N <- lists:seq(1, ?KEPT), file:read_file(kept_path(N)) =:= {ok, data_content(N)}] of
        Read when length(Read) =:= ?KEPT -> line("data read back kept files", []);
        Read -> line("data read back ~b of ~b files", [length(Read), ?KEPT])
    end,
    Cut = fun(Size) ->
                  Size rem ?SYNC_BYTES =:= 0 andalso Synced >= ?SYNC_BYTES andalso Size >= Synced andalso
                      Size < ?TRANSFER_BYTES andalso lists:member(Stopped, [running, driver_gone])
          end,
    case transfer_size() of
        {ok, Size} ->
            case Cut(Size) of
                true -> line("transfer cut at a sync", []);
                false -> line("transfer cut at ~b bytes, ~b synced, ~p", [Size, Synced, Stopped])
            end;
        other ->
            line("transfer read back other", []);
        _Failed ->
            line("transfer read failed", [])
    end.

%% /data/transfer's size if every byte of it is the transfer's, other if one is not, or
%% the error that stopped the read.
transfer_size() ->
    case file:open(?TRANSFER, [read, binary]) of
        {ok, File} ->
            try transfer_size(File, transfer_cycle(), 0) after file:close(File) end;
        Failed ->
            Failed
    end.

transfer_size(File, Cycle, Offset) ->
    case file:read(File, ?PIECE_BYTES) of
        {ok, Bytes} ->
            case Bytes =:= piece(Cycle, Offset, byte_size(Bytes)) of
                true -> transfer_size(File, Cycle, Offset + byte_size(Bytes));
                false -> other
            end;
        eof ->
            {ok, Offset};
        Failed ->
            Failed
    end.

kept_path(N) -> "/data/kept." ++ integer_to_list(N).

%% The transfer's bytes repeat every 251, so each piece is a part of one cycle long enough
%% to start anywhere in it.
transfer_cycle() -> << <<(Index rem 251)>> || Index <- lists:seq(0, 250 + ?PIECE_BYTES) >>.

%% Length =< PIECE_BYTES bytes of the transfer from Offset.
piece(Cycle, Offset, Length) -> binary:part(Cycle, Offset rem 251, Length).

%% A driver call, with the exit of a call that timed out or found the driver gone taken as
%% that step's failure, so one bad step does not end the run before "blk: done".
call(Fun) ->
    try Fun() catch exit:Reason -> {exit, Reason} end.

%% A line of the step, kept for the system domain to print.
line(Format, Arguments) ->
    put(lines, [text(Format, Arguments) | get(lines)]),
    ok.

text(Format, Arguments) ->
    iolist_to_binary(["blk: ", io_lib:format(Format, Arguments), $\n]).

display(Line) ->
    true = erlang:display_string(stdout, Line),
    ok.
