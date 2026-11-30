%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_f2fs_volume).
-moduledoc """
The volume process of a mounted F2FS volume (docs/design-f2fs.md, "One
process owns a volume" and "Processes and ownership"): the one process
that holds the volume's state and reads and writes its window, and the
one client of that window. The callback module erx_f2fs makes each erx_fs
callback one call to it.

It mounts in init/1 (erx_f2fs_mount) and then serves one request at a
time, in the order they arrive, so no two requests interleave. What a
request does is erx_f2fs_request's, pure; this module does its effects.
A step reads the volume's metadata cache, erx_blk_cache, of the kinds
erx_f2fs_core:kinds/1 names. One that answers {need, Needs} has those
blocks read, every contiguous run of them as one window request of at
most the window's max_sectors, all sent at once and collected in order,
each admitted as the kind it was needed as, and runs again from the
start. The cache trims to its share, ?CACHE_SHARE, only after a step
answers and after each written batch, so every block a step was given
stays until it answers. A write the window answered ok replaces the
entry at each of its blocks, as the kind erx_f2fs_core:written_kind/3
names, and a run it refused leaves no entry, so no entry disagrees with
the medium. The mount's own blocks, the SIT among them, are read into a
map of the mount's own and never cached: the mount's state holds what it
decoded; the cache is made once the superblock is known, for the root's
read and every step after it.

A step that fails a check of the medium, or a block read the window
refuses, answers eio and logs one line naming the node and the rule, or
the blocks; the volume goes on.

A volume started with mode read_write mounts read-write when its window's
role is writable and the mount answers read_write, and read-only
otherwise, with a log line naming why. A read-write mount builds
erx_f2fs_core's state and writes the mount checkpoint before it serves
anything ("Read-write mounts: the mount checkpoint"). Its requests read
the state's view, and every change is held in the state until an fsync,
checkpoint/2, unmount/1 or the checkpoint timer runs erx_f2fs_plan's
checkpoint, an unmount checkpoint for a freeze or an unmount and an
ordinary one otherwise: each
phase's blocks written, contiguous ones as one request, all sent at
once, then a flush, and the committed state adopted only once the last
flush is answered
("Checkpoints"). A write's blocks are claimed in the warm data log and
set in their slots in a state of its own, which is adopted only once the
blocks are written, so a checkpoint's first flush covers them (ordering
1); a state the room rule refuses is dropped while the volume cleans or
checkpoints, and the step is tried again, and a write past the space the
volume offers answers enospc having changed nothing. Every block written
replaces the cache's entry at its address, so no read and no plan takes a
block older than the medium's. A write or flush the window refuses ends the
volume with eio: until the last flush, the medium holds the committed
checkpoint whole, and the restart mounts it. A freeze leaves a read-only
volume behind its unmount checkpoint ("Freezing"): it reads the committed
state, answers every mutation erofs, keeps no holds and runs no timer, so
nothing it does writes again; its orphans are listed in that checkpoint,
for the next mount to free.

A read-write volume runs the checkpoint timer of "What is durable when":
a tick every period from its mount, 30 s unless start_link is given
another, on which the volume checkpoints what the epoch holds, if
anything: between two requests, or, when the tick falls due while a
request runs, before that request's next step. So a change no fsync
commits is durable within about one period of being made, whichever
request, release or step made it and however long a request runs,
and a volume with nothing to commit writes nothing.

A read-write volume runs erx_f2fs_clean's steps ("The cleaner"). After
each request, while the cleaner is due, it asks itself for one cleaning
step, which runs after the requests already waiting, so requests run
between steps. A step the room rule refuses waits for rounds of
foreground cleaning, each a cleaning step while the cleaner is due, else
a checkpoint of what the epoch holds, and answers enospc when a round
can make no room or a bound of rounds has passed. A cleaning step's moves
are written before the state holding them is adopted, as a write's are,
and only a state the rule admits for cleaning is; the checkpoint the
cleaner asks for is taken. A step over a victim that fails a check is
logged, and the state passing that section over is adopted, so no later
step takes it again until the section is free or the volume is mounted
again; a block read the window refuses ends the step, which the next
request asks for again.

A read-write volume keeps the holds of "The interface" in its core state:
a walk's or a make's answer holds the node for the grant that called,
the process the call came from, until the grant's forget, and an open's
or a file make's handle holds it until its clunk; both arrive as casts,
after the grant's earlier calls, and a grant's end, seen by a monitor,
releases all it held. An inode that loses its last name stays an orphan
while anything holds it, so its handles go on reading it. After every
request, release and end, each orphan no grant holds is freed by reap
steps, each stored as a change is, so a checkpoint may fall between
them and list the orphan; one whose freeing fails a check stays an
orphan, logged, for the next mount. The mount frees every orphan its
checkpoint lists before the mount checkpoint, and refuses the volume
when one fails ("Orphan cleanup"): eintegrity when its blocks failed a
check, eio when a block read failed. A move of several moves,
{and_then, First, Next}, runs First and, unless it answered an error,
Next; {steps, Change, Next} makes Change while it answers more, each
step stored, then runs Next.

The volume keeps its files' versions ("Nodes and identity"): one value
drawn from the domain's counter at the mount, which every file it has not
changed takes, and a value drawn when a step is adopted for each file
whose data, size or entries erx_f2fs_core answers the step changed, which
the file keeps until its reap; a step that would keep more than
f2fs_versions_max files' values makes its value the one every file takes
and keeps none apart. A request reads them through its reader
(erx_f2fs_request:reader/2). A
counter that can draw no more fails the mount, or refuses the step, eio.
""".
-behaviour(gen_server).

-export([start_link/2, call/2, checkpoint/2, unmount/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-ifdef(TEST).
-export([read_only_from/2, errno/1]).
-endif.

-include("generated/erx_abi.hrl").

-define(BLOCK_SIZE, (1 bsl ?ERX_F2FS_LOG_BLOCK_SIZE)).
%% The window's sector.
-define(SECTOR_SIZE, 512).
-define(SECTORS_PER_BLOCK, (?BLOCK_SIZE div ?SECTOR_SIZE)).
%% The metadata cache's share, 4 MiB of blocks and their forms
%% (docs/design-storage.md, "The metadata cache").
-define(CACHE_SHARE, 4194304).
%% The log a write's blocks are claimed in (docs/design-f2fs.md, "Scope: features and forms").
-define(WARM_DATA, 1).
%% The checkpoint timer's period unless start_link is given one, 30 s in
%% milliseconds (docs/design-f2fs.md, "What is durable when").
-define(TIMER_PERIOD, 30000).

-doc """
The volume over Window, an erx_blk_window, linked to the caller, mounting
with at most Allowance bytes of tables: {ok, Pid}; {error, {refused,
Errno}} when the mount reader, erx_f2fs_mount:mount/3, which reads only the
medium, refuses what it holds: eintegrity for read blocks that fail a check
or a chain to replay, enomem for tables that pass the allowance, eio for a
window shorter than the volume its superblocks describe; or {error, Errno}
for a failure of the volume's start outside that verdict: eintegrity for
orphans whose freeing or a mount checkpoint whose plan fails a check, enospc
for a mount checkpoint that finds no room, eio for a block read, write or
flush that failed, a window whose info fails, a file version counter that is
exhausted or a rule of erXos's own writer that a step broke, and einval for
a window whose requests cannot carry a block. Only {refused, eintegrity}
says that the medium holds no volume erXos can read; a later eintegrity
comes from work over state erXos's own writer may have changed. Mode,
read_only unless given, asks for a read-write mount; period, in
milliseconds, is its checkpoint timer's, 30 s unless given.
""".
-spec start_link(pid(), #{allowance := non_neg_integer(), mode => read_only | read_write,
                          period => pos_integer()}) ->
          {ok, pid()} | {error, {refused, atom()} | atom()}.
start_link(Window, #{allowance := Allowance} = Options) when is_pid(Window) ->
    gen_server:start_link(?MODULE, {Window, Allowance, maps:get(mode, Options, read_only),
                                    maps:get(period, Options, ?TIMER_PERIOD)}, []).

-doc """
Checkpoints Volume, the durability facet's call (docs/design-f2fs.md, "The
interface"): ok once the checkpoint's last flush is answered, or eio, the
volume ending, when a write or flush failed. Without a freeze a read-write
volume writes an ordinary checkpoint of what its epoch changed, if
anything. With one it writes an unmount checkpoint, whether or not the
epoch changed anything, and is frozen from its commit: it answers every
mutation erofs, as a read-only volume does, and writes nothing more
("Freezing"). A read-only or frozen volume answers ok at once.
""".
-spec checkpoint(pid(), #{freeze := boolean()}) -> ok | {error, eio}.
checkpoint(Volume, #{freeze := Freeze}) when is_boolean(Freeze) -> call(Volume, {checkpoint, Freeze}).

-doc """
Unmounts Volume: a read-write volume first writes an unmount checkpoint,
as a freeze does. ok, or eio when that checkpoint failed; the volume ends
either way.
""".
-spec unmount(pid()) -> ok | {error, eio}.
unmount(Volume) -> call(Volume, unmount).

-doc "Request, checkpoint or unmount on Volume, eio once the volume has ended.".
-spec call(pid(), erx_f2fs_request:request() | {checkpoint, boolean()} | unmount) -> term().
call(Volume, Request) ->
    try gen_server:call(Volume, Request, infinity) catch exit:_ -> {error, eio} end.

%%% The mount

-doc false.
-spec init({pid(), non_neg_integer(), read_only | read_write, pos_integer()}) ->
          {ok, map()} | {error, {refused, atom()} | atom()}.
init({Window, Allowance, Mode, Period}) ->
    case erx_blk_window:info(Window) of
        {ok, #{sectors := Sectors, max_sectors := MaxSectors, role := Role}}
          when is_integer(MaxSectors), MaxSectors >= ?SECTORS_PER_BLOCK ->
            %% The window's end ends the volume (handle_info/2).
            _ = monitor(process, Window),
            Effects = #{window => Window, max_blocks => MaxSectors div ?SECTORS_PER_BLOCK,
                        monitors => #{}, stuck => #{}, period => Period},
            Partition = Sectors div ?SECTORS_PER_BLOCK,
            Mount = fun(Blocks) -> erx_f2fs_mount:mount(Partition, Allowance, Blocks) end,
            case rooted(Mount, Effects) of
                {{ok, Volume}, Cached} ->
                    case mount_versions() of
                        {ok, Versions} ->
                            case mounted(Cached#{volume => Volume, versions => Versions},
                                         writable(Mode, Role, Volume)) of
                                {ok, #{core := _} = Writable} -> {ok, ticked(Writable)};
                                Mounted -> Mounted
                            end;
                        {error, eio} ->
                            {error, eio}
                    end;
                {{error, _Failure} = Refused, _Effects} ->
                    %% The mount reader's verdict, the one shape a start
                    %% answers for it (start_link/2).
                    {error, {refused, refused(Refused)}};
                {{unread, _Runs} = Unread, _Effects} ->
                    {error, refused(Unread)}
            end;
        {ok, #{}} ->
            {error, einval};
        Failed ->
            logger:error("f2fs: the window's info failed: ~0p", [Failed]),
            {error, eio}
    end.

%% Whether a mount asked for in Mode, over a window of Role, is read-write;
%% a read-only answer to a read-write ask is logged with its reason.
writable(read_only, _Role, _Volume) ->
    false;
writable(read_write, Role, #{mode := Mode}) ->
    case {erx_blk_table:read_only(Role), Mode} of
        {false, read_write} -> true;
        {true, _} -> read_only_because(window_read_only);
        {false, {read_only, Reasons}} -> read_only_because(Reasons)
    end.

read_only_because(Reason) ->
    logger:notice("f2fs: mounting read-only: ~0p", [Reason]),
    false.

%% The mount over a map of its own blocks, then its root through the
%% metadata cache, made once the mount knows the superblock: the answer and
%% Effects with the cache, or the mount's failure and Effects.
rooted(Mount, Effects) ->
    case mapped(Mount, #{}, Effects) of
        {ok, #{superblock := Super} = Unrooted} ->
            Cache = erx_blk_cache:new(#{kinds => erx_f2fs_core:kinds(Super), share => ?CACHE_SHARE}),
            Cached = Effects#{cache => Cache},
            {stepped(fun(Given) -> erx_f2fs_mount:root(Unrooted, Given) end, Cached), Cached};
        Failed ->
            {Failed, Effects}
    end.

%% A mounted volume's state: a read-write one's core state, read through
%% the cache, committed by the mount checkpoint.
mounted(State, false) ->
    {ok, State};
mounted(#{volume := Volume} = State, true) ->
    case stepped(fun(Given) -> erx_f2fs_core:state(Volume, Given) end, State) of
        {ok, Core} ->
            case reaped(State#{core => Core}) of
                {ok, #{stuck := Stuck, core := Reaped} = Freed} when map_size(Stuck) =:= 0 ->
                    case erx_f2fs_core:unheld_orphans(Reaped) of
                        [] ->
                            commit(Freed, ordinary);
                        Left ->
                            read_only_because({orphans_without_room, Left}),
                            left_read_only(State, Freed)
                    end;
                {ok, #{stuck := Stuck}} ->
                    logger:error("f2fs: the checkpoint's orphans failed their freeing, {orphan, cause} each: ~w",
                                 [maps:to_list(Stuck)]),
                    {error, unfreed(maps:values(Stuck))};
                {ended, _State} ->
                    {error, eio}
            end;
        {error, Failure} ->
            read_only_because(Failure),
            {ok, State};
        Failed ->
            {error, refused(Failed)}
    end.

%% Why the mount refuses a volume whose orphans it could not free, from each
%% one's cause: eio when a block read failed for any, as what that block
%% holds is unknown, or a rule of erXos's own writer broke, which says
%% nothing of it, else eintegrity, their blocks having failed a check.
unfreed(Causes) ->
    case lists:member(eio, Causes) of
        true -> eio;
        false -> eintegrity
    end.

%% The read-only volume of a mount that found no room to free its orphans,
%% from State, the mounted volume, and Freed, the state its reaping and
%% cleaning left: State itself, or, when read_only_from/2 answers freeze,
%% the read-only volume of a freezing checkpoint written from Freed.
left_read_only(State, Freed) ->
    case read_only_from(State, Freed) of
        {ok, _Mounted} = Served -> Served;
        {freeze, Last} -> frozen(ticked(Last))
    end.

%% Which state that read-only volume serves: the mounted one, {ok, State},
%% when the cleaning that tried to make room committed nothing, as the
%% medium then still holds that checkpoint whole; else {freeze, Freed}, a
%% freezing checkpoint of what Freed's last commit and the moves after it
%% hold, since that commit may have freed sections the mounted checkpoint
%% names and those moves written over them.
read_only_from(#{volume := #{checkpoint := Mounted}} = State, #{core := Core} = Freed) ->
    case erx_f2fs_core:view(Core) of
        #{checkpoint := Mounted} -> {ok, State};
        #{} -> {freeze, Freed}
    end.

%% Why a mount failed, its errno (errno/1), logged once.
refused({error, {allowance, _} = Failure}) ->
    logger:error("f2fs: the mount's tables pass its allowance: ~0p", [Failure]),
    errno(Failure);
refused({error, {walk, {chain, Start, Ino}} = Failure}) ->
    logger:error("f2fs: the volume holds a roll-forward chain from block ~b, its first fsynced "
                 "node inode ~b's, which erXos does not replay; mount it once in Linux, which "
                 "replays the chain and writes a checkpoint", [Start, Ino]),
    errno(Failure);
refused({error, {walk, long} = Failure}) ->
    logger:error("f2fs: the volume holds more than ~b matching node blocks after its checkpoint; mount it once "
                 "in Linux, which replays the chain and writes a checkpoint", [erx_f2fs_mount:walk_blocks()]),
    errno(Failure);
refused({unread, _Runs}) ->
    eio;
refused({error, Failure}) ->
    failed("the mount", Failure).

%% The errno of Failure, logged with What, the work that failed, when it
%% is eintegrity or eio; a refusal and a lack of room are a request's
%% ordinary answers.
failed(What, Failure) ->
    case errno(Failure) of
        Errno when Errno =:= eintegrity; Errno =:= eio ->
            logger:error("f2fs: ~s failed (~s): ~0p", [What, Errno, Failure]),
            Errno;
        Errno ->
            Errno
    end.

%% The errno a failure of the mount, the core, the codec or a request
%% answers, the one place the volume decides it. A failure is eintegrity
%% only when it is a check named for blocks read from the medium; whether
%% the recovery option formats is not decided here but by where the
%% failure came from, the mount reader's verdict alone answering
%% {refused, eintegrity} (start_link/2; docs/design-storage.md, "The
%% recovery option"):
%%
%% * eintegrity: a rule the medium's blocks broke, a decoder's (every
%%   {Structure, Rule} of erx_f2fs_codec:failure(), whose rules are its
%%   own) or one of the mount's, the core's or a request's checks;
%% * eio: a rule of erXos's own writer and its callers, which says nothing
%%   certain of the medium (erx_f2fs_core:failure()), and a window shorter
%%   than its volume, a question of the partition table;
%% * enospc: no room; enomem: tables past the allowance;
%% * a refusal's own errno.
%%
%% Every constructor of those types has a clause and no clause matches an
%% unknown structure, so a failure added to a type with no clause here
%% fails erx_f2fs_volume_tests' every_failure_has_an_errno_test, and one
%% that escapes the types ends the volume, which a mount never formats.
-spec errno(erx_f2fs_mount:failure() | erx_f2fs_request:failure()) ->
          eintegrity | eio | enospc | enomem | emlink | enametoolong.
%% The medium's blocks: the decoders' structures. A superblock's or a
%% checkpoint's rule is the codec's or the mount's check of that block.
errno({superblock, _Rule}) -> eintegrity;
errno({checkpoint, _Rule}) -> eintegrity;
errno({Structure, Rule}) when is_atom(Rule),
                              (Structure =:= orphan_block orelse Structure =:= nat_block orelse
                               Structure =:= nat_journal orelse Structure =:= sit_block orelse
                               Structure =:= sit_journal orelse Structure =:= summary_block orelse
                               Structure =:= compact_summary orelse Structure =:= inode orelse
                               Structure =:= direct_node orelse Structure =:= indirect_node orelse
                               Structure =:= dentry_block orelse Structure =:= inline_dentries orelse
                               Structure =:= node_footer) -> eintegrity;
%% The medium's blocks: the mount's checks of the SIT, the root and the walk.
errno({sit, journal_duplicate}) -> eintegrity;
errno({sit, journal_segno}) -> eintegrity;
errno({sit, log_next_block}) -> eintegrity;
errno({sit, log_type}) -> eintegrity;
errno({sit, valid_blocks}) -> eintegrity;
errno({sit, valid_nodes}) -> eintegrity;
errno({root, no_links}) -> eintegrity;
errno({root, no_size}) -> eintegrity;
errno({root, not_directory}) -> eintegrity;
errno({walk, loop}) -> eintegrity;
errno({walk, valid}) -> eintegrity;
errno({walk, long}) -> eintegrity;
errno({walk, {chain, _Start, _Ino}}) -> eintegrity;
%% The medium's blocks: the core's and a request's checks of what they read.
errno({nat, nid}) -> eintegrity;
errno({nat, free}) -> eintegrity;
errno({nat, owner}) -> eintegrity;
errno({nat, block_addr}) -> eintegrity;
errno({nat, journal_nid}) -> eintegrity;
errno({nat, journal_duplicate}) -> eintegrity;
errno({data, block_addr}) -> eintegrity;
errno({data, owner}) -> eintegrity;
errno({file, size}) -> eintegrity;
errno({file, type}) -> eintegrity;
errno({dir, dot}) -> eintegrity;
errno({dir, blocks}) -> eintegrity;
errno({dir, parent}) -> eintegrity;
errno({orphan, links}) -> eintegrity;
errno({node, offset}) -> eintegrity;
%% erXos's own writer and its callers.
errno({nat, epoch_nid}) -> eio;
errno({sit, valid_bit}) -> eio;
errno({sit, summary}) -> eio;
errno({sit, block_addr}) -> eio;
errno({file, inline}) -> eio;
errno({file, unmapped}) -> eio;
errno({dir, entry}) -> eio;
errno({mode, read_only}) -> eio;
%% The window.
errno({partition, short}) -> eio;
%% Room, memory and refusals.
errno({space, no_free_section}) -> enospc;
errno({space, full}) -> enospc;
errno({allowance, {sit, _Bytes}}) -> enomem;
errno({refused, enospc}) -> enospc;
errno({refused, emlink}) -> emlink;
errno({refused, enametoolong}) -> enametoolong.

%%% Requests

-doc false.
handle_call(unmount, _From, #{core := _} = State) ->
    case frozen(State) of
        {ok, Frozen} -> {stop, normal, ok, Frozen};
        {error, _} -> {stop, eio, {error, eio}, State}
    end;
handle_call(unmount, _From, State) ->
    {stop, normal, ok, State};
handle_call({checkpoint, Freeze}, _From, #{core := _} = State) ->
    case checkpointed(Freeze, State) of
        {ok, State1} -> {reply, ok, State1};
        {error, _} -> {stop, eio, {error, eio}, State}
    end;
handle_call({checkpoint, _Freeze}, _From, State) ->
    {reply, ok, State};
handle_call(Request, {Grant, _Tag}, State) ->
    case moved(erx_f2fs_request:start(Request, reader(State)), State) of
        {ended, Reply, State1} ->
            {stop, eio, answered(Reply), State1};
        {Reply, State1} ->
            case reaped(held(placed(Request, Reply), Grant, State1)) of
                {ok, State2} -> {reply, answered(Reply), cleaning(State2)};
                {ended, State2} -> {stop, eio, answered(Reply), State2}
            end
    end.

%% A request's answer as its client takes it: a step that failed a check of
%% the medium, eintegrity within the volume, answers eio, as one whose block
%% read failed does.
answered({error, eintegrity}) -> {error, eio};
answered(Reply) -> Reply.

%% The holds a request's answer places, {Node, walk | open} each: a walk's
%% and a make's node, an open's and a file make's handle.
placed({walk, _Dir, _Name}, {ok, Node, _Qid}) -> [{Node, walk}];
placed({make, _Make}, {ok, Node, _Qid}) -> [{Node, walk}];
placed({make, _Make}, {ok, Node, _Qid, _Handle}) -> [{Node, walk}, {Node, open}];
placed({open, Node, _Flags}, {ok, _Handle}) -> [{Node, open}];
placed(_Request, _Reply) -> [].

%% State with Holds placed for Grant, watched by a monitor; a read-only
%% volume keeps none, as nothing on it loses a name.
held([], _Grant, State) ->
    State;
held(Holds, Grant, #{core := Core, monitors := Monitors} = State) ->
    Held = lists:foldl(fun({Node, Kind}, C) -> erx_f2fs_core:hold(C, Grant, Node, Kind) end, Core, Holds),
    Watched = case Monitors of
                  #{Grant := _} -> Monitors;
                  #{} -> Monitors#{Grant => monitor(process, Grant)}
              end,
    State#{core := Held, monitors := Watched};
held(_Holds, _Grant, State) ->
    State.

%% What a request reads (erx_f2fs_request:reader/2): a read-write volume's
%% view of its state, else the mounted volume, and its files' versions.
reader(#{core := Core, versions := Versions}) ->
    erx_f2fs_request:reader(erx_f2fs_core:view(Core), version_of(Versions));
reader(#{volume := Volume, versions := Versions}) ->
    erx_f2fs_request:reader(Volume, version_of(Versions)).

%%% File versions

%% The volume's file versions (docs/design-files.md, "Identity and
%% version"), {Stamp, Changed}, read and built only by the four functions
%% below: a file the volume has not changed since its mount, or since
%% Changed was last emptied, has version Stamp, drawn from the domain's
%% counter at the mount, before the volume meets any file, or when Changed
%% was emptied; one it changed since has the value drawn when the step that
%% changed it was adopted, kept in Changed by nid until the file is freed.
%% A file that takes a freed file's nid starts at Stamp, as the freed file
%% may have; its qid differs from the freed file's by the i_generation the
%% nid's reuse raises (docs/design-f2fs.md, "Inodes"), so a qid never names
%% two files, whatever their versions.

%% A mount's versions, Stamp drawn and no file changed.
mount_versions() ->
    case drawn() of
        {ok, Stamp} -> {ok, {Stamp, #{}}};
        {error, eio} -> {error, eio}
    end.

%% Each file's version, from its nid.
version_of({Stamp, Changed}) -> fun(Nid) -> maps:get(Nid, Changed, Stamp) end.

%% Versions with one value drawn for Files, the files a step changed; a
%% step that changed none draws nothing. Changed holds at most
%% f2fs_versions_max files: a step that would pass that makes its value
%% the new Stamp and empties Changed, so every file's version changes,
%% which only makes a client read again what it holds, and no value names
%% two states of a file, as each is drawn once.
drawn_for([], Versions) ->
    {ok, Versions};
drawn_for(Files, {Stamp, Changed}) ->
    case drawn() of
        {ok, Version} ->
            Kept = maps:merge(Changed, maps:from_keys(Files, Version)),
            case map_size(Kept) > ?ERX_F2FS_VERSIONS_MAX of
                true -> {ok, {Version, #{}}};
                false -> {ok, {Stamp, Kept}}
            end;
        {error, eio} ->
            {error, eio}
    end.

%% Versions once file Ino is freed.
freed({Stamp, Changed}, Ino) -> {Stamp, maps:remove(Ino, Changed)}.

%% The domain's next file version; an exhausted counter is reported.
drawn() ->
    case erx_fs_version:draw() of
        {ok, _} = Drawn ->
            Drawn;
        {error, eio} ->
            logger:error("f2fs: the domain's file version counter is exhausted"),
            {error, eio}
    end.

%% A grant's forget of a node and clunk of a handle's node release their
%% holds; a stale node holds nothing here, so its release changes nothing.
-doc false.
handle_cast({Release, Grant, Node}, #{core := Core} = State)
  when (Release =:= forget orelse Release =:= clunk), is_pid(Grant) ->
    Kind = case Release of
               forget -> walk;
               clunk -> open
           end,
    after_release(State#{core := erx_f2fs_core:release(Core, Grant, Node, Kind)});
handle_cast(_Request, State) ->
    {noreply, State}.

%% The window's end ends the volume with eio, as a failed write does, so
%% no request is answered over a medium it can no longer reach, an fsync
%% with nothing to commit included. A grant's end releases its holds, a read-write volume's tick
%% checkpoints what the epoch holds, and a cleaning step asked for runs
%% while the cleaner is still due; the window's late answers and stray
%% messages, a tick's among them, are dropped.
-doc false.
handle_info({timeout, Tick, checkpoint}, #{tick := Tick} = State) ->
    case tick_taken(State) of
        {ok, Committed} -> {noreply, Committed};
        {error, _} -> {stop, eio, State}
    end;
handle_info(clean, #{core := _} = State) ->
    case due_step(State) of
        false -> {noreply, State};
        {ended, State1} -> {stop, eio, State1};
        {_Cleaned, State1} -> {noreply, State1}
    end;
handle_info({'DOWN', _Monitor, process, Window, Why}, #{window := Window} = State) ->
    logger:error("f2fs: the window ended (~0p); the volume ends", [Why]),
    {stop, eio, State};
handle_info({'DOWN', Monitor, process, Grant, _Why}, #{core := Core, monitors := Monitors} = State)
  when map_get(Grant, Monitors) =:= Monitor ->
    after_release(State#{core := erx_f2fs_core:release_grant(Core, Grant),
                         monitors := maps:remove(Grant, Monitors)});
handle_info(_Message, State) ->
    {noreply, State}.

after_release(State) ->
    case reaped(State) of
        {ok, State1} -> {noreply, State1};
        {ended, State1} -> {stop, eio, State1}
    end.

%% State, with one cleaning step asked for, to run after the requests
%% already waiting, when the cleaner is due.
cleaning(#{core := Core} = State) ->
    case erx_f2fs_clean:due(Core) of
        true -> self() ! clean;
        false -> ok
    end,
    State;
cleaning(State) ->
    State.

%% State with its next checkpoint tick due one period from now, the one
%% tick it answers. A tick over a clean epoch writes nothing, as
%% committed/1 checkpoints only a changed one.
ticked(#{period := Period} = State) ->
    State#{tick => erlang:start_timer(Period, self(), checkpoint)}.

%% What a tick that fell due calls for: a checkpoint, when the epoch changed
%% anything, and the next tick.
tick_taken(State) -> committed(ticked(State)).

%% Every orphan no grant holds freed by reap steps: {ok, State}, or {ended,
%% State} when a checkpoint between the steps failed. An orphan whose
%% freeing failed a check, eintegrity, or a read or a writer's rule, eio
%% (errno/1), joins the stuck
%% ones with its cause, logged,
%% which no request tries again; one the room rule refuses, enospc, stays
%% unheld and is tried again after the next request.
reaped(#{core := Core} = State) ->
    lists:foldl(fun(Ino, {ok, #{stuck := Stuck} = S}) ->
                        case moved({steps, {reap, Ino}, {reply, ok}}, S) of
                            {ok, #{versions := Versions} = S1} ->
                                {ok, S1#{versions := freed(Versions, Ino)}};
                            {{error, Failed}, S1} when Failed =:= eio; Failed =:= eintegrity ->
                                logger:error("f2fs: orphan ~b stays one: its freeing failed (~0p)", [Ino, Failed]),
                                {ok, S1#{stuck := Stuck#{Ino => Failed}}};
                            {{error, _Refused}, S1} ->
                                {ok, S1};
                            {ended, _Reply, S1} ->
                                {ended, S1}
                        end;
                   (_Ino, Ended) ->
                        Ended
                end, {ok, State}, erx_f2fs_core:unheld_orphans(Core) -- maps:keys(maps:get(stuck, State)));
reaped(State) ->
    {ok, State}.

%% A request's moves to its answer, each step run through the need loop
%% and the cache trimmed after it.
moved({reply, Reply}, State) ->
    {Reply, State};
moved({failed, Nid, Failure}, State) ->
    {{error, failed(io_lib:format("a request on node ~b", [Nid]), Failure)}, State};
moved(checkpoint, State) ->
    case committed(State) of
        {ok, Committed} -> {ok, Committed};
        {error, _} -> {ended, {error, eio}, State}
    end;
moved({write, _Ino, _Placed, _Size, _Reply} = Write, State) ->
    stored(fun(S) -> tried(Write, S) end, State);
moved({change, Change, Answer}, State) ->
    case stored(fun(S) -> applied(Change, S) end, State) of
        {{error, _}, _State1} = Refused -> Refused;
        {ended, _Reply, _State1} = Ended -> Ended;
        {Made, State1} -> moved(Answer(Made), State1)
    end;
moved({and_then, First, Next}, State) ->
    case moved(First, State) of
        {{error, _}, _State1} = Refused -> Refused;
        {ended, _Reply, _State1} = Ended -> Ended;
        {_Done, State1} -> moved(Next, State1)
    end;
moved({steps, Change, Next} = Steps, State) ->
    case stored(fun(S) -> applied(Change, S) end, State) of
        {more, State1} -> moved(Steps, State1);
        {done, State1} -> moved(Next, State1);
        Other -> Other
    end;
moved({then, Step}, State) ->
    Reader = reader(State),
    case stepped(fun(Given) -> Step(Reader, Given) end, State) of
        {unread, _Runs} -> {{error, eio}, State};
        Move -> moved(Move, State)
    end.

%% A checkpoint when the epoch changed anything, else nothing to write.
committed(#{core := Core} = State) ->
    case erx_f2fs_core:changed(Core) of
        false -> {ok, State};
        true -> commit(State, ordinary)
    end.

%% The durability facet's checkpoint: with a freeze the freezing one,
%% without one an ordinary checkpoint if the epoch changed anything.
checkpointed(true, State) -> frozen(State);
checkpointed(false, State) -> committed(State).

%% The freezing checkpoint of State (docs/design-f2fs.md, "Freezing"), which
%% an unmount writes too: an
%% unmount checkpoint of whatever its epoch holds, and from its commit a
%% read-only volume, reading the committed state through
%% erx_f2fs_core:frozen_view/1, with no tick and no holds, since no file
%% on it loses a name and no write follows.
frozen(#{core := _} = State) ->
    case commit(State, unmount) of
        {ok, #{core := Core, tick := Tick, monitors := Monitors} = Committed} ->
            _ = erlang:cancel_timer(Tick),
            _ = [demonitor(Monitor, [flush]) || Monitor <- maps:values(Monitors)],
            {ok, (maps:without([core, tick], Committed))#{volume := erx_f2fs_core:frozen_view(Core),
                                                         monitors := #{}}};
        {error, _} = Failed ->
            Failed
    end.

%% A write or a change tried on the state by Attempt: a write's blocks
%% claimed in the warm data log and set in their slots, a change made. The
%% state that leaves is adopted once the write's blocks are written, if it
%% is a step the room rule admits (erx_f2fs_core:room/2); else it is
%% tried again after each round of foreground cleaning (made_room/3). A
%% step past the space the volume offers answers enospc at once, as
%% cleaning frees none of it. Nothing is written or adopted before the
%% step is admitted.
%%
%% Every step starts at stored/2, which first takes the checkpoint of a tick
%% that fell due while the request ran: a step's start is a boundary a
%% checkpoint may fall on, as a round of cleaning's does, so however many steps a
%% request takes, no tick waits for its answer. The tick's message, left in
%% the mailbox, is a stray once the state names the next tick. A state with
%% no tick, a read-only volume's or a mount's before its checkpoint, has
%% none due. Only made_room/3's tries after a round enter attempted/3
%% directly.
stored(Attempt, #{tick := Tick} = State) ->
    case erlang:read_timer(Tick) of
        false ->
            case tick_taken(State) of
                {ok, Committed} -> attempted(Attempt, Committed, rounds(Committed));
                {error, _} -> {ended, {error, eio}, State}
            end;
        _Left ->
            attempted(Attempt, State, rounds(State))
    end;
stored(Attempt, State) ->
    attempted(Attempt, State, rounds(State)).

%% The rounds of foreground cleaning a step waits for at most: twice the
%% main area's segments, a move of each segment and a checkpoint after
%% it, so a step on a volume too fragmented for cleaning to gain on
%% answers enospc having cleaned the volume about once
%% (docs/design-f2fs.md, "Why a victim exists").
rounds(#{core := Core}) ->
    #{superblock := #{segment_count_main := Segments}} = erx_f2fs_core:view(Core),
    2 * Segments.

attempted(Attempt, State, Rounds) ->
    case Attempt(State) of
        {ok, Core, Writes, Files, Reply, State1} ->
            case erx_f2fs_core:room(Core, step) of
                true -> adopted(Core, Writes, Files, Reply, State1);
                false -> made_room(Attempt, State1, Rounds)
            end;
        {no_room, State1} ->
            made_room(Attempt, State1, Rounds);
        Refused ->
            Refused
    end.

%% The step the rule refused tried again after each round of foreground
%% cleaning that made room, at most Rounds rounds; enospc when a round can
%% make none or the rounds have passed, eio when a round's block read the
%% window refused.
made_room(_Attempt, State, 0) ->
    {{error, enospc}, State};
made_room(Attempt, State, Rounds) ->
    case room_round(State) of
        {made, State1} -> attempted(Attempt, State1, Rounds - 1);
        {stuck, State1} -> {{error, enospc}, State1};
        {unread, State1} -> {{error, eio}, State1};
        {ended, State1} -> {ended, {error, eio}, State1}
    end.

%% One round of foreground cleaning: a cleaning step while the cleaner is
%% due; else, or when the step can make no room, a checkpoint of what the
%% epoch holds, which frees the sections cleaning emptied and empties the
%% charge; stuck when there is nothing to commit either, unread when a
%% block read the window refused. A victim passed over makes no room, so
%% the round goes on with the next; each pass adds a section to the
%% passed ones, so a round passes over at most every section once.
room_round(State) ->
    case due_step(State) of
        {cleaned, State1} -> {made, State1};
        {passed, State1} -> room_round(State1);
        {ended, _State1} = Ended -> Ended;
        {unread, _State1} = Unread -> Unread;
        false -> committed_round(State);
        {stuck, State1} -> committed_round(State1)
    end.

committed_round(#{core := Core} = State) ->
    case erx_f2fs_core:changed(Core) andalso commit(State, ordinary) of
        false -> {stuck, State};
        {ok, Committed} -> {made, Committed};
        {error, _} -> {ended, State}
    end.

%% One cleaning step over State while the cleaner is due, else false: the
%% one way to a cleaning step, in the background and in a round alike.
due_step(#{core := Core} = State) ->
    erx_f2fs_clean:due(Core) andalso cleaned(State).

%% One cleaning step over State (docs/design-f2fs.md, "The cleaner"):
%% {cleaned, State1} when it moved blocks, written before the state that
%% holds them is adopted, or took the checkpoint the cleaner asked for;
%% {passed, State1} when it passed over a victim that failed a check,
%% logged; {stuck, State1} when it can make no room, with no victim, no
%% free section for its moves or a state the rule does not admit for
%% cleaning; {unread, State1} when the window refused a block read;
%% {ended, State1} when a write or a flush failed.
cleaned(#{core := Core} = State) ->
    case stepped(fun(Given) -> erx_f2fs_clean:step(Core, Given) end, State) of
        {ok, {moved, Writes, Next}} ->
            case erx_f2fs_core:room(Next, cleaning) andalso written(Writes, kinds(Next, data), State) of
                false -> {stuck, State};
                {ok, Written} -> {cleaned, Written#{core := Next}};
                {error, eio} -> {ended, State}
            end;
        {ok, checkpoint} ->
            case commit(State, ordinary) of
                {ok, Committed} -> {cleaned, Committed};
                {error, _} -> {ended, State}
            end;
        {ok, _NoMove} ->
            {stuck, State};
        {error, Failure, Passed} ->
            logger:error("f2fs: the cleaner passes over section ~w, which failed a check: ~0p",
                         [gb_sets:to_list(gb_sets:subtract(erx_f2fs_core:passed(Passed), erx_f2fs_core:passed(Core))),
                          Failure]),
            {passed, State#{core := Passed}};
        {unread, _Runs} ->
            {unread, State}
    end.

%% The core's state after the write, and the blocks to write, {Address,
%% Bytes} each; no_room when no free section takes the blocks.
tried({write, Ino, Placed, Size, Reply}, #{core := Core} = State) ->
    {Blocks, Bytes} = lists:unzip(Placed),
    case erx_f2fs_core:allocate(Core, ?WARM_DATA, length(Placed)) of
        {ok, Addresses, Claimed} ->
            Time = erlang:system_time(nanosecond),
            Set = fun(Pooled, Given) ->
                          erx_f2fs_core:write(Pooled, Ino, lists:zip(Blocks, Addresses), Size, Time, Given)
                  end,
            case pooled(Set, Claimed, State) of
                {ok, {Files, Written}} -> {ok, Written, lists:zip(Addresses, Bytes), Files, Reply, State};
                {unread, _Runs} -> {{error, eio}, State};
                {error, Failure} -> {{error, failed("setting a write's slots", Failure)}, State}
            end;
        {error, enospc} ->
            {no_room, State}
    end.

%% A change made on the core's state: the state it leaves, the files it
%% changed and its answer, with no block to write; a failure answers its
%% errno (errno/1) and a failed read eio.
applied(Change, #{core := Core} = State) ->
    Time = erlang:system_time(nanosecond),
    case pooled(fun(Pooled, Given) -> erx_f2fs_core:change(Pooled, Change, Time, Given) end, Core, State) of
        {ok, {Made, Files, Changed}} -> {ok, Changed, [], Files, Made, State};
        {unread, _Runs} -> {{error, eio}, State};
        {error, Failure} -> {{error, failed("a change", Failure)}, State}
    end.

%% A step's state adopted: a version drawn for Files, the files it changed,
%% then its blocks written. A counter that can draw no version refuses the
%% step eio before anything is written.
adopted(Core, Writes, Files, Reply, #{versions := Versions} = State) ->
    case drawn_for(Files, Versions) of
        {ok, Drawn} -> written_and_adopted(Core, Writes, Reply, State#{versions := Drawn});
        {error, eio} -> {{error, eio}, State}
    end.

%% A step's blocks written, then its state adopted and its answer given.
written_and_adopted(Core, Writes, Reply, State) ->
    case written(Writes, kinds(Core, data), State) of
        {ok, State1} -> {Reply, State1#{core := Core}};
        {error, eio} ->
            {ended, {error, eio}, State}
    end.

%%% Checkpoints and writes

%% The checkpoint of Kind of State's core (erx_f2fs_plan:kind()): the plan,
%% each phase written and then flushed, and the committed state adopted
%% after the last flush: {ok, State}, or {error, Reason}, eio for a block
%% read, write or flush that failed, else the errno of the plan's failure
%% (errno/1).
commit(#{core := Core} = State, Kind) ->
    case stepped(fun(Given) -> planned(Core, Kind, Given) end, State) of
        {ok, Plan, Committed} ->
            Kinds = kinds(Committed, dentry),
            case lists:foldl(fun(Phase, {ok, S}) -> flushed(written(Phase, Kinds, S));
                                (_Phase, Failed) -> Failed
                             end, {ok, State}, Plan) of
                {ok, State2} -> {ok, State2#{core := Committed}};
                Failed -> Failed
            end;
        {unread, _Runs} ->
            {error, eio};
        {error, Failure} ->
            {error, failed("a checkpoint's plan", Failure)}
    end.

-ifdef(TEST).
%% The checkpoint plan of Core, which a host test may replace by a fun of
%% three arguments in persistent term {erx_f2fs_volume, plan}, to answer a
%% failure no medium leads the plan to, such as a rule of its own writer.
planned(Core, Kind, Blocks) ->
    (persistent_term:get({?MODULE, plan}, fun erx_f2fs_plan:checkpoint/3))(Core, Kind, Blocks).
-else.
planned(Core, Kind, Blocks) -> erx_f2fs_plan:checkpoint(Core, Kind, Blocks).
-endif.

%% Writes, {Address, Block} each, sent to the window, each run of
%% contiguous blocks as requests of at most max_blocks, all before the
%% first answer is taken. Each block of a run the window answered ok
%% replaces the cache's entry there as the kind Kinds gives its address,
%% each block of a refused run leaves no entry, and the cache trims after
%% each run it admits, so a checkpoint's blocks never pass its share at once.
written(Writes, Kinds, #{window := Window, max_blocks := MaxBlocks, cache := Cache} = State) ->
    Requests = [{First, Count, Bytes, gen_server:send_request(Window, {write, First * ?SECTORS_PER_BLOCK, Bytes})}
                || {First, Count, Bytes} <- write_runs(lists:keysort(1, Writes), MaxBlocks)],
    Answers = [{First, Count, Bytes, gen_server:receive_response(Id, infinity)}
               || {First, Count, Bytes, Id} <- Requests],
    lists:foreach(fun({First, _Count, Bytes, {reply, ok}}) ->
                          [erx_blk_cache:written(Cache, Address, Kinds(Address), Block)
                           || {Address, Block} <- split(First, Bytes)],
                          erx_blk_cache:trim(Cache);
                     ({First, Count, _Bytes, _Refused}) ->
                          erx_blk_cache:discarded(Cache, First, Count)
                  end, Answers),
    case [{First, Count} || {First, Count, _Bytes, Answer} <- Answers, Answer =/= {reply, ok}] of
        [] ->
            {ok, State};
        Failed ->
            logger:error("f2fs: writing blocks failed, {first, count} each: ~0p", [Failed]),
            {error, eio}
    end.

%% A flush after written blocks; a medium that cannot flush keeps no
%% order, as docs/design-storage.md records.
flushed({ok, #{window := Window} = State}) ->
    case gen_server:call(Window, flush, infinity) of
        ok -> {ok, State};
        {error, enotsup} -> {ok, State};
        Failed ->
            logger:error("f2fs: a flush failed: ~0p", [Failed]),
            {error, eio}
    end;
flushed(Failed) ->
    Failed.

%% Sorted writes as runs {First, Count, Bytes} of contiguous blocks, each
%% at most Max long.
write_runs([], _Max) -> [];
write_runs([{First, Block} | Rest], Max) -> write_runs(First, 1, [Block], Rest, Max).

write_runs(First, Count, Run, [{Next, Block} | Rest], Max) when Next =:= First + Count, Count < Max ->
    write_runs(First, Count + 1, [Block | Run], Rest, Max);
write_runs(First, Count, Run, Rest, Max) ->
    [{First, Count, iolist_to_binary(lists:reverse(Run))} | write_runs(Rest, Max)].

%% The mount's Step run over Blocks, a map of its own, until it answers,
%% each need's blocks read and added. A read the window refuses ends the
%% loop with {unread, Runs}, a tag no step answers.
mapped(Step, Blocks, Effects) ->
    case Step(Blocks) of
        {need, Addresses} ->
            case read_blocks(lists:usort(Addresses), Effects) of
                {ok, Got} -> mapped(Step, maps:merge(Blocks, maps:from_list(Got)), Effects);
                {unread, _Runs} = Failed -> Failed
            end;
        Answer ->
            Answer
    end.

%% Step run against the cache until it answers, each need's blocks read and
%% admitted as the kind it names, then the cache trimmed: its answer, or
%% {unread, Runs} when the window refused a read. Every block a need names
%% is one the cache holds no bytes of, since the step found none there.
stepped(Step, #{cache := Cache} = Effects) ->
    Answer = cached(Step, Cache, Effects),
    erx_blk_cache:trim(Cache),
    Answer.

%% Step of Core run as stepped/2 runs it. A step short of free nids, which
%% answers {nids, N}, has the scan fill Core's pool first, one run of the
%% NAT a step, until the pool holds N or the scan refuses at the NAT's end,
%% and runs again on the scanned core (docs/design-f2fs.md, "The volume
%% state"). Each run of the step asks one more nid than the one before, and
%% a step makes a bounded number of nodes, so it runs a bounded number of
%% times.
pooled(Step, Core, Effects) ->
    case stepped(fun(Given) -> Step(Core, Given) end, Effects) of
        {nids, Count} ->
            case scanned(Core, Count, Effects) of
                {ok, Scanned} -> pooled(Step, Scanned, Effects);
                Failed -> Failed
            end;
        Answer ->
            Answer
    end.

scanned(Core, Count, Effects) ->
    case erx_f2fs_core:free_nids(Core) >= Count of
        true ->
            {ok, Core};
        false ->
            case stepped(fun(Given) -> erx_f2fs_core:scan(Core, Given) end, Effects) of
                {ok, Scanned} -> scanned(Scanned, Count, Effects);
                Failed -> Failed
            end
    end.

cached(Step, Cache, Effects) ->
    case Step(Cache) of
        {need, Needs} ->
            case read_blocks(lists:usort([Address || {Address, _Kind} <- Needs]), Effects) of
                {ok, Got} ->
                    Read = maps:from_list(Got),
                    lists:foreach(fun({Address, _Kind} = Need) ->
                                          erx_blk_cache:admit(Cache, Need, maps:get(Address, Read))
                                  end, Needs),
                    cached(Step, Cache, Effects);
                {unread, _Runs} = Failed ->
                    Failed
            end;
        Answer ->
            Answer
    end.

%% The kind each block a plan of Core writes enters the cache as, a data
%% segment's Data.
kinds(Core, Data) -> fun(Address) -> erx_f2fs_core:written_kind(Core, Address, Data) end.

%% The blocks at Addresses, sorted, read through the window: each run of
%% contiguous blocks as requests of at most MaxBlocks, all sent before the
%% first answer is taken.
read_blocks(Addresses, #{window := Window, max_blocks := MaxBlocks}) ->
    Requests = [{First, Count, gen_server:send_request(Window, {read, First * ?SECTORS_PER_BLOCK,
                                                                Count * ?SECTORS_PER_BLOCK})}
                || {First, Count} <- runs(Addresses, MaxBlocks)],
    Answers = [{First, Count, gen_server:receive_response(Id, infinity)}
               || {First, Count, Id} <- Requests],
    case [{First, Count} || {First, Count, Answer} <- Answers, not full_read(Answer, Count)] of
        [] ->
            {ok, lists:append([split(First, Bytes) || {First, _Count, {reply, {ok, Bytes}}} <- Answers])};
        Failed ->
            logger:error("f2fs: reading blocks failed, {first, count} each: ~0p", [Failed]),
            {unread, Failed}
    end.

full_read({reply, {ok, Bytes}}, Count) -> byte_size(Bytes) =:= Count * ?BLOCK_SIZE;
full_read(_Answer, _Count) -> false.

split(_Address, <<>>) -> [];
split(Address, <<Block:?BLOCK_SIZE/binary, Rest/binary>>) -> [{Address, Block} | split(Address + 1, Rest)].

%% Sorted addresses as runs {First, Count} of contiguous blocks, each at
%% most Max long.
runs([], _Max) -> [];
runs([First | Rest], Max) -> runs(First, 1, Rest, Max).

runs(First, Count, [Next | Rest], Max) when Next =:= First + Count, Count < Max ->
    runs(First, Count + 1, Rest, Max);
runs(First, Count, Rest, Max) ->
    [{First, Count} | runs(Rest, Max)].
