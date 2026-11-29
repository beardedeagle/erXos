%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

%% The cases of erx_pcie_walk and erx_pcie_ecam (docs/design-pcie.md, "Host tests of
%% the pure cores"), against erx_pcie_model: an open root bus behind the ECAM driver,
%% with multifunction devices and root ports, and a closed bridge whose root port sets
%% the multifunction bit and whose bus 1 holds functions at listed and unlisted places.
%% Every offset and bit is written out as sys/dev/pci/pcireg.h gives it.
-module(erx_pcie_walk_tests).

-include_lib("eunit/include/eunit.hrl").
-include("generated/erx_abi.hrl").

-import(erx_pcie_cfg_tests, [blank/0, put/4, endpoint/0, root_port/0, virtio/1, virtio_regions/0]).

%% A walk over the model for erx_pcie_cfg_fuzz.
-export([open_bridge/1, ecam_walk/3]).

%% The endpoint fixture's BAR registers, each register's writable bits: a 4 KiB BAR 0,
%% an I/O BAR 1, a 16 KiB 64-bit BAR in registers 2 and 3, and registers 4 and 5,
%% which implement no BAR and read 0 whatever is written.
endpoint_masks() ->
    #{16#10 => 16#fffff000, 16#14 => 16#ffffffc0, 16#18 => 16#ffffc000, 16#1c => 16#ffffffff,
      16#20 => 0, 16#24 => 0}.

%% A root port's two BAR registers, which implement none.
root_port_masks() -> #{16#10 => 0, 16#14 => 0}.

endpoint_at(Place) -> {Place, endpoint(), endpoint_masks()}.

%% The endpoint fixture as a single-function device.
single_at(Place) -> {Place, put(endpoint(), 16#0e, 1, 16#00), endpoint_masks()}.

root_port_at(Place) -> {Place, root_port(), root_port_masks()}.

open_bridge(Last) ->
    bridge(#{index => 7, bus_first => 0, bus_last => Last, flags => []}, []).

closed_bridge(Listed) ->
    bridge(#{index => 8, bus_first => 0, bus_last => 1, flags => [closed]}, Listed).

%% A host bridge record as the device service hands it: its bytes decoded, so its
%% windows, inbound windows and places are the record's slots, the unused ones zero.
bridge(Fields, Listed) ->
    Places = [#{bus => Bus, device => Device, function => Function, pin => 1}
              || {Bus, Device, Function} <- Listed],
    Unused = #{bus => 0, device => 0, function => 0, pin => 0},
    Window = #{pci => 0, cpu => 0, size => 0, flags => []},
    Record = Fields#{windows => lists:duplicate(?ERX_PCIE_WINDOWS_MAX, Window),
                     inbound => lists:duplicate(?ERX_PCIE_WINDOWS_MAX, Window),
                     places => Places ++ lists:duplicate(?ERX_PCIE_CLOSED_MAX - length(Places), Unused)},
    {ok, Bridge} = erx_abi_layout:decode(erx_pcie_bridge, erx_abi_layout:encode(erx_pcie_bridge, Record)),
    Bridge.

%% The walk run to its end over the ECAM driver on the model, each root port's
%% target applied with the answer ApplyAnswer.
ecam_walk(Kind, Bridge, Table) ->
    ecam_walk(Kind, Bridge, Table, ok).

ecam_walk(Kind, Bridge, Table, ApplyAnswer) ->
    {ok, State} = erx_pcie_ecam:open(Bridge, {erx_pcie_model, {Table, 0}}),
    drive(erx_pcie_walk:start(Bridge, Kind), {erx_pcie_ecam, State, ApplyAnswer}, Table, []).

closed_walk(Kind, Bridge, Table) ->
    {ok, State} = erx_pcie_model:closed(Bridge, Table),
    drive(erx_pcie_walk:start(Bridge, Kind), {erx_pcie_model, State, ok}, Table, []).

%% Each access made through the driver; each root port's target applied by
%% opening its secondary bus in the model when ApplyAnswer is ok. Returns the
%% stop and the root ports applied, with their buses, in order.
drive({_Walk, [{stop, Stop}]}, _Edge, _Table, Applied) ->
    {Stop, lists:reverse(Applied)};
drive({Walk, [{access, Access}]}, {Driver, State, ApplyAnswer}, Table, Applied) ->
    {Answer, Next} = Driver:access(Access, State),
    drive(erx_pcie_walk:step(Answer, Walk), {Driver, Next, ApplyAnswer}, Table, Applied);
drive({Walk, [{root_port, Place, _Read, #{secondary_bus := Bus} = Buses, _Windows}]}, {_, _, ApplyAnswer} = Edge,
      Table, Applied) ->
    ApplyAnswer =:= ok andalso erx_pcie_model:open_bus(Table, Bus),
    drive(erx_pcie_walk:step(ApplyAnswer, Walk), Edge, Table, [{Place, Buses} | Applied]).

places(#{found := Found}) -> [Place || #{place := Place} <- Found].

outcome(Place, #{found := Found}) ->
    [Outcome] = [O || #{place := P, outcome := O} <- Found, P =:= Place],
    Outcome.

an_open_root_bus_finds_every_function_and_numbers_root_ports_in_place_order_test() ->
    Table = erx_pcie_model:new([endpoint_at({0, 0, 0}), single_at({0, 0, 3}),
                                root_port_at({0, 2, 0}), single_at({1, 0, 0}),
                                root_port_at({0, 4, 0}), endpoint_at({2, 5, 0}),
                                single_at({2, 5, 6})]),
    {{done, Result}, Applied} = ecam_walk(later, open_bridge(255), Table),
    ?assertEqual([{0, 0, 0}, {0, 0, 3}, {1, 0, 0}, {2, 5, 0}, {2, 5, 6}], places(Result)),
    ?assertEqual([{{0, 2, 0}, #{primary_bus => 0, secondary_bus => 1, subordinate_bus => 1}},
                  {{0, 4, 0}, #{primary_bus => 0, secondary_bus => 2, subordinate_bus => 2}}], Applied),
    ?assertEqual([{{0, 2, 0}, ok}, {{0, 4, 0}, ok}],
                 [{P, A} || #{place := P, applied := A} <- maps:get(root_ports, Result)]),
    ?assertMatch(#{parent := {0, 2, 0}}, lists:nth(3, maps:get(found, Result))),
    ?assertMatch({read, #{vendor := 16#1af4, header := normal}, #{}}, outcome({0, 0, 0}, Result)).

a_closed_bridge_reaches_only_its_root_port_and_listed_places_test() ->
    RootPort = put(root_port(), 16#0e, 1, 16#81),
    Table = erx_pcie_model:new([{{0, 0, 0}, RootPort, root_port_masks()}, single_at({1, 0, 0}),
                                single_at({1, 1, 0}), single_at({0, 0, 1})]),
    {{done, Result}, Applied} = closed_walk(placing, closed_bridge([{1, 0, 0}]), Table),
    ?assertEqual([{1, 0, 0}], places(Result)),
    ?assertMatch([{{0, 0, 0}, #{secondary_bus := 1}}], Applied),
    Touched = lists:usort([Place || {_Kind, Place, _Offset} <- erx_pcie_model:hardware(Table)]),
    ?assertEqual([{0, 0, 0}, {1, 0, 0}], Touched).

a_header_type_above_1_is_unsupported_without_a_parse_test() ->
    CardBus = put(put(put(blank(), 16#00, 2, 16#104c), 16#0e, 1, 16#02), 16#3d, 1, 9),
    Table = erx_pcie_model:new([{{0, 0, 0}, CardBus, #{}}]),
    {{done, Result}, _} = ecam_walk(placing, open_bridge(255), Table),
    ?assertEqual({unsupported, header_type}, outcome({0, 0, 0}, Result)),
    ?assertMatch([#{identity := #{vendor := 16#104c, header_type := 2}}], maps:get(found, Result)).

a_refused_snapshot_is_malformed_and_gets_one_quieting_write_test() ->
    Refused = put(endpoint(), 16#34, 1, 16#38),
    Table = erx_pcie_model:new([{{0, 0, 0}, Refused, endpoint_masks()}]),
    {{done, Result}, _} = ecam_walk(placing, open_bridge(255), Table),
    ?assertEqual({malformed, capability_pointer}, outcome({0, 0, 0}, Result)),
    Writes = [Offset || {write, {0, 0, 0}, Offset} <- erx_pcie_model:hardware(Table)],
    ?assertEqual([16#04], Writes),
    ?assertEqual(16#0400, erx_pcie_model:register(Table, {0, 0, 0}, {16#04, 2})).

a_placing_walk_sizes_memory_bars_and_restores_them_test() ->
    Table = erx_pcie_model:new([single_at({0, 0, 0})]),
    Before = [erx_pcie_model:register(Table, {0, 0, 0}, R) || R <- registers()],
    {{done, Result}, _} = ecam_walk(placing, open_bridge(255), Table),
    ?assertMatch({read, _, #{0 := 12, 2 := 14}}, outcome({0, 0, 0}, Result)),
    {read, _, Sizes} = outcome({0, 0, 0}, Result),
    ?assertEqual([0, 2], lists:sort(maps:keys(Sizes))),
    ?assertEqual(Before, [erx_pcie_model:register(Table, {0, 0, 0}, R) || R <- registers()]).

registers() -> [{16#04, 2}, {16#10, 4}, {16#14, 4}, {16#18, 4}, {16#1c, 4}].

a_later_walk_writes_nothing_test() ->
    Table = erx_pcie_model:new([single_at({0, 0, 0}), root_port_at({0, 1, 0}), single_at({1, 0, 0})]),
    {{done, _}, _} = ecam_walk(later, open_bridge(255), Table),
    ?assertEqual([], [W || {write, _, _} = W <- erx_pcie_model:hardware(Table)]).

a_root_port_with_a_bar_is_unsupported_with_nothing_below_read_test() ->
    Table = erx_pcie_model:new([{{0, 1, 0}, root_port(), #{16#10 => 16#fffff000}},
                                single_at({1, 0, 0})]),
    {{done, Result}, Applied} = ecam_walk(placing, open_bridge(255), Table),
    ?assertEqual({unsupported, root_port_bar}, outcome({0, 1, 0}, Result)),
    ?assertEqual([], Applied),
    ?assertEqual([], [P || {_, {1, _, _} = P, _} <- erx_pcie_model:hardware(Table)]).

a_type_1_header_below_a_root_port_is_unsupported_test() ->
    Table = erx_pcie_model:new([root_port_at({0, 1, 0}), root_port_at({1, 0, 0}),
                                single_at({2, 0, 0})]),
    {{done, Result}, Applied} = ecam_walk(later, open_bridge(255), Table),
    ?assertEqual({unsupported, below_root_port}, outcome({1, 0, 0}, Result)),
    ?assertMatch([{{0, 1, 0}, _}], Applied),
    ?assertEqual([{1, 0, 0}], places(Result)).

a_root_port_whose_target_did_not_apply_has_nothing_below_read_test() ->
    Table = erx_pcie_model:new([root_port_at({0, 1, 0}), single_at({1, 0, 0})]),
    erx_pcie_model:open_bus(Table, 1),
    {{done, Result}, _} = ecam_walk(later, open_bridge(255), Table, {error, stuck}),
    ?assertMatch([#{place := {0, 1, 0}, applied := {error, stuck}}], maps:get(root_ports, Result)),
    ?assertEqual([], places(Result)),
    ?assertEqual([], [P || {_, {1, _, _} = P, _} <- erx_pcie_model:hardware(Table)]).

bus_numbers_follow_the_root_ports_places_alone_test() ->
    Functions = [{{0, 1, 0}, root_port(), #{16#10 => 16#fffff000}}, root_port_at({0, 2, 0})],
    {{done, Placing}, PlacingApplied} = ecam_walk(placing, open_bridge(255), erx_pcie_model:new(Functions)),
    ?assertEqual({unsupported, root_port_bar}, outcome({0, 1, 0}, Placing)),
    ?assertMatch([{{0, 2, 0}, #{secondary_bus := 2}}], PlacingApplied),
    {{done, _}, LaterApplied} = ecam_walk(later, open_bridge(255), erx_pcie_model:new(Functions)),
    ?assertMatch([{{0, 1, 0}, #{secondary_bus := 1}}, {{0, 2, 0}, #{secondary_bus := 2}}], LaterApplied).

a_sizing_mask_with_holes_is_malformed_test() ->
    Table = erx_pcie_model:new([{{0, 0, 0}, put(endpoint(), 16#0e, 1, 0),
                                 (endpoint_masks())#{16#10 => 16#ff0ff000}}]),
    {{done, Result}, _} = ecam_walk(placing, open_bridge(255), Table),
    ?assertEqual({malformed, {bar_mask, 0}}, outcome({0, 0, 0}, Result)).

a_bar_of_4_gib_is_unplaced_test() ->
    Snapshot = put(put(endpoint(), 16#0e, 1, 0), 16#18, 4, 16#0000000c),
    Table = erx_pcie_model:new([{{0, 0, 0}, Snapshot,
                                 (endpoint_masks())#{16#18 => 0}}]),
    {{done, Result}, _} = ecam_walk(placing, open_bridge(255), Table),
    ?assertMatch({unplaced, #{vendor := 16#1af4}, #{2 := 32}}, outcome({0, 0, 0}, Result)).

a_root_port_past_the_bus_range_is_unsupported_test() ->
    Table = erx_pcie_model:new([root_port_at({0, 1, 0})]),
    {{done, Result}, Applied} = ecam_walk(later, open_bridge(0), Table),
    ?assertEqual({unsupported, bus_range}, outcome({0, 1, 0}, Result)),
    ?assertEqual([], Applied).

%% A function past the bound is listed and quieted, as a function the walk reports but
%% does not place is: its command register ends with memory, I/O and bus master off
%% and INTx disabled, and no function the walk reported is written.
functions_past_the_bound_are_listed_and_quieted_test() ->
    Functions = [{{0, Device, Function}, endpoint(), endpoint_masks()}
                 || Device <- lists:seq(0, 4), Function <- lists:seq(0, 7)],
    Table = erx_pcie_model:new(Functions),
    {{done, Result}, _} = ecam_walk(later, open_bridge(255), Table),
    ?assertEqual(32, length(maps:get(found, Result))),
    Past = [{0, 4, F} || F <- lists:seq(0, 7)],
    ?assertEqual(Past, maps:get(past_bound, Result)),
    ?assertEqual([16#0400], lists:usort([erx_pcie_model:register(Table, P, {16#04, 2}) band 16#0407
                                         || P <- Past])),
    ?assertEqual(Past, lists:usort([P || {write, P, _} <- erx_pcie_model:hardware(Table)])),
    %% Device 4's probe reads its vendor and header type, then each function only
    %% its vendor and command register.
    ?assertEqual([0, 16#04, 16#0e], lists:usort([Offset || {read, {0, 4, _}, Offset}
                                                            <- erx_pcie_model:hardware(Table)])).

%% An unsupported function of each reason is quieted as a malformed one is (the first
%% with I/O decoding on as well), and the
%% endpoint beside it on the root bus keeps its command register as it read.
an_unsupported_function_is_quieted_beside_an_untouched_one_test() ->
    Cases = [{header_type, later, 255, {0, 1, 0},
              [{{0, 1, 0}, put(put(endpoint(), 16#0e, 1, 16#02), 16#04, 2, 16#0007), endpoint_masks()}]},
             {below_root_port, later, 255, {1, 0, 0},
              [root_port_at({0, 1, 0}), root_port_at({1, 0, 0})]},
             {root_port_bar, placing, 255, {0, 1, 0},
              [{{0, 1, 0}, root_port(), #{16#10 => 16#fffff000}}]},
             {bus_range, later, 0, {0, 1, 0}, [root_port_at({0, 1, 0})]}],
    Outcomes = [begin
                    Table = erx_pcie_model:new(Functions ++ [single_at({0, 2, 0})]),
                    Before = erx_pcie_model:register(Table, {0, 2, 0}, {16#04, 2}),
                    {{done, Result}, _} = ecam_walk(Kind, open_bridge(Last), Table),
                    {Reason, outcome(Place, Result),
                     erx_pcie_model:register(Table, Place, {16#04, 2}) band 16#0407,
                     erx_pcie_model:register(Table, {0, 2, 0}, {16#04, 2}) =:= Before}
                end || {Reason, Kind, Last, Place, Functions} <- Cases],
    ?assertEqual([{Reason, {unsupported, Reason}, 16#0400, true} || {Reason, _, _, _, _} <- Cases],
                 Outcomes).

a_link_down_stops_the_walk_test() ->
    Table = erx_pcie_model:new([single_at({0, 0, 0})]),
    erx_pcie_model:set_link(Table, down),
    ?assertMatch({link_down, []}, closed_walk(later, closed_bridge([]), Table)).

ecam_places_each_function_at_its_window_offset_test() ->
    Table = erx_pcie_model:new([single_at({2, 3, 4})]),
    erx_pcie_model:open_bus(Table, 2),
    Bridge = (open_bridge(255))#{bus_first => 1},
    {ok, State} = erx_pcie_ecam:open(Bridge, {erx_pcie_model, {Table, 1}}),
    ?assertMatch({{ok, 16#1af4}, _}, erx_pcie_ecam:access({read, {2, 3, 4}, 0, 2}, State)),
    ?assertEqual([{read, {2, 3, 4}, 0}], erx_pcie_model:hardware(Table)).

ecam_answers_absent_outside_its_bus_range_without_touching_the_window_test() ->
    Table = erx_pcie_model:new([single_at({1, 0, 0})]),
    erx_pcie_model:open_bus(Table, 1),
    {ok, State} = erx_pcie_ecam:open(open_bridge(0), {erx_pcie_model, {Table, 0}}),
    ?assertMatch({{error, absent}, _}, erx_pcie_ecam:access({read, {1, 0, 0}, 0, 4}, State)),
    ?assertMatch({{error, absent}, _}, erx_pcie_ecam:access({write, {1, 0, 0}, 4, 2, 0}, State)),
    ?assertEqual([], erx_pcie_model:hardware(Table)).

ecam_answers_absent_below_its_first_bus_test() ->
    Table = erx_pcie_model:new([single_at({0, 0, 0})]),
    Bridge = (open_bridge(255))#{bus_first => 1},
    {ok, State} = erx_pcie_ecam:open(Bridge, {erx_pcie_model, {Table, 1}}),
    ?assertMatch({{error, absent}, _}, erx_pcie_ecam:access({read, {0, 0, 0}, 0, 4}, State)),
    ?assertEqual([], erx_pcie_model:hardware(Table)).

%% A device past 31 or a function past 7 would carry into the routing ID's next field,
%% {0, 32, 0} into {1, 0, 0}'s block and {0, 0, 8} into {0, 1, 0}'s, so such a place
%% answers absent without touching the window.
ecam_answers_absent_at_a_device_or_function_past_its_field_test() ->
    Table = erx_pcie_model:new([single_at({1, 0, 0}), single_at({0, 1, 0})]),
    erx_pcie_model:open_bus(Table, 1),
    {ok, State} = erx_pcie_ecam:open(open_bridge(255), {erx_pcie_model, {Table, 0}}),
    ?assertMatch({{error, absent}, _}, erx_pcie_ecam:access({read, {0, 32, 0}, 0, 4}, State)),
    ?assertMatch({{error, absent}, _}, erx_pcie_ecam:access({read, {0, 0, 8}, 0, 4}, State)),
    ?assertMatch({{error, absent}, _}, erx_pcie_ecam:access({write, {0, 0, 8}, 4, 2, 0}, State)),
    ?assertEqual([], erx_pcie_model:hardware(Table)).

ecam_takes_all_ones_as_absent_only_at_offset_0_test() ->
    Table = erx_pcie_model:new([]),
    {ok, State} = erx_pcie_ecam:open(open_bridge(255), {erx_pcie_model, {Table, 0}}),
    ?assertMatch({{error, absent}, _}, erx_pcie_ecam:access({read, {0, 0, 0}, 0, 4}, State)),
    ?assertMatch({{ok, 16#ffff}, _}, erx_pcie_ecam:access({read, {0, 0, 0}, 4, 2}, State)),
    ?assertMatch({ok, _}, erx_pcie_ecam:ready(#{}, State)).

%% A tree whose bus-range reaches past its ECAM reg: the window holds two buses, so a place
%% on bus 2 answers absent before the window is asked, and one on bus 1 is reached.
ecam_answers_absent_past_its_window_test() ->
    Table = erx_pcie_model:new([single_at({1, 0, 0}), single_at({2, 0, 0})]),
    erx_pcie_model:open_bus(Table, 1),
    erx_pcie_model:open_bus(Table, 2),
    {ok, State} = erx_pcie_ecam:open(open_bridge(255), {erx_pcie_model, {Table, 0, 2}}),
    ?assertMatch({{error, absent}, _}, erx_pcie_ecam:access({read, {2, 0, 0}, 0, 4}, State)),
    ?assertMatch({{error, absent}, _}, erx_pcie_ecam:access({write, {2, 0, 0}, 4, 2, 0}, State)),
    ?assertMatch({{ok, 16#1af4}, _}, erx_pcie_ecam:access({read, {1, 0, 0}, 0, 2}, State)),
    ?assertEqual([{read, {1, 0, 0}, 0}], erx_pcie_model:hardware(Table)).

%% The windows a root port is numbered with, when its I/O base reads Base and takes
%% the bits Mask lets through.
io_window(Base, Mask) ->
    RootPort = put(root_port(), 16#1c, 1, Base),
    Table = erx_pcie_model:new([{{0, 0, 0}, RootPort, maps:merge(root_port_masks(), #{16#1c => Mask})}]),
    {{done, #{root_ports := [#{optional := Windows}]}}, _Applied} = ecam_walk(later, open_bridge(255), Table),
    {Windows, [Entry || {write, {0, 0, 0}, 16#1c} = Entry <- erx_pcie_model:hardware(Table)]}.

%% An optional window whose base reads zero is probed by writing its every bit, as
%% pci_pci.c:500-513 does: one whose base stays zero is not implemented, one that
%% takes the bits is; a base that reads nonzero is implemented without a write.
a_root_ports_optional_windows_are_probed_only_when_their_base_reads_zero_test() ->
    ?assertEqual({[prefetch], [{write, {0, 0, 0}, 16#1c}]}, io_window(0, 0)),
    ?assertEqual({[io, prefetch], [{write, {0, 0, 0}, 16#1c}]}, io_window(0, 16#f0)),
    ?assertEqual({[io, prefetch], []}, io_window(16#f0, 16#f0)).

%% --- The structures' bound (docs/design-virtio-pci.md, "Regions") ---------------------

%% A bridge of two single-function virtio endpoints, the honest one at {0, 2, 0}, walked
%% placing; the outcome of {0, 1, 0} with the snapshot given, and the honest one's.
beside_honest(Snapshot) ->
    beside_honest(Snapshot, endpoint_masks()).

beside_honest(Snapshot, Masks) ->
    Honest = put(virtio(virtio_regions()), 16#0e, 1, 0),
    Table = erx_pcie_model:new([{{0, 1, 0}, put(Snapshot, 16#0e, 1, 0), Masks},
                                {{0, 2, 0}, Honest, endpoint_masks()}]),
    {{done, Result}, _} = ecam_walk(placing, open_bridge(0), Table),
    ?assertMatch({read, _, #{2 := 14}}, outcome({0, 2, 0}, Result)),
    outcome({0, 1, 0}, Result).

%% The regions with the one of Type (its cfg_type byte) replaced by Region.
regions_with(Type, Region) ->
    lists:keyreplace(Type, 1, virtio_regions(), Region).

% The notify region ends at 0x4000, BAR 2's 16 KiB.
a_region_ending_at_its_bars_size_is_read_test() ->
    ?assertMatch({read, #{regions := #{notify := #{offset := 16#3800, length := 16#800}}}, _},
                 beside_honest(virtio(virtio_regions()))).

a_region_one_byte_past_its_bar_is_malformed_beside_a_read_function_test() ->
    ?assertEqual({malformed, {region, notify}},
                 beside_honest(virtio(regions_with(2, {2, 2, 16#3800, 16#0801})))),
    %% BAR 0 is 4 KiB.
    ?assertEqual({malformed, {region, common}},
                 beside_honest(virtio(regions_with(1, {1, 0, 16#0800, 16#0801})))).

%% A function whose MSI-X table lies past its BAR takes itself off and no other.
an_msix_table_past_its_bar_is_malformed_beside_a_read_function_test() ->
    %% Three entries from 0x3ff0 end at 0x4020, past BAR 2's 16 KiB.
    ?assertEqual({malformed, msix_table}, beside_honest(put(endpoint(), 16#44, 4, 16#00003ff2))),
    ?assertMatch({read, _, _}, beside_honest(put(endpoint(), 16#44, 4, 16#00003fd2))).

a_region_over_the_msix_table_is_malformed_beside_a_read_function_test() ->
    Notify = {2, 2, 16#0000, 16#2001},
    ?assertEqual({malformed, {overlap, common, notify}},
                 beside_honest(virtio(regions_with(2, Notify)))),
    ?assertEqual({malformed, {overlap, notify, msix_table}},
                 beside_honest(virtio([Notify]))),
    ?assertMatch({read, _, _}, beside_honest(virtio([{2, 2, 16#0000, 16#2000}]))).

%% A function refused after sizing gets the quieting write a refused snapshot gets:
%% its command register ends with memory, I/O and bus master off and INTx disabled,
%% so the decoding firmware left on does not stay live at an address placement may
%% hand to the honest function beside it, whose command register is as it read.
a_function_refused_after_sizing_is_quieted_test() ->
    Lying = [{msix_table_past_its_bar,
              put(endpoint(), 16#44, 4, 16#00003ff2), endpoint_masks()},
             {region_past_its_bar,
              virtio(regions_with(2, {2, 2, 16#3800, 16#0801})), endpoint_masks()},
             {regions_sharing_a_byte,
              virtio(regions_with(2, {2, 2, 16#0000, 16#2001})), endpoint_masks()},
             {bar_mask_with_holes,
              endpoint(), (endpoint_masks())#{16#10 => 16#ff0ff000}}],
    Outcomes = [begin
                    Table = erx_pcie_model:new([{{0, 1, 0}, put(Snapshot, 16#0e, 1, 0), Masks},
                                                {{0, 2, 0}, put(endpoint(), 16#0e, 1, 0), endpoint_masks()}]),
                    {{done, Result}, _} = ecam_walk(placing, open_bridge(0), Table),
                    {Case, outcome({0, 1, 0}, Result),
                     erx_pcie_model:register(Table, {0, 1, 0}, {16#04, 2}),
                     erx_pcie_model:register(Table, {0, 2, 0}, {16#04, 2})}
                end || {Case, Snapshot, Masks} <- Lying],
    ?assertMatch([{msix_table_past_its_bar, {malformed, msix_table}, 16#0400, 16#0006},
                  {region_past_its_bar, {malformed, {region, _}}, 16#0400, 16#0006},
                  {regions_sharing_a_byte, {malformed, {overlap, _, _}}, 16#0400, 16#0006},
                  {bar_mask_with_holes, {malformed, {bar_mask, 0}}, 16#0400, 16#0006}],
                 Outcomes).

%% An unplaced function's structures are held to its hardware sizes alone.
a_function_with_a_4_gib_bar_and_its_regions_inside_is_unplaced_test() ->
    Snapshot = put(virtio(virtio_regions()), 16#18, 4, 16#0000000c),
    ?assertMatch({unplaced, #{regions := #{notify := _}}, #{2 := 32}},
                 beside_honest(Snapshot, (endpoint_masks())#{16#18 => 0})),
    Lying = put(virtio(regions_with(4, {4, 0, 0, 16#1001})), 16#18, 4, 16#0000000c),
    ?assertEqual({malformed, {region, device}}, beside_honest(Lying, (endpoint_masks())#{16#18 => 0})).
