%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_f2fs_harness).
-moduledoc """
The power-cut harness (docs/design-f2fs.md, "The power-cut harness" and
"The crash rule"): run/2 runs a workload on erXos's F2FS over the
recording test window, makes the states a cut can leave and checks each
against the crash rule.

The run goes through erx_f2fs_backend_volume, request by request, and
notes for each request the model before it (erx_f2fs_interp:advance/2),
the versions committed before and after it, and where its writes end in
the journal of every write and flush the window served. Request 0 is the
mount the backend starts with, whose mount checkpoint is the first thing
the journal holds.

The medium's model is sector by sector. The window serves one request at
a time, in order, so a flush is answered only after every write served
before it, and a write served after it reaches the medium only once it is
answered. The journal therefore splits into phases at its flushes: a cut
before a phase's closing flush is answered keeps every write before its
opening flush, and each sector of the phase's own writes reads old or new
on its own. A state is a selection of those sectors, a mask over the
sectors whose new bytes differ from the old, since a sector written with
the bytes it held reads the same either way. A phase that writes one block
twice is refused, since the model would then have to choose between two
new contents of a sector.

states/2 makes a phase's selections. A phase of at most `unflushed` block
writes, four in the host slice and ten in the host runs, is enumerated in
the design's three families: every subset of its blocks, each kept or lost
whole; every choice of every sector when it spans at most 16 sectors; and
each block's every subset of sectors with every other block kept and again
with every other lost. A larger phase has its two states at its flushes,
none kept and all kept, enumerated. Every phase then gets `samples`
states, every sector drawn on its own. Each state is
mounted read-only, and its tree must be one the crash rule allows for the
version the mount reports. It is then mounted read-write: the tree is the
same, the counters of the mount checkpoint equal a recount, a second mount
of what that checkpoint left gives the same tree at the next version, and
a cut during that checkpoint, each of its phases kept whole and in
`mount_samples` drawn states, gives the same tree again (C14).

A failing state is named by its request, its phase and its mask, which
reproduce it from the workload whatever schedule made the writes. Every
read-only mount runs over a device that fails every write and flush, so a
read-only mount that writes fails the state it mounts.

format/2 cuts the format instead ("The crash states as the oracle", the
format's row): its three phases over an earlier volume a workload leaves,
each state of the first mounting as the earlier volume or not at all, of
the second not at all, and of the third not at all or as the empty volume.
""".

-export([run/2, format/2, states/2]).
-export_type([options/0, report/0]).

-define(BLOCK, 4096).
-define(SECTOR, 512).
-define(SECTORS_PER_BLOCK, (?BLOCK div ?SECTOR)).
%% The every-sector family's bound: the sectors of two blocks.
-define(EVERY_SECTOR_BOUND, 16).

-doc """
A run's settings: the geometry the backend formats; the most block writes
a phase may hold to be enumerated, four in the host slice and ten in the
host runs; the states sampled from each phase; the
states sampled from each phase of a state's mount checkpoint; and the seed
every draw starts from.
""".
-type options() :: #{geometry := erx_f2fs_workload:geometry(), unflushed := pos_integer(),
                     samples := non_neg_integer(), mount_samples := non_neg_integer(),
                     seed := pos_integer()}.
-doc "What a run checked: its phases and the states it enumerated and sampled.".
-type report() :: #{phases := non_neg_integer(), enumerated := non_neg_integer(),
                    sampled := non_neg_integer()}.

%% A phase: the medium its opening flush leaves, its writes as {Address,
%% Old, New}, and the journal index of its closing flush, or open for the
%% writes after the last one.
-type phase() :: #{prefix := term(), writes := [{non_neg_integer(), binary(), binary()}],
                   closes := pos_integer() | open}.

%%% Running

-doc """
Workload run through the harness under Options: the report, or an error
naming the first state that breaks the crash rule.
""".
-spec run(options(), [erx_f2fs_model:op()]) -> report().
run(#{geometry := Geometry} = Options, Workload) ->
    {Requests, Origin, Journal} = recorded(Geometry, Workload),
    Phases = phases(Origin, Journal),
    process_flag(trap_exit, true),
    lists:foldl(fun({Number, Phase}, Report) ->
                        phase_checked(Number, Phase, under_way(Phase, Requests), Options, Report)
                end, #{phases => length(Phases), enumerated => 0, sampled => 0},
                lists:enumerate(Phases)).

%% The workload's requests on a fresh volume, each with the model before
%% it, the versions committed before and after it and the journal index its
%% writes end at; the medium the volume started on and the journal.
recorded(Geometry, Workload) ->
    {Side0, _Image} = erx_f2fs_backend_volume:start(Geometry),
    {Origin, Mounted} = erx_f2fs_backend_volume:journal(Side0),
    Started = erx_f2fs_backend_volume:committed(Side0),
    Mount = #{index => 0, op => none, model => erx_f2fs_model:new(),
              before => erx_f2fs_volume_tests:version(Origin), 'after' => Started, ends => length(Mounted)},
    {Side, _Next, Requests} =
        lists:foldl(fun({Index, Op}, {S, {Model, Version} = Before, Acc}) ->
                            {Reply, S1} = erx_f2fs_backend_volume:request(Op, S),
                            Committed = erx_f2fs_backend_volume:committed(S1),
                            {_Origin, Journal} = erx_f2fs_backend_volume:journal(S1),
                            Event = #{index => Index, op => Op, reply => Reply, committed => Committed},
                            Next = try erx_f2fs_interp:advance(Event, Before)
                                   catch throw:{failed, Failure} -> error({disagreement, Failure})
                                   end,
                            {S1, Next, [#{index => Index, op => Op, model => Model, before => Version,
                                          'after' => Committed, ends => length(Journal)} | Acc]}
                    end, {Side0, {erx_f2fs_model:new(), Started}, [Mount]}, lists:enumerate(Workload)),
    {Origin, Journal} = erx_f2fs_backend_volume:journal(Side),
    ok = erx_f2fs_backend_volume:stop(Side),
    {lists:reverse(Requests), Origin, Journal}.

%% Journal split at its flushes over Origin, each phase with the medium
%% the flushes before it leave.
-spec phases(term(), [term()]) -> [phase()].
phases(Origin, Journal) ->
    {Prefix, Writes, Done} =
        lists:foldl(fun({Index, flush}, {Prefix, Writes, Acc}) ->
                            Phase = phase(Prefix, lists:reverse(Writes), Index),
                            {landed(Phase), [], [Phase | Acc]};
                       ({_Index, {write, Blocks}}, {Prefix, Writes, Acc}) ->
                            {Prefix, lists:reverse(Blocks, Writes), Acc}
                    end, {Origin, [], []}, lists:enumerate(Journal)),
    lists:reverse([phase(Prefix, lists:reverse(Writes), open) | Done]).

phase(Prefix, Blocks, Closes) ->
    Addresses = [A || {A, _} <- Blocks],
    length(lists:usort(Addresses)) =:= length(Addresses)
        orelse error({phase_rewrites_a_block, Addresses -- lists:usort(Addresses)}),
    #{prefix => Prefix, closes => Closes,
      writes => [{A, erx_f2fs_volume_tests:block(Prefix, A), New} || {A, New} <- Blocks]}.

%% The medium with every write of Phase kept.
landed(#{prefix := Prefix, writes := Writes}) ->
    erx_f2fs_volume_tests:landed(Prefix, [{A, New} || {A, _Old, New} <- Writes]).

%% The request a cut in Phase falls in: the one that sent its closing
%% flush, or the last request for the writes after every flush.
under_way(#{closes := open}, Requests) -> lists:last(Requests);
under_way(#{closes := Closes}, Requests) ->
    hd([Request || #{ends := Ends} = Request <- Requests, Ends >= Closes]).

%%% Cutting the format

-doc """
The format's plan at Options' geometry cut over the volume Workload
leaves, every state of each phase checked against the format's row: the
report, or an error naming the first state the row refuses.
""".
-spec format(options(), [erx_f2fs_model:op()]) -> report().
format(#{geometry := Geometry, seed := Seed} = Options, Workload) ->
    {_Requests, Origin, Journal} = recorded(Geometry, Workload),
    Earlier = landed(lists:last(phases(Origin, Journal))),
    Plan = erx_f2fs_volume_tests:format_plan(erx_f2fs_workload:geometry_sectors(Geometry)),
    %% The plan's phases, numbered as the plan numbers them, without the
    %% open one after the last flush, which holds no write.
    Phases = lists:droplast(phases(Earlier, lists:append([[{write, Blocks}, flush] || Blocks <- Plan]))),
    Request = #{index => format, op => format},
    process_flag(trap_exit, true),
    Fail = fun(Number, Mask) -> fun(Why) -> failed(Request, Number, Mask, Why) end end,
    Fresh = listed(landed(lists:last(Phases)), Fail(none, none)),
    [Root] = erx_f2fs_model:acceptable(erx_f2fs_model:new(), {next, none}),
    Empty = erx_f2fs_model:listing(Root),
    erx_f2fs_listing:diff(Empty, Fresh) =:= [] orelse (Fail(none, none))({not_empty, erx_f2fs_listing:diff(Empty, Fresh)}),
    %% A cut of the stamp's phase may leave an earlier copy whole; until the
    %% second copy's flush nothing mounts, and from it the new volume does.
    Expected = #{1 => listed(Earlier, Fail(none, none)), 2 => none, 3 => Fresh, 4 => Fresh},
    lists:foldl(fun({Number, #{writes := Writes} = Phase}, #{enumerated := E, sampled := S} = Report) ->
                        rand:seed(exsss, {Seed, Number, 1}),
                        {Enumerated, Sampled} = states(Writes, Options),
                        [format_cut_checked(state(Phase, Mask), maps:get(Number, Expected), Fail(Number, Mask))
                         || Mask <- Enumerated ++ Sampled],
                        Report#{enumerated := E + length(Enumerated), sampled := S + length(Sampled)}
                end, #{phases => length(Phases), enumerated => 0, sampled => 0}, lists:enumerate(Phases)).

%% A cut format's state: no valid superblock, or the one tree its phase
%% allows, none in the second phase. A crash of the mount or of the read
%% fails the state, as in state_checked/6: a refusal is the mount's answer,
%% a crash never is.
format_cut_checked(Medium, Allowed, Fail) ->
    try
        case mounted(Medium) of
            {error, _Refused} -> ok;
            {ok, Version} when Allowed =:= none -> Fail({mounted, Version});
            {ok, _Version} -> same(Allowed, listed(Medium, Fail), format_cut, Fail)
        end
    catch
        error:{cut_failed, _} = Failed -> error(Failed);
        Class:Reason:Stack -> Fail({crashed, Class, Reason, Stack})
    end.

%%% Checking a phase

phase_checked(Number, #{prefix := Prefix, writes := Writes} = Phase, Request, Options, Report) ->
    #{seed := Seed} = Options,
    #{before := Before} = Request,
    Opened = case mounted(Prefix) of
                 {ok, V} -> V;
                 {error, Failure} -> failed(Request, Number, none, {unmountable_opening, Failure})
             end,
    Opened >= Before orelse failed(Request, Number, none, {lost_commit, Opened, Before}),
    rand:seed(exsss, {Seed, Number, 1}),
    {Enumerated, Sampled} = states(Writes, Options),
    [state_checked(Request, Number, Mask, Opened, state(Phase, Mask), Options)
     || Mask <- Enumerated ++ Sampled],
    #{enumerated := E, sampled := S} = Report,
    Report#{enumerated := E + length(Enumerated), sampled := S + length(Sampled)}.

%% Medium's checkpoint version, or the failure the mount refused it with;
%% a crash of the mount is no refusal and propagates.
mounted(Medium) ->
    try erx_f2fs_volume_tests:mount_of(Medium) of
        #{checkpoint := #{checkpoint_ver := Version}} -> {ok, Version}
    catch
        error:{refused, Failure} -> {error, Failure}
    end.

-doc """
The selections of a phase's writes, {Address, Old, New} each: the masks
the exhaustive families enumerate, and past the unflushed bound only the
states at the phase's two flushes, none kept and all kept; and
those drawn from the model, which leaves out a drawn mask already
enumerated. Bit I of a mask keeps the I-th sector, in write order, whose
new bytes differ from its old.
""".
-spec states([{non_neg_integer(), binary(), binary()}], options()) -> {[non_neg_integer()], [non_neg_integer()]}.
states(Writes, #{unflushed := Unflushed, samples := Samples}) when length(Writes) > Unflushed ->
    Count = lists:sum([length(B) || B <- block_bits(Writes)]),
    Enumerated = lists:usort([0, (1 bsl Count) - 1]),
    {Enumerated, lists:usort([drawn(Count) || _ <- lists:seq(1, Samples)]) -- Enumerated};
states(Writes, #{samples := Samples}) ->
    Bits = block_bits(Writes),
    Count = lists:sum([length(B) || B <- Bits]),
    Masks = [union(B) || B <- Bits],
    All = (1 bsl Count) - 1,
    Whole = [union(S) || S <- subsets(Masks)],
    Every = case length(Writes) * ?SECTORS_PER_BLOCK =< ?EVERY_SECTOR_BOUND of
                true -> lists:seq(0, All);
                false -> []
            end,
    EachBlock = [Kept bor Others
                 || {B, Mask} <- lists:zip(Bits, Masks), Others <- [All band bnot Mask, 0],
                    Kept <- [union(S) || S <- subsets(B)]],
    Enumerated = lists:usort(Whole ++ Every ++ EachBlock),
    Drawn = lists:usort([drawn(Count) || _ <- lists:seq(1, Samples)]),
    {Enumerated, Drawn -- Enumerated}.

%% Each write's bits: one for each sector whose new bytes differ from its
%% old, numbered across the phase in write order.
block_bits(Writes) ->
    {Bits, _Next} = lists:mapfoldl(fun({_A, Old, New}, Next) ->
                                           Changed = changed_sectors(Old, New),
                                           {[1 bsl (Next + I) || I <- lists:seq(0, length(Changed) - 1)],
                                            Next + length(Changed)}
                                   end, 0, Writes),
    Bits.

changed_sectors(Old, New) ->
    [S || S <- lists:seq(0, ?SECTORS_PER_BLOCK - 1), sector(Old, S) =/= sector(New, S)].

sector(Block, S) -> binary:part(Block, S * ?SECTOR, ?SECTOR).

union(Masks) -> lists:foldl(fun(M, Acc) -> M bor Acc end, 0, Masks).

subsets([]) -> [[]];
subsets([X | Rest]) -> [S1 || S <- subsets(Rest), S1 <- [S, [X | S]]].

%% A mask over Count sectors with every bit drawn on its own.
drawn(Count) -> lists:foldl(fun(I, Acc) -> Acc bor ((rand:uniform(2) - 1) bsl I) end, 0, lists:seq(0, Count - 1)).

%% The medium Mask selects: the phase's prefix with each changed sector
%% Mask keeps written.
state(#{prefix := Prefix, writes := Writes}, Mask) ->
    {Blocks, _Next} =
        lists:mapfoldl(fun({A, Old, New}, Next) ->
                               Changed = changed_sectors(Old, New),
                               Kept = [S || {I, S} <- lists:enumerate(0, Changed), Mask band (1 bsl (Next + I)) =/= 0],
                               {{A, << <<(sector(case lists:member(S, Kept) of
                                                    true -> New;
                                                    false -> Old
                                                end, S))/binary>> || S <- lists:seq(0, ?SECTORS_PER_BLOCK - 1) >>},
                                Next + length(Changed)}
                       end, 0, Writes),
    erx_f2fs_volume_tests:landed(Prefix, Blocks).

%%% Checking a state

%% A state of a cut in Request's phase Number, whose opening flush left
%% version Opened: read-only, then read-write, then the mount checkpoint
%% and its cuts.
%% Whatever a check raises, a crash of a probe volume's mount or read
%% included, fails the run naming the state.
state_checked(Request, Number, Mask, Opened, Medium, Options) ->
    Fail = fun(Why) -> failed(Request, Number, Mask, Why) end,
    try state_checks(Request, Opened, Medium, Options, Number, Mask, Fail)
    catch
        error:{cut_failed, _} = Failed -> error(Failed);
        Class:Reason:Stack -> Fail({crashed, Class, Reason, Stack})
    after
        receive {'EXIT', _, _} -> ok after 0 -> ok end
    end.

state_checks(Request, Opened, Medium, Options, Number, Mask, Fail) ->
    Version = case mounted(Medium) of
                  {ok, V} -> V;
                  {error, Failure} -> Fail({unmountable, Failure})
              end,
    Trees = trees(Request, Opened, Version, Fail),
    Listing = listed(Medium, Fail),
    Diffs = [erx_f2fs_listing:diff(erx_f2fs_model:listing(T), Listing) || T <- Trees],
    lists:member([], Diffs) orelse Fail({read_only, hd(Diffs)}),
    {Volume, Device} = erx_f2fs_volume_tests:start_on(Medium, read_write),
    Written = erx_f2fs_backend_volume:listing(Volume),
    {After, Journal} = gen_server:call(Device, journal),
    erx_f2fs_volume_tests:stop(Volume),
    unlink(Device),
    exit(Device, kill),
    same(Listing, Written, read_write, Fail),
    mounted(After) =:= {ok, Version + 1} orelse Fail({second_mount, mounted(After), Version + 1}),
    recounted(After, Listing, Fail),
    same(Listing, listed(After, Fail), second_mount, Fail),
    #{seed := Seed, mount_samples := Samples} = Options,
    rand:seed(exsss, {Seed, Number, Mask + 2}),
    [mount_cut_checked(Cut, Version, Listing, Fail)
     || #{writes := Writes} = Phase <- phases(Medium, Journal),
        Cut <- [landed(Phase) | [state(Phase, drawn(length(lists:append(block_bits(Writes)))))
                                 || _ <- lists:seq(1, Samples)]]],
    ok.

%% The trees the crash rule allows a state of Request's cut whose mount
%% reports Version: D's for the version before the request, else the next
%% base's, which is the request's states of progress. A version below the
%% phase's opening one loses a commit, and one past the next checkpoint's
%% or the request's last commit is no checkpoint the request made.
trees(#{model := Model, op := Op, before := Before, 'after' := After}, Opened, Version, Fail) ->
    Version >= Opened andalso Version =< min(Opened + 1, After)
        orelse Fail({version, Version, {opened, Opened}, {committed, After}}),
    case Version =:= Before of
        true -> erx_f2fs_model:acceptable(Model, durable);
        false when Op =:= none -> erx_f2fs_model:acceptable(Model, {next, none});
        false -> erx_f2fs_model:acceptable(Model, {next, Op})
    end.

%% A cut during the mount checkpoint: the same tree, at the version the
%% state had or the checkpoint's.
mount_cut_checked(Medium, Version, Listing, Fail) ->
    case mounted(Medium) of
        {ok, V} when V =:= Version; V =:= Version + 1 -> same(Listing, listed(Medium, Fail), mount_cut, Fail);
        Other -> Fail({mount_cut_version, Other, Version})
    end.

same(Listing, Listing, _Which, _Fail) -> ok;
same(Expected, Listing, Which, Fail) -> Fail({Which, erx_f2fs_listing:diff(Expected, Listing)}).

%% The counters Medium's checkpoint commits against a recount: every valid
%% block the SIT holds, and every inode the tree reaches, a directory each
%% and one for each link class of the rest. The mount itself checks the
%% node count against the SIT's node segments.
recounted(Medium, Listing, Fail) ->
    #{checkpoint := Header, sit := Sit} = erx_f2fs_volume_tests:mount_of(Medium),
    Counted = maps:with([valid_block_count, valid_inode_count], Header),
    Segments = tuple_to_list(Sit),
    Classes = lists:usort([maps:get(link_class, Attributes) || {_Path, #{kind := Kind} = Attributes} <- Listing,
                                                               Kind =/= directory]),
    Directories = [Path || {Path, #{kind := directory}} <- Listing],
    Recount = #{valid_block_count => lists:sum([N || #{valid_blocks := N} <- Segments]),
                valid_inode_count => length(Directories) + length(Classes)},
    Counted =:= Recount orelse Fail({counters, Counted, recount, Recount}).

%% Medium's tree through a read-only volume over a device that fails every
%% write and flush, so a read-only mount that writes fails the state.
listed(Medium, Fail) ->
    case erx_f2fs_volume_tests:start_on(Medium, read_only, #{failing => writes_and_flushes}) of
        {ok, Volume, Device} ->
            Listing = erx_f2fs_backend_volume:listing(Volume),
            erx_f2fs_volume_tests:stop(Volume),
            unlink(Device),
            exit(Device, kill),
            Listing;
        {error, Why} ->
            Fail({read_only_mount, Why})
    end.

-spec failed(map(), pos_integer() | none, non_neg_integer() | none, term()) -> no_return().
failed(#{index := Index, op := Op}, Number, Mask, Why) ->
    error({cut_failed, #{request => Index, op => Op, phase => Number, mask => Mask, failure => Why}}).
