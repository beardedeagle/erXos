%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_virtio_net).
-moduledoc """
erXos's transport (docs/design-network-stack.md, "The driver"): a virtio-mmio network
device (section 5.1 of the virtio specification) over the device NIF, erx_device
(docs/design-runtime.md, "The device NIF"). Built only into erXos's images.

`init/1` runs one sequence at a start and at every restart, so a restarted driver finds
the device as its predecessor left it and resets it: open the record, check the
transport's magic, version and device id, create the receive and transmit queues,
`negotiate/2`, which resets the device and returns every buffer it held, bind the line,
read the configuration, and post a receive buffer in every entry of the receive queue.

* **Link information.** The device's address when it offers `VIRTIO_NET_F_MAC`, else a
  random locally administered unicast address drawn with `erx_net_clock:entropy/1`
  (section 5.1.5); its `mtu` when it offers `VIRTIO_NET_F_MTU`, at most 1,500, the
  frames the receive buffers hold, else 1,500; its link bit when it offers
  `VIRTIO_NET_F_STATUS`, read again at each configuration-change interrupt, else `up`;
  the transmit queue's size as `tx_limit`.
* **Receiving.** At each interrupt the receive queue's completions are taken until
  64 KiB are copied, one `frames` batch, and a buffer is posted again for each, in as
  few `erx_device:post/3` calls as its bounds allow. A batch
  that reached 64 KiB leaves the rest for a message to itself, so the interface runs
  between batches. Each completion is a 12-byte `virtio_net_hdr` and a frame: one shorter
  than the header and an Ethernet header is dropped as `malformed`, one longer than the
  MTU and the Ethernet header as `too_long`. No other byte the device wrote is read.
* **Transmitting.** The frames and runs of one `transmit/2` are posted in one
  `erx_device:post_frame/4`, as many frames as its bounds allow, with one doorbell: each
  frame one buffer, a zero `virtio_net_hdr` and then the frame, which the device NIF walks,
  cuts and sums as it copies, so `finish` is `copy` and no frame is joined in Erlang
  (docs/design-network-stack.md, "Each transport's cut"). A frame or a run's first frame
  longer than the MTU and its Ethernet header is dropped as `too_long`; a loopback frame,
  which names a zone, a frame shorter than an Ethernet header and a delayed frame that is
  not `erx_net_frame:finishable/2` as `malformed`. A full queue takes nothing; the
  interrupt that returns transmit entries is the `writable` event.
* **A broken queue**, a completion that does not match what is in flight, ends the
  driver: its restart resets the device, as the design's restart of a driver does.

The system domain drives the device in Phase 1, which is the stopgap placement: the
design places it in the network domain.
""".

-behaviour(erx_net_driver).

-export([interfaces/0]).
-export([init/1, event/2, transmit/2]).
-export([frames/2]).

-include("generated/erx_abi.hrl").
-include("generated/erx_hw_virtio_net.hrl").
-include("erx_net_frame.hrl").

-define(RXQ, ?ERX_VIRTIO_NET_QUEUE_RX).
-define(TXQ, ?ERX_VIRTIO_NET_QUEUE_TX).
-define(QUEUE_SIZE, 64).
-define(IRQ_LINE, 0).
-define(HDR, ?ERX_VIRTIO_NET_HDR_SIZE).
-define(ETHER_HDR_LEN, 14).
-define(MAX_MTU, 1500).
-define(MIN_MTU, 68).
%% Every buffer of both queues holds a header and the largest frame the MTU allows.
-define(BUFFER, (?HDR + ?ETHER_HDR_LEN + ?MAX_MTU)).
-define(BATCH_BYTES, 65536).
-define(GENERATION_TRIES, 4).
-define(WANTED, ((1 bsl ?ERX_VIRTIO_NET_F_MAC) bor (1 bsl ?ERX_VIRTIO_NET_F_MTU)
                 bor (1 bsl ?ERX_VIRTIO_NET_F_STATUS))).
%% The names interfaces/0 gives the devices it finds, in record order, as FreeBSD names
%% its vtnet(4) devices. A record past the last name is left undriven.
-define(NAMES, [vtnet0, vtnet1, vtnet2, vtnet3]).

-record(t, {dev :: erx_device:device(), irq :: erx_irq_line:handle(), rx :: erx_device:queue(), tx :: erx_device:queue(),
            features :: non_neg_integer(), mtu :: pos_integer(),
            tag = 0 :: non_neg_integer(),     % the next request's tag, of either queue
            tx_full = false :: boolean()}).   % transmit/2 last answered full

%% --- The interfaces --------------------------------------------------------------

-doc """
One interface for each network device record, configured for DHCP: the value of the
`interfaces` key on erXos. No record gives none, and so does a record the reader
refuses, with one line in the kernel log. Whether a device is behind a record's
transport is `init/1`'s to find.
""".
-spec interfaces() -> [map()].
interfaces() ->
    case erx_device_record:find(net, virtio_net) of
        {ok, Specs} ->
            [#{name => Name, transport => {?MODULE, #{record => Spec}}, ip4 => dhcp}
             || {Name, Spec} <- lists:zip(?NAMES, Specs, trim)];
        {error, {bad_device_record, _Text}} ->
            log("the network device record is malformed", []),
            []
    end.

%% --- The transport ---------------------------------------------------------------

%% A device this transport cannot drive is no interface, not a fault: init/1 answers
%% ignore, so its link starts nothing and the stack starts without it, as erx_blk does
%% without a disk. An empty transport, a machine without the device, has no line, as an
%% absent device's probe prints nothing on FreeBSD; any other refusal, an exception of
%% the sequence included, has one.
-doc false.
init(#{record := Spec}) ->
    case try start(Spec) catch Class:Raised -> {error, {Class, Raised}} end of
        {ok, Info, T} ->
            log("virtio-mmio, mtu ~b, link ~s", [maps:get(mtu, Info), maps:get(state, Info)]),
            {ok, Info, T};
        {error, no_device} ->
            ignore;
        {error, Reason} ->
            log("the network device is not driven: ~0p", [Reason]),
            ignore
    end.

%% The record, open, identify, the two queues, negotiate, attach, the configuration
%% and the receive buffers, in that order; each step's refusal stops the sequence.
start(Spec) ->
    maybe
        {ok, Dev} ?= erx_step:step(open, erx_device:open(Spec)),
        ok ?= erx_virtio:identify(fun(Register) -> erx_device:read(Dev, Register) end, ?ERX_VIRTIO_ID_NET),
        {ok, Rx} ?= erx_step:step(queue_create,
                                  erx_device:queue_create(Dev, ?RXQ, ?QUEUE_SIZE, ?BUFFER)),
        {ok, Tx} ?= erx_step:step(queue_create,
                                  erx_device:queue_create(Dev, ?TXQ, ?QUEUE_SIZE, ?BUFFER)),
        {ok, Features} ?= erx_step:step(negotiate, erx_device:negotiate(Dev, ?WANTED)),
        {ok, Irq} ?= erx_step:step(attach, erx_irq_line:attach(Dev, ?IRQ_LINE)),
        {ok, Config} ?= config(Dev, ?GENERATION_TRIES),
        {ok, Mtu} ?= mtu(Features, Config),
        T0 = #t{dev = Dev, irq = Irq, rx = Rx, tx = Tx, features = Features, mtu = Mtu},
        {ok, T} ?= refill(?QUEUE_SIZE, T0),
        {ok, #{link => ethernet, lladdr => lladdr(Features, Config), mtu => Mtu,
               state => link_state(Features, Config), tx_limit => ?QUEUE_SIZE,
               finish => copy}, T}
    end.

%% The configuration fields the driver uses, each read by name at its own width from
%% VIRTIO_NET's registers, between two equal reads of the configuration generation, so they
%% come from one configuration (section 4.2.2.2).
config(_Dev, 0) ->
    {error, {config, unstable}};
config(Dev, Tries) ->
    Before = erx_device:read(Dev, config_generation),
    Config = #{mac => << <<(erx_device:read(Dev, {mac, Index})):8>> || Index <- lists:seq(0, 5) >>,
               link_status => erx_device:read(Dev, link_status), mtu => erx_device:read(Dev, mtu)},
    case erx_device:read(Dev, config_generation) of
        Before -> {ok, Config};
        _Changed -> config(Dev, Tries - 1)
    end.

offers(Features, Bit) -> Features band (1 bsl Bit) =/= 0.

lladdr(Features, #{mac := Mac}) ->
    case offers(Features, ?ERX_VIRTIO_NET_F_MAC) of
        true -> Mac;
        false -> local_unicast(erx_net_clock:entropy(6))
    end.

%% A random address with the locally administered bit set and the group bit clear.
local_unicast(<<High:6, _:2, Rest:40>>) -> <<High:6, 1:1, 0:1, Rest:40>>.

mtu(Features, #{mtu := Mtu}) ->
    case offers(Features, ?ERX_VIRTIO_NET_F_MTU) of
        true when Mtu < ?MIN_MTU -> {error, {mtu, Mtu}};
        true -> {ok, min(Mtu, ?MAX_MTU)};
        false -> {ok, ?MAX_MTU}
    end.

link_state(Features, #{link_status := Status}) ->
    case offers(Features, ?ERX_VIRTIO_NET_F_STATUS) of
        true when ?ERX_HW_VIRTIO_NET_LINK_STATUS_LINK_UP_GET(Status) =:= 1 -> up;
        true -> down;
        false -> up
    end.

%% Posts N empty receive buffers, as many a call as the device NIF takes, each call one
%% doorbell (docs/design-network-stack.md, "The driver"): the start's fill of 64 is two calls.
refill(0, T) ->
    {ok, T};
refill(N, #t{dev = Dev, rx = Rx, tag = Tag} = T) ->
    Requests = [{(Tag + K) band 16#ffffffffffffffff, [{in, ?BUFFER}]}
                || K <- lists:seq(0, min(N, ?ERX_DEVICE_POST_RECORDS) - 1)],
    case erx_device:post(Dev, Rx, Requests) of
        {ok, Posted} -> refill(N - Posted, advance(T, Posted));
        {error, full} -> {ok, T};
        {error, Reason} -> {error, {post, Reason}}
    end.

%% The state after N requests took the tags from the next one on.
advance(#t{tag = Tag} = T, N) -> T#t{tag = (Tag + N) band 16#ffffffffffffffff}.

-doc false.
event({erx_irq, Dev, ?IRQ_LINE}, #t{dev = Dev} = T0) ->
    %% Acknowledge the device's interrupt, then answer the line (erx_irq_line:ack/1), before
    %% draining, so a
    %% completion that lands after the drain fires the line again.
    Status = erx_device:read(Dev, interrupt_status),
    ok = erx_device:write(Dev, interrupt_ack, Status band 3),
    ok = erx_irq_line:ack(T0#t.irq),
    Link = [{link, State} || Status band 2 =/= 0, {ok, Config} <- [config(Dev, ?GENERATION_TRIES)],
                             State <- [link_state(T0#t.features, Config)]],
    {Writable, T1} = reclaim(T0),
    {Received, T} = receive_batch(T1),
    {Link ++ Writable ++ Received, T};
event({?MODULE, more}, T0) ->
    {Received, T} = receive_batch(T0),
    {Received, T};
event(_Msg, T) ->
    {[], T}.

%% Takes the transmit queue's completions, which carry no bytes; room after a `full`
%% answer is the `writable` event.
reclaim(#t{dev = Dev, tx = Tx} = T) ->
    case reclaimed(erx_device:complete(Dev, Tx), Dev, Tx, 0) of
        0 -> {[], T};
        _ when T#t.tx_full -> {[writable], T#t{tx_full = false}};
        _ -> {[], T}
    end.

reclaimed({ok, []}, _Dev, _Tx, N) -> N;
reclaimed({ok, Done}, Dev, Tx, N) -> reclaimed(erx_device:complete(Dev, Tx), Dev, Tx, N + length(Done));
reclaimed({error, broken}, _Dev, _Tx, _N) -> error({virtio_net, broken, tx}).

%% One batch: the receive queue's completions until 64 KiB, each made a frame or a drop,
%% and a buffer posted again for each.
receive_batch(T0) ->
    {Completions, More} = take(T0, [], 0),
    [self() ! {?MODULE, more} || More],
    {ok, T} = refill(length(Completions), T0),
    {Drops, Frames} = frames(Completions, T#t.mtu),
    {Drops ++ [{frames, Frames} || Frames =/= []], T}.

take(#t{dev = Dev, rx = Rx} = T, Got, Bytes) when Bytes < ?BATCH_BYTES ->
    case erx_device:complete(Dev, Rx) of
        {ok, []} ->
            {lists:append(lists:reverse(Got)), false};
        {ok, Done} ->
            Taken = [B || {_Tag, B} <- Done],
            take(T, [Taken | Got], Bytes + lists:sum([byte_size(B) || B <- Taken]));
        {error, broken} ->
            error({virtio_net, broken, rx})
    end;
take(_T, Got, _Bytes) ->
    {lists:append(lists:reverse(Got)), true}.

%% The cut of a batch's completions, the bytes the device wrote, into its drops and its
%% frames, in order: each completion is the device header and a frame, and the header is
%% skipped unread. Exported for its fuzz target, tools/fuzz/erx_virtio_net_frame.rb.
-doc false.
-spec frames([binary()], pos_integer()) ->
          {[{dropped, malformed | too_long}], [binary()]}.
frames(Completions, Mtu) ->
    lists:foldr(fun(Bytes, Acc) -> frame(Bytes, Mtu, Acc) end, {[], []}, Completions).

frame(<<_Header:?HDR/binary, Frame/binary>>, Mtu, {Drops, Frames}) when byte_size(Frame) >= ?ETHER_HDR_LEN ->
    case byte_size(Frame) =< Mtu + ?ETHER_HDR_LEN of
        true -> {Drops, [Frame | Frames]};
        false -> {[{dropped, too_long} | Drops], Frames}
    end;
frame(_Short, _Mtu, {Drops, Frames}) ->
    {[{dropped, malformed} | Drops], Frames}.

%% The frames handed in one transmit/2 posted as one burst, one erx_device:post_frame/4 call
%% and one doorbell (docs/design-network-stack.md, "Transmitting"): every frame is planned
%% first, a frame it drops taking its units with its reason, and the call posts frames from
%% the first while its bounds and the queue's room allow, each entry tagged after the frames
%% before it. The frames taken are those before the first frame not posted.
-doc false.
transmit(Frames, #t{dev = Dev, tx = Tx, tag = Tag} = T) ->
    Plans = [plan(Frame, T) || Frame <- Frames],
    {Entries, _} = lists:mapfoldl(fun({post, Units, Frame}, Before) ->
                                          {{(Tag + Before) band 16#ffffffffffffffff, Frame}, Before + Units}
                                  end, 0, lists:sublist([Plan || {post, _, _} = Plan <- Plans],
                                                        ?ERX_DEVICE_POST_RECORDS)),
    case posted(Dev, Tx, Entries) of
        full -> {taken(Plans, 0, 0, []), T#t{tx_full = true}};
        Posted -> {taken(Plans, Posted, 0, []), advance(T, Posted)}
    end.

%% A frame as the entry it posts, with its units, or the reason it is dropped.
plan({_Zone, _Packet}, _T) ->
    {drop, malformed, 1};
plan({csum, Start, Field, Iodata} = Frame, T) ->
    Size = iolist_size(Iodata),
    case erx_net_frame:finishable(Frame, Size) of
        true -> sized(Size, {csum, Start, Field, flat(Iodata)}, 1, T);
        false -> {drop, malformed, 1}
    end;
plan(#run{link = Link, template = Template, seg = Seg, payload = Payload} = Run, T) ->
    First = byte_size(Link) + byte_size(Template) + min(Seg, iolist_size(Payload)),
    sized(First, Run, erx_net_frame:frames(Run), T);
plan(Frame, T) ->
    sized(iolist_size(Frame), flat(Frame), 1, T).

%% A frame's iodata as the device NIF walks it within its bounds: its binaries as one flat
%% list when there are at most RUN_PIECES of them, the bound a frame shares with a run's
%% payload (erx_net_frame.hrl), else joined into one, as a frame of many small sends makes.
flat(Iodata) ->
    case leaves(Iodata, []) of
        Leaves when length(Leaves) =< ?RUN_PIECES -> lists:reverse(Leaves);
        _ -> iolist_to_binary(Iodata)
    end.

%% The binaries of an iodata term, last first, a byte of a list as a binary of its own.
leaves(B, Acc) when is_binary(B) -> [B | Acc];
leaves(Byte, Acc) when is_integer(Byte) -> [<<Byte>> | Acc];
leaves([], Acc) -> Acc;
leaves([Head | Tail], Acc) -> leaves(Tail, leaves(Head, Acc)).

%% A frame of Size bytes, or a run whose first, longest, frame has them, against the MTU.
sized(Size, _Frame, Units, #t{mtu = Mtu}) when Size > Mtu + ?ETHER_HDR_LEN -> {drop, too_long, Units};
sized(Size, _Frame, Units, _T) when Size < ?ETHER_HDR_LEN -> {drop, malformed, Units};
sized(_Size, Frame, Units, _T) -> {post, Units, Frame}.

posted(_Dev, _Tx, []) ->
    0;
posted(Dev, Tx, Entries) ->
    case erx_device:post_frame(Dev, Tx, <<0:(?HDR * 8)>>, Entries) of
        {ok, Posted} -> Posted;
        {error, full} -> full;
        {error, broken} -> error({virtio_net, broken, tx})
    end.

%% transmit/2's answer for the frames planned, of which the first Posted frames were posted;
%% a run posted in part ends the frames taken there.
taken([{drop, Reason, Units} | Plans], Posted, Taken, Dropped) ->
    taken(Plans, Posted, Taken + Units, lists:duplicate(Units, Reason) ++ Dropped);
taken([{post, Units, _} | Plans], Posted, Taken, Dropped) when Posted >= Units ->
    taken(Plans, Posted - Units, Taken + Units, Dropped);
taken(_Plans, Posted, Taken, Dropped) ->
    {Taken + Posted, lists:reverse(Dropped)}.

%% One line of the kernel log. Every value in it is an integer or a fixed atom of this
%% transport's or erx_device's, never text the device wrote.
log(Format, Arguments) ->
    _ = erx_log:debug(["erx_virtio_net: ", io_lib:format(Format, Arguments)]),
    ok.
