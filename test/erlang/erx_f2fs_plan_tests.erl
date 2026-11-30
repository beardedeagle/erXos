%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_f2fs_plan_tests).
-moduledoc """
EUnit cases for erXos's F2FS volume state and checkpoint plan
(docs/design-f2fs.md, "The volume state", "Allocation", "Checkpoints" and
"Read-write mounts: the mount checkpoint"): mounting read-write and
committing an unchanged tree, over erx_f2fs_format's fresh volume and the
corpus images that mount read-write, some with sections of two segments,
gives a checkpoint erXos's own mount accepts, its table copies flipped
exactly where it wrote, and repeated cycles stay valid. After every commit
the six current segments lie in six sections, the free set holds no
section with a durable block, and every main-area block written lies in a
section free at the last commit or past its log's next block. Every crash
state at the plan's phase boundaries, under a device that honours flushes
and writes a sector whole or not at all, mounts to the old checkpoint or
the new one. set_node keeps the counters and i_blocks through creating,
moving and freeing nodes, and a dirty dentry block goes to the warm data
log. A write stays within the space the volume offers, and the room
rule bounds the epoch by the matching blocks the walk passes. An unmount
checkpoint sets UMOUNT and carries the node logs' summaries, which an
ordinary one does not.
""".

-include_lib("eunit/include/eunit.hrl").
-include("generated/erx_abi.hrl").

-define(BLOCK, 4096).
%% The most needs a step of these tests answers in (erx_f2fs_cached).
-define(ROUNDS, 16).
-define(SECTOR, 512).
-define(SEG, 512).
-define(MIB_SECTORS, 2048).
-define(ALLOWANCE, (64 bsl 20)).
%% A 4 GiB partition.
-define(SECTORS, (4096 * ?MIB_SECTORS)).
-define(WARM_DATA, 1).
-define(WARM_NODE, 4).
-define(COLD_NODE, 5).

%%% The medium: blocks by address, zeros where nothing was written

fresh() ->
    Geometry = #{start => ?ERX_MEDIUM_DATA_START, sectors => ?SECTORS},
    {ok, Plan} = erx_f2fs_format:plan(Geometry, #{version => 16#2468ace1, uuid => binary:copy(<<16#5a>>, 16),
                                                  time => 1700000000}),
    {?SECTORS div 8, written(#{}, Plan)}.

%% The fresh volume re-described with sections of two segments, as another
%% writer may leave one: only its superblock and copy change, the main area
%% trimmed to whole sections, so each pair of its six logs, in segments 0
%% to 5, shares a section.
wide({Partition, Medium}) ->
    {ok, #{segment_count_main := Segments} = Super} = erx_f2fs_codec:superblock(maps:get(0, Medium)),
    Block = erx_f2fs_codec:encode_superblock(Super#{segs_per_sec := 2, section_count := Segments div 2,
                                                    segment_count_main := Segments div 2 * 2}),
    {Partition, Medium#{0 => Block, 1 => Block}}.

written(Medium, Plan) ->
    lists:foldl(fun({Address, Block}, M) -> M#{Address => Block} end, Medium, lists:append(Plan)).

mount({Partition, Medium}) ->
    erx_f2fs_cached:mounted(fun(Blocks) -> erx_f2fs_mount:mount(Partition, ?ALLOWANCE, Blocks) end, Medium, ?ROUNDS).

state(Mounted, Medium) ->
    {ok, State} = erx_f2fs_cached:answered(Mounted, fun(Blocks) -> erx_f2fs_core:state(Mounted, Blocks) end, Medium, ?ROUNDS),
    State.

checkpoint(State, Medium) -> checkpoint(State, ordinary, Medium).

checkpoint(State, Kind, Medium) ->
    {ok, Plan, Committed} = erx_f2fs_cached:answered(State, fun(Blocks) -> erx_f2fs_plan:checkpoint(State, Kind, Blocks) end, Medium, ?ROUNDS),
    {Plan, Committed}.

%% The root's names, as a mount of Medium lists them.
names(Mounted, Medium) ->
    #{root := Root} = Mounted,
    {ok, {Entries, done}} = erx_f2fs_cached:answered(Mounted, fun(Blocks) -> erx_f2fs_core:readdir(Mounted, Root, 0, Blocks) end, Medium, ?ROUNDS),
    lists:sort([Name || #{name := Name} <- Entries]).

%%% Mount and commit cycles

fresh_volumes_commit_and_remount_test_() ->
    {timeout, 300, ?_test(cycles(fresh(), 4))}.

corpus_images_commit_and_remount_test_() ->
    {timeout, 600,
     fun() ->
             Writable = [Image || Pin <- erx_f2fs_corpus:pins(os:getenv("ERX_DEPS_LOCK")),
                                  Image <- [corpus_image(Pin)],
                                  {ok, #{mode := read_write}} <- [mount(Image)]],
             ?assertMatch([_, _ | _], Writable),
             [cycles(Image, 3) || Image <- Writable]
     end}.

corpus_image(Pin) ->
    {ok, Image} = erx_f2fs_corpus:image(Pin, erx_f2fs_corpus:fetched(os:getenv("ERX_F2FS_CORPUS"), Pin)),
    Partition = byte_size(Image) div ?BLOCK,
    {Partition, maps:from_list([{A, binary:part(Image, A * ?BLOCK, ?BLOCK)}
                                || A <- lists:seq(0, Partition - 1)])}.

cycles(_Image, 0) -> ok;
cycles({Partition, Medium} = Image, N) ->
    {ok, #{checkpoint := Old} = Mounted} = mount(Image),
    State = state(Mounted, Medium),
    {Plan, Committed} = checkpoint(State, Medium),
    check_plan(Mounted, State, Plan, Committed),
    crash_states(Image, Mounted, Plan),
    After = written(Medium, Plan),
    {ok, #{checkpoint := New} = Remounted} = mount({Partition, After}),
    ?assertEqual(maps:get(checkpoint_ver, Old) + 1, maps:get(checkpoint_ver, New)),
    ?assertEqual(names(Mounted, Medium), names(Remounted, After)),
    ?assertEqual(maps:with([valid_block_count, valid_node_count, valid_inode_count], Old),
                 maps:with([valid_block_count, valid_node_count, valid_inode_count], New)),
    ?assertNotEqual(maps:get(pack, Mounted), maps:get(pack, Remounted)),
    cycles({Partition, After}, N - 1).

%% The properties of one commit: six logs in six sections, a free set
%% clear of the new durable view, writes only into what was free or past a
%% log's next block, and table copies flipped exactly where written.
check_plan(#{superblock := #{segs_per_sec := S, main_blkaddr := Main} = Super,
             checkpoint := Old},
           Before, [_Body, [_Last]] = Plan, Committed) ->
    Section = fun(A) -> (A - Main) div ?SEG div S end,
    #{volume := #{sit := Sit, checkpoint := New}} = erx_f2fs_core:epoch(Committed),
    Logs = erx_f2fs_core:logs(Committed),
    ?assertEqual(6, length(lists:usort([Section(A) || A <- Logs]))),
    Durable = lists:usort([Section(lists:nth(?WARM_NODE + 1, Logs)) |
                           [Segno div S || {Segno, #{valid_blocks := V}}
                                               <- lists:enumerate(0, tuple_to_list(Sit)), V > 0]]),
    ?assertEqual([], ordsets:intersection(Durable, erx_f2fs_core:free_sections(Committed))),
    Free = erx_f2fs_core:free_sections(Before),
    Positions = erx_f2fs_core:logs(Before),
    MainWrites = [A || {A, _} <- lists:append(Plan), A >= Main],
    ?assertEqual([], [A || A <- MainWrites, not lists:member(Section(A), Free),
                           not lists:any(fun(P) -> Section(P) =:= Section(A) andalso A >= P end,
                                         Positions)]),
    lists:foreach(fun(Table) -> check_flips(Table, Super, Old, New, lists:append(Plan)) end, [nat, sit]).

check_flips(Table, Super, Old, New, Writes) ->
    Key = #{nat => nat_version_bitmap, sit => sit_version_bitmap},
    OldBits = maps:get(maps:get(Table, Key), Old),
    NewBits = maps:get(maps:get(Table, Key), New),
    Flipped = [I || I <- lists:seq(0, bit_size(OldBits) - 1),
                    erx_f2fs_codec:bit(OldBits, I) =/= erx_f2fs_codec:bit(NewBits, I)],
    Addresses = maps:from_list([{A, ok} || {A, _} <- Writes]),
    Written = [I || I <- lists:seq(0, bit_size(OldBits) - 1),
                    is_map_key(erx_f2fs_codec:current_block(Table, Super, New, I), Addresses)],
    ?assertEqual(Written, Flipped).

%%% Crash states

%% Every crash state at the plan's phase boundaries mounts to the old
%% checkpoint or the new one with the same root: each phase's blocks over
%% the medium of the phases before it, any of its sectors landed, sampled
%% as none, all, all but each one block, each block torn in half, and
%% random subsets of whole blocks and sectors.
crash_states({Partition, Medium}, #{checkpoint := Old} = Mounted, Plan) ->
    rand:seed(exsss, {16#c2a5, 7, length(lists:append(Plan))}),
    {ok, #{checkpoint := New}} = mount({Partition, written(Medium, Plan)}),
    Versions = [maps:get(checkpoint_ver, C) || C <- [Old, New]],
    Names = names(Mounted, Medium),
    lists:foldl(
      fun(Phase, Prefix) ->
              [begin
                   Crashed = written(Prefix, [Landed]),
                   case mount({Partition, Crashed}) of
                       {ok, #{checkpoint := #{checkpoint_ver := V}} = Got} ->
                           ?assert(lists:member(V, Versions)),
                           ?assertEqual(Names, names(Got, Crashed));
                       Failed ->
                           ?assertEqual({landed, length(Landed), ok}, {landed, length(Landed), Failed})
                   end
               end || Landed <- landings(Phase, Prefix)],
              written(Prefix, [Phase])
      end, Medium, Plan).

landings(Phase, Medium) ->
    Torn = fun({A, Block}) ->
                   OldBlock = maps:get(A, Medium, <<0:(?BLOCK * 8)>>),
                   {A, <<(binary:part(Block, 0, ?BLOCK div 2))/binary,
                         (binary:part(OldBlock, ?BLOCK div 2, ?BLOCK div 2))/binary>>}
           end,
    Sectors = fun({A, Block}) ->
                      OldBlock = maps:get(A, Medium, <<0:(?BLOCK * 8)>>),
                      {A, << <<(case rand:uniform(2) of
                                    1 -> binary:part(Block, I * ?SECTOR, ?SECTOR);
                                    2 -> binary:part(OldBlock, I * ?SECTOR, ?SECTOR)
                                end)/binary>> || I <- lists:seq(0, ?BLOCK div ?SECTOR - 1) >>}
              end,
    [[], Phase] ++
        [Phase -- [Write] || Write <- Phase] ++
        [[Torn(Write) | Phase -- [Write]] || Write <- Phase] ++
        [[case rand:uniform(3) of
              1 -> Write;
              2 -> Sectors(Write);
              3 -> Torn(Write)
          end || Write <- Phase, rand:uniform(2) =:= 1] || _ <- lists:seq(1, 8)].

%%% The log positions at mount

a_read_only_mount_gets_no_writable_state_test() ->
    Image = fresh(),
    {ok, Mounted} = mount(Image),
    ?assertEqual({error, {mode, read_only}},
                 erx_f2fs_core:state(Mounted#{mode := {read_only, [{section_count, 16}]}}, erx_f2fs_cached:cache(Mounted))).

%% A block live in a later segment of the warm node log's section moves the
%% log past it, here to a free section, since the segment it would resume
%% in holds a live block whose summary only its SSA block has; a footprint
%% block there moves it to the block after, in that segment. The volume is
%% the wide one, its cold node log, which shares the warm node log's
%% section, moved to a section of its own.
a_log_resumes_past_the_durable_blocks_of_its_whole_section_test() ->
    {_, Medium} = Image = wide(fresh()),
    {ok, #{superblock := #{main_blkaddr := Main, segs_per_sec := 2}, sit := Sit,
           logs := Shared} = Wide} = mount(Image),
    {?COLD_NODE, _, 0, Alloc} = lists:keyfind(?COLD_NODE, 1, Shared),
    Logs = lists:keyreplace(?COLD_NODE, 1, Shared, {?COLD_NODE, 2 * ?COLD_NODE, 0, Alloc}),
    Mounted = Wide#{logs := Logs},
    {?WARM_NODE, Segno, 1, _} = lists:keyfind(?WARM_NODE, 1, Logs),
    Later = Segno + 1,
    Entry = element(Later + 1, Sit),
    Live = Mounted#{sit := setelement(Later + 1, Sit, Entry#{valid_blocks := 1, type := ?WARM_NODE,
                                                            valid_map := <<0:7, 1:1, 0:504>>})},
    Moved = lists:nth(?WARM_NODE + 1, erx_f2fs_core:logs(state(Live, Medium))),
    ?assertNotEqual(Segno div 2, (Moved - Main) div ?SEG div 2),
    ?assertEqual(0, (Moved - Main) rem (2 * ?SEG)),
    Walked = Mounted#{footprint := [Main + Later * ?SEG + 3]},
    ?assertEqual(Main + Later * ?SEG + 4,
                 lists:nth(?WARM_NODE + 1, erx_f2fs_core:logs(state(Walked, Medium)))).

%% A log the checkpoint leaves in an empty segment whose SIT type is
%% another log's, as a checkpoint another writer left may, gives the
%% segment its own type when it resumes there, so the root the mount
%% checkpoint writes into it is counted as a node and the medium mounts
%% again. The volume is the fresh one, its warm node log moved to the
%% first empty segment typed for data that no log holds.
a_log_resumed_in_a_segment_of_another_type_gives_it_its_own_test_() ->
    {timeout, 60, fun resumed_in_another_type/0}.

resumed_in_another_type() ->
    {Partition, Medium} = Image = fresh(),
    {ok, #{sit := Sit, logs := Logs, root := Root} = Fresh} = mount(Image),
    Held = [Segno || {_, Segno, _, _} <- Logs],
    [Segno | _] = [S || S <- lists:seq(0, tuple_size(Sit) - 1), not lists:member(S, Held),
                        #{valid_blocks := 0, type := Type} <- [element(S + 1, Sit)],
                        Type < ?ERX_F2FS_LOG_HOT_NODE],
    {?WARM_NODE, _, _, Alloc} = lists:keyfind(?WARM_NODE, 1, Logs),
    Mounted = Fresh#{logs := lists:keyreplace(?WARM_NODE, 1, Logs, {?WARM_NODE, Segno, 0, Alloc})},
    #{footer := #{ino := Ino}} = Root,
    State = erx_f2fs_core:put_node(state(Mounted, Medium), Ino, {inode, Root}),
    {Plan, _Committed} = checkpoint(State, Medium),
    Remounted = mount({Partition, written(Medium, Plan)}),
    ?assertMatch({ok, #{}}, Remounted),
    {ok, #{sit := After}} = Remounted,
    ?assertMatch(#{type := ?WARM_NODE, valid_blocks := 1}, element(Segno + 1, After)).

%%% set_node, set_slot and the dirty blocks

%% Creating a direct, an indirect and an xattr node of the root, writing
%% them at a checkpoint and freeing one keeps valid_node_count,
%% valid_block_count and the root's i_blocks equal to a recount, and every
%% crash state of each checkpoint mounts to one of its two sides.
set_node_keeps_every_count_a_node_is_in_test_() ->
    {timeout, 120, fun set_node_counts/0}.

set_node_counts() ->
    {Partition, Medium} = Image = fresh(),
    {ok, #{root := Root, checkpoint := Header} = Mounted} = mount(Image),
    Root3 = ?ERX_F2FS_ROOT_INO,
    Footer = fun(Nid, Offset) -> #{nid => Nid, ino => Root3, flag => Offset bsl ?ERX_F2FS_NODE_MARK_BITS,
                                   cp_ver => 0, next_blkaddr => 0} end,
    Nodes = [{4, {direct, lists:duplicate(?ERX_F2FS_ADDRS_PER_BLOCK, 0), Footer(4, 1)}},
             {5, {indirect, lists:duplicate(?ERX_F2FS_NIDS_PER_BLOCK, 0), Footer(5, 3)}},
             {6, {direct, lists:duplicate(?ERX_F2FS_ADDRS_PER_BLOCK, 0),
                  Footer(6, ?ERX_F2FS_XATTR_NODE_OFFSET)}}],
    Created = lists:foldl(
                fun({Nid, Value}, S) ->
                        S1 = erx_f2fs_core:put_node(S, Nid, Value),
                        {ok, S2} = erx_f2fs_cached:answered(S1, fun(B) -> erx_f2fs_core:set_node(S1, Nid, Root3, ?ERX_F2FS_NEW_ADDR, B)
                                        end, Medium, ?ROUNDS),
                        S2
                end, erx_f2fs_core:put_node(state(Mounted, Medium), Root3, {inode, Root}), Nodes),
    expect_counts(Created, Header, 3, 2 + 3),
    %% A dirty node freed is gone: no checkpoint writes it back.
    {ok, Dropped} = erx_f2fs_cached:answered(Created, fun(B) -> erx_f2fs_core:set_node(Created, 6, Root3, ?ERX_F2FS_NULL_ADDR, B) end,
                         Medium, ?ROUNDS),
    expect_counts(Dropped, Header, 2, 2 + 2),
    {DroppedPlan, _} = checkpoint(Dropped, Medium),
    ?assertEqual(3, length([A || {A, _} <- hd(DroppedPlan), A >= main(Mounted)])),
    {Plan, Committed} = checkpoint(Created, Medium),
    crash_states(Image, Mounted, Plan),
    check_plan(Mounted, Created, Plan, Committed),
    expect_counts(Committed, Header, 3, 2 + 3),
    ?assertEqual([], [A || {A, _} <- hd(Plan), A >= main(Mounted), not in_log(A, Created, Committed)]),
    After = written(Medium, Plan),
    {ok, #{root := #{i_blocks := 5}} = Remounted} = mount({Partition, After}),
    Freed0 = erx_f2fs_core:put_node(state(Remounted, After), Root3, {inode, maps:get(root, Remounted)}),
    {ok, Freed} = erx_f2fs_cached:answered(Freed0, fun(B) -> erx_f2fs_core:set_node(Freed0, 5, Root3, ?ERX_F2FS_NULL_ADDR, B) end, After, ?ROUNDS),
    expect_counts(Freed, Header, 2, 2 + 2),
    {Plan2, Committed2} = checkpoint(Freed, After),
    crash_states({Partition, After}, Remounted, Plan2),
    {ok, #{root := #{i_blocks := 4}, checkpoint := #{valid_node_count := 3}}} =
        mount({Partition, written(After, Plan2)}),
    expect_counts(Committed2, Header, 2, 2 + 2).

%% The counters Created nodes past the format's and the root's i_blocks.
expect_counts(State, #{valid_block_count := Blocks, valid_node_count := Nodes, valid_inode_count := Inodes},
              Created, IBlocks) ->
    #{counts := Counts, nodes := Dirty} = erx_f2fs_core:epoch(State),
    ?assertEqual(#{valid_block_count => Blocks + Created, valid_node_count => Nodes + Created,
                   valid_inode_count => Inodes}, Counts),
    case lists:keyfind(?ERX_F2FS_ROOT_INO, 1, Dirty) of
        {_, {inode, #{i_blocks := Got}}} -> ?assertEqual(IBlocks, Got);
        false -> ok
    end.

main(#{superblock := #{main_blkaddr := Main}}) -> Main.

%% Whether A lies in the warm node or warm data log, at or past its next
%% block before the plan and before its next block after it.
in_log(A, Before, After) ->
    lists:any(fun(Type) ->
                      From = lists:nth(Type + 1, erx_f2fs_core:logs(Before)),
                      To = lists:nth(Type + 1, erx_f2fs_core:logs(After)),
                      A >= From andalso A < To
              end, [?WARM_DATA, ?WARM_NODE]).

%% The root's dentry block, dirty, goes to the warm data log and its slot
%% follows it; its old block's section stays out of the free set, and the
%% other four logs keep their places.
a_dirty_dentry_block_goes_to_the_warm_data_log_test() ->
    {Partition, Medium} = Image = fresh(),
    {ok, #{root := #{addresses := <<Old:32/little, _/binary>>} = Root, checkpoint := Header} = Mounted} = mount(Image),
    {ok, Dentries} = erx_f2fs_codec:dentry_block(maps:get(Old, Medium)),
    State0 = erx_f2fs_core:put_node(state(Mounted, Medium), ?ERX_F2FS_ROOT_INO, {inode, Root}),
    {ok, Cleared} = erx_f2fs_cached:answered(State0, fun(B) -> erx_f2fs_core:set_slot(State0, ?ERX_F2FS_ROOT_INO, 0,
                                                         ?ERX_F2FS_NULL_ADDR, B) end, Medium, ?ROUNDS),
    #{superblock := #{segs_per_sec := S}} = Mounted,
    ?assertNot(lists:member((Old - main(Mounted)) div ?SEG div S, erx_f2fs_core:free_sections(Cleared))),
    State = erx_f2fs_core:put_dentries(State0, {?ERX_F2FS_ROOT_INO, 0}, Dentries),
    {Plan, Committed} = checkpoint(State, Medium),
    check_plan(Mounted, State, Plan, Committed),
    Main = main(Mounted),
    [Dentry, Inode] = [A || {A, _} <- hd(Plan), A >= Main],
    ?assertEqual({?WARM_DATA, ?WARM_NODE}, {log_of(Dentry, State), log_of(Inode, State)}),
    Untouched = [0, 2, 3, 5],
    ?assertEqual([lists:nth(T + 1, erx_f2fs_core:logs(State)) || T <- Untouched],
                 [lists:nth(T + 1, erx_f2fs_core:logs(Committed)) || T <- Untouched]),
    After = written(Medium, Plan),
    {ok, #{root := #{addresses := <<Dentry:32/little, _/binary>>, i_blocks := 2},
           checkpoint := #{valid_block_count := Valid}} = Remounted} = mount({Partition, After}),
    ?assertEqual(maps:get(valid_block_count, Header), Valid),
    ?assertEqual([<<".">>, <<"..">>], names(Remounted, After)).

log_of(A, State) ->
    hd([T || T <- lists:seq(0, 5), lists:nth(T + 1, erx_f2fs_core:logs(State)) =:= A]).

%% set_slot clears a block's valid bit only when the block's summary names
%% the slot it clears: a crafted second slot of the root naming the root's
%% dentry block, its i_blocks counting both slots, cleared, leaves the
%% block live and valid_block_count as it was, the root's i_blocks one
%% less; clearing the owner's slot then frees the block. (A crafted slot
%% that i_blocks does not count would take a live inode's i_blocks below
%% its own block, which counts_never_fall_below_their_floors_test_ of
%% erx_f2fs_volume_tests refuses.) The summary is the pack's on the fresh volume, and its SSA
%% block's once the wide volume's first checkpoint has moved its logs away.
set_slot_clears_only_what_the_summary_confirms_test_() ->
    {timeout, 120, fun() ->
                           confirmed_clears(fresh(), pack),
                           {Partition, Medium} = Wide = wide(fresh()),
                           {ok, Mounted} = mount(Wide),
                           {Plan, _} = checkpoint(state(Mounted, Medium), Medium),
                           confirmed_clears({Partition, written(Medium, Plan)}, ssa)
                   end}.

%% Source names where the dentry block's summary lies: in the pack when its
%% segment is a committed log's, else in the segment's SSA block.
confirmed_clears({_Partition, Medium} = Image, Source) ->
    {ok, #{root := #{addresses := <<Old:32/little, _:32, Rest/binary>>, i_blocks := IBlocks} = Root, logs := Logs} = Mounted} =
        mount(Image),
    ?assertEqual(Source =:= pack, lists:keymember((Old - main(Mounted)) div ?SEG, 2, Logs)),
    Root3 = ?ERX_F2FS_ROOT_INO,
    State0 = erx_f2fs_core:put_node(state(Mounted, Medium), Root3,
                                    {inode, Root#{addresses := <<Old:32/little, Old:32/little, Rest/binary>>,
                                                  i_blocks := IBlocks + 1}}),
    {ok, Kept} = erx_f2fs_cached:answered(State0, fun(B) -> erx_f2fs_core:set_slot(State0, Root3, 1, ?ERX_F2FS_NULL_ADDR, B) end,
                      Medium, ?ROUNDS),
    ?assertEqual({1, 0, IBlocks}, slot_effect(Kept, State0, Old)),
    {ok, Freed} = erx_f2fs_cached:answered(Kept, fun(B) -> erx_f2fs_core:set_slot(Kept, Root3, 0, ?ERX_F2FS_NULL_ADDR, B) end,
                       Medium, ?ROUNDS),
    ?assertEqual({0, -1, IBlocks - 1}, slot_effect(Freed, State0, Old)),
    %% statfs reads the state's counts, not the last checkpoint's.
    ?assertEqual({free(State0), free(State0) + 1}, {free(Kept), free(Freed)}).

%% The free blocks statfs answers on State's view.
free(State) ->
    {reply, {ok, #{bfree := Free}}} = erx_f2fs_request:start(statfs, erx_f2fs_request:reader(erx_f2fs_core:view(State), fun(_Nid) -> 0 end)),
    Free.

%% Address's valid bit in State, State's valid_block_count less Before's,
%% and the root's i_blocks.
slot_effect(State, Before, Address) ->
    #{volume := #{superblock := #{main_blkaddr := Main}, sit := Sit},
      counts := #{valid_block_count := Count}, nodes := Nodes} = erx_f2fs_core:epoch(State),
    #{counts := #{valid_block_count := Was}} = erx_f2fs_core:epoch(Before),
    #{valid_map := Map} = element((Address - Main) div ?SEG + 1, Sit),
    {_, {inode, #{i_blocks := IBlocks}}} = lists:keyfind(?ERX_F2FS_ROOT_INO, 1, Nodes),
    {erx_f2fs_codec:bit(Map, (Address - Main) rem ?SEG), Count - Was, IBlocks}.

%%% Logs that share a section

%% A volume another writer left with logs sharing sections, as mkfs.f2fs
%% leaves two to four ([T 19]): the wide volume, whose six logs share three
%% sections. The mount checkpoint moves all six to free sections, writes
%% the SSA blocks of the segments the warm logs leave, naming the root's
%% inode and dentry block, and its crash states and the cycles after it
%% stay valid.
logs_sharing_a_section_move_at_the_mount_checkpoint_test_() ->
    {timeout, 120, fun shared_sections/0}.

shared_sections() ->
    {Partition, Medium} = Shared = wide(fresh()),
    {ok, #{superblock := #{main_blkaddr := Main, ssa_blkaddr := Ssa}, logs := Logs} = Mounted} = mount(Shared),
    {?WARM_DATA, WarmData, 1, _} = lists:keyfind(?WARM_DATA, 1, Logs),
    {?WARM_NODE, WarmNode, 1, _} = lists:keyfind(?WARM_NODE, 1, Logs),
    State = state(Mounted, Medium),
    Section = fun(A) -> (A - Main) div ?SEG div 2 end,
    Before = [Section(Main + Segno * ?SEG) || {_, Segno, _, _} <- Logs],
    After = [Section(A) || A <- erx_f2fs_core:logs(State)],
    ?assertEqual(3, length(lists:usort(Before))),
    ?assertEqual([], [T || {T, B, A} <- lists:zip3(lists:seq(0, 5), Before, After), B =:= A]),
    {Plan, Committed} = checkpoint(State, Medium),
    check_plan(Mounted, State, Plan, Committed),
    crash_states(Shared, Mounted, Plan),
    Written = maps:from_list(lists:append(Plan)),
    Root = #{nid => ?ERX_F2FS_ROOT_INO, version => 0, ofs_in_node => 0},
    [?assertMatch({ok, #{entries := [Root | _], entry_type := Type}},
                  erx_f2fs_codec:summary_block(maps:get(Ssa + Segno, Written)))
     || {Segno, Type} <- [{WarmNode, ?ERX_F2FS_SUMMARY_NODE}, {WarmData, ?ERX_F2FS_SUMMARY_DATA}]],
    cycles({Partition, written(Medium, Plan)}, 2).

%%% Two checkpoints in one mount

%% The second checkpoint of a mount writes its first node at the walk's
%% start of the checkpoint the first committed, with that checkpoint's
%% version and no fsync mark, so a cut before its last block leaves nodes
%% the walk passes: every crash state mounts to one side or the other.
a_second_checkpoint_in_one_mount_cuts_to_either_side_test_() ->
    {timeout, 300,
     fun() ->
             {Partition, Medium} = fresh(),
             {ok, #{root := #{footer := #{ino := Ino}} = Root} = Mounted} = mount({Partition, Medium}),
             Dirty = fun(State) -> erx_f2fs_core:put_node(State, Ino, {inode, Root}) end,
             {Plan1, Committed1} = checkpoint(Dirty(state(Mounted, Medium)), Medium),
             After1 = written(Medium, Plan1),
             {ok, Mounted1} = mount({Partition, After1}),
             {Plan2, _} = checkpoint(Dirty(Committed1), After1),
             crash_states({Partition, After1}, Mounted1, Plan2)
     end}.

%%% The space a volume offers and the room rule

%% A volume whose checkpoint offers two blocks more than it holds takes
%% two new blocks in the root's empty slots, refuses a third with {space,
%% full}, still rewrites a block it holds, and its checkpoint remounts at
%% exactly its space; a volume already past its space rewrites a block.
a_write_stays_within_the_space_the_volume_offers_test_() ->
    {timeout, 120,
     fun() ->
             {Partition, Medium} = Fresh = fresh(),
             {ok, #{checkpoint := #{valid_block_count := Valid} = Header} = Mounted} = mount(Fresh),
             Space = Valid + 2,
             State0 = state(Mounted#{checkpoint := Header#{user_block_count := Space}}, Medium),
             Write = fun(State, Slots) ->
                             {ok, Addresses, Claimed} = erx_f2fs_core:allocate(State, ?WARM_DATA, length(Slots)),
                             erx_f2fs_cached:answered(Claimed, fun(B) -> erx_f2fs_core:write(Claimed, ?ERX_F2FS_ROOT_INO,
                                                                lists:zip(Slots, Addresses), 0, 0, B) end,
                                  Medium, ?ROUNDS)
                     end,
             {ok, {_, Full}} = Write(State0, [1, 2]),
             ?assertEqual({error, {space, full}}, Write(Full, [3])),
             {ok, {_, Rewritten}} = Write(Full, [0]),
             {Plan, _} = checkpoint(Rewritten, Medium),
             ?assertMatch({ok, #{checkpoint := #{valid_block_count := Space, user_block_count := Space}}},
                          mount({Partition, written(Medium, Plan)})),
             Past = state(Mounted#{checkpoint := Header#{user_block_count := Valid - 1}}, Medium),
             ?assertMatch({ok, _}, Write(Past, [0])),
             ?assertEqual({error, {space, full}}, Write(Past, [1]))
     end}.

%%% The room rule

%% The epoch's charge stays within one segment's blocks, the least a section
%% holds, and the walk's bound is that charge: an epoch of 512 dirty nodes
%% and dentry blocks has room, one more block has none.
the_charge_stays_within_a_segment_and_bounds_the_walk_test() ->
    {_Partition, Medium} = Fresh = fresh(),
    {ok, #{root := Root} = Mounted} = mount(Fresh),
    State = state(Mounted, Medium),
    ?assertEqual(?SEG, erx_f2fs_core:charge_bound()),
    ?assertEqual(erx_f2fs_core:charge_bound(), erx_f2fs_mount:walk_blocks()),
    ?assert(erx_f2fs_core:room(dirtied(State, 512, Root), step)),
    ?assertNot(erx_f2fs_core:room(dirtied(State, 513, Root), step)),
    ?assertNot(erx_f2fs_core:room(erx_f2fs_core:put_dentries(dirtied(State, 512, Root), {1000, 0}, []), step)),
    ?assertNot(erx_f2fs_core:changed(State)),
    ?assert(erx_f2fs_core:changed(dirtied(State, 1, Root))).

%% The rule leaves need free sections for a cleaning step and need + 2 for
%% any other step. need is 0 for a clean epoch with room in its logs, 1 for
%% a dentry block that fills the warm data log's section, and 2 for a node
%% that fills the warm node log's: a mount after a cut during its
%% checkpoint finds that node in the section and the block after it in the
%% next one, which it leaves for a fresh section.
the_room_rule_leaves_need_and_two_more_for_a_step_test() ->
    {_Partition, Medium} = Image = small(),
    {ok, #{root := Root} = Mounted} = mount(Image),
    State = state(Mounted, Medium),
    Admits = fun(S) -> {erx_f2fs_core:room(S, step), erx_f2fs_core:room(S, cleaning)} end,
    Clean = drained(State, 2, Mounted),
    ?assertEqual(0, erx_f2fs_plan:need(Clean)),
    ?assertEqual({true, true}, Admits(Clean)),
    ?assertEqual({false, true}, Admits(drained(Clean, 1, Mounted))),
    Dentry = erx_f2fs_core:put_dentries(erx_f2fs_core:put_node(to_tail(drained(State, 3, Mounted), ?WARM_DATA, 1, Mounted),
                                                           ?ERX_F2FS_ROOT_INO, {inode, Root}),
                                        {?ERX_F2FS_ROOT_INO, 0}, []),
    ?assertEqual(1, erx_f2fs_plan:need(Dentry)),
    ?assertEqual({true, true}, Admits(Dentry)),
    Node = dirtied(to_tail(drained(State, 4, Mounted), ?WARM_NODE, 1, Mounted), 1, Root),
    ?assertEqual(2, erx_f2fs_plan:need(Node)),
    ?assertEqual({true, true}, Admits(Node)),
    ?assertEqual({false, true}, Admits(drained(Node, 3, Mounted))),
    ?assertEqual({false, false}, Admits(drained(Node, 1, Mounted))).

%% need is what the next checkpoint takes, measured after a commit, when
%% the warm node log's next block is the committed one: the free sections
%% its plan's logs take, and those a mount after a cut before the plan's
%% last block finds gone. With T blocks left in the warm node log's section, a
%% checkpoint of up to T - 2 nodes leaves the log and the walk's end block
%% in it, of T - 1 nodes ends the walk at the section's last block, so the
%% mount moves the log to a free section, and of T nodes or more spills
%% into a free section, which the mount leaves for a fresh one.
need_is_what_a_checkpoint_and_a_mount_after_its_cut_take_test_() ->
    [{lists:flatten(io_lib:format("~p nodes past T", [Delta])), {timeout, 60, fun() -> cut_need(Delta, Need) end}}
     || {Delta, Need} <- [{none, 0}, {-2, 0}, {-1, 1}, {0, 2}, {1, 2}]].

cut_need(Delta, Expected) ->
    {Partition, Formatted} = Image = small(),
    {ok, Mounted} = mount(Image),
    {MountPlan, State} = checkpoint(state(Mounted, Formatted), Formatted),
    Medium = written(Formatted, MountPlan),
    {ok, #{root := Root, checkpoint := #{checkpoint_ver := Version}}} = mount({Partition, Medium}),
    Nodes = case Delta of
                none -> 0;
                _ -> tail(State, ?WARM_NODE, Mounted) + Delta
            end,
    Before = dirtied(State, Nodes, Root),
    Need = erx_f2fs_plan:need(Before),
    {ok, [Tables, _Last], Committed} = erx_f2fs_cached:answered(Before, fun(B) -> erx_f2fs_plan:checkpoint(Before, ordinary, B) end, Medium, ?ROUNDS),
    Cut = written(Medium, [Tables]),
    %% The walk reads one chain block a round.
    {ok, #{checkpoint := #{checkpoint_ver := Version}} = CutMounted} =
        erx_f2fs_cached:mounted(fun(B) -> erx_f2fs_mount:mount(Partition, ?ALLOWANCE, B) end, Cut, ?ROUNDS),
    Free = fun(S) -> length(erx_f2fs_core:free_sections(S)) end,
    Taken = max(Free(Before) - Free(Committed), Free(Before) - Free(state(CutMounted, Cut))),
    ?assertEqual({Nodes, Expected, Expected}, {Nodes, Need, Taken}).

%% A volume of 256 MiB, whose free sections a test can use up.
small() ->
    Sectors = 256 * ?MIB_SECTORS,
    Geometry = #{start => ?ERX_MEDIUM_DATA_START, sectors => Sectors},
    {ok, Plan} = erx_f2fs_format:plan(Geometry, #{version => 16#2468ace1, uuid => binary:copy(<<16#5a>>, 16),
                                                  time => 1700000000}),
    {Sectors div 8, written(#{}, Plan)}.

%% State with Count dirty nodes: the root inode and copies of it at nids from
%% 1000 on, which a checkpoint writes as the root's.
dirtied(State, 0, _Root) ->
    State;
dirtied(State, Count, Root) ->
    lists:foldl(fun(Nid, S) -> erx_f2fs_core:put_node(S, Nid, {inode, Root}) end,
                State, [?ERX_F2FS_ROOT_INO | lists:seq(1000, 998 + Count)]).

%% The blocks left in log Type's section from its next block on.
tail(State, Type, #{superblock := #{segs_per_sec := S}} = Mounted) ->
    Section = S * ?SEG,
    Section - (lists:nth(Type + 1, erx_f2fs_core:logs(State)) - main(Mounted)) rem Section.

%% State with log Type moved on until Left blocks remain in its section;
%% at 0 the log has taken the next free section.
to_tail(State, Type, Left, Mounted) ->
    {ok, _Addresses, Moved} = erx_f2fs_core:allocate(State, Type, tail(State, Type, Mounted) - Left),
    Moved.

%% State with the warm data log moved on until Count free sections remain.
drained(State, Count, Mounted) ->
    case length(erx_f2fs_core:free_sections(State)) > Count of
        true -> drained(to_tail(State, ?WARM_DATA, 0, Mounted), Count, Mounted);
        false -> State
    end.

%%% The unmount checkpoint

%% An unmount checkpoint (docs/design-f2fs.md, "Checkpoints", step 3 and
%% the flags) sets UMOUNT and writes the three node logs' summaries in its
%% pack after the data logs', three blocks more than an ordinary
%% checkpoint of the same state, which sets no UMOUNT and writes none. A
%% mount of what it leaves reads the node logs' summaries from the pack,
%% and they equal, at every valid block of the logs' segments, those the
%% committed state holds (erx_f2fs_volume_tests compares them with the
%% footers of the nodes a workload wrote; the copies of the root here all
%% carry the root's nid in their footers); every crash state of it mounts
%% to the old checkpoint or the new one, and the mount checkpoint after it
%% clears UMOUNT. The state is a fresh volume's with twenty dirty nodes, so
%% the warm node log's segment holds the nodes the unmount wrote.
an_unmount_checkpoint_carries_umount_and_the_node_summaries_test_() ->
    {timeout, 300,
     fun() ->
             {Partition, Formatted} = Image = fresh(),
             {ok, Mounted} = mount(Image),
             {MountPlan, _} = checkpoint(state(Mounted, Formatted), Formatted),
             Medium = written(Formatted, MountPlan),
             {ok, #{root := Root} = Remounted} = mount({Partition, Medium}),
             Before = dirtied(state(Remounted, Medium), 20, Root),
             {Ordinary, _} = checkpoint(Before, Medium),
             {ok, #{checkpoint := OrdinaryHeader, node_summaries := none}} =
                 mount({Partition, written(Medium, Ordinary)}),
             ?assertEqual(0, maps:get(ckpt_flags, OrdinaryHeader) band ?ERX_F2FS_CP_UMOUNT),
             {Plan, Committed} = checkpoint(Before, unmount, Medium),
             check_plan(Remounted, Before, Plan, Committed),
             crash_states({Partition, Medium}, Remounted, Plan),
             After = written(Medium, Plan),
             {ok, #{checkpoint := Header, node_summaries := [_, _, _]} = Unmounted} = mount({Partition, After}),
             ?assertNotEqual(0, maps:get(ckpt_flags, Header) band ?ERX_F2FS_CP_UMOUNT),
             ?assertEqual(maps:get(cp_pack_total_block_count, OrdinaryHeader) + 3,
                          maps:get(cp_pack_total_block_count, Header)),
             Packed = valid_node_summaries(state(Unmounted, After), Unmounted),
             ?assertEqual(valid_node_summaries(Committed, Unmounted), Packed),
             ?assert(length(lists:append([Entries || {_Segno, Entries} <- Packed])) >= 20),
             {Again, _} = checkpoint(state(Unmounted, After), After),
             {ok, #{checkpoint := AgainHeader, node_summaries := none}} = mount({Partition, written(After, Again)}),
             ?assertEqual(0, maps:get(ckpt_flags, AgainHeader) band ?ERX_F2FS_CP_UMOUNT)
     end}.

%% Each node log's summary entries at its segment's valid blocks, by
%% segment, as State holds them, the logs and the SIT a mount's.
valid_node_summaries(State, #{logs := Logs, sit := Sit}) ->
    #{summaries := Summaries} = erx_f2fs_core:epoch(State),
    [{Segno, [lists:nth(I + 1, Entries)
              || {I, 1} <- lists:enumerate(0, [B || <<B:1>> <= maps:get(valid_map, element(Segno + 1, Sit))])]}
     || {Type, Segno, _, _} <- Logs, Type >= ?ERX_F2FS_LOG_HOT_NODE,
        {_, Entries} <- [lists:keyfind(Segno, 1, Summaries)]].

%%% Facts made once (docs/design-f2fs.md, "Every fact is decoded once"
%%% and "Performance"), counted by call counts on the functions that make them

%% A checkpoint of a state with many dirty nodes reads the epoch once:
%% after creates of 1, 64 and 512 files, each plan calls epoch/1 one time,
%% where reading it once per dirty node would cost one sort of the nodes
%% and one expansion of the summaries each. The plan is counted on a cache
%% its first run filled, so it runs once, needing nothing.
a_checkpoint_reads_the_epoch_once_test_() ->
    {timeout, 300,
     fun() ->
             {_Partition, Medium} = Fresh = fresh(),
             {ok, Mounted} = mount(Fresh),
             State = state(Mounted, Medium),
             Cache = erx_f2fs_cached:cache(Mounted),
             lists:foreach(
               fun(Files) ->
                       Made = created(Cache, State, Files, Medium),
                       #{nodes := Dirty} = erx_f2fs_core:dirty(Made),
                       ?assert(length(Dirty) > Files),
                       Plan = fun() ->
                                      {ok, _, _} = erx_f2fs_cached:over(
                                                     Cache, fun(B) -> erx_f2fs_plan:checkpoint(Made, ordinary, B) end,
                                                     Medium, ?ROUNDS)
                              end,
                       Plan(),
                       ?assertEqual(#{{erx_f2fs_core, epoch, 1} => 1}, calls([{erx_f2fs_core, epoch, 1}], Plan))
               end, [1, 64, 512])
     end}.

%% Lookups, stats and a write of a file whose inode and direct node are
%% dirty read each as the value the state holds: no node block is
%% encoded, and none decoded, outside a checkpoint's plan.
a_dirty_node_is_read_as_its_value_test() ->
    {_Partition, Medium} = Fresh = fresh(),
    {ok, Mounted} = mount(Fresh),
    State = state(Mounted, Medium),
    Cache = erx_f2fs_cached:cache(Mounted),
    {{ok, {{made, Ino, _}, _, Made}}, _} =
        erx_f2fs_cached:pooled(Cache, State, fun(S, B) -> erx_f2fs_core:change(S, create(), 0, B) end, Medium, ?ROUNDS),
    {ok, #{addresses := Array}} = erx_f2fs_cached:over(Cache, fun(B) -> erx_f2fs_core:inode(erx_f2fs_core:view(Made), Ino, B) end,
                                                        Medium, ?ROUNDS),
    First = byte_size(Array) div 4,
    Written = written_block(Cache, Made, Ino, First, Medium),
    #{nodes := Dirty} = erx_f2fs_core:dirty(Written),
    ?assert(lists:keymember(Ino, 1, Dirty)),
    ?assert(lists:any(fun({_Nid, Kind, Of}) -> Kind =:= direct andalso Of =:= Ino end, Dirty)),
    Uses = fun() ->
                   View = erx_f2fs_core:view(Written),
                   [begin
                        {ok, Root} = erx_f2fs_cached:over(Cache, fun(B) -> erx_f2fs_core:inode(View, ?ERX_F2FS_ROOT_INO, B) end, Medium, ?ROUNDS),
                        {ok, #{ino := Ino}} = erx_f2fs_cached:over(Cache, fun(B) -> erx_f2fs_core:lookup(View, Root, <<"f">>, B) end, Medium, ?ROUNDS),
                        {ok, _} = erx_f2fs_cached:over(Cache, fun(B) -> erx_f2fs_core:inode(View, Ino, B) end, Medium, ?ROUNDS)
                    end || _ <- lists:seq(1, 10)],
                   written_block(Cache, Written, Ino, First + 1, Medium)
           end,
    Made0 = maps:from_keys(node_codec(), 0),
    ?assertEqual(Made0, calls(node_codec(), Uses)).

%% The codec's node encoders and its node decoder.
node_codec() ->
    [{erx_f2fs_codec, encode_inode, 2}, {erx_f2fs_codec, encode_direct_node, 2},
     {erx_f2fs_codec, encode_indirect_node, 2}, {erx_f2fs_codec, node, 2}].

%% State with Files more files created in the root, through Cache.
created(Cache, State, Files, Medium) ->
    lists:foldl(fun(N, S) ->
                        Name = integer_to_binary(N),
                        Create = fun(S1, B) -> erx_f2fs_core:change(S1, {create, ?ERX_F2FS_ROOT_INO, Name, regular, 8#644}, 0, B) end,
                        {{ok, {{made, _, _}, _, Made}}, _} = erx_f2fs_cached:pooled(Cache, S, Create, Medium, ?ROUNDS),
                        Made
                end, State, lists:seq(1, Files)).

%% State with block Block of file Ino written at a fresh address.
written_block(Cache, State, Ino, Block, Medium) ->
    {ok, [Address], Claimed} = erx_f2fs_core:allocate(State, ?WARM_DATA, 1),
    Write = fun(S, B) -> erx_f2fs_core:write(S, Ino, [{Block, Address}], (Block + 1) * ?BLOCK, 0, B) end,
    {{ok, {_, Written}}, _} = erx_f2fs_cached:pooled(Cache, Claimed, Write, Medium, ?ROUNDS),
    Written.

%% How many times each of MFAs is called while Fun runs, by any process.
calls(MFAs, Fun) ->
    [erlang:trace_pattern(MFA, true, [call_count]) || MFA <- MFAs],
    try
        Fun(),
        maps:from_list([{MFA, element(2, erlang:trace_info(MFA, call_count))} || MFA <- MFAs])
    after
        [erlang:trace_pattern(MFA, false, [call_count]) || MFA <- MFAs]
    end.

%%% The free nid scan

%% A sparse write that makes three nodes, a direct node under the inode's
%% first node id and an indirect node with its first direct node, on a
%% volume whose free nids lie one each in NAT blocks 0, 40 and 80: the
%% scan runs between the write's runs, a run of 32 NAT blocks at a time,
%% each NAT block is read once and the write answers on its fourth run;
%% with only the first two, the scan answers enospc at the NAT's end
%% (docs/design-f2fs.md, "Performance"), its state keeping the two nids
%% the scan found. A step short of nids that asked
%% for one where it needs one more than the pool held would run again on
%% every scan and pass the bound on its runs.
nat_scan_fills_the_pool_between_runs_test_() ->
    {timeout, 120,
     fun() ->
             {Partition, Medium0} = Fresh = fresh(),
             {ok, Mounted0} = mount(Fresh),
             Create = fun(S, B) -> erx_f2fs_core:change(S, create(), 0, B) end,
             {{ok, {{made, Ino, _}, _, Made}}, _} = erx_f2fs_cached:pooled(state(Mounted0, Medium0), Create, Medium0, ?ROUNDS),
             {Plan, _} = checkpoint(Made, Medium0),
             Medium1 = written(Medium0, Plan),
             Per = ?ERX_F2FS_NAT_ENTRIES_PER_BLOCK,
             Free = [Index * Per + 10 || Index <- [0, 40, 80]],
             ?assertMatch({{ok, {_, _}}, _}, scanned_write(Partition, nat_free(Partition, Medium1, Free), Ino)),
             {Refused, Scanned} = scanned_write(Partition, nat_free(Partition, Medium1, lists:droplast(Free)), Ino),
             ?assertEqual({error, {refused, enospc}}, Refused),
             ?assertEqual(2, erx_f2fs_core:free_nids(Scanned))
     end}.

%% A step that empties the free nid pool answers nids alone: how many the
%% scan must find is erx_f2fs_core:pooled/3's to count, from the state it
%% handed the step.
short_step_answers_nids_test() ->
    {_Partition, Medium} = Fresh = fresh(),
    {ok, Mounted} = mount(Fresh),
    State = state(Mounted, Medium),
    ?assertEqual(0, erx_f2fs_core:free_nids(State)),
    ?assertEqual(nids, erx_f2fs_cached:answered(State, fun(B) -> erx_f2fs_core:change(State, create(), 0, B) end,
                                                Medium, ?ROUNDS)).

%% A create on a volume whose only free nid lies in the NAT's last block,
%% and on one with none: the scan reads each NAT block once, and the
%% cache, trimmed after each step as the volume trims it, never holds
%% more blocks than its share and one run of 32 NAT blocks; the second
%% answers enospc at the NAT's end (docs/design-f2fs.md, "Performance").
%% A scan that read the NAT to its end in one need would hold every NAT
%% block past the cursor at once.
nat_scan_of_the_last_block_test_() ->
    {timeout, 120,
     fun() ->
             {Partition, Medium} = Fresh = fresh(),
             {ok, #{superblock := Super}} = mount(Fresh),
             Last = erx_f2fs_codec:nat_capacity(Super) - 1,
             ?assert(erx_f2fs_codec:valid_nid(Super, Last)),
             ?assertMatch({{ok, {{made, Last, _}, _, _}}, _}, scanned_create(Partition, nat_free(Partition, Medium, [Last]))),
             ?assertMatch({{error, {refused, enospc}}, _}, scanned_create(Partition, nat_free(Partition, Medium, [])))
     end}.

create() -> {create, ?ERX_F2FS_ROOT_INO, <<"f">>, regular, 8#644}.

%% A create in the root of the volume on Medium through
%% erx_f2fs_core:pooled/3 over a cache of a share of 16 blocks, trimmed
%% after each run, with every NAT block read at most once and the bytes
%% the cache holds bounded by the share and one run of the scan.
scanned_create(Partition, Medium) ->
    {ok, #{superblock := Super} = Mounted} = mount({Partition, Medium}),
    State = state(Mounted, Medium),
    Share = 16 * ?BLOCK,
    Cache = erx_blk_cache:new(#{kinds => erx_f2fs_core:kinds(Super), share => Share}),
    Read = ets:new(read, [set, private]),
    Medium1 = fun(Wanted) ->
                      [?assert(ets:insert_new(Read, {A})) || A <- Wanted, nat_block(Mounted, A)],
                      maps:from_list([{A, maps:get(A, Medium, <<0:(?BLOCK * 8)>>)} || A <- Wanted])
              end,
    Run = fun(Step) ->
                  Answer = erx_f2fs_cached:over(Cache, Step, Medium1, ?ROUNDS),
                  Held = lists:sum([byte_size(Bytes) || {_, Bytes, _} <- erx_blk_cache:entries(Cache)]),
                  ?assert(Held =< Share + 32 * ?BLOCK),
                  erx_blk_cache:trim(Cache),
                  Answer
          end,
    erx_f2fs_core:pooled(fun(S, B) -> erx_f2fs_core:change(S, create(), 0, B) end, State, Run).

%% Whether Address lies in the NAT's area of Mounted, either copy.
nat_block(#{superblock := #{nat_blkaddr := Nat, segment_count_nat := Segments}}, Address) ->
    Address >= Nat andalso Address < Nat + Segments * ?SEG.

%% Medium with every nid its NAT leaves free taken but Free's.
nat_free(Partition, Medium, Free) ->
    {ok, #{superblock := Super, checkpoint := Header}} = mount({Partition, Medium}),
    Per = ?ERX_F2FS_NAT_ENTRIES_PER_BLOCK,
    Blocks = (erx_f2fs_codec:nat_capacity(Super) + Per - 1) div Per,
    ?assert(Blocks > 80),
    Taken = fun(Nid, #{block_addr := ?ERX_F2FS_NULL_ADDR} = Entry) ->
                    case lists:member(Nid, Free) of
                        true -> Entry;
                        false -> Entry#{ino := Nid, block_addr := 1}
                    end;
               (_Nid, Entry) -> Entry
            end,
    lists:foldl(fun(Index, M) ->
                        Address = erx_f2fs_codec:current_block(nat, Super, Header, Index),
                        {ok, Entries} = erx_f2fs_codec:nat_block(maps:get(Address, M, <<0:(?BLOCK * 8)>>)),
                        Bytes = << <<(erx_abi_packed:encode(erx_f2fs_nat_entry, Taken(Nid, Entry)))/binary>>
                                   || {Nid, Entry} <- lists:enumerate(Index * Per, Entries) >>,
                        M#{Address => <<Bytes/binary, 0:((?BLOCK - byte_size(Bytes)) * 8)>>}
                end, Medium, lists:seq(0, Blocks - 1)).

%% The three-node write of file Ino on Medium through one cache, its runs
%% that answer counted and bounded at four, and every block read at most once.
scanned_write(Partition, Medium, Ino) ->
    {ok, Mounted} = mount({Partition, Medium}),
    State = state(Mounted, Medium),
    {ok, #{addresses := Array}} =
        erx_f2fs_cached:answered(State, fun(B) -> erx_f2fs_core:inode(Mounted, Ino, B) end, Medium, ?ROUNDS),
    First = byte_size(Array) div 4,
    Blocks = [First, First + 2 * ?ERX_F2FS_ADDRS_PER_BLOCK],
    {ok, Addresses, Claimed} = erx_f2fs_core:allocate(State, ?WARM_DATA, length(Blocks)),
    Runs = counters:new(1, []),
    Size = (lists:last(Blocks) + 1) * ?BLOCK,
    Write = fun(S, B) ->
                    case erx_f2fs_core:write(S, Ino, lists:zip(Blocks, Addresses), Size, 0, B) of
                        {need, _} = Need ->
                            Need;
                        Answer ->
                            counters:add(Runs, 1, 1),
                            ?assert(counters:get(Runs, 1) =< 4),
                            Answer
                    end
            end,
    Read = fun(Wanted) ->
                   [?assertNot(is_map_key(A, get(read))) || A <- Wanted],
                   put(read, maps:merge(get(read), maps:from_keys(Wanted, true))),
                   maps:from_list([{A, maps:get(A, Medium, <<0:(?BLOCK * 8)>>)} || A <- Wanted])
           end,
    put(read, #{}),
    Answer = erx_f2fs_cached:pooled(erx_f2fs_cached:cache(Mounted), Claimed, Write, Read, ?ROUNDS),
    erase(read),
    Answer.
