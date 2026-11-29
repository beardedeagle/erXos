%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_f2fs_clean).
-moduledoc """
The cleaner's victim choice and its move step (docs/design-f2fs.md, "The
cleaner"), a pure function of the volume state that erx_f2fs_volume runs
between requests. [R n] cites fact n of the F2FS facts record, part 2.

The victim is the victim in progress while it is closed and holds a
valid block; else, once a prefree section, closed with no valid block,
waits for a checkpoint to free it, the step asks for that checkpoint;
else the closed section with the fewest valid blocks, the lowest on a
tie, when it holds an invalid block (greedy, [R 84]).

A step reads the victim's segments in order and moves the live blocks of
the first that has a block to move, at most a segment's 512, whatever the
section's size, so requests run between steps.

A data block is live when the node its summary entry names still holds
its address at the entry's index; it is moved to the warm data log, and
the state the step answers has it set in that slot with
erx_f2fs_core:set_slot/5, the node made dirty, which the volume adopts
once the block's copy is written. A node block is live when the NAT still
places its node there; it is moved by making the node dirty, so the next
checkpoint writes it afresh ([R 80], [R 81]). A dirty node's block waits
for that checkpoint, so a victim with nothing left to move but such
blocks asks for one too, after which it is empty, and prefree, and free
at the next commit ([R 82]), which ends it as the victim in progress.

A step over a victim that fails a check, a damaged volume's or one
holding a block the cleaner cannot move, answers the failure with the
state that passes the section over (erx_f2fs_core:pass_over/2): no
victim is chosen among the passed sections, so the volume that adopts
that state does not take the same failing step again at every request,
and a passed section is a candidate again once it is free.

step/2 answers which of these the volume does next; whether the step's
state has room is the room rule's question (erx_f2fs_core:room/2, with
cleaning), and when cleaning runs is due/1's.
""".

-export([due/1, step/2]).
-export_type([answer/0]).

-include("generated/erx_abi.hrl").

-define(BLOCKS_PER_SEG, (1 bsl ?ERX_F2FS_LOG_BLOCKS_PER_SEG)).
-define(WARM_DATA, 1).
%% The free sections beyond need below which the volume cleans between
%% requests (docs/design-f2fs.md, "The cleaner").
-define(BACKGROUND_SECTIONS, 6).

-doc """
What the volume does next: write each {Address, Bytes} of a move, then
adopt the state; take a checkpoint, which frees prefree sections and
writes the nodes a move made dirty; nothing, as no closed section holds
an invalid block; or nothing, as no free section takes the move's blocks.
""".
-type answer() :: {moved, [{non_neg_integer(), binary()}], erx_f2fs_core:state()} |
                  checkpoint | none | no_room.

-doc "Whether the volume cleans between requests: fewer than need + 6 free sections.".
-spec due(erx_f2fs_core:state()) -> boolean().
due(State) ->
    length(erx_f2fs_core:free_sections(State)) < erx_f2fs_plan:need(State) + ?BACKGROUND_SECTIONS.

-doc """
The next cleaning step over State from Blocks, the blocks read so far:
{ok, Answer}, {need, Addresses} naming the SSA, NAT, node and data
blocks it needs, every one a step needs asked at once, or {error,
Failure, Passed}, Failure the check the victim failed, {clean, unowned}
for one whose valid blocks no node holds, and Passed State with the
victim passed over.
""".
-spec step(erx_f2fs_core:state(), erx_f2fs_core:blocks()) ->
          {ok, answer()} | {need, [non_neg_integer()]} | {error, term(), erx_f2fs_core:state()}.
step(State, Blocks) ->
    case victim(State) of
        prefree ->
            {ok, checkpoint};
        none ->
            {ok, none};
        {victim, Section} ->
            try
                {ok, cleaned(State, Section, Blocks)}
            catch
                throw:{?MODULE, need, Addresses} -> {need, Addresses};
                throw:{?MODULE, failure, Failure} -> {error, Failure, erx_f2fs_core:pass_over(State, Section)}
            end
    end.

%% The victim in progress while it is closed with a valid block; else
%% prefree when a closed section holds none; else the greedy choice among
%% the closed sections that hold an invalid block; a passed section is
%% none of these.
victim(State) ->
    Passed = erx_f2fs_core:passed(State),
    Closed = [Sec || {Section, _Valid} = Sec <- erx_f2fs_core:closed(State), not gb_sets:is_element(Section, Passed)],
    Full = ?BLOCKS_PER_SEG * segs_per_sec(State),
    case lists:keyfind(erx_f2fs_core:victim(State), 1, Closed) of
        {Section, Valid} when Valid > 0 ->
            {victim, Section};
        _ ->
            case lists:sort([{Valid, Section} || {Section, Valid} <- Closed, Valid < Full]) of
                [{0, _} | _] -> prefree;
                [{_, Section} | _] -> {victim, Section};
                [] -> none
            end
    end.

segs_per_sec(State) ->
    #{superblock := #{segs_per_sec := S}} = erx_f2fs_core:view(State),
    S.

%% The step over Section: the moves of its first segment that has one,
%% else a checkpoint for the dirty nodes it waits on.
cleaned(State0, Section, Blocks) ->
    S = segs_per_sec(State0),
    State = erx_f2fs_core:put_victim(State0, Section),
    case first_moves(State, lists:seq(Section * S, Section * S + S - 1), Blocks, false) of
        {data, Moves} -> data_moved(State, Moves, Blocks);
        {node, Moves} -> {moved, [], nodes_moved(State, Moves)};
        waiting -> checkpoint;
        unowned -> fail({clean, unowned})
    end.

%% The moves of the first of Segments that has one; else waiting when a
%% dirty node's block is all that is left, unowned when not.
first_moves(_State, [], _Blocks, Waiting) ->
    case Waiting of
        true -> waiting;
        false -> unowned
    end;
first_moves(State, [Segno | Segnos], Blocks, Waiting) ->
    case classified(State, Segno, Blocks) of
        {_Kind, [], Waits} -> first_moves(State, Segnos, Blocks, Waiting orelse Waits);
        {Kind, Moves, _Waits} -> {Kind, Moves}
    end.

%% Segment Segno's kind, data or node, the moves of its live blocks, and
%% whether a dirty node's block waits in it: each valid block judged,
%% {Address, Summary, Held}, against the node its summary entry names, as
%% the state holds it, every such node looked up once.
classified(State, Segno, Blocks) ->
    {Type, Valid} = ok(erx_f2fs_core:segment(State, Segno, Blocks)),
    Nids = lists:usort([Nid || {_Address, #{nid := Nid}} <- Valid]),
    Held = maps:from_list(lists:zip(Nids, all(fun(Nid) -> erx_f2fs_core:held_node(State, Nid, Blocks) end,
                                              Nids))),
    Judged = [{Address, Summary, maps:get(Nid, Held)} || {Address, #{nid := Nid} = Summary} <- Valid],
    case Type < ?ERX_F2FS_LOG_HOT_NODE of
        true ->
            {data, data_moves(Judged), false};
        false ->
            {Moves, Waits} = node_moves(Judged),
            {node, Moves, Waits}
    end.

%% The live data blocks, each {Address, Nid, Index}: the node the summary
%% names still holds the block's address at the summary's index.
data_moves(Judged) ->
    [{Address, Nid, Index}
     || {Address, #{nid := Nid, ofs_in_node := Index}, #{value := Value}} <- Judged,
        erx_f2fs_core:value_slot(Value, Index) =:= Address].

%% The live node blocks, those the NAT still places their node at: the
%% clean ones' moves, each {Nid, Value}, and whether a dirty one's block
%% waits for the checkpoint that writes it afresh.
node_moves(Judged) ->
    Live = [{Nid, Held} || {Address, #{nid := Nid}, #{address := Address} = Held} <- Judged],
    {[{Nid, Value} || {Nid, #{dirty := false, value := Value}} <- Live],
     lists:any(fun({_Nid, #{dirty := Dirty}}) -> Dirty end, Live)}.

%% State with each node of Moves dirty, so the next checkpoint writes it.
nodes_moved(State, Moves) ->
    lists:foldl(fun({Nid, Value}, St) -> erx_f2fs_core:put_node(St, Nid, Value) end, State, Moves).

%% Moves, each live data block's copy at the warm data log's next blocks
%% and the state with each set in its slot, its node made dirty first.
data_moved(State, Moves, Blocks) ->
    Bytes = fetch(Blocks, [Address || {Address, _, _} <- Moves]),
    case erx_f2fs_core:allocate(State, ?WARM_DATA, length(Moves)) of
        {ok, Addresses, Claimed} ->
            Set = lists:foldl(fun({{_Old, Nid, Index}, New}, St) ->
                                      installed(St, Nid, Index, New, Blocks)
                              end,
                              Claimed, lists:zip(Moves, Addresses)),
            {moved, lists:zip(Addresses, Bytes), Set};
        {error, enospc} ->
            no_room
    end.

installed(State, Nid, Index, Address, Blocks) ->
    Dirty = case ok(erx_f2fs_core:held_node(State, Nid, Blocks)) of
                #{dirty := true} -> State;
                #{value := Value} -> erx_f2fs_core:put_node(State, Nid, Value)
            end,
    ok(erx_f2fs_core:set_slot(Dirty, Nid, Index, Address, Blocks)).

%%% Blocks and the one failure path

%% The values of Fun over Items, or a need of every block any of them
%% lacks, or the first failure.
all(Fun, Items) ->
    Answers = [Fun(Item) || Item <- Items],
    case lists:usort(lists:append([Addresses || {need, Addresses} <- Answers])) of
        [] -> [ok(Answer) || Answer <- Answers];
        Missing -> throw({?MODULE, need, Missing})
    end.

fetch(Blocks, Addresses) ->
    case [Address || Address <- Addresses, not is_map_key(Address, Blocks)] of
        [] -> [maps:get(Address, Blocks) || Address <- Addresses];
        Missing -> throw({?MODULE, need, lists:usort(Missing)})
    end.

ok({ok, Value}) -> Value;
ok({need, Addresses}) -> throw({?MODULE, need, Addresses});
ok({error, Failure}) -> fail(Failure).

fail(Failure) -> throw({?MODULE, failure, Failure}).
