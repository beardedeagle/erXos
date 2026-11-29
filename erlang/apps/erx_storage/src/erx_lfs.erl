%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_lfs).
-moduledoc """
The data partition's trees: the `erx_fs` callback module over littlefs, the stopgap
read-write file system (docs/design-stopgap.md#littlefs-in-the-storage-domain),
on one window of the block service.

Two processes serve a volume. The **owner** takes every request of the
callbacks, one at a time in arrival order, and never blocks: it hands each
request's littlefs work to the **worker**, the one process that calls
`erx_littlefs`'s operations, each on a dirty I/O scheduler. While an operation
runs, littlefs's block callbacks post `{erx_lfs_block, Op, Sector, Count, Req}`
to the owner, which sends the request to the window with
`gen_server:send_request/2`, returns to its receive, and on the window's
answer calls `erx_littlefs:complete/2`, a normal NIF that wakes the callback.

**No deadlock.** The worker's operation holds one dirty I/O thread and waits
only for the owner's `complete/2`. The owner, the window and the block driver
run on normal schedulers, and the owner never waits for anything: it makes no
synchronous call after its start, so it always reaches the next block request.
None of them uses a file of `/data`, so nothing they wait on needs a second
dirty thread or the worker.

**Failure ends the volume.** Any block failure, whether the window answers
an error, the NIF's deadline passes or the owner refuses the request,
breaks the NIF's volume: the operation and every later one answer
`{error, eio}`. The worker reads that flag (`erx_littlefs:broken/1`) after
each operation and ends when it is set. The worker's end, the window's, or
a mount that fails ends the owner, and its supervisors end the storage
domain: every queued request answers `{error, eio}`, as a call to an owner
that is gone does. Nothing is retried or remounted within the domain. The
domain service's restart gives the domain the device again and mounts the
volume afresh, so no write of the failed volume can race a later one.

**Trees.** The volume holds the trees the storage domain serves
(docs/design-storage.md, "Interfaces"), each a files service of its name:
`data`, the whole volume, `home`, the users' homes, `root/` and `home/NAME/`
(docs/design-files.md, "A user's home"), and `packages`, the volume's `packages/` directory
of installed app packages (docs/design-packaging.md, "Where a package
lies"), which holds `installed/`, the packages whose checks passed, apart
from any upload in progress; and the development state trees, `bt_state`, the
volume's `bt/`, the Bluetooth domain's store (docs/design-bluetooth.md, "Bonds and the
store"), and `ssh_state`, its `ssh/`, the SSH domain's host key (docs/design-ssh.md,
"Host keys"), each a root of its own that the mount makes, so the one domain the build
grants it reaches that directory and no principal's files.

A grant of a tree roots at the tree's root, or, when its facet row states the files
interface's `tree` (erx_fs_grants, subtree/3), at the root that `tree` names within it: `installed`, the
packages tree's `installed/`, where the app template's grant roots, and `home`,
the grantee's user's home, made by the grant's start when the volume lacks it;
the home tree has no root of its own, so a home grant whose row states no tree
is not started.
root_path/1 is the one table of the roots. A grant names its root in init/1
and roots there, and nothing it sends names a node above that root:
no walk names `..`, which the grammar refuses (erx_fs_grant), and every
path the owner makes extends a node the grant already holds by one name that
is neither `.` nor `..` (child/2). The mount makes each root's directory the
volume lacks, each after the one it lies within; one it cannot make is
logged and costs only the grants rooted there, whose
starts then fail (root/1), never the volume or the `data` tree.

Every grant of the volume answers `root` with one tree name, `data`, whatever its
service or root: a tree is the numbering its files' qid paths come from, and the
volume has one, so a file reached through the data, packages, installed and home
grants has one identity (docs/design-files.md, "Version and attach").

Nodes are paths from the volume's root, `<<"/">>` and `<<"/a/b">>`, and a
handle is `{dir, Path}` or `{file, Path, Slot}`. littlefs stores no file
numbers, so the owner draws a qid path from the domain's counter the first
time it meets a path and keeps it in a table of at most 65,536 paths, which a
rename moves and a remove drops (design-storage.md, "littlefs and FAT").
littlefs keeps no modes, owners, times, links or device nodes: files show as
0644, directories as 0755, times as 0, and a make of a link or a node is
`eperm`.

The handle `erx_fs` passes every callback is the owner's pid and a reference
it made at its start, published under its registered name; the owner acts
only on a request that carries the reference.
""".

-behaviour(erx_fs).

-include("generated/erx_abi.hrl").

-export([start_link/2, owner/1, worker/2, trees/0, subtree/3]).
-export([init/1, root/1, largest_node/0, walk/3, getattr/2, open/3, read/4, readdir/4, statfs/1,
         clunk/2, write/4, make/4, setattr/3, unlink/4, rename/5,
         fsync/2]).

%% The one tree the volume's qid paths come from, which every grant of it answers.
-define(TREE, <<"data">>).
-define(ROOT, <<"/">>).
-define(BLOCK_SIZE, 4096).
-define(SECTOR_SIZE, 512).
-define(MIN_BLOCKS, 8).
%% Longer than a window's own call timeout (erx_blk's and 5 s), so the window answers first.
-define(DEADLINE_MS, (2 * ?ERX_BLK_CALL_TIMEOUT_MS)).
-define(MAX_PATHS, 65536).
-define(PATH_MAX, 1023).
-define(NAME_MAX, 255).
%% littlefs's open flags (lfs.h).
-define(LFS_O_RDONLY, 1).
-define(LFS_O_WRONLY, 2).
-define(LFS_O_RDWR, 3).
-define(LFS_O_CREAT, 16#0100).
-define(LFS_O_EXCL, 16#0200).
-define(LFS_O_TRUNC, 16#0400).
-define(LFS_O_APPEND, 16#0800).
-define(GETATTR_VALID, (?ERX_P9_GETATTR_MASK_MODE bor ?ERX_P9_GETATTR_MASK_NLINK
                        bor ?ERX_P9_GETATTR_MASK_UID bor ?ERX_P9_GETATTR_MASK_GID
                        bor ?ERX_P9_GETATTR_MASK_RDEV bor ?ERX_P9_GETATTR_MASK_ATIME
                        bor ?ERX_P9_GETATTR_MASK_MTIME bor ?ERX_P9_GETATTR_MASK_CTIME
                        bor ?ERX_P9_GETATTR_MASK_INO bor ?ERX_P9_GETATTR_MASK_SIZE
                        bor ?ERX_P9_GETATTR_MASK_BLOCKS
                        bor ?ERX_P9_GETATTR_MASK_DATA_VERSION)).

-record(owner, {secret :: reference(),
                vol :: erx_littlefs:vol(),
                worker :: pid(),
                window :: pid(),
                %% The request the worker runs: its caller's alias and what
                %% turns its result into the reply.
                busy = idle :: idle | {reference() | mount, fun()},
                queue = queue:new() :: queue:queue(),
                %% The one block request the window has: its id and the NIF's request.
                block = none :: none | {gen_server:request_id(), erx_littlefs:req()},
                %% Each path met: its qid path and data version.
                paths = #{} :: #{binary() => {pos_integer(), pos_integer()}}}).

%% ---------------------------------------------------------------------------
%% The owner and the worker
%% ---------------------------------------------------------------------------

-doc """
Starts the owner of the volume on the block service's window of `Role`,
registered as `Name`, and mounts it. It never formats: installation alone
writes a volume (docs/design-f2fs.md, "What the switch deletes"), so blocks that hold
no volume, or a volume whose metadata is corrupt, fail the mount with
`eintegrity` and stay as they are. It answers `{ok, Pid}` once the volume has
mounted; a mount that fails ends the owner, and the answer is the mount's
`{error, Reason}`. A machine without that
window starts nothing: `ignore`. Tests pass `{window, Pid}` for a window of
their own.
""".
-spec start_link(erx_blk_table:role() | {window, pid()}, atom()) -> {ok, pid()} | ignore | {error, term()}.
start_link(Role, Name) when is_atom(Name) ->
    proc_lib:start_link(?MODULE, owner, [{start, self(), Role, Name}]).

-doc false.
owner({start, Parent, Role, Name}) ->
    %% A crash report shows no queued request, whose data is the domain's files.
    _ = process_flag(sensitive, true),
    _ = process_flag(trap_exit, true),
    case window(Role) of
        {ok, Window, Blocks} ->
            true = register(Name, self()),
            Secret = make_ref(),
            Vol = erx_littlefs:new(self(), Blocks, ?DEADLINE_MS),
            Worker = proc_lib:spawn_link(?MODULE, worker, [{start, self()}, Vol]),
            _ = erlang:monitor(process, Window),
            persistent_term:put({?MODULE, Name}, {self(), Secret}),
            State = #owner{secret = Secret, vol = Vol, worker = Worker, window = Window},
            %% Acknowledged once mounted (mounted/3): the owner serves the
            %% mount's block requests in its loop, so it acknowledges there.
            Mounted = fun(Result, S) -> mounted(Result, Parent, S) end,
            ?MODULE:owner(run(mount, fun mount/1, Mounted, State));
        {error, {refused, no_device}} ->
            %% No block driver: a machine without a disk, which has no line, or a disk
            %% erx_blk refused and has already logged. No second line either way.
            proc_lib:init_ack(Parent, ignore);
        {error, Reason} ->
            log("no volume on the ~p window: ~p", [Role, Reason]),
            proc_lib:init_ack(Parent, ignore)
    end;
owner(#owner{secret = Secret, worker = Worker} = State) ->
    receive
        {?MODULE, Secret, Alias, Request} when is_reference(Alias), node(Alias) =:= node() ->
            ?MODULE:owner(next(State#owner{queue = queue:in({Alias, Request},
                                                             State#owner.queue)}));
        {erx_lfs_block, Op, Sector, Count, Req} ->
            ?MODULE:owner(block(Op, Sector, Count, Req, State));
        {?MODULE, Worker, done, Result} ->
            ?MODULE:owner(next(done(Result, State)));
        {'EXIT', Worker, {?MODULE, broken}} ->
            fail("a block failure broke the volume", [], State);
        {'EXIT', Worker, _} ->
            fail("the worker ended", [], State);
        %% Its own monitor's or a block request's: either way the window is gone.
        {'DOWN', _, process, Window, _} when Window =:= State#owner.window ->
            fail("the window ended", [], State);
        Message ->
            ?MODULE:owner(answered(Message, State))
    end.

%% The window's pid and the volume's size in blocks.
window(Role) ->
    Found = case Role of
                {window, Pid} when is_pid(Pid) -> {ok, Pid};
                _ -> erx_blk_service:window(Role)
            end,
    case Found of
        {ok, Window} ->
            case erx_blk_window:info(Window) of
                {ok, #{sectors := Sectors}} when Sectors * ?SECTOR_SIZE div ?BLOCK_SIZE >= ?MIN_BLOCKS ->
                    {ok, Window, min(Sectors * ?SECTOR_SIZE div ?BLOCK_SIZE, 1 bsl 20)};
                {ok, _} -> {error, too_small};
                Error -> Error
            end;
        Error ->
            Error
    end.

-doc false.
%% The worker runs one request's littlefs work at a time, for its owner only,
%% and ends once a block failure has broken the volume (moduledoc). Its heap
%% holds the files' data, which a crash dump of the domain must not show.
worker({start, Owner}, Vol) ->
    _ = process_flag(sensitive, true),
    worker(Owner, Vol);
worker(Owner, Vol) ->
    receive
        {?MODULE, Owner, run, Work} ->
            Result = try Work(Vol) catch _:_ -> {error, eio} end,
            %% Never ebusy: the worker alone runs operations on Vol.
            case erx_littlefs:broken(Vol) of
                false -> ok;
                true -> exit({?MODULE, broken})
            end,
            Owner ! {?MODULE, self(), done, Result},
            ?MODULE:worker(Owner, Vol)
    end.

%% The next queued request, when the worker is idle. A request the owner
%% answers itself never reaches the worker.
next(#owner{busy = idle, queue = Queue} = State) ->
    case queue:out(Queue) of
        {empty, _} ->
            State;
        {{value, {Alias, Request}}, Queue1} ->
            State1 = State#owner{queue = Queue1},
            case plan(Request, State1) of
                {reply, Reply, State2} ->
                    reply(Alias, Reply),
                    next(State2);
                {run, Work, Then} ->
                    run(Alias, Work, Then, State1)
            end
    end;
next(State) ->
    State.

run(Alias, Work, Then, #owner{worker = Worker} = State) ->
    Worker ! {?MODULE, self(), run, Work},
    State#owner{busy = {Alias, Then}}.

done(_Result, #owner{busy = idle} = State) ->
    State;
done(Result, #owner{busy = {Alias, Then}} = State) ->
    {Reply, State1} = Then(Result, State#owner{busy = idle}),
    reply(Alias, Reply),
    State1.

reply(mount, _Reply) -> ok;
reply(Alias, Reply) -> erlang:send(Alias, {?MODULE, Alias, Reply}).

%% The worker's mount: the volume, then each root's directory it lacks, in
%% roots/0's order, so a root's parent is made first. Only the volume's own
%% mount decides the answer: a directory that cannot be made, on a full volume
%% say, is logged and leaves the grants rooted there failing their requests.
mount(Vol) ->
    case erx_littlefs:mount(Vol) of
        ok -> make_roots(Vol, [Root || Root <- [root_path(At) || At <- roots()], Root =/= ?ROOT]);
        Error -> Error
    end.

make_roots(_Vol, []) ->
    ok;
make_roots(Vol, [Root | Rest]) ->
    case erx_littlefs:mkdir(Vol, Root) of
        ok -> make_roots(Vol, Rest);
        {error, eexist} -> make_roots(Vol, Rest);
        {error, Reason} ->
            log("cannot make ~s: ~p; its tree fails its requests", [Root, Reason]),
            make_roots(Vol, Rest)
    end.

mounted(ok, Parent, State) ->
    log("volume mounted", []),
    proc_lib:init_ack(Parent, {ok, self()}),
    {ok, State};
%% The mount's answer goes to the starter, and the owner ends as any failure ends it.
mounted({error, Reason} = Error, Parent, _State) ->
    log("mount failed: ~p; the storage domain ends", [Reason]),
    proc_lib:init_fail(Parent, Error, {exit, {?MODULE, failed}}).

%% A block request from the worker's operation, sent on to the window: a read,
%% a write, or littlefs's sync as the window's flush, which answers once every
%% write the window answered before it is durable on the medium. The NIF makes
%% one request at a time, so a request while one is outstanding means a message
%% the NIF did not send took the slot: it is refused, which breaks the volume.
%% Completing a message that holds no request of the NIF changes nothing.
block(Op, Sector, Count, Req, #owner{block = Block, window = Window} = State) ->
    Request = case {Op, Block} of
                  {_, {_, _}} -> refuse;
                  {read, none} when is_integer(Sector), is_integer(Count) -> {read, Sector, Count};
                  {write, none} when is_integer(Sector) -> {write, Sector, payload(Req)};
                  {flush, none} -> flush;
                  _ -> refuse
              end,
    case Request of
        refuse ->
            complete(Req, error),
            State;
        {write, _, error} ->
            complete(Req, error),
            State;
        _ ->
            State#owner{block = {gen_server:send_request(Window, Request), Req}}
    end.

%% The window's answer to the block request, or a message for no one.
answered(_Message, #owner{block = none} = State) ->
    State;
answered(Message, #owner{block = {Id, Req}} = State) ->
    case gen_server:check_response(Message, Id) of
        no_reply ->
            State;
        {reply, {ok, Bytes}} when is_binary(Bytes) ->
            complete(Req, {ok, Bytes}),
            State#owner{block = none};
        {reply, ok} ->
            complete(Req, ok),
            State#owner{block = none};
        Failure ->
            %% Complete first: the callback waits on it, and logging may wait.
            complete(Req, error),
            log("block request failed: ~p", [Failure]),
            State#owner{block = none}
    end.

%% Ends the owner, and with it the worker and the storage domain (moduledoc).
%% The outstanding block request completes with error first: its callback
%% waits on it, and logging may wait.
fail(Format, Arguments, #owner{block = Block}) ->
    _ = case Block of
            {_, Req} -> complete(Req, error);
            none -> ok
        end,
    log(Format ++ "; the storage domain ends", Arguments),
    exit({erx_lfs, failed}).

%% The answer to a block request. It is late after the request's deadline,
%% or for a message that holds no request of the NIF. Ignoring that is safe:
%% a deadline has already broken the volume, which ends the worker.
complete(Req, Answer) ->
    try erx_littlefs:complete(Req, Answer) catch error:badarg -> late end.

payload(Req) ->
    try erx_littlefs:payload(Req) catch error:badarg -> error end.

log(Format, Arguments) ->
    _ = erx_log:debug(["erx_lfs: ", io_lib:format(Format, Arguments)]),
    ok.

%% ---------------------------------------------------------------------------
%% Requests: each is littlefs work for the worker and what makes its reply
%% ---------------------------------------------------------------------------

plan({walk, Dir, Name}, State) ->
    case child(Dir, Name) of
        {ok, Path} ->
            {run, fun(V) -> erx_littlefs:stat(V, Path) end,
             fun({ok, Kind, _Size}, S) -> with_qid(Path, Kind, S, fun(Qid, _) -> {ok, Path, Qid} end);
                (Error, S) -> {Error, S}
             end};
        Error ->
            {reply, Error, State}
    end;
plan({getattr, Path}, _State) ->
    {run, fun(V) -> erx_littlefs:stat(V, Path) end,
     fun({ok, Kind, Size}, S) -> with_qid(Path, Kind, S, fun(Qid, S1) -> {ok, attr(Kind, Size, Qid, S1, Path)} end);
        (Error, S) -> {Error, S}
     end};
plan({open, Path, Flags}, _State) ->
    {run, fun(V) ->
                  case erx_littlefs:stat(V, Path) of
                      {ok, directory, _} -> {ok, {dir, Path}};
                      {ok, file, _} -> open_file(V, Path, lfs_flags(Flags));
                      Error -> Error
                  end
          end,
     fun({ok, {file, _, _}} = Reply, S) when Flags band ?ERX_P9_O_TRUNC =/= 0 -> {Reply, changed(Path, S)};
        (Reply, S) -> {Reply, S}
     end};
plan({read, {file, _, Slot}, Offset, Count}, _State) ->
    work(fun(V) -> erx_littlefs:read(V, Slot, Offset, Count) end);
plan({readdir, {dir, Path}, Offset, Max}, _State) ->
    {run, fun(V) -> erx_littlefs:readdir(V, Path, Offset, Max) end,
     fun({ok, Entries}, S) -> listing(Path, Offset, Entries, S);
        (Error, S) -> {Error, S}
     end};
plan(statfs, _State) ->
    {run, fun(V) -> erx_littlefs:fsstat(V) end,
     fun({ok, Bsize, Blocks, Used}, S) ->
             Free = max(0, Blocks - Used),
             {{ok, #{type => ?ERX_P9_MAGIC_LITTLEFS, fsid => 0, bsize => Bsize, blocks => Blocks,
                     bfree => Free, bavail => Free, files => Free, ffree => Free,
                     namelen => ?NAME_MAX}}, S};
        (Error, S) -> {Error, S}
     end};
plan({clunk, {file, _, Slot}}, _State) ->
    work(fun(V) -> erx_littlefs:close(V, Slot) end);
plan({write, {file, Path, Slot}, Offset, Data}, _State) ->
    {run, fun(V) -> erx_littlefs:write(V, Slot, Offset, Data) end,
     fun({ok, _, _} = Reply, S) -> {Reply, changed(Path, S)};
        (Error, S) -> {Error, S}
     end};
plan({make, Dir, Name, What}, State) ->
    case {child(Dir, Name), What} of
        {{ok, Path}, {file, _Mode, Flags}} ->
            Lfs = lfs_flags(Flags) bor ?LFS_O_CREAT bor ?LFS_O_EXCL,
            {run, fun(V) -> open_file(V, Path, Lfs) end,
             fun({ok, Handle}, S) -> with_qid(Path, file, S, fun(Qid, _) -> {ok, Path, Qid, Handle} end);
                (Error, S) -> {Error, S}
             end};
        {{ok, Path}, {directory, _Mode}} ->
            {run, fun(V) -> erx_littlefs:mkdir(V, Path) end,
             fun(ok, S) -> with_qid(Path, directory, S, fun(Qid, _) -> {ok, Path, Qid} end);
                (Error, S) -> {Error, S}
             end};
        {{ok, _}, _} ->
            {reply, {error, eperm}, State};
        {Error, _} ->
            {reply, Error, State}
    end;
%% A size change truncates; littlefs keeps nothing else setattr sets.
plan({setattr, Target, #{valid := Valid, size := Size}}, _State)
  when Valid band ?ERX_P9_SETATTR_VALID_SIZE =/= 0 ->
    {Path, Work} = case Target of
                       {open, {file, P, Slot}} ->
                           {P, fun(V) -> erx_littlefs:truncate(V, Slot, Size) end};
                       {open, {dir, P}} ->
                           {P, fun(_) -> {error, eisdir} end};
                       {node, P} ->
                           {P, fun(V) -> truncate_path(V, P, Size) end}
                   end,
    {run, Work, fun(ok, S) -> {ok, changed(Path, S)};
                   (Error, S) -> {Error, S}
                end};
plan({setattr, _Target, _Changes}, State) ->
    {reply, ok, State};
plan({unlink, Dir, Name, Kind}, State) ->
    case child(Dir, Name) of
        {ok, Path} ->
            {run, fun(V) -> remove(V, Path, Kind) end,
             fun(ok, S) -> {ok, S#owner{paths = moved(Path, none, S#owner.paths)}};
                (Error, S) -> {Error, S}
             end};
        Error ->
            {reply, Error, State}
    end;
plan({rename, Dir, Name, NewDir, NewName}, State) ->
    case {child(Dir, Name), child(NewDir, NewName)} of
        {{ok, From}, {ok, To}} ->
            {run, fun(V) -> erx_littlefs:rename(V, From, To) end,
             fun(ok, S) -> {ok, S#owner{paths = moved(From, To, moved(To, none, S#owner.paths))}};
                (Error, S) -> {Error, S}
             end};
        {{ok, _}, Error} -> {reply, Error, State};
        {Error, _} -> {reply, Error, State}
    end;
plan({fsync, {file, _, Slot}}, _State) ->
    work(fun(V) -> erx_littlefs:sync(V, Slot) end);
plan({Op, {dir, _}}, State) when Op =:= clunk; Op =:= fsync ->
    {reply, ok, State};
plan(_Request, State) ->
    {reply, {error, einval}, State}.

work(Work) ->
    {run, Work, fun(Result, S) -> {Result, S} end}.

open_file(V, Path, Flags) ->
    case erx_littlefs:open(V, Path, Flags) of
        {ok, Slot} -> {ok, {file, Path, Slot}};
        Error -> Error
    end.

truncate_path(V, Path, Size) ->
    case erx_littlefs:open(V, Path, ?LFS_O_WRONLY) of
        {ok, Slot} ->
            Result = erx_littlefs:truncate(V, Slot, Size),
            case erx_littlefs:close(V, Slot) of
                ok -> Result;
                Error -> Error
            end;
        Error ->
            Error
    end.

%% unlink's kind must be the entry's: rmdir of a file is enotdir, unlink of
%% a directory eisdir.
remove(V, Path, Kind) ->
    case {erx_littlefs:stat(V, Path), Kind} of
        {{ok, file, _}, directory} -> {error, enotdir};
        {{ok, directory, _}, file} -> {error, eisdir};
        {{ok, _, _}, _} -> erx_littlefs:remove(V, Path);
        {Error, _} -> Error
    end.

%% A listing's entries, each with its qid; an entry's offset is where the
%% next listing continues.
listing(Dir, Offset, Entries, State) ->
    {Dirents, State1} =
        lists:foldl(fun({Name, Kind, _Size}, {Acc, S}) ->
                            Path = join(Dir, Name),
                            case qid(Path, Kind, S) of
                                {ok, Qid, S1} ->
                                    Next = Offset + length(Acc) + 1,
                                    {[{Qid, Next, dirent_type(Kind), Name} | Acc], S1};
                                {error, _} ->
                                    {Acc, S}
                            end
                    end, {[], State}, Entries),
    {{ok, lists:reverse(Dirents)}, State1}.

%% ---------------------------------------------------------------------------
%% Paths and qids
%% ---------------------------------------------------------------------------

%% The path of Dir's entry Name. A name is one plain entry, never `.` or `..`, so
%% the path is always below Dir and a grant never reaches above its root.
child(_Dir, Name) when Name =:= <<".">>; Name =:= <<"..">> -> {error, einval};
child(_Dir, Name) when byte_size(Name) =:= 0 -> {error, einval};
child(_Dir, Name) when byte_size(Name) > ?NAME_MAX -> {error, enametoolong};
child(Dir, Name) ->
    case binary:match(Name, [<<"/">>, <<0>>]) of
        nomatch ->
            Path = join(Dir, Name),
            case byte_size(Path) > ?PATH_MAX of
                true -> {error, enametoolong};
                false -> {ok, Path}
            end;
        _ ->
            {error, einval}
    end.

join(?ROOT, Name) -> <<"/", Name/binary>>;
join(Dir, Name) -> <<Dir/binary, "/", Name/binary>>.

with_qid(Path, Kind, State, Reply) ->
    case qid(Path, Kind, State) of
        {ok, Qid, State1} -> {Reply(Qid, State1), State1};
        Error -> {Error, State}
    end.

%% A path's qid, drawing its qid path and version the first time it is met.
qid(Path, Kind, #owner{paths = Paths} = State) ->
    case Paths of
        #{Path := {Id, Version}} ->
            {ok, {qid_type(Kind), Version band 16#ffffffff, Id}, State};
        _ when map_size(Paths) >= ?MAX_PATHS ->
            {error, enfile};
        _ ->
            case {erx_fs_version:draw(), erx_fs_version:draw()} of
                {{ok, Id}, {ok, Version}} ->
                    qid(Path, Kind, State#owner{paths = Paths#{Path => {Id, Version}}});
                _ ->
                    {error, eio}
            end
    end.

%% A change to a file's data draws it a new version.
changed(Path, #owner{paths = Paths} = State) ->
    case {Paths, erx_fs_version:draw()} of
        {#{Path := {Id, _}}, {ok, Version}} -> State#owner{paths = Paths#{Path => {Id, Version}}};
        _ -> State
    end.

%% Moves the entries of From and everything under it to To, or drops them.
moved(From, To, Paths) ->
    Prefix = <<From/binary, "/">>,
    maps:fold(fun(Path, Entry, Acc) when Path =:= From ->
                      put_moved(To, <<>>, Entry, Acc);
                 (Path, Entry, Acc) ->
                      case Path of
                          <<Prefix:(byte_size(Prefix))/binary, Rest/binary>> ->
                              put_moved(To, <<"/", Rest/binary>>, Entry, Acc);
                          _ ->
                              Acc#{Path => Entry}
                      end
              end, #{}, Paths).

put_moved(none, _Rest, _Entry, Acc) -> Acc;
put_moved(To, Rest, Entry, Acc) -> Acc#{<<To/binary, Rest/binary>> => Entry}.

version(Path, #owner{paths = Paths}) ->
    {_, Version} = map_get(Path, Paths),
    Version.

qid_type(directory) -> ?ERX_P9_QTDIR;
qid_type(file) -> 0.

dirent_type(directory) -> ?ERX_P9_DT_DIR;
dirent_type(file) -> ?ERX_P9_DT_REG.

attr(Kind, Size, Qid, State, Path) ->
    {Mode, Nlink} = case Kind of
                        directory -> {?ERX_P9_S_IFDIR bor 8#755, 2};
                        file -> {?ERX_P9_S_IFREG bor 8#644, 1}
                    end,
    #{valid => ?GETATTR_VALID, qid => Qid, mode => Mode, uid => 0, gid => 0,
      nlink => Nlink, rdev => 0, size => Size, blksize => ?BLOCK_SIZE,
      blocks => (Size + 511) div 512,
      atime_sec => 0, atime_nsec => 0, mtime_sec => 0, mtime_nsec => 0,
      ctime_sec => 0, ctime_nsec => 0, btime_sec => 0, btime_nsec => 0,
      gen => 0, data_version => version(Path, State)}.

%% Linux's open flags as littlefs's: the access mode, truncation and append.
lfs_flags(Flags) ->
    Access = case Flags band ?ERX_P9_O_ACCMODE of
                 ?ERX_P9_O_WRONLY -> ?LFS_O_WRONLY;
                 ?ERX_P9_O_RDWR -> ?LFS_O_RDWR;
                 _ -> ?LFS_O_RDONLY
             end,
    lists:foldl(fun({Bit, Lfs}, Acc) when Flags band Bit =/= 0 -> Acc bor Lfs;
                   (_, Acc) -> Acc
                end, Access, [{?ERX_P9_O_TRUNC, ?LFS_O_TRUNC}, {?ERX_P9_O_APPEND, ?LFS_O_APPEND}]).

%% ---------------------------------------------------------------------------
%% erx_fs's callbacks: one request to the owner each
%% ---------------------------------------------------------------------------

call({Pid, Secret, _Tree}, Request) ->
    Alias = erlang:monitor(process, Pid, [{alias, reply_demonitor}]),
    erlang:send(Pid, {?MODULE, Secret, Alias, Request}),
    receive
        {?MODULE, Alias, Reply} -> Reply;
        {'DOWN', Alias, process, _, _} -> {error, eio}
    end.

-doc "The trees of the volume, each served as the files service of its name.".
-spec trees() -> [atom()].
trees() -> [data, packages, home, bt_state, ssh_state].

-doc """
The arguments of a grant of the tree that Args name, rooted at the root that
Tree, a facet row's `tree` (abi/services/files.txt), names within it, which
erx_fs_grants asks before it starts the grant: `installed` within `packages`,
the same root for every grantee, and `home` within `home`, the home of the
grantee's user (erx_ns:home_place/1), refused for a name that is not one path
name; `{error, einval}` for any other, so a row's
tree never roots a grant elsewhere.
""".
-spec subtree({atom(), atom()}, atom(), erx_fs_grants:grantee()) ->
          {ok, {atom(), atom() | {home, binary()}}} | {error, einval}.
subtree({Name, packages}, installed, _Grantee) -> {ok, {Name, installed}};
subtree({Name, home}, home, #{principal := User}) ->
    case erx_ns:home_place(User) of
        {ok, {Home, _Options}} -> {ok, {Name, {home, Home}}};
        {error, einval} = Refused -> Refused
    end;
subtree({_Name, _Tree}, _Subtree, _Grantee) -> {error, einval}.

%% Every root the mount makes, each after the one it lies within: a home is made by its
%% grant's start (init/1), and the home tree has no root of its own.
roots() -> [data, packages, installed, bt_state, ssh_state].

%% Where each root of roots/0, and a home, lies in the volume.
root_path(data) -> ?ROOT;
root_path(packages) -> <<"/packages">>;
root_path(installed) -> <<"/packages/installed">>;
root_path(bt_state) -> <<"/bt">>;
root_path(ssh_state) -> <<"/ssh">>;
root_path({home, Home}) -> Home.

-doc false.
init({Name, Tree}) when is_atom(Name) ->
    Root = root_path(Tree),
    {Pid, Secret} = persistent_term:get({?MODULE, Name}),
    true = Pid =:= whereis(Name),
    Server = {Pid, Secret, Tree},
    ok = make_home(Tree, Root, Server),
    {ok, Server}.

%% A home grant's start makes the home's directories the volume lacks, /home before
%% /home/NAME, each through the owner's own make, so a user's first login creates
%% the home (docs/design-files.md, "A user's home"). Each answer is ignored: a
%% directory that exists answers eexist, and one that cannot be made fails the
%% grant's start at root/1, as a root the mount cannot make does.
make_home({home, _}, Home, Server) ->
    Make = fun(Name, Dir) ->
                   _ = call(Server, {make, Dir, Name, {directory, 8#755}}),
                   join(Dir, Name)
           end,
    _ = lists:foldl(Make, ?ROOT, binary:split(Home, <<"/">>, [global, trim_all])),
    ok;
make_home(_Tree, _Root, _Server) ->
    ok.

-doc false.
root({_Pid, _Secret, Tree} = Server) ->
    Root = root_path(Tree),
    %% A grant's root identity is fixed for its life (erx_fs_grant:new/1), so a
    %% root the owner cannot answer, an owner that has ended or a root directory
    %% the volume lacks, fails the grant's start rather than fixing a made-up one.
    case call(Server, {getattr, Root}) of
        {ok, #{qid := Qid}} -> {ok, ?TREE, Root, Qid};
        {error, _} = Error -> Error
    end.

%% The largest node or handle a grant of the tree holds, which its heap reserve
%% counts (erx_fs): a file's handle on a path of PATH_MAX bytes.
-doc false.
largest_node() -> {file, binary:copy(<<"/">>, ?PATH_MAX), 16#ffffffff}.
-doc false.
walk(Dir, Name, Server) -> call(Server, {walk, Dir, Name}).
-doc false.
getattr(Path, Server) -> call(Server, {getattr, Path}).
-doc false.
open(Path, Flags, Server) -> call(Server, {open, Path, Flags}).
-doc false.
read(Handle, Offset, Count, Server) -> call(Server, {read, Handle, Offset, Count}).
-doc false.
readdir(Handle, Offset, Max, Server) -> call(Server, {readdir, Handle, Offset, Max}).
-doc false.
statfs(Server) ->
    case call(Server, statfs) of
        {ok, _} = Reply -> Reply;
        _ -> {ok, #{type => ?ERX_P9_MAGIC_LITTLEFS, fsid => 0, bsize => ?BLOCK_SIZE, blocks => 0,
                    bfree => 0, bavail => 0, files => 0, ffree => 0, namelen => ?NAME_MAX}}
    end.
-doc false.
clunk(Handle, Server) ->
    call(Server, {clunk, Handle}).
-doc false.
write(Handle, Offset, Data, Server) -> call(Server, {write, Handle, Offset, Data}).
-doc false.
make(Dir, Name, {directory, Mode, _Owner}, Server) -> call(Server, {make, Dir, Name, {directory, Mode}});
make(Dir, Name, What, Server) -> call(Server, {make, Dir, Name, What}).
-doc false.
setattr(Target, Changes, Server) -> call(Server, {setattr, Target, Changes}).
-doc false.
unlink(Dir, Name, Kind, Server) -> call(Server, {unlink, Dir, Name, Kind}).
-doc false.
rename(Dir, Name, NewDir, NewName, Server) -> call(Server, {rename, Dir, Name, NewDir, NewName}).
-doc false.
fsync(Handle, Server) -> call(Server, {fsync, Handle}).
