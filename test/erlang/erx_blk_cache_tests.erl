%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

%% EUnit cases of erx_blk_cache, the metadata cache (docs/design-storage.md, "The metadata
%% cache"): a model run against a fake medium, the charge against ETS's own report, a walk
%% that passes through probation, a step kind gone after its trim, the cost of a hit in
%% ETS calls, and the tables' privacy. Each has the seeded fault of
%% test/host/erx_blk_cache_test.rb that must fail it.
-module(erx_blk_cache_tests).

-include_lib("eunit/include/eunit.hrl").

-define(BLOCK, 4096).
%% A first byte of 255 is what the test kinds' decoders refuse.
-define(BAD, 255).

%% Two metadata kinds and a step kind, each decoding a block to a different form.
kinds() ->
    #{meta => {metadata, fun(<<?BAD, _/binary>>) -> {error, bad}; (<<Tag, _/binary>>) -> {ok, {tag, Tag}} end},
      other => {metadata, fun(<<_, Second, _/binary>>) -> {ok, {second, Second}} end},
      data => {step, fun(Bytes) -> {ok, byte_size(Bytes)} end},
      raw => {metadata, fun(Bytes) -> {ok, Bytes} end},
      big => {metadata, fun(<<Tag, _/binary>>) -> {ok, lists:seq(Tag, Tag + 999)} end}}.

new(ShareBlocks) -> erx_blk_cache:new(#{kinds => kinds(), share => ShareBlocks * ?BLOCK}).

block(Tag, Second) -> <<Tag, Second, 0:((?BLOCK - 2) * 8)>>.

decode(Kind, Bytes) ->
    {_, Decoder} = maps:get(Kind, kinds()),
    Decoder(Bytes).

%% The cache's form of Kind at Address, read from Medium on a miss: the form, and the
%% reads made, 0 or 1.
read(Cache, Medium, Address, Kind) ->
    case erx_blk_cache:form(Cache, Address, Kind) of
        miss ->
            erx_blk_cache:admit(Cache, {Address, Kind}, maps:get(Address, Medium)),
            {erx_blk_cache:form(Cache, Address, Kind), 1};
        Form ->
            {Form, 0}
    end.

%% The two tables this process made for a cache, as ETS lists them.
tables() ->
    [T || T <- ets:all(), lists:member(ets:info(T, name), [erx_blk_cache_entries, erx_blk_cache_order]),
          ets:info(T, owner) =:= self()].

%%% A model run

%% Random reads, writes, discards and trims over 32 addresses through a cache of 8 blocks:
%% after every step each entry's bytes are the medium's and each form its decoder's
%% answer for them, and the charge is the blocks' bytes and the tables' memory; after
%% every trim it is within the share.
model_run_test() ->
    rand:seed(exsss, {1, 2, 3}),
    Cache = new(8),
    Medium = maps:from_list([{A, block(A rem 7, 0)} || A <- lists:seq(0, 31)]),
    lists:foldl(fun(_, M) -> model_step(Cache, M) end, Medium, lists:seq(1, 2000)).

model_step(Cache, Medium) ->
    Address = rand:uniform(32) - 1,
    Kind = lists:nth(rand:uniform(3), [meta, other, data]),
    Next = case rand:uniform(10) of
               N when N =< 5 ->
                   read(Cache, Medium, Address, Kind),
                   Medium;
               N when N =< 8 ->
                   %% A write's block arrives as part of its run.
                   Bytes = block(rand:uniform(256) - 1, rand:uniform(256) - 1),
                   <<_:?BLOCK/binary, Written:?BLOCK/binary>> = <<0:(?BLOCK * 8), Bytes/binary>>,
                   erx_blk_cache:written(Cache, Address, Kind, Written),
                   Medium#{Address := Bytes};
               9 ->
                   Count = rand:uniform(4),
                   erx_blk_cache:discarded(Cache, Address, Count),
                   maps:merge(Medium, maps:from_list([{A, block(0, 0)} || A <- lists:seq(Address, Address + Count - 1),
                                                                          is_map_key(A, Medium)]));
               10 ->
                   erx_blk_cache:trim(Cache),
                   ?assert(erx_blk_cache:charge(Cache) =< 8 * ?BLOCK),
                   Medium
           end,
    Entries = erx_blk_cache:entries(Cache),
    [begin
         ?assertEqual(maps:get(A, Next), Bytes),
         [?assertEqual(decode(K, Bytes), Form) || K := Form <- Forms]
     end || {A, Bytes, Forms} <- Entries],
    Words = lists:sum([ets:info(T, memory) || T <- tables()]),
    ?assertEqual(lists:sum([byte_size(B) || {_, B, _} <- Entries]) + Words * erlang:system_info(wordsize),
                 erx_blk_cache:charge(Cache)),
    Next.

%%% Scans

%% A block in use, used in two steps so it is protected, is read once while walks of ten
%% times the share, each block in a step of its own, pass between its later uses.
walk_passes_through_probation_test() ->
    Cache = new(16),
    Hot = 1000000,
    Medium = maps:from_list([{A, block(1, 0)} || A <- [Hot | lists:seq(0, 159)]]),
    Reads = lists:sum([begin
                           {_, Read} = read(Cache, Medium, Hot, meta),
                           erx_blk_cache:trim(Cache),
                           read(Cache, Medium, Hot, meta),
                           erx_blk_cache:trim(Cache),
                           [begin read(Cache, Medium, A, meta), erx_blk_cache:trim(Cache) end
                            || A <- lists:seq(0, 159)],
                           Read
                       end || _ <- lists:seq(1, 5)]),
    ?assertEqual(1, Reads).

%% Forms far larger than their blocks still leave probation room: protected is held to its
%% part of the share by weight, so each new block used in two steps is read once.
large_forms_leave_probation_room_test() ->
    Cache = erx_blk_cache:new(#{kinds => kinds(), share => 100 * 1024}),
    Medium = maps:from_list([{A, block(A, 0)} || A <- lists:seq(1, 10)]),
    Reads = lists:sum([begin
                           {_, First} = read(Cache, Medium, A, big),
                           erx_blk_cache:trim(Cache),
                           {_, Second} = read(Cache, Medium, A, big),
                           erx_blk_cache:trim(Cache),
                           First + Second
                       end || A <- lists:seq(1, 10)]),
    ?assertEqual(10, Reads).

%% A step kind's block is gone after the trim that ends its step.
step_block_leaves_at_trim_test() ->
    Cache = new(16),
    Medium = #{7 => block(1, 2)},
    ?assertEqual({{ok, ?BLOCK}, 1}, read(Cache, Medium, 7, data)),
    ?assertEqual({ok, ?BLOCK}, erx_blk_cache:form(Cache, 7, data)),
    erx_blk_cache:trim(Cache),
    ?assertEqual(miss, erx_blk_cache:form(Cache, 7, data)).

%% A refused decode is the form until the next trim, and then the block is read again.
failure_leaves_at_trim_test() ->
    Cache = new(16),
    Medium = #{3 => block(?BAD, 0)},
    ?assertEqual({{error, bad}, 1}, read(Cache, Medium, 3, meta)),
    ?assertEqual({error, bad}, erx_blk_cache:form(Cache, 3, meta)),
    erx_blk_cache:trim(Cache),
    ?assertEqual(miss, erx_blk_cache:form(Cache, 3, meta)).

%% A written block has no form until its first use, which decodes the written bytes.
written_block_decodes_at_first_use_test() ->
    Cache = new(16),
    erx_blk_cache:admit(Cache, {5, meta}, block(1, 0)),
    erx_blk_cache:written(Cache, 5, meta, block(2, 9)),
    ?assertEqual([{5, block(2, 9), #{}}], erx_blk_cache:entries(Cache)),
    ?assertEqual({ok, {second, 9}}, erx_blk_cache:form(Cache, 5, other)),
    ?assertEqual({ok, {tag, 2}}, erx_blk_cache:form(Cache, 5, meta)).

%% A block that arrives as part of a run is copied before it is decoded, so neither it nor
%% a form referring into it keeps the run alive.
admitted_block_keeps_no_run_alive_test() ->
    Cache = new(16),
    <<_:?BLOCK/binary, Block:?BLOCK/binary, _/binary>> = binary:copy(<<0:(16 * ?BLOCK * 8)>>),
    erx_blk_cache:admit(Cache, {1, raw}, Block),
    {ok, Form} = erx_blk_cache:form(Cache, 1, raw),
    [{1, Bytes, _}] = erx_blk_cache:entries(Cache),
    ?assertEqual([?BLOCK, ?BLOCK], [binary:referenced_byte_size(B) || B <- [Bytes, Form]]).

%%% A hit's cost

%% 1,000 hits on a protected entry make one lookup of the entry and one move in the order
%% each, counted by call counts on the ets functions the module calls.
hit_cost_test() ->
    Cache = new(16),
    erx_blk_cache:admit(Cache, {1, meta}, block(1, 0)),
    erx_blk_cache:trim(Cache),
    %% A use in a later step than the read promotes it.
    {ok, _} = erx_blk_cache:form(Cache, 1, meta),
    Counted = [{ets, lookup, 2}, {ets, lookup_element, 3}, {ets, insert, 2}, {ets, delete, 2},
               {ets, update_element, 3}],
    [erlang:trace_pattern(MFA, true, [call_count]) || MFA <- Counted],
    [{ok, {tag, 1}} = erx_blk_cache:form(Cache, 1, meta) || _ <- lists:seq(1, 1000)],
    Counts = [{F, element(2, erlang:trace_info(MFA, call_count))} || {_, F, _} = MFA <- Counted],
    [erlang:trace_pattern(MFA, false, [call_count]) || MFA <- Counted],
    ?assertEqual([{lookup, 1000}, {lookup_element, 0}, {insert, 1000}, {delete, 1000},
                  {update_element, 1000}], Counts).

%%% Privacy

%% A cache made by one process cannot be read by another.
other_process_is_refused_test() ->
    Cache = new(16),
    erx_blk_cache:admit(Cache, {1, meta}, block(1, 0)),
    Self = self(),
    spawn(fun() ->
                  Answer = try erx_blk_cache:form(Cache, 1, meta) catch error:Reason -> {error, Reason} end,
                  Self ! {read, Answer}
          end),
    receive {read, Answer} -> ?assertEqual({error, badarg}, Answer) end.
