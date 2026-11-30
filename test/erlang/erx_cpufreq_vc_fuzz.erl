%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

%% The fuzz target of the Raspberry Pi's CPU clock answer (docs/design-frequency.md,
%% "Verification"): erx_cpufreq_vc:answer/2, the decode of the firmware's untrusted
%% answer to a level's set. A round takes a well-formed answer, for the clock or another,
%% and uses it as it is, cut short, extended past its 8 bytes, mutated, or replaced by
%% random bytes, or it takes one of the library's error replies or a term of no reply's
%% shape. Whatever arrives, answer/2 makes no atom and never raises; it returns a level or
%% a status of the set's results; and it returns a level exactly for an 8-byte answer
%% that echoes the clock's id with a rate above 0, that rate to the nearest megahertz.
%% The seed comes from make check-fuzz.

-module(erx_cpufreq_vc_fuzz).
-export([run/1]).

-define(ROUNDS, 20000).
-define(MIN_LEVELS, ?ROUNDS div 10).
-define(ARM, 3).

run([Seed]) ->
    rand:seed(exsss, {20, 26, list_to_integer(Seed)}),
    %% Loading a module makes atoms; a round must not, so every module the rounds reach is loaded first.
    ok = erx_fuzz_warm:closure(?MODULE),
    Levels = length([ok || _ <- lists:seq(1, ?ROUNDS), round_of(reply()) =:= level]),
    case Levels >= ?MIN_LEVELS of
        true -> io:format("fuzz: ~p rounds ok, ~p levels~n", [?ROUNDS, Levels]);
        false -> error({too_few_levels, Levels})
    end.

round_of(Reply) ->
    Atoms = erlang:system_info(atom_count),
    Result = erx_cpufreq_vc:answer(?ARM, Reply),
    erlang:system_info(atom_count) =:= Atoms orelse error({atoms_made, Reply}),
    case {Result, expected(Reply)} of
        {{ok, MHz}, {ok, MHz}} ->
            level;
        {Status, any_status} ->
            is_status(Status) orelse error({not_a_status, Reply, Status}),
            status;
        {Status, Status} ->
            status;
        {Got, Expected} ->
            error({disagrees, Reply, Expected, Got})
    end.

%% What answer/2 must give: the level for a well-formed answer of the clock, unsupported
%% for one of rate 0, {error, malformed} for any other {ok, Bytes}, or any status for the
%% other replies, whose rows the host tests hold.
expected({ok, <<?ARM:32/little, 0:32/little>>}) -> unsupported;
expected({ok, <<?ARM:32/little, Hz:32/little>>}) -> {ok, (Hz + 500000) div 1000000};
expected({ok, _Bytes}) -> {error, malformed};
expected(_Other) -> any_status.

is_status(unsupported) -> true;
is_status({timeout, Ms}) -> is_integer(Ms) andalso Ms > 0;
is_status({error, Reason}) -> lists:member(Reason, [malformed, busy, failed]);
is_status(_) -> false.

reply() ->
    case rand:uniform(10) of
        N when N =< 6 -> {ok, bytes()};
        7 -> {error, lists:nth(rand:uniform(7), [enotsup, eproto, etimedout, ebusy, failed, einval, enomem])};
        8 -> {error, {status, rand:uniform(100) - 50}};
        9 -> ok;
        10 -> {ok, rand:uniform(1 bsl 32)}
    end.

%% An answer for the clock or another, as it is, cut, extended, mutated, or random.
bytes() ->
    Id = case rand:uniform(4) of 1 -> rand:uniform(16) - 1; _ -> ?ARM end,
    Hz = case rand:uniform(5) of 1 -> 0; 2 -> rand:uniform(1 bsl 32) - 1; _ -> 600000000 * rand:uniform(3) end,
    Answer = <<Id:32/little, Hz:32/little>>,
    case rand:uniform(6) of
        1 -> binary:part(Answer, 0, rand:uniform(8) - 1);
        2 -> <<Answer/binary, (rand:bytes(rand:uniform(8)))/binary>>;
        3 -> mutated(Answer);
        4 -> rand:bytes(rand:uniform(16) - 1);
        _ -> Answer
    end.

mutated(Answer) ->
    At = rand:uniform(byte_size(Answer)) - 1,
    <<Before:At/binary, _:8, After/binary>> = Answer,
    <<Before/binary, (rand:uniform(256) - 1):8, After/binary>>.
