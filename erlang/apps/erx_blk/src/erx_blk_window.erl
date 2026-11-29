%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

%% A window of the block service (docs/design-storage.md, "Partitions are windows", PW1):
%% one partition's sectors, numbered from 0, and nothing of the medium beyond them. A
%% file system holds a window's pid and nothing of the device; the window checks every
%% request against its sectors with erx_blk_table:place/3, a write with place_write/3,
%% and hands only what passes to the device process, erx_blk, at the medium's sector.
%% erx_blk_service starts one per partition the table admits, linked to itself; a USB
%% medium's transport, erx_blk_usb, starts one of role drive over the whole medium,
%% linked to itself and bound to it from the start (start_link/3), so its requests reach
%% that transport alone.
%%
%% A request answers {ok, Bytes} for a read and ok for a write or a flush, or {error,
%% Reason}: einval for a request that names no whole sectors or more than one device
%% request carries (max_sectors of erx_blk:info/1), erange for one that leaves the window,
%% erofs for a write to a read-only window or passed on from the write path, and eio for
%% anything else the device process answered or a device process that did not answer. A
%% flush is the whole medium's (erx_blk:flush/1), and enotsup on a medium that cannot
%% flush. A window answers one request at a time, in order. Its info names its role, its
%% length in sectors and max_sectors, the most sectors one request carries, which its
%% starter takes from the device's info (erx_blk:info/1): the block service, or the
%% transport a window is bound to.
%%
%% A window is bound to one device process's life, and to one medium of it: every request
%% it hands the device carries the medium reference it was started with (erx_blk:medium()),
%% so once the device process has ended that medium (erx_blk:renew/1) the device answers
%% the window's requests {device, gone}, its client eio, and none reaches the next medium
%% (docs/design-drives.md, "A drive and its medium"). A window started without one
%% carries current, the medium the device holds when each request arrives: a partition's
%% window, on a device whose medium never ends, and a USB medium's, whose transport serves
%% that one medium. One started by start_link/4 or start_link/3 is bound
%% from its start to the transport it names. One started by start_link/2 is bound by its
%% first request that reaches the device to the process erx_blk names then
%% (erx_blk:device/0); it calls that
%% process by pid from then on and monitors it. Once that process has ended, every request
%% that would reach the device answers eio, even when a new device process runs: whatever
%% restarted the driver (storage_ctl, /dev's ctl, the supervisor) reset the device, and
%% nothing promises the reset kept what its write cache held, so a later flush could not
%% vouch for the writes this window answered ok. The file system over the window breaks
%% on its next request, and its restart mounts it afresh on a window opened after the
%% restart, which binds to the new process. A request made while no device process runs
%% answers eio and binds nothing.
%%
%% Every write goes through erx_blk:write/3 to the driver's one write path, erx_blk_write,
%% which is where the trial rule (U4) applies to it. A window adds one rule of its own: a
%% window of a role abi/manifest.txt does not mark writable (erx_blk_table:read_only/1), the
%% system window or one of role {image, Name} on an EROFS image (erx_blk_image) among them,
%% is read-only and sends no write to the device.
%%
%% A window the partition process starts (start_on_partition/2) is that process's: its
%% info's fresh is whether its partition is fresh, its first boot's flag set and its block
%% 0 the stamp (docs/design-storage.md, "The first boot"), asked of that process at each info, so
%% the window keeps no copy of it, and clear_fresh/1 asks that process to clear the flag,
%% answering ok only once the cleared sector has been flushed and read back. Every other
%% window's fresh is false and its clear_fresh/1 is einval.
%%
%% A window keeps one fact for the breaks of its device (docs/design-recovery.md, "Promises
%% across a break"): whether it holds a write answered ok that no flush answered ok since
%% has covered. Whatever answers its requests tells it of a reset after which the device
%% may have lost such writes (break/1), as the USB mass-storage function does of each class
%% reset; at a break a clean window carries on, and an unclean one ends with
%% {shutdown, break}, which every holder sees as a removal, its request in progress, if
%% any, answered eio.

-module(erx_blk_window).
-behaviour(gen_server).

-export([start_link/2, start_link/3, start_link/4, start_on_partition/2, read/3, write/3, flush/1, info/1,
         clear_fresh/1, break/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-include("generated/erx_abi.hrl").

%% Longer than erx_blk's own call timeout, so the window answers a device that did not.
-define(CALL_TIMEOUT, (?ERX_BLK_CALL_TIMEOUT_MS + 5000)).
%% A clear is a write, a flush and a read, each bounded by erx_blk's own call timeout: the
%% partition process answers within CLEAR_TIMEOUT, and the window within a margin more.
-define(CLEAR_TIMEOUT, (3 * ?ERX_BLK_CALL_TIMEOUT_MS + 5000)).

%% The window's sectors, and the device process it is bound to: unbound until a request
%% first reaches the device, {bound, Pid, Monitor} after, and ended once Pid has ended, for
%% good. Calling by pid alone already fails once Pid has ended; the monitor makes the end
%% final, so a later process that reused the pid is never reached. max_sectors is the
%% most sectors one request to the device carries, which info answers. partition is the
%% partition process that started the window, which holds its fresh flag, or none.
%% medium is the medium reference every request to the device carries.
%% unflushed is whether the window holds a write answered ok that no flush answered ok
%% since has covered.
-record(state, {window :: erx_blk_table:window(),
                max_sectors :: pos_integer(),
                device = unbound :: unbound | {bound, pid(), reference()} | ended,
                medium = current :: erx_blk:medium(),
                partition = none :: none | pid(),
                unflushed = false :: boolean()}).

-spec start_link(erx_blk_table:window(), pos_integer()) -> {ok, pid()}.
start_link(Window, MaxSectors) ->
    gen_server:start_link(?MODULE, {Window, MaxSectors}, []).

%% A window bound from its start to the transport Device, a process that answers erx_blk's
%% calls by pid, as a USB medium's transport does (erx_blk_usb), whose requests carry at
%% most MaxSectors sectors: it reaches no process registered as erx_blk, and answers eio
%% once Device has ended.
-spec start_link(erx_blk_table:window(), pid(), pos_integer()) -> {ok, pid()}.
start_link(Window, Device, MaxSectors) ->
    start_link(Window, Device, current, MaxSectors).

%% start_link/3 of the medium Medium of Device: a request of it that Device no longer
%% holds is the client's eio.
-spec start_link(erx_blk_table:window(), pid(), erx_blk:medium(), pos_integer()) -> {ok, pid()}.
start_link(Window, Device, Medium, MaxSectors) ->
    gen_server:start_link(?MODULE, {bound, Window, Device, Medium, MaxSectors}, []).

%% A window of the partition process, the caller, which answers its fresh flag and its
%% clear; otherwise as start_link/2.
-spec start_on_partition(erx_blk_table:window(), pos_integer()) -> {ok, pid()}.
start_on_partition(Window, MaxSectors) ->
    gen_server:start_link(?MODULE, {partition, self(), Window, MaxSectors}, []).

%% Count sectors from Sector of the window.
-spec read(pid(), non_neg_integer(), pos_integer()) -> {ok, binary()} | {error, einval | erange | erofs | eio}.
read(Window, Sector, Count) -> call(Window, {read, Sector, Count}).

%% Bytes, whole sectors, from Sector of the window.
-spec write(pid(), non_neg_integer(), binary()) -> ok | {error, einval | erange | erofs | eio}.
write(Window, Sector, Bytes) -> call(Window, {write, Sector, Bytes}).

%% ok once every write the window answered before it is durable on the medium.
-spec flush(pid()) -> ok | {error, enotsup | eio}.
flush(Window) -> call(Window, flush).

%% The window's role, its length in sectors, the most sectors one request carries and its
%% partition's fresh flag; where it lies on the medium is not the client's to know.
-spec info(pid()) -> {ok, #{role := erx_blk_table:role(), sectors := pos_integer(), max_sectors := pos_integer(),
                            fresh := boolean()}}
                     | {error, eio}.
info(Window) -> call(Window, info).

%% ok once the partition's fresh flag is cleared on the medium, flushed and read back;
%% einval on a window whose partition has no flag, erofs where the write path refuses the
%% write, eio for anything else, and the flag kept on any error.
-spec clear_fresh(pid()) -> ok | {error, einval | erofs | eio}.
clear_fresh(Window) ->
    try gen_server:call(Window, clear_fresh, ?CLEAR_TIMEOUT + 5000) catch exit:_ -> {error, eio} end.

%% The device process that answers Window's requests took a break (docs/design-recovery.md,
%% "Promises across a break"): a reset after which the device may have lost writes it
%% answered. Sent by the process that sends Window its answers, before any answer the
%% break precedes.
-spec break(pid()) -> ok.
break(Window) ->
    Window ! {?MODULE, break},
    ok.

%% A window that is gone or did not answer is the client's eio.
call(Window, Request) ->
    try gen_server:call(Window, Request, ?CALL_TIMEOUT) catch exit:_ -> {error, eio} end.

init({bound, Window, Device, Medium, MaxSectors}) ->
    {ok, #state{window = Window, max_sectors = MaxSectors, device = {bound, Device, monitor(process, Device)},
                medium = Medium}};
init({partition, Partition, Window, MaxSectors}) ->
    {ok, #state{window = Window, max_sectors = MaxSectors, partition = Partition}};
init({Window, MaxSectors}) ->
    {ok, #state{window = Window, max_sectors = MaxSectors}}.

handle_call({read, Sector, Count}, _From, State = #state{window = Window, medium = Medium}) ->
    case erx_blk_table:place(Window, Sector, Count) of
        {ok, First} ->
            on_bound_device(read, fun(Device) -> erx_blk:read(Device, Medium, First, Count) end, fun answer/1,
                            State);
        Refused -> {reply, Refused, State}
    end;
%% A read-only window's write (erx_blk_table:read_only/1) is the client's erofs, and
%% reaches no device.
handle_call({write, Sector, Bytes}, _From,
            State = #state{window = Window = {Role, _Start, _Sectors}, medium = Medium}) ->
    Placed = case {erx_blk_table:read_only(Role), sectors(Bytes)} of
                 {true, _} -> {error, erofs};
                 {false, {ok, Count}} -> erx_blk_table:place_write(Window, Sector, Count);
                 {false, NotSectors} -> NotSectors
             end,
    case Placed of
        {ok, First} ->
            on_bound_device(write, fun(Device) -> erx_blk:write(Device, Medium, First, Bytes) end, fun answer/1,
                            State);
        Refused -> {reply, Refused, State}
    end;
%% A flush covers the whole medium, so it covers the window's sectors too.
handle_call(flush, _From, State = #state{medium = Medium}) ->
    on_bound_device(flush, fun(Device) -> erx_blk:flush(Device, Medium) end, fun flush_answer/1, State);
handle_call(info, _From, State = #state{window = {Role, _Start, Sectors}, max_sectors = Max}) ->
    case partition(State, fresh, false) of
        Fresh when is_boolean(Fresh) ->
            {reply, {ok, #{role => Role, sectors => Sectors, max_sectors => Max, fresh => Fresh}}, State};
        _Failed ->
            {reply, {error, eio}, State}
    end;
%% The partition process knows the window by its pid, so the request names no role.
handle_call(clear_fresh, _From, State) ->
    {reply, partition(State, clear_fresh, {error, einval}), State};
handle_call(_Other, _From, State) ->
    {reply, {error, einval}, State}.

handle_cast(_Other, State) ->
    {noreply, State}.

%% A break while the window waits on nothing: a clean window carries on, one holding a
%% write no flush has covered ends, as a removal ends it.
handle_info({?MODULE, break}, State = #state{unflushed = true}) ->
    {stop, {shutdown, break}, State};
handle_info({?MODULE, break}, State) ->
    {noreply, State};
%% The device process the window is bound to has ended: the window answers eio from now on.
handle_info({'DOWN', Monitor, process, Device, _Reason},
            State = #state{device = {bound, Device, Monitor}}) ->
    {noreply, State#state{device = ended}};
%% A stray message is dropped unlogged, so no sender fills the log with terms it chose.
handle_info(_Other, State) ->
    {noreply, State}.

%% The partition process's answer to Request, None for a window no partition process
%% started, and eio when that process did not answer.
partition(#state{partition = none}, _Request, None) ->
    None;
partition(#state{partition = Partition}, Request, _None) ->
    try gen_server:call(Partition, Request, ?CLEAR_TIMEOUT) catch exit:_ -> {error, eio} end.

%% The sectors a write's bytes fill: einval when they are not one or more whole sectors.
sectors(Bytes) when is_binary(Bytes), byte_size(Bytes) > 0, byte_size(Bytes) rem ?ERX_VIRTIO_BLK_SECTOR_SIZE =:= 0 ->
    {ok, byte_size(Bytes) div ?ERX_VIRTIO_BLK_SECTOR_SIZE};
sectors(_Bytes) ->
    {error, einval}.

%% The reply to a request that reaches the device: Call on the device process the window
%% is bound to, in the window's terms by Answer, or eio when that process has ended or
%% there is none to bind to, Kind the request's kind.
on_bound_device(Kind, Call, Answer, State) ->
    case bind(State) of
        {ok, Device, Bound} -> answered(Kind, Answer(fun() -> Call(Device) end), Bound);
        none -> {reply, {error, eio}, State}
    end.

%% A break the device process sent before this answer is in the mailbox once the answer
%% is, and the call's receive took the answer ahead of it; one sent after the answer may
%% be there too, and which came first is no longer known. So every queued break is taken
%% now, and the window ends, the answer given as eio, when it was unclean before the
%% answer or is after it: a break is never missed, and one taken early costs at most a
%% remount. Otherwise the answer moves the window's one fact: a write answered ok makes it
%% unclean, a flush answered ok clean.
answered(Kind, Reply, State = #state{unflushed = Unflushed}) ->
    After = unflushed(Kind, Reply, Unflushed),
    case broken() andalso (Unflushed orelse After) of
        true -> {stop, {shutdown, break}, {error, eio}, State};
        false -> {reply, Reply, State#state{unflushed = After}}
    end.

unflushed(write, ok, _Unflushed) -> true;
unflushed(flush, ok, _Unflushed) -> false;
unflushed(_Kind, _Reply, Unflushed) -> Unflushed.

%% Whether a break is queued, every queued one taken.
broken() ->
    receive {?MODULE, break} -> broken(), true
    after 0 -> false
    end.

%% The device process the window is bound to, binding an unbound window to the one
%% registered now and monitoring it; none once the bound process has ended or while no
%% device process runs.
bind(State = #state{device = {bound, Device, _Monitor}}) ->
    {ok, Device, State};
bind(#state{device = ended}) ->
    none;
bind(State = #state{device = unbound}) ->
    case erx_blk:device() of
        {ok, Device} ->
            Monitor = monitor(process, Device),
            {ok, Device, State#state{device = {bound, Device, Monitor}}};
        {error, no_device} ->
            none
    end.

%% The device process's answer to a flush in the window's terms: ok only for ok, since a
%% flush moves no bytes; enotsup for a medium that cannot flush (no_flush, which only a
%% USB medium's transport answers); and eio for anything else.
flush_answer(Call) ->
    try Call() of
        ok -> ok;
        {error, no_flush} -> {error, enotsup};
        _DeviceError -> {error, eio}
    catch
        exit:_ -> {error, eio}
    end.

%% The device process's answer to a read or a write in the window's terms.
answer(Call) ->
    try Call() of
        {ok, Bytes} when is_binary(Bytes) -> {ok, Bytes};
        ok -> ok;
        {error, bad_count} -> {error, einval};
        {error, erofs} -> {error, erofs};
        _DeviceError -> {error, eio}
    catch
        exit:_ -> {error, eio}
    end.
