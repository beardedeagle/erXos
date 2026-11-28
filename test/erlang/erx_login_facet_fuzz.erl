%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

%% The fuzz target of the login facet's request decoding (docs/design-login.md,
%% "Security" and "Verification"): erx_login_facet:admit/3 over decode/1, the reader
%% of what a front end sends the login service. A round builds a request: a third are
%% root_line, the one request the interface takes; the rest are root_line given an
%% argument or wrapped, other atoms and random terms. Whatever arrives, admit/3 returns
%% and never raises, makes no atom, forwards exactly what in_bounds/1 below takes and
%% refuses the rest badarg; operation/1 names the operation of what it forwards and
%% error for anything else. The seed comes from make check-fuzz.

-module(erx_login_facet_fuzz).
-export([run/1]).

-define(ROUNDS, 30000).
-define(MIN_ACCEPTED, ?ROUNDS div 10).

run([Seed]) ->
    rand:seed(exsss, {20, 26, list_to_integer(Seed)}),
    %% Loading a module makes atoms; a round must not, so every module the rounds reach is loaded first.
    ok = erx_fuzz_warm:closure(?MODULE),
    {ok, root_line} = erx_login_facet:operation(root_line),
    Accepted = length([ok || _ <- lists:seq(1, ?ROUNDS), round_of(request()) =:= accepted]),
    case Accepted >= ?MIN_ACCEPTED of
        true -> io:format("fuzz: ~p rounds ok, ~p accepted~n", [?ROUNDS, Accepted]);
        false -> error({too_few_accepted, Accepted})
    end.

state() -> #{service => self(), grant => #{}}.

round_of(Request) ->
    Atoms = erlang:system_info(atom_count),
    Said = try erx_login_facet:admit(Request, self(), state())
           catch Class:Reason -> error({admit_raised, Class, Reason})
           end,
    Operation = try erx_login_facet:operation(Request)
                catch OpClass:OpReason -> error({operation_raised, OpClass, OpReason})
                end,
    erlang:system_info(atom_count) =:= Atoms orelse error({atoms_made, Request}),
    case {Said, Operation, in_bounds(Request)} of
        {{forward, _, {login, root_line, _, _}, _}, {ok, root_line}, true} -> accepted;
        {{refuse, badarg, _}, error, false} -> refused;
        {{forward, _, _, _}, _, false} -> error({accepted_out_of_bounds, Request});
        {_, _, true} -> error({refused_in_bounds, Request, Said, Operation});
        _Disagreeing -> error({operation_disagrees, Request, Said, Operation})
    end.

%% The interface, restated from abi/services/login.txt.
in_bounds(root_line) -> true;
in_bounds(_Request) -> false.

%% A request: a third root_line, the rest mutated or random.
request() ->
    case rand:uniform(9) of
        N when N =< 3 -> root_line;
        4 -> {root_line, other_type()};
        5 -> {root_line};
        6 -> [root_line];
        7 -> {root_line, rand:bytes(rand:uniform(64))};
        8 -> lists:nth(rand:uniform(5), [cookie, key_ok, login_key, login_passphrase, root_lines]);
        9 -> other_type()
    end.

other_type() ->
    lists:nth(rand:uniform(6), [42, an_atom, "list", {tuple}, [<<"x">>], make_ref()]).
