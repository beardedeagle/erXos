%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

%% The littlefs NIF and erx_lfs on the host over a RAM window
%% (test/host/erx_littlefs_test.rb). The runtime runs with one dirty I/O
%% scheduler, so every case also shows that a block callback completes
%% through the owner on normal schedulers. Each case prints "ok Name";
%% main/0 halts 0 only when all pass.
-module(erx_littlefs_tests).

-export([main/0, window/3]).
-export([synced_file_survives_a_cut/0, tree_operations/0, block_error_ends_the_owner/0,
         worker_end_ends_the_owner/0, window_end_ends_the_owner/0,
         mount_failure_ends_the_owner/0, corrupt_volume_never_formats/0, blank_blocks_do_not_mount/0,
         deadline_ends_a_request/0, refuses_bad_arguments/0, fsync_flushes_the_window/0,
         failed_flush_fails_the_fsync/0, setattr_refuses_what_it_cannot_keep/0]).

-include("generated/erx_abi.hrl").

-define(SECTOR, 512).
-define(DISK_SECTORS, 2048).
%% The fresh volume of a DISK_SECTORS partition, as installation writes it: lfs-format's
%% output (DataVolume.format), which the test leaves in the runtime's directory.
-define(VOLUME, "data.lfs").
-define(BLOCK, 4096).

main() ->
    ok = erx_fs_version:init(),
    Cases = [synced_file_survives_a_cut, tree_operations, block_error_ends_the_owner,
             worker_end_ends_the_owner, window_end_ends_the_owner,
             mount_failure_ends_the_owner, corrupt_volume_never_formats, blank_blocks_do_not_mount,
             deadline_ends_a_request, refuses_bad_arguments, fsync_flushes_the_window,
             failed_flush_fails_the_fsync, setattr_refuses_what_it_cannot_keep],
    Results = [run(Case, fun() -> ?MODULE:Case() end) || Case <- Cases] ++
              [run(Case, fun() -> erx_storage_data_tests:run(Case, fun() -> layout_volume(Case) end) end)
               || Case <- erx_storage_data_tests:cases()],
    erlang:halt(case lists:all(fun(R) -> R end, Results) of true -> 0; false -> 1 end).

run(Case, Run) ->
    try Run() of
        ok -> io:format("ok ~s~n", [Case]), true
    catch
        Class:Reason:Stack ->
            io:format("FAIL ~s ~p:~p ~p~n", [Case, Class, Reason, Stack]),
            false
    end.

%% ---------------------------------------------------------------------------
%% A RAM window: answers gen_server calls as erx_blk_window does, and counts the flushes
%% it receives. Mode normal answers every request; fail answers eio to every request but
%% info; flush_fail answers eio to a flush alone; silent answers nothing.
%% ---------------------------------------------------------------------------

start_window(Disk) ->
    proc_lib:spawn(?MODULE, window, [Disk, normal, 0]).

-doc false.
window(Disk, Mode, Flushes) ->
    receive
        {'$gen_call', From, Request} ->
            {Reply, Disk1} = serve(Request, Disk, Mode),
            case Mode of
                silent -> ok;
                _ -> gen_server:reply(From, Reply)
            end,
            window(Disk1, Mode, Flushes + case Request of flush -> 1; _ -> 0 end);
        {mode, Mode1} ->
            window(Disk, Mode1, Flushes);
        {snapshot, Pid} ->
            Pid ! {snapshot, Disk},
            window(Disk, Mode, Flushes);
        {flushes, Pid} ->
            Pid ! {flushes, Flushes},
            window(Disk, Mode, Flushes)
    end.

serve(info, Disk, _) ->
    {{ok, #{role => data, sectors => byte_size(Disk) div ?SECTOR}}, Disk};
serve(_, Disk, fail) ->
    {{error, eio}, Disk};
serve(flush, Disk, flush_fail) ->
    {{error, eio}, Disk};
serve(flush, Disk, _) ->
    {ok, Disk};
serve({read, Sector, Count}, Disk, _) ->
    {{ok, binary:part(Disk, Sector * ?SECTOR, Count * ?SECTOR)}, Disk};
serve({write, Sector, Bytes}, Disk, _) ->
    At = Sector * ?SECTOR,
    <<Before:At/binary, _:(byte_size(Bytes))/binary, After/binary>> = Disk,
    {ok, <<Before/binary, Bytes/binary, After/binary>>}.

%% A medium's data partition as installation leaves it: the fresh volume's blocks, then
%% zeros.
fresh_disk() ->
    {ok, Volume} = file:read_file(?VOLUME),
    <<Volume/binary, 0:((?DISK_SECTORS * ?SECTOR) - byte_size(Volume))/unit:8>>.

snapshot(Window) ->
    Window ! {snapshot, self()},
    receive {snapshot, Disk} -> Disk after 5000 -> error(no_snapshot) end.

flushes(Window) ->
    Window ! {flushes, self()},
    receive {flushes, Flushes} -> Flushes after 5000 -> error(no_flushes) end.

start_volume(Disk, Name) ->
    Window = start_window(Disk),
    {ok, Owner} = erx_lfs:start_link({window, Window}, Name),
    unlink(Owner),
    {ok, Fs} = erx_lfs:init({Name, <<"/">>, #{}}),
    {Window, Owner, Fs}.

stop_volume({Window, Owner, _}) ->
    exit(Owner, kill),
    exit(Window, kill),
    ok.

%% A fresh volume for a case of the partition's layout (erx_storage_data_tests), under a
%% name of the case's own, so no case's owner meets the name of one that is ending.
layout_volume(Case) ->
    Name = list_to_atom("lfs_" ++ atom_to_list(Case)),
    Volume = start_volume(fresh_disk(), Name),
    {erx_lfs, Name, fun() -> stop_volume(Volume) end}.

%% ---------------------------------------------------------------------------
%% Cases
%% ---------------------------------------------------------------------------

%% A file synced before the power cut is read back whole after it, on a
%% fresh owner over the blocks as the cut left them; a file written but not
%% synced holds none of its data.
synced_file_survives_a_cut() ->
    Volume = {Window, _, Fs} = start_volume(fresh_disk(), lfs_cut1),
    {ok, <<"data">>, Root, _} = erx_lfs:root(Fs),
    Data = binary:copy(<<"synced data ">>, 1000),
    {ok, Path, _, Handle} = erx_lfs:make(Root, <<"kept">>, {file, 8#644, ?ERX_P9_O_RDWR}, Fs),
    {ok, Size, 0} = erx_lfs:write(Handle, 0, Data, Fs),
    Size = byte_size(Data),
    ok = erx_lfs:fsync(Handle, Fs),
    {ok, _, _, Lost} = erx_lfs:make(Root, <<"lost">>, {file, 8#644, ?ERX_P9_O_RDWR}, Fs),
    {ok, _, _} = erx_lfs:write(Lost, 0, <<"never synced">>, Fs),
    Image = snapshot(Window),
    ok = stop_volume(Volume),
    Again = {_, _, Fs2} = start_volume(Image, lfs_cut2),
    {ok, Path, _} = erx_lfs:walk(Root, <<"kept">>, Fs2),
    {ok, #{size := Size}} = erx_lfs:getattr(Path, Fs2),
    {ok, H2} = erx_lfs:open(Path, 0, Fs2),
    Data = read_all(H2, 0, Size, Fs2, <<>>),
    ok = erx_lfs:clunk(H2, Fs2),
    case erx_lfs:walk(Root, <<"lost">>, Fs2) of
        {error, enoent} -> ok;
        {ok, LostPath, _} -> {ok, #{size := 0}} = erx_lfs:getattr(LostPath, Fs2)
    end,
    stop_volume(Again).

read_all(_Handle, Offset, Size, _Fs, Acc) when Offset >= Size ->
    Acc;
read_all(Handle, Offset, Size, Fs, Acc) ->
    {ok, Bytes} = erx_lfs:read(Handle, Offset, 4096, Fs),
    true = byte_size(Bytes) > 0,
    read_all(Handle, Offset + byte_size(Bytes), Size, Fs, <<Acc/binary, Bytes/binary>>).

%% An fsync reaches the medium: littlefs's sync goes to the window as a flush, so the
%% fsync answers only once the window has flushed.
fsync_flushes_the_window() ->
    Volume = {Window, _, Fs} = start_volume(fresh_disk(), lfs_flush),
    {ok, _, Root, _} = erx_lfs:root(Fs),
    {ok, _, _, Handle} = erx_lfs:make(Root, <<"f">>, {file, 8#644, ?ERX_P9_O_RDWR}, Fs),
    {ok, 4, 0} = erx_lfs:write(Handle, 0, <<"data">>, Fs),
    Before = flushes(Window),
    ok = erx_lfs:fsync(Handle, Fs),
    true = flushes(Window) > Before,
    stop_volume(Volume).

%% A flush the window fails fails the fsync with eio though every write succeeded, and
%% breaks the volume: the owner and its worker end, as at any block failure.
failed_flush_fails_the_fsync() ->
    Volume = {Window, Owner, Fs} = start_volume(fresh_disk(), lfs_flush_fail),
    {ok, _, Root, _} = erx_lfs:root(Fs),
    {ok, _, _, Handle} = erx_lfs:make(Root, <<"f">>, {file, 8#644, ?ERX_P9_O_RDWR}, Fs),
    Monitors = [erlang:monitor(process, Pid) || Pid <- [Owner, worker(Owner)]],
    Window ! {mode, flush_fail},
    {ok, 4, 0} = erx_lfs:write(Handle, 0, <<"data">>, Fs),
    {error, eio} = erx_lfs:fsync(Handle, Fs),
    ok = ended(Monitors),
    {error, eio} = erx_lfs:getattr(<<"/">>, Fs),
    stop_volume(Volume).

%% Directories, listings, renames, removals and their refusals.
tree_operations() ->
    Volume = {_, _, Fs} = start_volume(fresh_disk(), lfs_tree),
    {ok, _, Root, {?ERX_P9_QTDIR, _, _}} = erx_lfs:root(Fs),
    {ok, Dir, {?ERX_P9_QTDIR, _, DirId}} = erx_lfs:make(Root, <<"d">>, {directory, 8#755, self()}, Fs),
    {ok, File, {0, _, FileId}, H} = erx_lfs:make(Dir, <<"f">>, {file, 8#644, ?ERX_P9_O_WRONLY}, Fs),
    {ok, 3, 0} = erx_lfs:write(H, 0, <<"abc">>, Fs),
    %% A write-only file refuses a read, which littlefs would assert on.
    {error, ebadf} = erx_lfs:read(H, 0, 3, Fs),
    ok = erx_lfs:clunk(H, Fs),
    {error, eexist} = erx_lfs:make(Dir, <<"f">>, {file, 8#644, ?ERX_P9_O_WRONLY}, Fs),
    {error, eperm} = erx_lfs:make(Dir, <<"l">>, {symlink, <<"f">>}, Fs),
    {error, einval} = erx_lfs:walk(Dir, <<"a/b">>, Fs),
    %% `.` and `..` are no entry: the grammar refuses `..` before any walk (erx_fs_grant).
    {error, einval} = erx_lfs:walk(Dir, <<"..">>, Fs),
    {error, einval} = erx_lfs:walk(Dir, <<".">>, Fs),
    {ok, DirH} = erx_lfs:open(Dir, 0, Fs),
    {ok, [{{0, _, FileId}, 1, 8, <<"f">>}]} = erx_lfs:readdir(DirH, 0, 16, Fs),
    {ok, []} = erx_lfs:readdir(DirH, 1, 16, Fs),
    {error, enotempty} = erx_lfs:unlink(Root, <<"d">>, directory, Fs),
    {error, eisdir} = erx_lfs:unlink(Root, <<"d">>, file, Fs),
    ok = erx_lfs:rename(Dir, <<"f">>, Root, <<"g">>, Fs),
    {ok, Moved, {0, _, FileId}} = erx_lfs:walk(Root, <<"g">>, Fs),
    {ok, #{size := 3}} = erx_lfs:getattr(Moved, Fs),
    ok = erx_lfs:setattr({node, Moved}, #{valid => ?ERX_P9_SETATTR_VALID_SIZE, size => 1}, Fs),
    {ok, #{size := 1}} = erx_lfs:getattr(Moved, Fs),
    {error, enoent} = erx_lfs:getattr(File, Fs),
    ok = erx_lfs:unlink(Root, <<"g">>, file, Fs),
    ok = erx_lfs:unlink(Root, <<"d">>, directory, Fs),
    {error, enoent} = erx_lfs:walk(Root, <<"d">>, Fs),
    %% A name that is not UTF-8 is bytes like any other.
    {ok, _, _} = erx_lfs:make(Root, <<"\xff">>, {directory, 8#755, self()}, Fs),
    ok = erx_lfs:rename(Root, <<"\xff">>, Root, <<"\xfe">>, Fs),
    ok = erx_lfs:unlink(Root, <<"\xfe">>, directory, Fs),
    {ok, #{bsize := 4096, blocks := 256}} = erx_lfs:statfs(Fs),
    true = DirId =/= FileId,
    stop_volume(Volume).

%% littlefs keeps a file's size and nothing else a setattr sets: a mode or a time it
%% would drop is enotsup, with the size it came with left as it was, and an owner
%% other than the file's own, 0, is eperm (design-files.md, the setattr row).
setattr_refuses_what_it_cannot_keep() ->
    Volume = {_, _, Fs} = start_volume(fresh_disk(), lfs_setattr),
    {ok, _, Root, _} = erx_lfs:root(Fs),
    {ok, File, _, H} = erx_lfs:make(Root, <<"f">>, {file, 8#644, ?ERX_P9_O_WRONLY}, Fs),
    {ok, 3, 0} = erx_lfs:write(H, 0, <<"abc">>, Fs),
    ok = erx_lfs:clunk(H, Fs),
    Size = ?ERX_P9_SETATTR_VALID_SIZE,
    {error, enotsup} = erx_lfs:setattr({node, File}, #{valid => ?ERX_P9_SETATTR_VALID_MODE, mode => 8#755}, Fs),
    {error, enotsup} = erx_lfs:setattr({node, File}, #{valid => Size bor ?ERX_P9_SETATTR_VALID_MODE,
                                                       size => 1, mode => 8#755}, Fs),
    {error, enotsup} = erx_lfs:setattr({node, File}, #{valid => ?ERX_P9_SETATTR_VALID_MTIME, mtime_sec => 5}, Fs),
    {ok, #{size := 3}} = erx_lfs:getattr(File, Fs),
    {error, eperm} = erx_lfs:setattr({node, File}, #{valid => ?ERX_P9_SETATTR_VALID_UID, uid => 5}, Fs),
    ok = erx_lfs:setattr({node, File}, #{valid => ?ERX_P9_SETATTR_VALID_UID bor ?ERX_P9_SETATTR_VALID_GID,
                                         uid => 0, gid => 0}, Fs),
    ok = erx_lfs:setattr({node, File}, #{valid => Size, size => 1}, Fs),
    {ok, #{size := 1}} = erx_lfs:getattr(File, Fs),
    stop_volume(Volume).

%% A block request the window refuses fails its operation with eio, and the
%% owner ends, which ends its worker: nothing answers from a volume whose
%% state is unknown, and the storage domain's restart mounts it afresh.
block_error_ends_the_owner() ->
    Volume = {Window, Owner, Fs} = start_volume(fresh_disk(), lfs_fail),
    {ok, _, Root, _} = erx_lfs:root(Fs),
    Worker = worker(Owner),
    Monitors = [erlang:monitor(process, Pid) || Pid <- [Owner, Worker]],
    Window ! {mode, fail},
    {error, eio} = erx_lfs:make(Root, <<"x">>, {directory, 8#755, self()}, Fs),
    ok = ended(Monitors),
    {error, eio} = erx_lfs:walk(Root, <<"x">>, Fs),
    stop_volume(Volume).

%% A worker that ends ends its owner, and the request it ran answers eio.
worker_end_ends_the_owner() ->
    Volume = {_, Owner, Fs} = start_volume(fresh_disk(), lfs_worker),
    {ok, _, _, _} = erx_lfs:root(Fs),
    Monitor = erlang:monitor(process, Owner),
    exit(worker(Owner), kill),
    ok = ended([Monitor]),
    {error, eio} = erx_lfs:getattr(<<"/">>, Fs),
    stop_volume(Volume).

%% A window that ends ends the owner and its worker.
window_end_ends_the_owner() ->
    Volume = {Window, Owner, Fs} = start_volume(fresh_disk(), lfs_window),
    {ok, _, _, _} = erx_lfs:root(Fs),
    Monitors = [erlang:monitor(process, Pid) || Pid <- [Owner, worker(Owner)]],
    exit(Window, kill),
    ok = ended(Monitors),
    stop_volume(Volume).

%% A mount that fails ends the owner before it answers its start, so a
%% volume that did not mount never starts.
mount_failure_ends_the_owner() ->
    Window = start_window(<<0:(?DISK_SECTORS * ?SECTOR)/unit:8>>),
    Window ! {mode, fail},
    Trapped = process_flag(trap_exit, true),
    %% The link's 'EXIT', which proc_lib:start_link consumes, would kill a
    %% caller that did not trap exits.
    {error, _} = erx_lfs:start_link({window, Window}, lfs_unmounted),
    process_flag(trap_exit, Trapped),
    undefined = whereis(lfs_unmounted),
    exit(Window, kill),
    ok.

%% A populated volume whose superblock pair, both copies of the root's metadata pair, is
%% corrupt fails to mount with eintegrity, and the mount writes nothing: the files stay
%% for repair and the volume is never formatted over.
corrupt_volume_never_formats() ->
    Volume = {Window, _, Fs} = start_volume(fresh_disk(), lfs_corrupt1),
    {ok, <<"data">>, Root, _} = erx_lfs:root(Fs),
    {ok, _, _, Handle} = erx_lfs:make(Root, <<"kept">>, {file, 8#644, ?ERX_P9_O_RDWR}, Fs),
    {ok, 4000, 0} = erx_lfs:write(Handle, 0, binary:copy(<<"kept">>, 1000), Fs),
    ok = erx_lfs:fsync(Handle, Fs),
    Populated = snapshot(Window),
    ok = stop_volume(Volume),
    Corrupt = corrupt_block(corrupt_block(Populated, 0), 1),
    unmounted(Corrupt, lfs_corrupt2).

%% Blocks that hold no volume are no special case: the mount fails as for a corrupt one.
blank_blocks_do_not_mount() ->
    unmounted(<<0:(?DISK_SECTORS * ?SECTOR)/unit:8>>, lfs_blank).

%% The owner over Disk answers eintegrity and ends, and Disk is as it was.
unmounted(Disk, Name) ->
    Window = start_window(Disk),
    Trapped = process_flag(trap_exit, true),
    %% The link's 'EXIT', which proc_lib:start_link consumes, would kill a
    %% caller that did not trap exits.
    {error, eintegrity} = erx_lfs:start_link({window, Window}, Name),
    process_flag(trap_exit, Trapped),
    undefined = whereis(Name),
    Disk = snapshot(Window),
    exit(Window, kill),
    ok.

%% Disk with every byte of block Index inverted.
corrupt_block(Disk, Index) ->
    At = Index * ?BLOCK,
    <<Before:At/binary, Block:?BLOCK/binary, After/binary>> = Disk,
    <<Before/binary, << <<(B bxor 16#ff)>> || <<B>> <= Block >>/binary, After/binary>>.

%% The owner's worker: the one process it linked to besides its parent. It is
%% sensitive, so its initial call does not show.
worker(Owner) ->
    [{links, Links}, {parent, Parent}] = process_info(Owner, [links, parent]),
    [Worker] = [Pid || Pid <- Links, is_pid(Pid), Pid =/= Parent],
    Worker.

ended(Monitors) ->
    lists:foreach(fun(Monitor) ->
                          receive {'DOWN', Monitor, process, _, _} -> ok
                          after 5000 -> error(not_ended)
                          end
                  end, Monitors).

%% A block request nobody answers ends at its deadline as eio; the owner's
%% answer after it is late and changes nothing, and the volume stays failed.
deadline_ends_a_request() ->
    Vol = erx_littlefs:new(self(), 16, 200),
    Self = self(),
    _ = spawn(fun() -> Self ! {result, erx_littlefs:mount(Vol)} end),
    {Req, Count} = receive {erx_lfs_block, read, _, C, R} -> {R, C} after 5000 -> error(no_request) end,
    {error, eio} = receive {result, Result} -> Result after 5000 -> error(no_deadline) end,
    late = erx_littlefs:complete(Req, {ok, <<0:(Count * 512)/unit:8>>}),
    true = erx_littlefs:broken(Vol),
    {error, eio} = erx_littlefs:mount(Vol),
    ok.

%% Arguments outside the NIF's limits are badarg, never a crash.
refuses_bad_arguments() ->
    Bad = [fun() -> erx_littlefs:new(self(), 4, 100) end,
           fun() -> erx_littlefs:new(self(), 16, 0) end,
           fun() -> erx_littlefs:stat(make_ref(), <<"/">>) end,
           fun() -> erx_littlefs:complete(make_ref(), ok) end,
           fun() -> erx_littlefs:payload(make_ref()) end,
           fun() -> erx_littlefs:broken(make_ref()) end],
    [badarg = try F() catch error:badarg -> badarg end || F <- Bad],
    %% An unmounted volume refuses every operation.
    Vol = erx_littlefs:new(self(), 16, 100),
    {error, enodev} = erx_littlefs:stat(Vol, <<"/">>),
    false = erx_littlefs:broken(Vol),
    {error, enodev} = erx_littlefs:read(Vol, 99, 0, 1),
    ok.

