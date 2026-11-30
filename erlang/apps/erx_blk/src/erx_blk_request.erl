%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

%% The virtio transport's pure core (docs/design-storage.md, "The block driver"): what the
%% driver checks before it touches the device and what it makes of the bytes the device
%% wrote. Nothing here calls the device NIF, so the module builds and runs anywhere and its
%% decisions are tested and fuzzed on the host (test/erlang/erx_blk_request_tests.erl and
%% erx_blk_request_fuzz.erl).
%%
%% It also holds what every block transport shares: the range check, range/4, and the
%% transport contract's deadline rule, accepted/2, issue_by/2 and answer_by/1, which the SD
%% host controller's core and the USB Bulk-Only core call with their own issue allowance.
%%
%% A request is virtio's (section 5.2.6 of the specification): a 16-byte header the device
%% reads, then the sectors it reads or writes, then one status byte it writes. Its segments
%% are built and posted by erx_blk_write, the one module that posts and so the driver's one
%% write path, with range/4.
%%
%% Everything the device wrote is untrusted. decode/2 takes the bytes erx_device:complete/2
%% copied out of the pool, of any size, and returns the request's result or a reason built
%% from fixed atoms and integers, never an atom made from the device's bytes.

-module(erx_blk_request).

-export([capacity/2, range/4, decode/2]).
-export([max_sectors/0, buffer_size/0]).
-export([accepted/2, issue_by/2, answer_by/1]).

-export_type([request/0, reason/0]).

-include("generated/erx_abi.hrl").

%% The status byte the device writes last, after a request's sectors.
-define(STATUS_BYTES, 1).
%% The transport contract's one bound (abi/formats/blk.txt): every request is answered
%% within blk_answer_ms of its acceptance.
-define(ANSWER_MS, ?ERX_BLK_ANSWER_MS).

%% What a completion answers, as the device process remembers it beside the tag it posted.
-type request() :: {read, Count :: pos_integer()} | write | flush.
-type reason() :: out_of_range | bad_count | ioerr | unsupp | {status, 0..255}
                | {length, non_neg_integer()}.

%% The most sectors one request moves, derived from what the transport takes, since the
%% device bounds none: virtio 1.2 bounds a read or a write by the capacity and whole
%% sectors alone (5.2.6.1), and size_max and seg_max belong to features erXos does not
%% accept (5.2.3). A request is a header, the sectors and the status byte, end to end in
%% one buffer of the queue, which the device NIF lends up to device_buffer_max bytes
%% (erx_device:queue_create/4); the limit is the largest power of two of sectors whose
%% request fits one. A power of two keeps a client that splits a long run at the limit on
%% whole blocks and clusters of any power-of-two size, as the SD controller's limit does.
-spec max_sectors() -> pos_integer().
max_sectors() -> largest_fitting(1).

%% The largest power of two of sectors, from Sectors up, whose request fits one buffer;
%% a one-sector request always fits, since device_buffer_max is whole pages.
largest_fitting(Sectors) ->
    case request_bytes(2 * Sectors) =< ?ERX_DEVICE_BUFFER_MAX of
        true -> largest_fitting(2 * Sectors);
        false -> Sectors
    end.

%% The bytes of the queue's every buffer: one request of max_sectors/0.
-spec buffer_size() -> pos_integer().
buffer_size() -> request_bytes(max_sectors()).

request_bytes(Sectors) ->
    ?ERX_VIRTIO_BLK_REQ_HEADER_SIZE + Sectors * ?ERX_VIRTIO_BLK_SECTOR_SIZE + ?STATUS_BYTES.

%% The transport contract's deadline rule, which every transport keeps
%% (docs/design-storage.md, "Data model"), in monotonic milliseconds. A request is accepted
%% at the stamp its caller took as it made the call, or at Now, the device process's clock,
%% if the stamp is later, so no caller lengthens its own bound: accepted(Stamp, Now). A
%% request accepted at Accepted, whose issue allowance on its transport is Allowance, is
%% issued, and a command of it sent again, only before issue_by(Accepted, Allowance), so
%% that its allowance, counted from that moment, still ends within the answer bound; at
%% that moment or after, it is answered {device, deadline} unissued. An issued request
%% still not complete at answer_by(Accepted) is a failure of its device.
-spec accepted(integer(), integer()) -> integer().
accepted(Stamp, Now) -> min(Stamp, Now).

-spec issue_by(integer(), pos_integer()) -> integer().
issue_by(Accepted, Allowance) -> Accepted + ?ANSWER_MS - Allowance.

-spec answer_by(integer()) -> integer().
answer_by(Accepted) -> Accepted + ?ANSWER_MS.

%% The capacity in sectors from the configuration space's two 32-bit words.
-spec capacity(0..16#ffffffff, 0..16#ffffffff) -> non_neg_integer().
capacity(Low, High) -> (High bsl 32) bor Low.

%% Whether Count sectors from Sector lie on a device of Capacity sectors, and Count is one
%% request's worth, at most Max, the transport's own limit: max_sectors/0 on virtio,
%% erx_blk_sd_host:max_sectors/0 on the SD controller, and erx_blk_usb's bulk buffer on a
%% USB medium. One clause admits, on integers alone: Erlang orders every number below every
%% non-number, so a bare comparison would admit any sector against a Capacity that is not an
%% integer. The sum is an Erlang integer, so it cannot wrap.
-spec range(term(), term(), pos_integer(), term()) -> ok | {error, out_of_range | bad_count}.
range(_Sector, Count, Max, _Capacity) when not is_integer(Count); Count < 1; Count > Max ->
    {error, bad_count};
range(Sector, Count, _Max, Capacity) when is_integer(Sector), Sector >= 0, is_integer(Capacity),
                                          Sector + Count =< Capacity ->
    ok;
range(_Sector, _Count, _Max, _Capacity) ->
    {error, out_of_range}.

%% The result of a request from the bytes the device wrote into its in segments, end to end
%% and cut at the length it reported. A read must have written every sector and the status;
%% a write or a flush only the status. Any other length is refused whole: the status byte
%% is the last one written, so a short completion has no status to believe.
-spec decode(request(), binary()) -> ok | {ok, binary()} | {error, reason()}.
decode({read, Count}, Bytes) ->
    Size = Count * ?ERX_VIRTIO_BLK_SECTOR_SIZE,
    case Bytes of
        <<Data:Size/binary, Status:8>> ->
            case status(Status) of
                ok -> {ok, Data};
                Error -> Error
            end;
        _ ->
            {error, {length, byte_size(Bytes)}}
    end;
decode(Kind, <<Status:8>>) when Kind =:= write; Kind =:= flush ->
    status(Status);
decode(Kind, Bytes) when Kind =:= write; Kind =:= flush ->
    {error, {length, byte_size(Bytes)}}.

status(?ERX_VIRTIO_BLK_S_OK) -> ok;
status(?ERX_VIRTIO_BLK_S_IOERR) -> {error, ioerr};
status(?ERX_VIRTIO_BLK_S_UNSUPP) -> {error, unsupp};
status(Other) -> {error, {status, Other}}.
