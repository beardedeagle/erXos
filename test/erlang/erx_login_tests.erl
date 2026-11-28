%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

%% The login service, erx_login, behind its core (docs/design-login.md,
%% "Verification"): a host front end stands in for a real one, calling the service
%% as the facet forwards, and this module stands in for the domain service and the
%% console, whose answers a stub server gives as each case sets them.
-module(erx_login_tests).

-include_lib("eunit/include/eunit.hrl").

-export([line_request/4, login_session/0]).

-define(SENTINEL, <<"sentinel-request-7f3a">>).

%% The stand-ins: each request goes to the stub server, which answers with what
%% its case set for that kind, and records it.
line_request(Line, Session, Grantee, Facet) -> gen_server:send_request(stub, {mint, Line, Session, Grantee, Facet}).
%% The console's root session as its case sets it, {ok, Id} or none.
login_session() -> gen_server:call(stub, {console}).

stub(Answers, Seen) ->
    receive
        {'$gen_call', From, Request} ->
            gen:reply(From, maps:get(element(1, Request), Answers)),
            stub(Answers, [Request | Seen]);
        {seen, Pid} -> Pid ! {seen, lists:reverse(Seen)}, stub(Answers, Seen)
    end.

seen() ->
    stub ! {seen, self()},
    receive {seen, Seen} -> Seen end.

setup(Answers) ->
    true = register(stub, spawn(fun() -> stub(Answers, []) end)),
    {ok, Login} = erx_login:start_link(#{domain => ?MODULE, console => ?MODULE}),
    unlink(Login),
    Login.

cleanup(Login) ->
    exit(Login, kill),
    exit(whereis(stub), kill),
    wait_unregistered(stub),
    wait_unregistered(erx_login).

wait_unregistered(Name) ->
    case whereis(Name) of
        undefined -> ok;
        _Pid -> timer:sleep(5), wait_unregistered(Name)
    end.

%% The console holds root session 5 and the domain service mints its line.
minting() -> #{console => {ok, 5}, mint => {ok, list_to_pid("<0.77.0>")}}.

grant() -> #{facet => self(), grantee => 7, line => tty_line, logins => 16}.

%% A call as the facet forwards it, from Owner's connection.
login(Owner, Request) -> gen_server:call(erx_login, {login, Request, Owner, grant()}).

%% A front end's connection process, which lives until it is told to end.
connection() -> spawn(fun() -> receive stop -> ok end end).

with(Answers, Case) ->
    {setup, fun() -> setup(Answers) end, fun cleanup/1, fun(Login) -> fun() -> Case(Login) end end}.

%% root_line (docs/design-login.md, "Operations"): the console's root session's line,
%% minted for the grantee with the facet as the opening; no session started.
root_line_mints_the_console_s_root_session_s_line_test_() ->
    with(minting(), fun(_Login) ->
        Owner = connection(),
        ?assertEqual({ok, list_to_pid("<0.77.0>")}, login(Owner, root_line)),
        Facet = self(),
        ?assertEqual([{console}, {mint, tty_line, 5, 7, Facet}], seen()),
        ?assertEqual({error, badarg}, login(Owner, root_line))
    end).

%% With no console session root_line answers unavailable and keeps no row; a mint the
%% domain service refuses answers unavailable and stops nothing, the console's session
%% least of all.
root_line_without_a_session_or_a_mint_is_unavailable_test_() ->
    [with((minting())#{console => none}, fun(Login) ->
         ?assertEqual({error, unavailable}, login(connection(), root_line)),
         ?assertEqual({error, unavailable}, login(connection(), root_line)),
         ?assertMatch({monitors, []}, process_info(Login, monitors))
     end),
     with((minting())#{mint => {error, no_line}}, fun(Login) ->
         ?assertEqual({error, unavailable}, login(connection(), root_line)),
         ?assertEqual([{console}, {mint, tty_line, 5, 7, self()}], seen()),
         ?assertMatch({monitors, []}, process_info(Login, monitors))
     end)].

a_request_of_another_shape_is_badarg_test_() ->
    with(minting(), fun(_Login) ->
        ?assertEqual({error, badarg}, login(connection(), cookie)),
        ?assertEqual({error, badarg}, gen_server:call(erx_login, root_line)),
        ?assertEqual([], seen())
    end).

the_owner_s_end_frees_its_row_test_() ->
    with(minting(), fun(Login) ->
        Owner = connection(),
        {ok, _Line} = login(Owner, root_line),
        ?assertMatch({monitors, [_]}, process_info(Login, monitors)),
        Owner ! stop,
        timer:sleep(50),
        ?assertMatch({monitors, []}, process_info(Login, monitors))
    end).

%% The secrets: the service's queue is not readable from outside, and its status shows
%% each row by its state alone, never the owner it is keyed by.
the_service_s_queue_is_hidden_test_() ->
    with(minting(), fun(Login) ->
        ok = sys:suspend(Login),
        Login ! {held, ?SENTINEL},
        ?assertEqual(nomatch, binary:match(term_to_binary(process_info(Login, messages)), ?SENTINEL)),
        ok = sys:resume(Login)
    end).

the_status_shows_each_row_by_its_state_test_() ->
    with(minting(), fun(Login) ->
        Owner = connection(),
        {ok, _Line} = login(Owner, root_line),
        <<131, Name/binary>> = term_to_binary(Owner),
        ?assertEqual(nomatch, binary:match(term_to_binary(sys:get_status(Login)), Name))
    end).

%% The login service's crash restarts it alone (docs/design-system.md, "System services"):
%% its supervisor allows within one period a restart of each of its permanent children, so
%% a crash of the service and one of the PCIe process, /dev or the machine tree in the same
%% period end neither the supervisor nor the system domain.
each_permanent_child_restarts_once_within_the_period_test() ->
    {ok, {Flags, Children}} = erx_domain_sup:init([]),
    Permanent = [Id || #{id := Id, restart := permanent} <- Children],
    ?assert(lists:member(erx_login, Permanent)),
    ?assert(maps:get(intensity, Flags, 1) >= length(Permanent)).
