%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

%% The counting test of a 4 KiB read (docs/design-storage.md, "Verification and testing")
%% through the SD device process, on the card model (erx_blk_sd_card_model.erl) and the
%% recording stand-in for the device NIF (test/erlang/stand_in/erx_device.erl). The test
%% process runs the device process's callbacks itself, so the stand-in records every call
%% in its dictionary: init/1 identifies the model's card, its reads answering what the model
%% answers each command the card core issues, and then one read of 8 sectors is taken and
%% given its interrupt words one delivery at a time.

-module(erx_blk_sd_read_tests).

-include_lib("eunit/include/eunit.hrl").

%% Present state: card inserted and stable, DAT[3:0] and CMD high, no inhibit.
-define(PRESENT, 16#01ff0000).
-define(CAPABILITIES, 16#052134b4).
-define(VERSION, 16#24020000).
%% The `interrupt` word's command complete, transfer complete and buffer read ready bits
%% (Host Controller 2.2.18, p.76; hw/svd/sdhci/sdhci.svd, DATA_AVAIL).
-define(CC, 16#1).
-define(TC, 16#2).
-define(BRR, 16#20).
%% An R1 in the transfer state, ready for data.
-define(TRAN, 16#900).
-define(BLOCK, 512).

%% 8 FIFO runs of 128 accesses of `data` each and no single access of it, over 10 status
%% events, 8 of them buffer ready; run k is given the k - 1 blocks before it, and the answer,
%% sent at the tenth event, is the last run's result with no join.
four_kib_read_test_() ->
    {timeout, 10, fun four_kib_read/0}.

four_kib_read() ->
    State = identified(),
    Data = << <<(I rem 251):8>> || I <- lists:seq(0, 8 * ?BLOCK - 1) >>,
    Words = [?CC | lists:duplicate(8, ?BRR)] ++ [?TC],
    erx_device:script(#{present => [?PRESENT], interrupt => Words, {resp, 0} => [?TRAN], {resp, 3} => [?TRAN],
                        data => [W || <<W:32/little>> <= Data]}),
    Ref = make_ref(),
    {noreply, Issued} = erx_blk_sd:handle_call({read, current, 0, 8, now_ms()}, {self(), Ref}, State),
    Before = lists:foldl(fun(_, S) -> deliver(S) end, Issued, lists:droplast(Words)),
    ?assertEqual(none, answer(Ref)),
    _ = deliver(Before),
    Answer = answer(Ref),
    Ops = [Op || {_Us, Op} <- erx_device:calls()],
    ?assertEqual(10, length([R || {read, interrupt} = R <- Ops])),
    ?assertEqual(8, length([E || W <- Words, E <- erx_blk_sd_host:decode(W), E =:= buffer_read_ready])),
    ?assertEqual([], [Op || {read, data} = Op <- Ops]),
    Runs = [{Count, Acc} || {read_fifo, data, Count, Acc} <- Ops],
    ?assertEqual(lists:duplicate(8, 128), [Count || {Count, _Acc} <- Runs]),
    ?assertEqual([binary:part(Data, 0, K * ?BLOCK) || K <- lists:seq(0, 7)], [Acc || {_Count, Acc} <- Runs]),
    {_, Last} = lists:last(Runs),
    ?assertEqual({ok, <<Last/binary, (binary:part(Data, 7 * ?BLOCK, ?BLOCK))/binary>>}, Answer),
    ?assertEqual({ok, Data}, Answer).

%% One delivery of the line to the device process.
deliver(State) ->
    {noreply, Next} = erx_blk_sd:handle_info({erx_irq, dev, 0}, State),
    Next.

answer(Ref) ->
    receive {Ref, Reply} -> Reply after 0 -> none end.

%% The device process's state once init/1 has identified the model's card: each command
%% the card core issues answered as the model answers it, a command without data with one
%% word of command complete and transfer complete (a transfer complete it does not await
%% is ignored), a read with command complete, buffer read ready and transfer complete in
%% three words, and its block given at `data`.
identified() ->
    Answers = lists:map(fun interrupts/1, model_answers()),
    Script = lists:foldl(fun({Interrupts, Reads}, Acc) ->
                                 maps:fold(fun(Register, Values, A) ->
                                                   maps:update_with(Register, fun(Old) -> Old ++ Values end, Values, A)
                                           end, Acc, Reads#{interrupt => Interrupts})
                         end, #{}, Answers),
    erx_device:script(Script#{present => [?PRESENT], capabilities => [?CAPABILITIES], slotisr_ver => [?VERSION],
                              {control1, clock_int_stable} => [1], {control0, power_on} => [1]}),
    lists:foreach(fun(_) -> self() ! {erx_irq, dev, 0} end, maps:get(interrupt, Script)),
    {ok, State} = erx_blk_sd:init(#{}),
    ?assertEqual(none, receive {erx_irq, dev, 0} = Left -> Left after 0 -> none end),
    State.

interrupts({response, none}) ->
    {[?CC bor ?TC], #{}};
interrupts({response, [W0, W1, W2, W3]}) ->
    {[?CC bor ?TC], #{{resp, 0} => [W0], {resp, 1} => [W1], {resp, 2} => [W2], {resp, 3} => [W3]}};
interrupts({response, R}) when is_integer(R) ->
    {[?CC bor ?TC], #{{resp, 0} => [R]}};
interrupts({data, R1, Bytes}) ->
    {[?CC, ?BRR, ?TC], #{{resp, 0} => [R1], data => [W || <<W:32/little>> <= Bytes]}}.

%% The model card's answers, in order, to the commands the card core issues to identify it.
model_answers() ->
    {Core, Actions} = erx_blk_sd_card:start(),
    model_answers(Actions, Core, erx_blk_sd_card_model:card(#{busy => 1}), []).

model_answers(Actions, Core, Model, Answers) ->
    case lists:last(Actions) of
        {issue, Step} ->
            {Answer, Next} = erx_blk_sd_card_model:command(Step, Model),
            {Core1, Actions1} = erx_blk_sd_card:step(Core, Answer),
            model_answers(Actions1, Core1, Next, [Answer | Answers]);
        {identified, _Card} ->
            lists:reverse(Answers)
    end.

now_ms() ->
    erlang:monotonic_time(millisecond).
