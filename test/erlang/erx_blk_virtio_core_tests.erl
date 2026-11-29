%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

%% The virtio-blk device process's decisions (erx_blk_virtio_core), explored to a fixed
%% point: from a core holding nothing, every order of up to three writes, each carrying
%% current or any medium reference made so far, two renews, two steps of the clock (to the
%% first requests' wait limit and to their answer bound), a broken queue and a completion
%% of any posted tag, with every outcome a post can have, ok, full, broken or refused.
%% Each transition is checked against the medium's handoff (docs/design-drives.md, "A
%% drive and its medium") and the transport contract's answers:
%%
%% * no_stale_post: every post is of a request of the core's medium, while no renew is
%%   ending, and the core posts at most one request, as its step's last effect;
%% * gone_only_if_stale: a request is answered {device, gone} only if its reference is not
%%   the core's once the step that answered it has run;
%% * renew_after_issued: a renew is answered {ok, Fresh} only once no posted request of an
%%   earlier medium is still unanswered, and Fresh is the core's medium;
%% * answered_once: no caller is answered twice, and a deadline goes only to a request
%%   past its wait limit;
%% * stop_answers_all: a stop is the last effect, answers every caller left, and a stopped
%%   core posts nothing again.
%%
%% Named cases then pin each rule on its own. test/host/erx_blk_virtio_core_test.rb runs
%% them, and its seeded faults show the exploration fails without the rule.

-module(erx_blk_virtio_core_tests).

-include_lib("eunit/include/eunit.hrl").
-include("generated/erx_abi.hrl").

-define(CALLS, 3).
-define(RENEWS, 2).

%% The explored world: the core, the clock, the medium references made so far (the first
%% is the core's own), and what the test knows of each caller: its medium as resolved at
%% the call, whether it is posted, when it was accepted, and the callers already answered.
-record(w, {core, now = 0, refs, calls = 0, renews = 0, broken = false,
            requests = #{}, posted = #{}, answered = #{}, stopped = false}).

refs() -> [make_ref() || _ <- lists:seq(0, ?RENEWS)].

wait_limit() -> erx_blk_request:issue_by(0, ?ERX_BLK_ISSUE_ALLOWANCE_MS).
answer_bound() -> erx_blk_request:answer_by(0).

explored_to_a_fixed_point_test_() ->
    {timeout, 600, fun() ->
        [First | _] = Refs = refs(),
        Visited = explore([#w{core = erx_blk_virtio_core:new(First), refs = Refs}], #{}),
        ?assert(map_size(Visited) > 1000)
    end}.

%% Breadth first over every world reachable, each seen once.
explore([], Visited) ->
    Visited;
explore([W | Rest], Visited) ->
    Key = key(W),
    case Visited of
        #{Key := _} -> explore(Rest, Visited);
        _ -> explore(Rest ++ next(W), Visited#{Key => true})
    end.

key(#w{core = Core, now = Now, calls = Calls, renews = Renews, broken = Broken, posted = Posted,
       answered = Answered, requests = Requests, stopped = Stopped}) ->
    {Core, Now, Calls, Renews, Broken, Posted, Answered, Requests, Stopped}.

%% Every world one event away from W.
next(W = #w{stopped = true}) ->
    lists:append([call(W, current) || W#w.calls < ?CALLS]);
next(W = #w{now = Now, refs = Refs, renews = Renews}) ->
    Made = lists:sublist(Refs, Renews + 1),
    lists:append(lists:append(
                   [[call(W, Medium) || W#w.calls < ?CALLS, Medium <- [current | Made]],
                    [renew(W) || Renews < ?RENEWS],
                    [step(W, tick, T) || T <- [wait_limit(), answer_bound()], T > Now],
                    [step(W, broken, Now) || not W#w.broken],
                    [complete(W, Tag) || Tag <- maps:keys(W#w.posted)]])).

%% A write of caller N carries N as its sector, so a post names its caller.
call(W = #w{calls = N, core = Core, now = Now}, Medium) ->
    From = {caller, N},
    Resolved = case Medium of current -> erx_blk_virtio_core:medium(Core); _ -> Medium end,
    Requests = (W#w.requests)#{From => {Resolved, Now}},
    step(W#w{calls = N + 1, requests = Requests},
         {call, From, Medium, {write, N, <<0:512/unit:8>>}, Now}, Now).

renew(W = #w{renews = R, refs = Refs, now = Now}) ->
    From = {renew, R},
    step(W#w{renews = R + 1, requests = (W#w.requests)#{From => renew}},
         {renew, From, lists:nth(R + 2, Refs)}, Now).

complete(W = #w{now = Now}, Tag) ->
    step(W, {completed, [{Tag, <<?ERX_VIRTIO_BLK_S_OK>>}]}, Now).

%% Event at Now, every outcome of a post it makes explored; a list of worlds.
step(W = #w{core = Core}, Event, Now) ->
    Before = W#w{now = Now, broken = W#w.broken orelse Event =:= broken},
    {Effects, Next} = erx_blk_virtio_core:step(Event, Now, Core),
    effects(Effects, Core, Before#w{core = Next}).

effects(Effects, Core, W) ->
    case lists:splitwith(fun(E) -> element(1, E) =:= reply end, Effects) of
        {Replies, []} ->
            [lists:foldl(fun(Reply, Acc) -> reply(Reply, Core, Acc) end, W, Replies)];
        {Replies, [{post, Tag, {write, N, _Data}}]} ->
            Replied = lists:foldl(fun(Reply, Acc) -> reply(Reply, Core, Acc) end, W, Replies),
            posting(Tag, {caller, N}, Replied);
        {Replies, [{stop, _Reason}]} ->
            Stopped = lists:foldl(fun(Reply, Acc) -> reply(Reply, Core, Acc) end, W, Replies),
            stop_answers_all(Stopped),
            [Stopped#w{stopped = true, posted = #{}}];
        {_Replies, Rest} ->
            error({not_last, Rest})
    end.

%% The post of From's request under Tag, then every outcome the device may give it.
posting(Tag, From, W = #w{core = Core, stopped = Stopped}) ->
    #{From := {Medium, _Accepted}} = W#w.requests,
    no_stale_post(Medium, Core, Stopped, From, W),
    lists:append([after_post(Outcome, Tag, From, W) || Outcome <- [ok, full, broken, {refused, unsupp}]]).

after_post(Outcome, Tag, From, W = #w{core = Core, now = Now}) ->
    Posted = case Outcome of ok -> (W#w.posted)#{Tag => From}; _ -> W#w.posted end,
    {Effects, Next} = erx_blk_virtio_core:step({posted, Outcome}, Now, Core),
    effects(Effects, Core, W#w{core = Next, posted = Posted}).

no_stale_post(Medium, Core, Stopped, From, W) ->
    ?assertEqual({From, false}, {From, Stopped}),
    ?assertEqual({From, Medium}, {From, erx_blk_virtio_core:medium(Core)}),
    ?assertEqual({From, none}, {From, ending(W)}).

%% The renew still ending, as the test knows it: one asked and not answered.
ending(#w{requests = Requests, answered = Answered}) ->
    case [F || F = {renew, _} <- maps:keys(Requests), not maps:is_key(F, Answered)] of
        [] -> none;
        [Renew] -> Renew
    end.

reply({reply, From, Reply}, Core, W = #w{answered = Answered, posted = Posted}) ->
    ?assertNot(maps:is_key(From, Answered)),
    check_reply(From, Reply, Core, W),
    Unposted = maps:filter(fun(_Tag, F) -> F =/= From end, Posted),
    W#w{answered = Answered#{From => Reply}, posted = Unposted}.

check_reply(From = {renew, _}, {ok, Fresh}, Core, W) ->
    renew_after_issued(From, Fresh, Core, W);
%% A gone answer is right only for a request whose medium the core no longer holds once
%% the step that answered it has run.
check_reply(From = {caller, _}, {error, {device, gone}}, _Core, #w{requests = Requests, core = After}) ->
    #{From := {Medium, _Accepted}} = Requests,
    ?assertNotEqual({From, Medium}, {From, erx_blk_virtio_core:medium(After)});
check_reply(From = {caller, _}, {error, {device, deadline}}, _Core, #w{requests = Requests, now = Now}) ->
    #{From := {_Medium, Accepted}} = Requests,
    ?assert(Now >= erx_blk_request:issue_by(Accepted, ?ERX_BLK_ISSUE_ALLOWANCE_MS));
check_reply(_From, _Reply, _Core, _W) ->
    ok.

%% The core's medium after the step that answered is the fresh one, and no request of
%% another medium is posted and unanswered.
renew_after_issued(From, Fresh, _Core, W = #w{posted = Posted, requests = Requests}) ->
    Old = [F || F <- maps:values(Posted), element(1, maps:get(F, Requests)) =/= Fresh],
    ?assertEqual({From, []}, {From, Old}),
    ?assertEqual(Fresh, erx_blk_virtio_core:medium(W#w.core)).

stop_answers_all(#w{requests = Requests, answered = Answered}) ->
    ?assertEqual([], [F || F <- maps:keys(Requests), not maps:is_key(F, Answered)]).

%% Named cases.

%% A request carrying a medium the core no longer holds is answered gone, never posted; one
%% carrying the medium it holds is posted and answered ok.
a_stale_reference_is_refused_and_a_current_one_served_test() ->
    [Old, Fresh] = [make_ref(), make_ref()],
    {[{reply, renew, {ok, Fresh}}], C1} = erx_blk_virtio_core:step({renew, renew, Fresh}, 0, erx_blk_virtio_core:new(Old)),
    ?assertMatch({[{reply, stale, {error, {device, gone}}}], _},
                 erx_blk_virtio_core:step({call, stale, Old, flush, 0}, 0, C1)),
    {[{post, 0, flush}], C2} = erx_blk_virtio_core:step({call, fresh, Fresh, flush, 0}, 0, C1),
    {[], C3} = erx_blk_virtio_core:step({posted, ok}, 0, C2),
    ?assertMatch({[{reply, fresh, ok}], _},
                 erx_blk_virtio_core:step({completed, [{0, <<?ERX_VIRTIO_BLK_S_OK>>}]}, 0, C3)).

%% A renew ends the medium of every held request at once, answers only after the posted
%% one completes, and holds a request that arrives meanwhile until then.
a_renew_waits_for_the_issued_and_holds_what_comes_after_test() ->
    [Old, Fresh] = [make_ref(), make_ref()],
    {[{post, 0, flush}], C1} = erx_blk_virtio_core:step({call, a, current, flush, 0}, 0, erx_blk_virtio_core:new(Old)),
    {[], C2} = erx_blk_virtio_core:step({posted, ok}, 0, C1),
    {[{post, 1, flush}], C3} = erx_blk_virtio_core:step({call, b, Old, flush, 0}, 0, C2),
    {[], C4} = erx_blk_virtio_core:step({posted, full}, 0, C3),
    {[{reply, b, {error, {device, gone}}}], C5} = erx_blk_virtio_core:step({renew, r, Fresh}, 0, C4),
    {[], C6} = erx_blk_virtio_core:step({call, c, current, flush, 0}, 0, C5),
    {Effects, _C7} = erx_blk_virtio_core:step({completed, [{0, <<?ERX_VIRTIO_BLK_S_OK>>}]}, 0, C6),
    ?assertEqual([{reply, a, ok}, {reply, r, {ok, Fresh}}, {post, 1, flush}], Effects).

%% A second renew while one is ending is busy; a failed device answers the waiting renew.
a_renew_while_ending_is_busy_and_a_failure_answers_it_test() ->
    [Old, Fresh, Later] = [make_ref(), make_ref(), make_ref()],
    {[{post, 0, flush}], C1} = erx_blk_virtio_core:step({call, a, current, flush, 0}, 0, erx_blk_virtio_core:new(Old)),
    {[], C2} = erx_blk_virtio_core:step({posted, ok}, 0, C1),
    {[], C3} = erx_blk_virtio_core:step({renew, r, Fresh}, 0, C2),
    ?assertMatch({[{reply, s, {error, busy}}], _}, erx_blk_virtio_core:step({renew, s, Later}, 0, C3)),
    ?assertMatch({[{reply, a, {error, {device, broken}}}, {reply, r, {error, {device, broken}}}, {stop, broken_queue}], _},
                 erx_blk_virtio_core:step(broken, 0, C3)).
