%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_cpufreq_vc_tests).
-moduledoc """
erx_cpufreq_vc:answer/2, each row of its table in docs/design-frequency.md
("Setting a level"), one reply each, for the firmware's `arm` clock, id 3.
""".

-include_lib("eunit/include/eunit.hrl").

-define(ARM, 3).

answer_rows_test() ->
    ?assertEqual({ok, 1500}, answer({ok, <<?ARM:32/little, 1500000000:32/little>>})),
    ?assertEqual({ok, 600}, answer({ok, <<?ARM:32/little, 600499999:32/little>>})),
    ?assertEqual({ok, 601}, answer({ok, <<?ARM:32/little, 600500000:32/little>>})),
    ?assertEqual(unsupported, answer({ok, <<?ARM:32/little, 0:32/little>>})),
    ?assertEqual(unsupported, answer({error, enotsup})),
    ?assertEqual({error, malformed}, answer({error, eproto})),
    ?assertEqual({timeout, 1000}, answer({error, etimedout})),
    ?assertEqual({error, busy}, answer({error, ebusy})),
    ?assertEqual({error, failed}, answer({error, failed})).

another_clocks_answer_test() ->
    ?assertEqual({error, malformed}, answer({ok, <<4:32/little, 1500000000:32/little>>})).

answer_of_other_than_eight_bytes_test() ->
    Answer = <<?ARM:32/little, 1500000000:32/little>>,
    [?assertEqual({error, malformed}, answer({ok, Bytes}))
     || Bytes <- [<<>>, binary:part(Answer, 0, 7), <<Answer/binary, 0>>, <<Answer/binary, Answer/binary>>]].

answer(Reply) -> erx_cpufreq_vc:answer(?ARM, Reply).
