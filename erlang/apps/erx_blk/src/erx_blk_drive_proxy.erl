%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_blk_drive_proxy).
-moduledoc """
A window proxy (docs/design-drives.md, "How the grant reaches the media domain",
item 3): a process of the serving domain, started by a drive's facet
(erx_blk_drive_facet) for one `window` ask, that acts for the facet's grantee alone,
as every process a facet starts does (docs/design-domains.md, "Facets", "Processes a
facet starts").

It takes the facet's forward of the ask, and only the facet's, and asks the drive's
grant for the window. On `{ok, Window}` it monitors the window, exports itself toward
the grantee with `send` alone and answers `{ok, Proxy}`, its own pid; any other answer
it passes on and ends, and if the grant ends first the proxy ends with it, which the
facet answers `{error, failed}`.

From then it takes the window's requests, `{read, Sector, Count}`,
`{write, Sector, Bytes}`, `flush` and `info`, through the facet's admission path
(erx_facet:admitted/2): a call of the grantee's within `max_request`, whose reply goes
to a name of the grantee's, or it is dropped unanswered. A call that names none of
the four is answered `{error, einval}`, and one past `in_flight` requests forwarded and
unanswered `{error, busy}`. Each admitted request goes to its window, the one the
grant answered it, and to no other, and the window's answer goes back to its caller,
an `info` answer's `max_sectors` no more than one call within `max_request` carries
(answer/3): every client sizes its requests by `info`, so none sends one the
admission path drops.

It ends when its window ends, when the facet ends, even while it waits on the grant's
answer, both of which it monitors, when the facet ends it for the next ask, or when it
passes the grant's `max_heap_size`, off-heap binaries counted; its end ends nothing of
the window or the medium. Its charge of the facet's
account and its pause while the share is spent wait on erx_facet's account
(docs/todo-storage.md, the erx_media item).
""".

-export([start/2]).

-include("generated/erx_abi.hrl").

%% The facet's grant's limits, the grant record's alone, and the facet.
-type limits() :: #{grantee := pos_integer(), max_request := pos_integer(), in_flight := pos_integer(),
                    max_heap_size := pos_integer(), exports := module(), facet := pid()}.

-doc """
Starts a proxy of Grant's window for the facet and grantee Limits name, which waits
for the facet's forward of `window`, under the grant's `max_heap_size` in words.
Unlinked: the proxy monitors the facet instead.
""".
-spec start(pid(), limits()) -> pid().
start(Grant, #{facet := Facet, max_heap_size := Words} = Limits)
  when is_pid(Grant), is_pid(Facet), is_integer(Words), Words > 0 ->
    Heap = #{size => Words, kill => true, error_logger => false, include_shared_binaries => true},
    spawn_opt(fun() -> init(Grant, Limits) end, [{max_heap_size, Heap}]).

init(Grant, #{facet := Facet} = Limits) ->
    FacetMonitor = monitor(process, Facet),
    receive
        {'$gen_call', {Facet, _Tag} = From, window} ->
            window(Grant, From, Limits#{facet_monitor => FacetMonitor});
        {'DOWN', FacetMonitor, process, Facet, _Reason} ->
            exit(normal)
    end.

%% The grant's answer to the facet's ask passed on, and on a window the proxy serves it.
window(Grant, From, #{grantee := Grantee, exports := Exports} = Limits) ->
    case grant_answer(Grant, Limits) of
        {ok, Window} when is_pid(Window) ->
            WindowMonitor = monitor(process, Window),
            ok = Exports:export(self(), [send], Grantee),
            gen:reply(From, {ok, self()}),
            loop(Limits#{window => Window, window_monitor => WindowMonitor,
                         requests => gen_server:reqids_new()});
        Answer ->
            gen:reply(From, Answer)
    end.

%% The grant's answer to `window`, waited on together with the facet's end: a grant
%% may hold the ask until a medium ends, and a facet that ends meanwhile, or a grant
%% that ends before it answers, ends the proxy unexported. The facet answers the
%% grant's end, as any forward's, `{error, failed}`.
%%
%% OTP's call API waits on a request's monitor alone (gen_server:receive_response/2),
%% and a receive of every message would drop what is not the answer, so this one call
%% is spelled in gen's call protocol: the request's alias as `[alias | Alias]`, the
%% improper list gen:call/3 itself sends, which Dialyzer flags.
-dialyzer({no_improper_lists, grant_answer/2}).
grant_answer(Grant, #{facet_monitor := FacetMonitor}) ->
    Alias = monitor(process, Grant, [{alias, demonitor}]),
    Grant ! {'$gen_call', {self(), [alias | Alias]}, window},
    receive
        {[alias | Alias], Answer} ->
            demonitor(Alias, [flush]),
            Answer;
        {'DOWN', Alias, process, Grant, _Reason} ->
            exit(normal);
        {'DOWN', FacetMonitor, process, _Facet, _Reason} ->
            exit(normal)
    end.

%% Each forwarded request is one of the collection Requests, labelled with its
%% operation and its caller's From: the window's answer goes back to that caller, as
%% answer/3 gives it for the operation, or {error, failed}
%% when the request's own monitor sees the window end before the proxy's does. The
%% window is of this domain, so its answers never arrive enveloped: a message in an
%% `erx_origin` envelope goes to admission whole, and no other domain can answer a
%% forwarded request, whatever reference it names.
loop(#{window := Window, window_monitor := WindowMonitor, facet_monitor := FacetMonitor,
       requests := Requests} = State) ->
    receive
        {'DOWN', WindowMonitor, process, Window, _Reason} ->
            exit(normal);
        {'DOWN', FacetMonitor, process, _Facet, _Reason} ->
            exit(normal);
        {erx_origin, _Domain, _Payload} = Message ->
            loop(request(erx_facet:admitted(Message, State), State));
        Message ->
            case gen_server:check_response(Message, Requests, true) of
                {{reply, Reply}, {Operation, From}, Rest} ->
                    loop(replied(From, answer(Operation, Reply, State), Rest, State));
                {{error, {_Reason, Window}}, {_Operation, From}, Rest} ->
                    loop(replied(From, {error, failed}, Rest, State));
                NotAnswer when NotAnswer =:= no_reply; NotAnswer =:= no_request ->
                    loop(request(erx_facet:admitted(Message, State), State))
            end
    end.

request({call, From, Request}, #{window := Window, in_flight := InFlight, requests := Requests} = State) ->
    Full = gen_server:reqids_size(Requests) >= InFlight,
    case operation(Request) of
        none ->
            gen:reply(From, {error, einval}),
            State;
        _Operation when Full ->
            gen:reply(From, {error, busy}),
            State;
        Operation ->
            State#{requests := gen_server:send_request(Window, Request, {Operation, From}, Requests)}
    end;
%% A message in no call's shape, or one the admission path drops: no answer.
request(_Dropped, State) ->
    State.

replied(From, Reply, Rest, State) ->
    gen:reply(From, Reply),
    State#{requests := Rest}.

%% The operation of one of the window's four requests (docs/design-storage.md, "Data
%% model"), or none; the window checks their ranges.
operation({read, Sector, Count}) when is_integer(Sector), is_integer(Count) -> read;
operation({write, Sector, Bytes}) when is_integer(Sector), is_binary(Bytes) -> write;
operation(flush) -> flush;
operation(info) -> info;
operation(_Other) -> none.

%% The window's answer as its caller gets it: an `info` answer's max_sectors no more
%% than a write within max_request carries (request_sectors/1), every other answer as
%% the window gave it.
answer(info, {ok, #{max_sectors := Max} = Info}, #{max_request := MaxRequest}) when is_integer(Max) ->
    {ok, Info#{max_sectors := min(Max, request_sectors(MaxRequest))}};
answer(_Operation, Reply, _State) ->
    Reply.

%% The whole sectors of half of max_request. The other half holds a write's call
%% envelope, its caller's pid and alias, whose node names are atoms of at most 255
%% characters, and its sector number: about 2 KiB at its largest.
request_sectors(MaxRequest) ->
    MaxRequest div 2 div ?ERX_VIRTIO_BLK_SECTOR_SIZE.
