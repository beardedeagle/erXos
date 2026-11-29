%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

%% The block driver's virtio-mmio transport (docs/design-storage.md, "The block driver"):
%% the device process erx_blk starts for a block record whose peripheral is virtio_blk,
%% registered as erx_blk, under erx_blk_sup in the storage domain, over erx_device
%% (docs/design-runtime.md, "The device NIF"). It owns the device's one request queue,
%% posts each read, write and flush as one request through erx_blk_write, and answers its
%% caller when the device completes it, on the line's interrupt.
%%
%% Its start and every restart run one sequence, so a restarted process finds the device as
%% its predecessor left it and resets it: erx_device:open/1 on the record, the transport's
%% magic, version and device id, queue_create/4, negotiate/2, which resets the device and
%% returns every buffer it held, erx_irq_line:attach/2, and the capacity from the
%% configuration space.
%% The start requires VIRTIO_BLK_F_FLUSH of the device, since flush has nothing to post on a
%% device without it. A transport with no device behind it gives no line and no process; a
%% device that fails any step gives one line in the kernel log and no process: init/1 returns
%% ignore, so the boot goes on.
%%
%% A call answers as the transport contract says (erx_blk): {ok, Bytes} for a read, ok for a
%% write or a flush, or {error, Reason}: out_of_range and bad_count before the device is
%% touched, busy when the backlog is full, and {device, Detail} for a request the device
%% failed: Detail is ioerr, unsupp, {status, N} or {length, N} from what the device wrote
%% (erx_blk_request:decode/2), deadline for a request, never posted, still held behind the
%% full queue once its issue allowance, blk_issue_allowance_ms for every request, would no longer end
%% within blk_answer_ms of its acceptance, and broken or answer_bound for every request the
%% process holds when the device breaks its queue or leaves a posted request incomplete
%% blk_answer_ms after its acceptance (erx_blk_request:issue_by/2 and answer_by/1,
%% abi/formats/blk.txt, docs/design-storage.md, "Data model"). Each request, held or
%% posted, carries the time it was accepted, the deadlines are derived from it, and one
%% timer wakes the process at the earliest of them.
%%
%% A broken queue or a missed answer bound ends the process with a shutdown, which, as
%% any end of the device process, ends erx_blk_sup and the storage domain; the domain's
%% restart resets the device and mounts its file systems afresh. The process posts nothing
%% after either, so no completion the device writes later reaches a new request: the new
%% process's negotiate/2 resets the device before its queue takes a request, and the
%% buffers of the requests in flight stay the device's until that reset returns them
%% (docs/design-runtime.md, "The device NIF"). The process does not reset the device
%% itself: nothing promises that a reset keeps what the device's volatile write cache
%% holds, so writes it answered ok before the reset could be lost while a later flush
%% answered ok, and a file system would report durable what was not. A restart through the
%% driver-control facet starts a new process, and the windows bound to this one answer eio
%% from then on (erx_blk_window).
%%
%% Every decision above, which request is posted, held or answered and when the device has
%% failed, is erx_blk_virtio_core's, a pure state machine; this process reads the device,
%% the clock and its mailbox, feeds the core each event and carries out the effects it
%% returns. Every request carries the medium reference it is for (erx_blk:medium()), and
%% the core posts none whose reference is not the one the process holds now, which renew
%% replaces (erx_blk:renew/1, docs/design-drives.md, "A drive and its medium"): a request
%% from a window of an ended medium is answered {device, gone} and never posted.

-module(erx_blk_virtio).
-behaviour(gen_server).

-export([start_link/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-include("generated/erx_abi.hrl").

%% The request queue and its entries.
-define(QUEUE, 0).
-define(QUEUE_SIZE, 16).
-define(IRQ_LINE, 0).
%% Features wanted beyond VERSION_1: FLUSH alone, so the device takes a flush and runs the
%% plain request set otherwise.
-define(WANTED, (1 bsl ?ERX_VIRTIO_BLK_F_FLUSH)).
-define(GENERATION_TRIES, 4).

-type ms() :: integer().

%% dev, irq, queue, capacity and features are fixed once init/1 returns; core holds every
%% request and the medium reference (erx_blk_virtio_core); timer is the one wake-up, at the
%% core's earliest deadline, or none.
-record(state, {dev, irq, queue, capacity :: non_neg_integer(), features :: non_neg_integer(),
                core :: erx_blk_virtio_core:core(),
                timer = none :: {ms(), reference()} | none}).

%% The device process of the block record Spec, registered as erx_blk, the name the
%% transport contract's calls reach it by.
-spec start_link(erx_device_record:spec()) -> {ok, pid()} | ignore | {error, term()}.
start_link(Spec) ->
    gen_server:start_link({local, erx_blk}, ?MODULE, Spec, []).

%% Any exception of the sequence, a bug or a NIF that changed, is one line and no process as
%% well: the application is permanent, so a raise here would end the boot. An empty
%% transport is no disk, a configuration and not a fault, so it has no line, as an absent
%% device's probe prints nothing on FreeBSD.
init(Spec) ->
    case try start_device(Spec) catch Class:Raised -> {error, {Class, Raised}} end of
        {ok, State} ->
            log("virtio-mmio version ~b, capacity ~b sectors", [?ERX_VIRTIO_MMIO_VERSION, State#state.capacity]),
            {ok, State};
        {error, no_device} ->
            ignore;
        {error, Reason} ->
            log("the block device is not driven: ~0p", [Reason]),
            ignore
    end.

%% Open, identify, queue_create, negotiate, attach and capacity, in that order; each
%% step's refusal is the sequence's error and stops it.
start_device(Spec) ->
    maybe
        {ok, Dev} ?= erx_step:step(open, erx_device:open(Spec)),
        ok ?= erx_virtio:identify(fun(Register) -> erx_device:read(Dev, Register) end, ?ERX_VIRTIO_ID_BLOCK),
        {ok, Queue} ?= erx_step:step(queue_create,
                                     erx_device:queue_create(Dev, ?QUEUE, ?QUEUE_SIZE,
                                                             erx_blk_request:buffer_size())),
        {ok, Features} ?= erx_step:step(negotiate, negotiate(Dev)),
        {ok, Irq} ?= erx_step:step(attach, erx_irq_line:attach(Dev, ?IRQ_LINE)),
        {ok, Capacity} ?= capacity(Dev, ?GENERATION_TRIES),
        {ok, #state{dev = Dev, irq = Irq, queue = Queue, capacity = Capacity, features = Features,
                    core = erx_blk_virtio_core:new(make_ref())}}
    end.

%% The device's reset and features, at the start. The NIF accepts of WANTED only what the
%% device offers, so a device that does not offer FLUSH is refused here.
negotiate(Dev) ->
    case erx_device:negotiate(Dev, ?WANTED) of
        {ok, Features} when Features band ?WANTED =:= ?WANTED -> {ok, Features};
        {ok, _Features} -> {error, no_flush};
        Refused -> Refused
    end.

%% The capacity, read between two equal reads of the configuration generation, so the two
%% words come from one configuration (section 4.2.2.2 of the specification).
capacity(_Dev, 0) ->
    {error, {capacity, unstable}};
capacity(Dev, Tries) ->
    Before = erx_device:read(Dev, config_generation),
    Low = erx_device:read(Dev, capacity_low),
    High = erx_device:read(Dev, capacity_high),
    case erx_device:read(Dev, config_generation) of
        Before -> {ok, erx_blk_request:capacity(Low, High)};
        _Changed -> capacity(Dev, Tries - 1)
    end.

%% A medium is current or a reference this process made; anything else is outside the
%% contract.
-define(IS_MEDIUM(M), (M =:= current orelse is_reference(M))).

handle_call(info, _From, State = #state{capacity = Capacity, features = Features}) ->
    {reply, {ok, #{transport => virtio_mmio, capacity => Capacity, max_sectors => erx_blk_request:max_sectors(),
                   flush => true,
                   detail => #{version => ?ERX_VIRTIO_MMIO_VERSION, features => Features}}}, State};
handle_call({read, Medium, Sector, Count, Stamp}, From, State) when ?IS_MEDIUM(Medium), is_integer(Stamp) ->
    call(From, Medium, {read, Sector, Count}, Stamp, State);
handle_call({write, Medium, Sector, Data, Stamp}, From, State) when ?IS_MEDIUM(Medium), is_integer(Stamp) ->
    call(From, Medium, {write, Sector, Data}, Stamp, State);
handle_call({flush, Medium, Stamp}, From, State) when ?IS_MEDIUM(Medium), is_integer(Stamp) ->
    call(From, Medium, flush, Stamp, State);
handle_call(renew, From, State) ->
    run({renew, From, make_ref()}, now_ms(), State);
%% A call outside the transport contract, which only a caller that bypasses erx_blk sends,
%% is refused with bad_count, the nearest reason of the contract's closed set, before the
%% device is touched. It is answered, not crashed on, so no process of the domain can end
%% the device process by sending one.
handle_call(_Other, _From, State) ->
    {reply, {error, bad_count}, State}.

handle_cast(_Other, State) ->
    {noreply, State}.

%% The line fired: acknowledge the device's interrupt before draining, so a completion that
%% lands after the drain fires the line again, then unmask the line before draining, for
%% the same reason, and hand the core whatever the device returned. A delivery may be
%% spurious, which drains nothing. The core decides the deadlines due now first, so a
%% completion that arrives after its request's answer bound answers nothing.
handle_info({erx_irq, Dev, ?IRQ_LINE}, State = #state{dev = Dev, queue = Queue}) ->
    Status = erx_device:read(Dev, interrupt_status),
    ok = erx_device:write(Dev, interrupt_ack, Status band 3),
    ok = erx_irq_line:ack(State#state.irq),
    run(drain(Dev, Queue, []), now_ms(), State);
%% The timer is a hint to look at the clock, never an event in itself: whatever timer sent
%% it, the deadlines due now are acted on and the timer is set again.
handle_info({timeout, _Timer, tick}, State = #state{timer = Timer}) ->
    _ = cancel(Timer),
    run(tick, now_ms(), State#state{timer = none});
handle_info(_Other, State) ->
    {noreply, State}.

%% A call, accepted when its caller made it (erx_blk_request:accepted/2).
call(From, Medium, Op, Stamp, State) ->
    Now = now_ms(),
    Accepted = erx_blk_request:accepted(Stamp, Now),
    run({call, From, Medium, Op, Accepted}, Now, State).

%% Every completion the device has returned, as one event. The NIF returns only tags in
%% flight, so each call returns fewer entries than are pending and the loop ends.
drain(Dev, Queue, Completions) ->
    case erx_device:complete(Dev, Queue) of
        {ok, []} -> {completed, Completions};
        {ok, More} -> drain(Dev, Queue, Completions ++ More);
        {error, broken} -> broken
    end.

%% Event at Now through the core, and its effects carried out in order.
run(Event, Now, State = #state{core = Core}) ->
    {Effects, Next} = erx_blk_virtio_core:step(Event, Now, Core),
    effects(Effects, Now, State#state{core = Next}).

%% A post is the last effect of a step, and its outcome is the core's next event.
effects([], _Now, State) ->
    {noreply, arm(State)};
effects([{reply, From, Reply} | Rest], Now, State) ->
    gen_server:reply(From, Reply),
    effects(Rest, Now, State);
effects([{post, Tag, Op}], Now, State) ->
    run({posted, post(Tag, Op, State)}, Now, State);
effects([{stop, Reason}], _Now, State) ->
    log("~s; the storage domain ends", [ending(Reason)]),
    {stop, {shutdown, Reason}, State}.

ending(broken_queue) -> "the device broke its queue";
ending(answer_bound) -> "a request passed its answer bound".

%% One post, of a read, a write or a flush, through erx_blk_write, the one module that
%% posts and so the one write path. A flush posted now covers every write answered before
%% it, since a write is answered only once the device has completed it.
post(Tag, Op, #state{dev = Dev, queue = Queue, capacity = Capacity}) ->
    Posted = case Op of
                 {read, Sector, Count} -> erx_blk_write:read(Dev, Queue, Tag, Sector, Count, Capacity);
                 {write, Sector, Data} -> erx_blk_write:write(Dev, Queue, Tag, Sector, Data, Capacity);
                 flush -> erx_blk_write:flush(Dev, Queue, Tag)
             end,
    case Posted of
        ok -> ok;
        {error, full} -> full;
        {error, broken} -> broken;
        {error, Reason} -> {refused, Reason}
    end.

%% The timer set to the core's earliest deadline: kept when that deadline is the one it is
%% set for, otherwise cancelled and set again.
arm(State = #state{core = Core, timer = Timer}) ->
    case {erx_blk_virtio_core:next_deadline(Core), Timer} of
        {Deadline, {Deadline, _Ref}} ->
            State;
        {Deadline, _Other} ->
            _ = cancel(Timer),
            State#state{timer = start_timer(Deadline)}
    end.

start_timer(infinity) -> none;
start_timer(Deadline) -> {Deadline, erlang:start_timer(Deadline, self(), tick, [{abs, true}])}.

cancel(none) -> ok;
cancel({_Deadline, Ref}) -> erlang:cancel_timer(Ref, [{async, true}, {info, false}]).

now_ms() ->
    erlang:monotonic_time(millisecond).

%% One line of the kernel log. Every value in it is an integer or a fixed atom of this
%% driver's or erx_device's, never text the device wrote.
log(Format, Arguments) ->
    _ = erx_log:debug(["erx_blk: ", io_lib:format(Format, Arguments)]),
    ok.
