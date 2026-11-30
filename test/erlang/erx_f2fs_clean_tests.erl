%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_f2fs_clean_tests).
-moduledoc """
EUnit cases for erXos's F2FS cleaner, erx_f2fs_clean (docs/design-f2fs.md,
"The cleaner", and the unit rows of "Unit and property tests"), over core
states built directly from erx_f2fs_format's volumes on a medium held in a
map: a driver that does what the volume does with a step, admitting it by
the room rule, cleaning between requests while erx_f2fs_clean:due/1 says
so and in the foreground when the rule refuses a request, and taking the
checkpoints the cleaner asks for, fills a volume with a few files and
churns them with overwrites. At every format size, and with sections of
1, 2, 4 and 8 segments, every state it adopts leaves need free sections,
no write meets enospc, the cleaner empties victims, no cleaning step moves
more than a segment's 512 blocks, and a fresh mount reads every file's
blocks as last written.
""".

%% A volume re-described with wider sections, for the volume's cleaning
%% cases (erx_f2fs_clean_volume_tests).
-export([wide/2]).

-include_lib("eunit/include/eunit.hrl").
-include("generated/erx_abi.hrl").

-define(BLOCK, 4096).
%% The most needs a step of these tests answers in (erx_f2fs_cached).
-define(ROUNDS, 64).
-define(SEG, 512).
-define(MIB_SECTORS, 2048).
-define(ALLOWANCE, (64 bsl 20)).
-define(WARM_DATA, 1).
%% The blocks one churn write overwrites at most, and the steps one request
%% waits on at most before the driver calls the volume stuck.
-define(RUN, 16).
-define(STEPS, 4096).
%% The cleaning steps the driver runs between two requests at most.
-define(BACKGROUND, 4).
-define(FILES, 4).

%%% The cases

filling_and_churning_at_every_format_size_keeps_need_covered_test_() ->
    [{lists:flatten(io_lib:format("~b MiB", [MiB])), {timeout, 600, fun() -> churned(format(MiB), 1) end}}
     || MiB <- [64, 96]].

filling_and_churning_with_wide_sections_moves_a_segment_a_step_test_() ->
    [{lists:flatten(io_lib:format("~b-segment sections", [S])),
      {timeout, 600, fun() -> churned(wide(format(48 * S + 16), S), S) end}}
     || S <- [1, 2, 4, 8]].

%% A victim never outlives its section's freeing: once its blocks are moved
%% and the checkpoint it asks for commits, the section is free and no
%% victim is in progress, so a log that takes the section and fills it
%% again never makes it the victim of a cleaning that gains nothing; and
%% a section passed over is a candidate again once that commit frees it.
a_victim_ends_with_the_commit_that_frees_it_test() ->
    {Ino, World0} = created(mounted(format(64)), <<"f">>),
    #{state := State0} = World1 = checkpointed(written(World0, Ino, lists:seq(0, ?SEG + 63))),
    [{Section, _} | _] = lists:reverse(lists:keysort(2, erx_f2fs_core:closed(State0))),
    World = World1#{state := erx_f2fs_core:put_victim(State0, Section)},
    {moved, #{state := Emptied, medium := Medium} = Moved} = cleaning(World),
    ?assertEqual({ok, checkpoint}, erx_f2fs_cached:answered(Emptied, fun(B) -> erx_f2fs_clean:step(Emptied, B) end, Medium, ?ROUNDS)),
    #{state := Committed} = checkpointed(Moved),
    ?assert(lists:member(Section, erx_f2fs_core:free_sections(Committed))),
    ?assertEqual(none, erx_f2fs_core:victim(Committed)),
    #{state := Unpassed} = checkpointed(Moved#{state := erx_f2fs_core:pass_over(Emptied, Section)}),
    ?assertEqual({true, []}, {lists:member(Section, erx_f2fs_core:free_sections(Unpassed)),
                              gb_sets:to_list(erx_f2fs_core:passed(Unpassed))}).

%% A data block is live only while the node its summary entry names holds
%% its address at the entry's index: a closed section moves each of its
%% valid blocks, but with every entry of its SSA block naming the slot
%% after its own, no block of it is moved and the step answers that no
%% node holds them, with the state that passes the section over, so the
%% next step does not choose it again.
a_block_is_moved_only_while_its_summary_slot_holds_it_test() ->
    {Ino, World} = created(mounted(format(64)), <<"f">>),
    #{state := State, medium := Medium} = checkpointed(written(World, Ino, lists:seq(0, ?SEG + 63))),
    [{Section, Valid} | _] = lists:reverse(lists:keysort(2, erx_f2fs_core:closed(State))),
    #{superblock := #{ssa_blkaddr := Ssa, segs_per_sec := 1}} = erx_f2fs_core:view(State),
    {ok, #{entries := Entries, entry_type := Type}} = erx_f2fs_codec:summary_block(maps:get(Ssa + Section, Medium)),
    Shifted = erx_f2fs_codec:encode_summary_block([E#{ofs_in_node := I + 1} || #{ofs_in_node := I} = E <- Entries],
                                                  Type),
    Victim = erx_f2fs_core:put_victim(State, Section),
    {ok, {moved, Moved, _Next}} = erx_f2fs_cached:answered(Victim, fun(B) -> erx_f2fs_clean:step(Victim, B) end, Medium, ?ROUNDS),
    ?assertEqual(Valid, length(Moved)),
    Damaged = Medium#{Ssa + Section => Shifted},
    {error, {clean, unowned}, Passed} = erx_f2fs_cached:answered(Victim, fun(B) -> erx_f2fs_clean:step(Victim, B) end, Damaged, ?ROUNDS),
    ?assertEqual({[Section], none}, {gb_sets:to_list(erx_f2fs_core:passed(Passed)), erx_f2fs_core:victim(Passed)}),
    ?assertMatch({ok, _}, erx_f2fs_cached:answered(Passed, fun(B) -> erx_f2fs_clean:step(Passed, B) end, Damaged, ?ROUNDS)).

%% Fills Image's volume to nine tenths of the space it offers with
%% ?FILES files, overwrites twice that space in runs, and checks the
%% driver's findings and a fresh mount's reads.
churned({Partition, _} = Image, S) ->
    #{state := State0} = World0 = mounted(Image),
    #{superblock := #{section_count := Sections, segs_per_sec := S}} = Volume = erx_f2fs_core:view(State0),
    ?assert(Sections > 16),
    Space = erx_f2fs_mount:offered(Volume),
    FileBlocks = Space * 9 div 10 div ?FILES,
    {Inos, World1} = lists:mapfoldl(fun(N, W) -> created(W, <<"f", (integer_to_binary(N))/binary>>) end,
                                    World0, lists:seq(1, ?FILES)),
    World2 = lists:foldl(fun({Ino, First}, W) ->
                                 written(W, Ino, lists:seq(First, min(First + 63, FileBlocks - 1)))
                         end, World1, [{Ino, First} || Ino <- Inos, First <- lists:seq(0, FileBlocks - 1, 64)]),
    Churned = churn(World2#{rand := rand:seed_s(exsss, {S, Sections, 7})}, Inos, FileBlocks, 2 * Space),
    #{medium := Medium, victims := Victims, largest := Largest, model := Model} = checkpointed(Churned),
    ?assert(Victims >= 3),
    ?assert(Largest =< ?SEG),
    {ok, Mounted} = erx_f2fs_cached:mounted(fun(B) -> erx_f2fs_mount:mount(Partition, ?ALLOWANCE, B) end, Medium, ?ROUNDS),
    lists:foreach(fun(Ino) -> read_back(Mounted, Medium, Ino, FileBlocks, Model) end, Inos).

%%% The driver: what the volume does with each step

%% The world after Count overwritten blocks, in runs of up to ?RUN of a
%% random file at a random block.
churn(World, _Inos, _FileBlocks, Count) when Count =< 0 ->
    World;
churn(#{rand := Rand0} = World, Inos, FileBlocks, Count) ->
    {I, Rand1} = rand:uniform_s(length(Inos), Rand0),
    {Length, Rand2} = rand:uniform_s(?RUN, Rand1),
    {First, Rand3} = rand:uniform_s(FileBlocks - Length + 1, Rand2),
    Blocks = lists:seq(First - 1, First + Length - 2),
    churn(written(World#{rand := Rand3}, lists:nth(I, Inos), Blocks), Inos, FileBlocks, Count - Length).

%% The world with file Ino's Blocks written afresh, each a block of a tag
%% one past the tag it held.
written(#{model := Model} = World, Ino, Blocks) ->
    Tagged = [{Block, (maps:get({Ino, Block}, Model, 0) + 1) band 255} || Block <- Blocks],
    Size = (lists:max(Blocks) + 1) * ?BLOCK,
    Step = fun(State, B) ->
                   case erx_f2fs_core:allocate(State, ?WARM_DATA, length(Tagged)) of
                       {ok, Addresses, Claimed} ->
                           Placed = lists:zip([Block || {Block, _} <- Tagged], Addresses),
                           case erx_f2fs_core:write(Claimed, Ino, Placed, Size, 0, B) of
                               {ok, {_Altered, Written}} ->
                                   {ok, {ok, Written, [{A, pattern(Tag)} || {{_, Tag}, A} <- lists:zip(Tagged, Addresses)]}};
                               Other ->
                                   Other
                           end;
                       {error, enospc} ->
                           no_room
                   end
           end,
    {ok, Done} = requested(World, Step, ?STEPS),
    Done#{model := put_all([{{Ino, Block}, Tag} || {Block, Tag} <- Tagged], Model)}.

%% File Name made in the root: its inode's nid and the world after.
created(World, Name) ->
    Step = fun(State, B) ->
                   case erx_f2fs_core:change(State, {create, ?ERX_F2FS_ROOT_INO, Name, regular, 8#644}, 0, B) of
                       {ok, {{made, Nid, _Inode}, _Altered, Made}} -> {ok, {Nid, Made, []}};
                       Other -> Other
                   end
           end,
    requested(World, Step, ?STEPS).

%% Request Step's answer and the world after it, run as the volume runs
%% it, Step answering {ok, {Answer, State, Writes}}: admitted when
%% the state it leaves has room for a step, else tried again once a
%% cleaning step or a checkpoint has made progress; then cleaning between
%% requests while it is due.
requested(_World, _Step, 0) ->
    error(stuck);
requested(#{state := State, medium := Medium} = World, Step, Left) ->
    {Stepped, Scanned} = erx_f2fs_cached:pooled(State, Step, Medium, ?ROUNDS),
    case Stepped of
        {ok, {Answer, Next, Writes}} ->
            case erx_f2fs_core:room(Next, step) of
                true -> {Answer, background(adopted(World, Next, Writes), ?BACKGROUND)};
                false -> requested(cleaned(World#{state := Scanned}), Step, Left - 1)
            end;
        no_room ->
            requested(cleaned(World#{state := Scanned}), Step, Left - 1);
        {error, {space, full}} = Full ->
            error(Full)
    end.

%% Cleaning steps between requests, up to Left, while the cleaner is due
%% and each step has room.
background(World, 0) ->
    World;
background(#{state := State} = World, Left) ->
    case erx_f2fs_clean:due(State) andalso cleaning(World) of
        {moved, Next} -> background(Next, Left - 1);
        _ -> World
    end.

%% The world after one round of foreground cleaning: a cleaning step the
%% rule admits, else a checkpoint; stuck when neither can be taken.
cleaned(#{state := State} = World) ->
    case cleaning(World) of
        {moved, Next} -> Next;
        _ ->
            ?assert(erx_f2fs_core:changed(State)),
            checkpointed(World)
    end.

%% One cleaning step: {moved, World1} when it moved blocks and the rule
%% admits the state it leaves, else what it answered.
cleaning(#{state := State, medium := Medium, victims := Victims, largest := Largest} = World) ->
    case erx_f2fs_cached:answered(State, fun(B) -> erx_f2fs_clean:step(State, B) end, Medium, ?ROUNDS) of
        {ok, {moved, Writes, Next}} ->
            #{nodes := Before} = erx_f2fs_core:charge(State),
            #{nodes := After} = erx_f2fs_core:charge(Next),
            Moved = max(length(Writes), After - Before),
            ?assert(Moved > 0),
            #{counts := Counts} = erx_f2fs_core:view(State),
            ?assertMatch(#{counts := Counts}, erx_f2fs_core:view(Next)),
            case erx_f2fs_core:room(Next, cleaning) of
                true ->
                    Taken = case erx_f2fs_core:victim(Next) =:= erx_f2fs_core:victim(State) of
                                true -> 0;
                                false -> 1
                            end,
                    {moved, (adopted(World, Next, Writes))#{victims := Victims + Taken,
                                                             largest := max(Largest, Moved)}};
                false ->
                    refused
            end;
        {ok, Answer} ->
            Answer
    end.

%% The world with State adopted once Writes are on the medium; every state
%% adopted leaves need free sections.
adopted(#{medium := Medium} = World, State, Writes) ->
    ?assert(length(erx_f2fs_core:free_sections(State)) >= erx_f2fs_plan:need(State)),
    World#{medium := put_all(Writes, Medium), state := State}.

checkpointed(#{state := State, medium := Medium} = World) ->
    {ok, Plan, Committed} = erx_f2fs_cached:answered(State, fun(B) -> erx_f2fs_plan:checkpoint(State, ordinary, B) end, Medium, ?ROUNDS),
    adopted(World, Committed, lists:append(Plan)).

%%% Volumes

format(MiB) ->
    Sectors = MiB * ?MIB_SECTORS,
    {ok, Plan} = erx_f2fs_format:plan(#{start => ?ERX_MEDIUM_DATA_START, sectors => Sectors},
                                      #{version => 16#2468ace1, uuid => binary:copy(<<16#5a>>, 16),
                                        time => 1700000000}),
    {Sectors div 8, maps:from_list(lists:append(Plan))}.

%% A volume re-described with sections of S segments, as another writer
%% may leave one: only its superblock and copy change, the main area
%% trimmed to whole sections.
wide(Image, 1) ->
    Image;
wide({Partition, Medium}, S) ->
    {ok, #{segment_count_main := Segments} = Super} = erx_f2fs_codec:superblock(maps:get(0, Medium)),
    Block = erx_f2fs_codec:encode_superblock(Super#{segs_per_sec := S, section_count := Segments div S,
                                                    segment_count_main := Segments div S * S}),
    {Partition, Medium#{0 => Block, 1 => Block}}.

%% Image mounted read-write and its mount checkpoint taken.
mounted({Partition, Medium}) ->
    {ok, Mounted} = erx_f2fs_cached:mounted(fun(B) -> erx_f2fs_mount:mount(Partition, ?ALLOWANCE, B) end, Medium, ?ROUNDS),
    {ok, State} = erx_f2fs_cached:answered(Mounted, fun(B) -> erx_f2fs_core:state(Mounted, B) end, Medium, ?ROUNDS),
    checkpointed(#{medium => Medium, state => State, model => #{}, rand => none, victims => 0, largest => 0}).

%% Each of file Ino's blocks, read through a fresh mount, as last written.
read_back(Mounted, Medium, Ino, FileBlocks, Model) ->
    {ok, Inode} = erx_f2fs_cached:answered(Mounted, fun(B) -> erx_f2fs_core:inode(Mounted, Ino, B) end, Medium, ?ROUNDS),
    {ok, Bytes} = erx_f2fs_cached:answered(Mounted, fun(B) -> erx_f2fs_core:read(Mounted, Inode, 0, FileBlocks * ?BLOCK, B) end, Medium, ?ROUNDS),
    Read = [Block || <<Block:?BLOCK/binary>> <= Bytes],
    Expected = [pattern(maps:get({Ino, Block}, Model)) || Block <- lists:seq(0, FileBlocks - 1)],
    ?assertEqual(FileBlocks, length(Read)),
    ?assert(Read =:= Expected).

%% The block of a tag: a byte repeated, one binary per tag, so the medium
%% shares them.
pattern(Tag) ->
    Key = {?MODULE, pattern, Tag},
    case persistent_term:get(Key, none) of
        none ->
            Block = binary:copy(<<Tag>>, ?BLOCK),
            persistent_term:put(Key, Block),
            Block;
        Block ->
            Block
    end.

%% Map with each {Key, Value} of Pairs put in it: one put each, where a
%% merge would copy the medium on every write.
put_all(Pairs, Map) -> lists:foldl(fun({Key, Value}, M) -> M#{Key => Value} end, Map, Pairs).
