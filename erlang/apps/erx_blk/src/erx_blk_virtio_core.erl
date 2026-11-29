%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

%% The decisions of the virtio-blk device process (erx_blk_virtio), as a pure state
%% machine: which request is posted next, which is held, which caller is answered what, and
%% when the device has failed. It reads no device, clock or mailbox; the device process
%% feeds it events with the time they happen at and carries out the effects it returns, in
%% order (docs/design-storage.md, "The block driver"; CLAUDE.md, "Functional core, effects
%% at the edge").
%%
%% Requests. Every request carries the medium reference it is for (erx_blk:medium()): the
%% one the core holds now, or an earlier one, or current, which names the core's reference
%% when the request arrives. Every request is held at the back of one queue, oldest first,
%% and only the head is ever posted, so the device takes requests in the order they arrive.
%% The head is checked when it is taken (next_post/3): one past its wait limit is answered
%% {device, deadline} and one whose reference is not the core's {device, gone}, neither
%% posted. That check is the one route to a post, so no request reaches a medium other than
%% the one it names (docs/design-drives.md, "A drive and its medium").
%%
%% Posting. A post is an effect whose outcome only the device knows, so at most one is in
%% progress: {post, Tag, Op} is the last effect of a step, and the device process answers
%% it at once with the event {posted, Outcome}, ok, full, broken or {refused, Reason}. ok
%% moves the request to the posted set under its tag and takes the next head; full puts it
%% back at the head, where the next completion takes it again; broken fails the device;
%% refused answers its caller and takes the next head.
%%
%% Ending a medium (renew). The reference ends in one step: the core takes the fresh
%% reference it is handed, and answers every held request of the old one gone. The requests
%% already posted finish first: until the last of them completes, or fails the device at
%% its answer bound, nothing is posted, and the renew's caller is answered {ok, Fresh} only
%% then. A request that arrives meanwhile, current resolved to the fresh reference, is
%% held behind the step. A second renew while one is ending is answered busy.
%%
%% Deadlines. Every request carries the time it was accepted (erx_blk_request:accepted/2),
%% from which its wait limit (erx_blk_request:issue_by/2, ALLOWANCE_MS) and, once posted,
%% its answer bound (erx_blk_request:answer_by/1) are derived. Each event decides the
%% deadlines due at its time first, except a post's outcome, which belongs to the event
%% that posted: a posted request past its answer bound fails the device, and held requests
%% past their wait limit are answered deadline. next_deadline/1 is the earliest of them, at
%% which the device process sets its one timer.
%%
%% Failing. A broken queue or a missed answer bound answers every request the core holds,
%% posted or held, the renew waiting on them and the callers the event names, all
%% {device, Detail}, and returns {stop, broken_queue | answer_bound} as the last effect. A
%% stopped core posts nothing and answers every later event's callers {device, Detail}.

-module(erx_blk_virtio_core).

-export([new/1, step/3, next_deadline/1, medium/1]).

-export_type([core/0, event/0, effect/0, op/0]).

-include("generated/erx_abi.hrl").

%% How many requests are held while the queue is full; one more is answered busy.
-define(MAX_WAITING, 64).
%% Every request's issue allowance, in milliseconds of the monotonic clock (abi/formats/blk.txt),
%% since virtio bounds no device's time: it sets how long a request may be held before it
%% is posted. A posted one still incomplete at erx_blk_request:answer_by/1 fails the device.
-define(ALLOWANCE_MS, ?ERX_BLK_ISSUE_ALLOWANCE_MS).

-type ms() :: integer().
-type from() :: gen_server:from().
-type op() :: {read, non_neg_integer(), pos_integer()} | {write, non_neg_integer(), binary()} | flush.
-type held() :: {from(), erx_blk:medium(), op(), ms()}.
-type posted() :: {from(), erx_blk_request:request(), ms()}.

-type event() :: {call, from(), erx_blk:medium(), op(), ms()}
               | {posted, ok | full | broken | {refused, term()}}
               | {completed, [{non_neg_integer(), binary()}]}
               | broken
               | tick
               | {renew, from(), reference()}.
-type effect() :: {reply, from(), term()} | {post, non_neg_integer(), op()} | {stop, broken_queue | answer_bound}.

%% medium is the reference the device holds now; tag the next post's tag; pending the
%% posted requests by tag; waiting the held requests, oldest first; posting the head whose
%% post is in progress, or none; ending the renew's caller waiting for the posted requests
%% of the old reference to finish, or none; stopped how the device failed, or running.
-record(core, {medium :: reference(),
               tag = 0 :: non_neg_integer(),
               pending = #{} :: #{non_neg_integer() => posted()},
               waiting = queue:new() :: queue:queue(held()),
               posting = none :: none | {non_neg_integer(), held()},
               ending = none :: none | from(),
               stopped = running :: running | broken | answer_bound}).

-opaque core() :: #core{}.

%% A core holding nothing, for the medium reference Medium.
-spec new(reference()) -> core().
new(Medium) -> #core{medium = Medium}.

%% The medium reference the core holds now.
-spec medium(core()) -> reference().
medium(#core{medium = Medium}) -> Medium.

%% The effects of Event at Now, in the order the device process carries them out, and the
%% next core.
-spec step(event(), ms(), core()) -> {[effect()], core()}.
step(Event, _Now, Core = #core{stopped = Detail}) when Detail =/= running ->
    {[{reply, From, {error, {device, Detail}}} || From <- callers(Event)], Core};
step({posted, Outcome}, Now, Core = #core{posting = {Tag, Held}}) ->
    posted(Outcome, Tag, Held, Now, Core#core{posting = none});
%% A post's outcome is the event after the post, so any other event while one is in
%% progress, or an outcome with none in progress, is a bug of the caller, and raises.
step(Event, _Now, #core{posting = {_Tag, _Held}}) ->
    error({posting, element(1, Event)});
step({posted, _Outcome}, _Now, #core{}) ->
    error(nothing_posted);
step(Event, Now, Core) ->
    case due(Core, Now) of
        answer_bound ->
            fail(answer_bound, callers(Event), Core);
        {Late, Next} ->
            {Effects, After} = event(Event, Now, Next),
            {[deadline(From) || From <- Late] ++ Effects, After}
    end.

%% The callers an event brings, answered when the device has failed.
callers({call, From, _Medium, _Op, _Accepted}) -> [From];
callers({renew, From, _Fresh}) -> [From];
callers(_Event) -> [].

event({call, From, Medium, Op, Accepted}, Now, Core = #core{medium = Current, waiting = Waiting}) ->
    case {late(Accepted, Now), queue:len(Waiting) < ?MAX_WAITING} of
        {true, _} ->
            {[deadline(From)], Core};
        {false, false} ->
            {[{reply, From, {error, busy}}], Core};
        {false, true} ->
            Held = {From, resolved(Medium, Current), Op, Accepted},
            pump(Now, [], Core#core{waiting = queue:in(Held, Waiting)})
    end;
event({completed, Completions}, Now, Core) ->
    {Answers, Answered} = lists:foldl(fun answer/2, {[], Core}, Completions),
    {Ended, After} = ended(Answered),
    pump(Now, lists:reverse(Answers) ++ Ended, After);
event(broken, _Now, Core) ->
    fail(broken, [], Core);
event(tick, _Now, Core) ->
    {[], Core};
event({renew, From, _Fresh}, _Now, Core = #core{ending = Ending}) when Ending =/= none ->
    {[{reply, From, {error, busy}}], Core};
event({renew, From, Fresh}, Now, Core = #core{waiting = Waiting}) ->
    {Stale, Kept} = lists:partition(fun({_From, Medium, _Op, _Accepted}) -> Medium =/= Fresh end,
                                    queue:to_list(Waiting)),
    Gone = [{reply, Caller, {error, {device, gone}}} || {Caller, _Medium, _Op, _Accepted} <- Stale],
    {Ended, After} = ended(Core#core{medium = Fresh, waiting = queue:from_list(Kept), ending = From}),
    pump(Now, Gone ++ Ended, After).

%% current names the reference the core holds when the request arrives.
resolved(current, Current) -> Current;
resolved(Medium, _Current) -> Medium.

%% A completion answers only the request posted under its tag; a tag that names none is
%% dropped. What the device or the medium failed is {device, Detail}, Detail one of
%% erx_blk_request:reason()'s fixed atoms and integers.
answer({Tag, Bytes}, {Answers, Core = #core{pending = Pending}}) ->
    case maps:take(Tag, Pending) of
        {{From, Request, _Accepted}, Rest} ->
            {[{reply, From, device(erx_blk_request:decode(Request, Bytes))} | Answers], Core#core{pending = Rest}};
        error ->
            {Answers, Core}
    end.

device({error, Detail}) -> {error, {device, Detail}};
device(Result) -> Result.

%% An ending medium whose posted requests have all finished: the renew's caller is answered
%% the fresh reference, and the held requests may be posted again.
ended(Core = #core{ending = From, pending = Pending, medium = Medium}) when From =/= none, map_size(Pending) =:= 0 ->
    {[{reply, From, {ok, Medium}}], Core#core{ending = none}};
ended(Core) ->
    {[], Core}.

%% The outcome of the post of Held under Tag.
posted(ok, Tag, {From, _Medium, Op, Accepted}, Now, Core = #core{pending = Pending}) ->
    pump(Now, [], Core#core{tag = (Tag + 1) band 16#ffffffffffffffff,
                            pending = Pending#{Tag => {From, request(Op), Accepted}}});
posted(full, _Tag, Held, _Now, Core = #core{waiting = Waiting}) ->
    {[], Core#core{waiting = queue:in_r(Held, Waiting)}};
posted(broken, _Tag, {From, _Medium, _Op, _Accepted}, _Now, Core) ->
    fail(broken, [From], Core);
posted({refused, Reason}, _Tag, {From, _Medium, _Op, _Accepted}, Now, Core) ->
    pump(Now, [{reply, From, {error, Reason}}], Core).

%% What erx_blk_request:decode/2 makes of a posted Op's completion.
request({read, _Sector, Count}) -> {read, Count};
request({write, _Sector, _Data}) -> write;
request(flush) -> flush.

%% Effects, then the post of the next head if one may be posted: none while a medium is
%% ending. A head past its wait limit or of another medium is answered and passed over.
pump(_Now, Effects, Core = #core{ending = Ending}) when Ending =/= none ->
    {Effects, Core};
pump(Now, Effects, Core = #core{waiting = Waiting, medium = Current, tag = Tag}) ->
    case queue:out(Waiting) of
        {empty, _} ->
            {Effects, Core};
        {{value, Held = {From, _Medium, Op, _Accepted}}, Rest} ->
            Next = Core#core{waiting = Rest},
            case next_post(Held, Current, Now) of
                post -> {Effects ++ [{post, Tag, Op}], Next#core{posting = {Tag, Held}}};
                Refused -> pump(Now, Effects ++ [{reply, From, Refused}], Next)
            end
    end.

%% Whether the head Held may be posted at Now: not past its wait limit, and of the medium
%% the core holds.
next_post({_From, Medium, _Op, Accepted}, Current, Now) ->
    case {late(Accepted, Now), Medium =:= Current} of
        {true, _} -> {error, {device, deadline}};
        {false, false} -> {error, {device, gone}};
        {false, true} -> post
    end.

deadline(From) -> {reply, From, {error, {device, deadline}}}.

%% A held request's wait limit, from the contract's issue rule and its issue allowance: the
%% moment from which it is answered deadline, never posted.
wait_limit(Accepted) -> erx_blk_request:issue_by(Accepted, ?ALLOWANCE_MS).

late(Accepted, Now) -> Now >= wait_limit(Accepted).

%% A posted request's answer limit, from the contract's rule (erx_blk_request:answer_by/1):
%% the moment from which, still incomplete, it fails the device.
answer_limit(Accepted) -> erx_blk_request:answer_by(Accepted).

%% What the deadlines decide at Now: answer_bound when a posted request is past its answer
%% bound, else the callers of the held requests past their wait limit and the core without
%% them. The held requests are oldest first, so those past it are a prefix.
due(Core = #core{pending = Pending, waiting = Waiting}, Now) ->
    case lists:any(fun({_From, _Request, Accepted}) -> Now >= answer_limit(Accepted) end,
                   maps:values(Pending)) of
        true ->
            answer_bound;
        false ->
            {Late, Held} = lists:splitwith(fun({_From, _Medium, _Op, Accepted}) -> late(Accepted, Now) end,
                                           queue:to_list(Waiting)),
            {[From || {From, _Medium, _Op, _Accepted} <- Late], Core#core{waiting = queue:from_list(Held)}}
    end.

%% The earliest deadline the core holds, as a monotonic time in milliseconds: each posted
%% request's answer bound and the oldest held request's wait limit; infinity when it holds
%% none or has stopped.
-spec next_deadline(core()) -> ms() | infinity.
next_deadline(#core{stopped = Detail}) when Detail =/= running ->
    infinity;
next_deadline(#core{pending = Pending, waiting = Waiting}) ->
    Answers = [answer_limit(Accepted) || {_From, _Request, Accepted} <- maps:values(Pending)],
    Held = case queue:peek(Waiting) of
               {value, {_From, _Medium, _Op, Accepted}} -> [wait_limit(Accepted)];
               empty -> []
           end,
    lists:min([infinity | Answers ++ Held]).

%% The device failed: every request posted or held, the renew waiting on them and the
%% callers in Extra are answered {device, Detail}, since none of their completions can be
%% believed, and the device process stops.
fail(Detail, Extra, Core = #core{pending = Pending, waiting = Waiting, ending = Ending}) ->
    Callers = Extra ++ [From || {From, _Request, _Accepted} <- maps:values(Pending)]
        ++ [From || {From, _Medium, _Op, _Accepted} <- queue:to_list(Waiting)]
        ++ [Ending || Ending =/= none],
    {[{reply, From, {error, {device, Detail}}} || From <- Callers] ++ [{stop, stopping(Detail)}],
     Core#core{pending = #{}, waiting = queue:new(), posting = none, ending = none, stopped = Detail}}.

stopping(broken) -> broken_queue;
stopping(answer_bound) -> answer_bound.
