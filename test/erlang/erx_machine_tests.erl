%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

%% The machine's end through the machine tree (docs/design-system.md, "A session's
%% request"): the ctl parse, the tree's answers, and the coordinator's one entry, with
%% a stand-in for init's stop, so no case ends the emulator.
-module(erx_machine_tests).

-include_lib("eunit/include/eunit.hrl").

-export([log/2]).
-include("generated/erx_abi.hrl").

ctl_parse_test() ->
    ?assertEqual({ok, reset}, erx_machine_fs:parse(<<"reset">>)),
    ?assertEqual({ok, reset}, erx_machine_fs:parse(<<"reset\n">>)),
    ?assertEqual({ok, off}, erx_machine_fs:parse(<<"off">>)),
    ?assertEqual({ok, off}, erx_machine_fs:parse(<<"off\n">>)),
    [?assertEqual({error, einval}, erx_machine_fs:parse(Bytes))
     || Bytes <- [<<"trial">>, <<"trial\n">>, <<"reset\n\n">>, <<"Reset">>, <<"reset now">>, <<>>,
                  <<"\n">>, <<"off\r\n">>, <<"reset", 0>>, binary:copy(<<"r">>, 65536)]].

%% A write reaches the coordinator with the grant's principal and nothing else, and
%% answers its errno; a write that does not parse reaches no one.
ctl_write_test() ->
    Self = self(),
    Fs = fun(Answer) ->
                 #{principal => <<"clock">>,
                   request => fun(End, Principal) -> Self ! {asked, End, Principal}, Answer() end}
         end,
    ?assertEqual({ok, 6, 0}, erx_machine_fs:write(ctl, 0, <<"reset\n">>, Fs(fun() -> ok end))),
    ?assertEqual({asked, reset, <<"clock">>}, next()),
    ?assertEqual({ok, 3, 4096}, erx_machine_fs:write(ctl, 4096, <<"off">>, Fs(fun() -> ok end))),
    ?assertEqual({asked, off, <<"clock">>}, next()),
    ?assertEqual({error, ebusy}, erx_machine_fs:write(ctl, 0, <<"off\n">>, Fs(fun() -> busy end))),
    ?assertEqual({asked, off, <<"clock">>}, next()),
    ?assertEqual({error, eio}, erx_machine_fs:write(ctl, 0, <<"off">>, Fs(fun() -> exit(noproc) end))),
    ?assertEqual({asked, off, <<"clock">>}, next()),
    ?assertEqual({error, einval}, erx_machine_fs:write(ctl, 0, <<"trial\n">>, Fs(fun() -> ok end))),
    ?assertEqual(none, next()).

%% ctl is write-only, mode 0200, and the root lists it alone.
ctl_open_test() ->
    Fs = #{principal => <<"clock">>, request => fun(_, _) -> ok end},
    ?assertEqual({error, eacces}, erx_machine_fs:open(ctl, 0, Fs)),
    ?assertEqual({error, eacces}, erx_machine_fs:open(ctl, ?ERX_P9_O_RDWR, Fs)),
    ?assertEqual({ok, ctl}, erx_machine_fs:open(ctl, ?ERX_P9_O_WRONLY, Fs)),
    ?assertEqual({error, eacces}, erx_machine_fs:read(ctl, 0, 16, Fs)),
    {ok, #{mode := Mode}} = erx_machine_fs:getattr(ctl, Fs),
    ?assertEqual(8#200, Mode band 8#777),
    {ok, Listing} = erx_machine_fs:open(root, 0, Fs),
    ?assertMatch({ok, [{_, 1, _, <<"ctl">>}]}, erx_machine_fs:readdir(Listing, 0, 8, Fs)),
    ?assertEqual({error, enoent}, erx_machine_fs:walk(root, <<"power">>, Fs)).

%% The first request is accepted and names its user; every
%% later one is busy.
decide_test() ->
    {accept, {reset, <<"clock">>} = Ending, Line} = erx_machine:decide(none, reset, <<"clock">>),
    ?assertEqual(<<"rebooted by clock">>, iolist_to_binary(Line)),
    {accept, _, Off} = erx_machine:decide(none, off, <<"root">>),
    ?assertEqual(<<"powered off by root">>, iolist_to_binary(Off)),
    ?assertEqual(busy, erx_machine:decide(Ending, off, <<"root">>)),
    ?assertEqual(busy, erx_machine:decide(Ending, reset, <<"clock">>)).

%% The coordinator stops the machine once, for the first request, whoever asks later.
coordinator_test() ->
    Self = self(),
    {ok, Pid} = erx_machine:start_link(#{stop => fun(End) -> Self ! {stopped, End}, ok end, held => fun() -> #{} end,
                                         granted => fun(_Deadline) -> [] end}),
    try
        ?assertEqual(ok, erx_machine:request(reset, <<"clock">>)),
        ?assertEqual({stopped, reset}, next()),
        ?assertEqual(busy, erx_machine:request(off, <<"root">>)),
        ?assertEqual(busy, erx_machine:request(reset, <<"clock">>)),
        ?assertEqual(none, next())
    after
        unlink(Pid),
        exit(Pid, kill)
    end.

%% The freeze's log line for each outcome of a facet's freezing checkpoint: only ok is a
%% notice; an error, any other answer, no answer and an end first are each an error, and
%% a term that is no atom reaches the line only by its kind.
outcome_test() ->
    Line = fun(Response) -> {Level, Text} = erx_machine:outcome(durability, Response), {Level, iolist_to_binary(Text)} end,
    ?assertEqual({notice, <<"durability froze">>}, Line({reply, ok})),
    ?assertEqual({error, <<"durability did not freeze: eio">>}, Line({reply, {error, eio}})),
    ?assertEqual({error, <<"durability did not freeze: an answer no checkpoint gives">>}, Line({reply, {error, "\e[2J"}})),
    ?assertEqual({error, <<"durability did not freeze: an answer no checkpoint gives">>}, Line({reply, yes})),
    ?assertEqual({error, <<"durability did not freeze within 5000 ms">>}, Line(timeout)),
    ?assertEqual({error, <<"durability ended before it froze: noproc">>}, Line({error, {noproc, self()}})),
    ?assertEqual({error, <<"durability ended before it froze">>}, Line({error, {{shutdown, "\e]0;x\a"}, self()}})),
    ?assertEqual({error, <<"durability did not freeze: not installed">>}, Line(not_installed)).

%% A facet that never answers and one that has ended prevent no end: the stop comes once
%% the freeze's deadline passes, after each facet was asked, and the one that answers is
%% asked for a freezing checkpoint alone. The grants query runs for real, with no domain
%% service to answer it, and prevents nothing either.
freeze_prevents_no_end_test_() ->
    {timeout, 30, fun() ->
        Self = self(),
        Silent = spawn(fun() -> receive {'$gen_call', _From, Request} -> Self ! {silent, Request}, receive after infinity -> ok end end end),
        Dead = spawn(fun() -> ok end),
        Answers = answers(),
        Facets = #{a_silent => Silent, b_dead => Dead, c_answers => Answers},
        {ok, Pid} = erx_machine:start_link(#{stop => fun(End) -> Self ! {stopped, End}, ok end,
                                             held => fun() -> Facets end}),
        try
            Started = erlang:monotonic_time(millisecond),
            ?assertEqual(ok, erx_machine:request(off, <<"root">>)),
            Freeze = {checkpoint, #{freeze => true}},
            ?assertEqual({silent, Freeze}, receive {silent, _} = S -> S after 6000 -> none end),
            ?assertEqual({answers, Freeze}, receive {answers, _} = A -> A after 6000 -> none end),
            ?assertEqual({stopped, off}, receive {stopped, _} = E -> E after 10000 -> none end),
            ?assert(erlang:monotonic_time(millisecond) - Started >= 4900)
        after
            unlink(Pid),
            [exit(P, kill) || P <- [Pid, Silent, Answers]]
        end
    end}.

%% Every expected outcome is reported (docs/design-system.md, "Shutting down"): a durability
%% facet the manifest grants that is not installed is logged as an unsuccessful freeze,
%% beside the one that froze. And the coordinator sends no checkpoint itself: each goes
%% from a process of its own, so a send that a busy connection to a domain suspends
%% (docs/todo-runtime.md, the system domain's queue to a domain) suspends only that
%% process, and the freeze's deadline holds.
freeze_reports_every_granted_facet_and_sends_from_its_own_processes_test_() ->
    {timeout, 30, fun() ->
        Self = self(),
        Answers = answers(),
        ok = logger:add_handler(?MODULE, ?MODULE, #{config => Self}),
        {ok, Pid} = erx_machine:start_link(#{stop => fun(End) -> Self ! {stopped, End}, ok end,
                                             end_begin => fun() -> ok end,
                                             held => fun() -> #{a_answers => Answers} end,
                                             granted => fun(_Deadline) -> [a_answers, b_absent] end}),
        try
            1 = erlang:trace(Pid, true, [send]),
            ?assertEqual(ok, erx_machine:request(off, <<"root">>)),
            ?assertEqual({stopped, off}, receive {stopped, _} = E -> E after 10000 -> none end),
            Queue = drained(),
            ?assertEqual([{notice, <<"a_answers froze">>}, {error, <<"b_absent did not freeze: not installed">>}],
                         [{Level, Line} || {logged, Level, Line} <- Queue, Level =/= critical]),
            ?assertEqual([], [Message || {trace, Sender, send, Message, To} <- Queue, Sender =:= Pid, To =:= Answers])
        after
            _ = logger:remove_handler(?MODULE),
            unlink(Pid),
            [exit(P, kill) || P <- [Pid, Answers]]
        end
    end}.

%% The end begins at the domain service before any durability facet is asked to freeze
%% (docs/design-system.md, "Shutting down"), so no domain that ends after its freeze is
%% started again; a domain service that does not take the begin prevents no end, and its
%% silence is logged.
end_begins_before_the_freeze_test_() ->
    {timeout, 30, fun() ->
        Self = self(),
        Answers = answers(),
        ok = logger:add_handler(?MODULE, ?MODULE, #{config => Self}),
        Begin = fun(Answer) -> fun() -> Self ! began, Answer end end,
        Start = fun(Answer) ->
                        erx_machine:start_link(#{stop => fun(End) -> Self ! {stopped, End}, ok end,
                                                 held => fun() -> #{a_answers => Answers} end,
                                                 granted => fun(_Deadline) -> [a_answers] end,
                                                 end_begin => Begin(Answer)})
                end,
        {ok, Pid} = Start(ok),
        try
            ?assertEqual(ok, erx_machine:request(off, <<"root">>)),
            ?assertEqual({stopped, off}, receive {stopped, _} = E -> E after 10000 -> none end),
            ?assertEqual([began, {answers, {checkpoint, #{freeze => true}}}],
                         [M || M <- drained(), M =:= began orelse element(1, M) =:= answers])
        after
            unlink(Pid),
            Down = monitor(process, Pid),
            exit(Pid, kill),
            receive {'DOWN', Down, process, Pid, _} -> ok end
        end,
        {ok, Silent} = Start(unknown),
        try
            ?assertEqual(ok, erx_machine:request(off, <<"root">>)),
            ?assertEqual({stopped, off}, receive {stopped, _} = E2 -> E2 after 10000 -> none end),
            ?assert(lists:member({logged, error, <<"the domain service did not take the end's begin: "
                                                   "a domain may still be restarted">>}, drained()))
        after
            _ = logger:remove_handler(?MODULE),
            unlink(Silent),
            exit(Silent, kill)
        end
    end}.

%% A logger handler that sends each event's line to the test process.
log(#{level := Level, msg := {Format, Args}}, #{config := Test}) ->
    Test ! {logged, Level, iolist_to_binary(io_lib:format(Format, Args))};
log(_Event, _Config) ->
    ok.

%% A facet that answers its one freezing checkpoint ok and tells the test it was asked.
answers() ->
    Self = self(),
    spawn(fun() -> receive {'$gen_call', From, Request} -> Self ! {answers, Request}, gen_server:reply(From, ok) end end).

%% Every message in the test's queue, taken in order.
drained() ->
    receive Message -> [Message | drained()] after 0 -> [] end.

next() ->
    receive Message -> Message after 100 -> none end.

%% The system domain reaches its own tree by the path a session does: serving the tree
%% names its grants the machine service and mounts one grant of them, bound to the
%% system domain, at /svc/machine in the domain's own namespace, from the interface the
%% domain's declaration gives its name (docs/design-shell.md,
%% "Interfaces"). The grant is a child of the grants, so it ends with them.
serving_mounts_the_own_grant_test() ->
    persistent_term:erase(erx_ns),
    {ok, Ns} = erx_ns:start_link(erx_ns_prim_stub),
    persistent_term:put(erx_serves, [{<<"machine">>, ?ERX_SERVICE_SVC}]),
    {ok, Grants} = erx_machine_fs:start_link(),
    try
        ?assert(lists:member(machine, erx_facet:served())),
        [#{point := [<<"svc">>, <<"machine">>], provider := {own, machine, ?ERX_SERVICE_SVC, Own, <<"machine">>},
           rights := rw}] =
            [Entry || #{point := [<<"svc">>, <<"machine">>]} = Entry <- erx_ns_prim_stub:erx_mounts()],
        ?assertEqual([Own], [Pid || {_, Pid, _, _} <- supervisor:which_children(Grants)])
    after
        [begin unlink(Pid), exit(Pid, kill) end || Pid <- [Grants, Ns]],
        persistent_term:erase(erx_ns),
        persistent_term:erase({erx, serves}),
        persistent_term:erase(erx_serves)
    end.
