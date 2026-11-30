# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require 'open3'
require 'tmpdir'
require_relative '../fixtures/erlang_build'

# Runs test/erlang/erx_usb_bus_tests.erl, the bus process row of docs/design-usb.md's
# host tests: the domain's top supervisor, erx_usb, with its places and a bus group,
# the bus process over erx_usb_bus_core and the hub function over erx_usb_hub_core,
# against erx_usb_fake_xhci, a controller speaking the design's controller-to-bus
# protocol, on stock's emulator (ERX_ERL and ERX_ERLC, which make check supplies),
# against the sources as they are and against each seeded fault, where the named case
# must fail.
class ErxUsbBusTest < Minitest::Test
  # erx_blk holds the mass-storage function's write path and block transport.
  APPLICATIONS = %w[erx erx_usb erx_blk].freeze
  # The places' grants need the stand-ins of the erx modules a grant calls; the HID function is a stand-in the
  # cases end at will.
  TESTS = %w[
    test/erlang/stand_in/erx_dist.erl
    test/erlang/stand_in/erx_connections.erl
    test/erlang/stand_in/erx_usb_hid.erl
    test/erlang/erx_usb_desc_tests.erl
    test/erlang/erx_fault_plan.erl
    test/erlang/erx_usb_fake_stick.erl
    test/erlang/erx_usb_fake_xhci.erl
    test/erlang/erx_usb_bus_tests.erl
    test/erlang/erx_pcie_log_capture.erl
  ].freeze
  DEADLINE_SECONDS = '300'
  # The domain's drive records, as the domain library writes them: drives 0 and 1 on
  # the USB controllers (docs/design-fiasco.md, "Drive records").
  DRIVE_RECORDS = %w[-erx_record drive usb 0 -erx_record drive usb 1].freeze
  # Every EUnit timeout scaled by 12: the default per-case timeout from 5 s to 60 s, above
  # the cases' own waits (WAIT_MS), and any explicit {timeout, N, ...} to 12 N s.
  TIMEOUT_SCALE = 12
  BUS = 'erlang/apps/erx_usb/src/erx_usb_bus.erl'
  HOLD = 'erlang/apps/erx/src/erx_driver_hold.erl'
  CORE = 'erlang/apps/erx_usb/src/erx_usb_bus_core.erl'
  BUS_SUP = 'erlang/apps/erx_usb/src/erx_usb_bus_sup.erl'
  TOP = 'erlang/apps/erx_usb/src/erx_usb.erl'
  DRIVER_CTL = 'erlang/apps/erx/src/erx_driver_ctl.erl'
  BOT = 'erlang/apps/erx_usb/src/erx_usb_bot.erl'
  BOT_CORE = 'erlang/apps/erx_usb/src/erx_usb_bot_core.erl'
  PIPE = 'erlang/apps/erx_usb/src/erx_usb_pipe.erl'
  BLK_USB = 'erlang/apps/erx_blk/src/erx_blk_usb.erl'

  Seed = Data.define(:fault, :module_path, :anchor, :replacement, :catching_case)

  SEEDS = [
    Seed.new(fault: 'a function whose start fails sends no end',
             module_path: BUS,
             anchor: '            {Bus, [{function_ended, Ref, Interface, Run, start_failure(Failed)} | Ended]}',
             replacement: '            {Bus, Ended}',
             catching_case: 'a_function_whose_start_fails_ends_test'),
    Seed.new(fault: "a detach that leaves the device's functions running",
             module_path: BUS,
             anchor: '    request({detach, Ref}, {stop_instances(Ref, Bus), Ended});',
             replacement: '    request({detach, Ref}, {Bus, Ended});',
             catching_case: 'a_hub_removed_detaches_below_it_first_test'),
    Seed.new(fault: "a hub's report passed on with the running instance's number, whoever sent it",
             module_path: BUS,
             anchor: "        \#{} -> {noreply, Bus}\n    end;\nhandle_info({'DOWN'",
             replacement: "        \#{} -> case [R || _ := {H, _, R, _} <- Instances, H =:= Hub] of\n" \
                          "                   [Run] -> {noreply, handle({changed, Hub, Set, Run, Pid}, Bus)};\n" \
                          "                   _ -> {noreply, Bus}\n" \
                          "               end\n    end;\nhandle_info({'DOWN'",
             catching_case: 'a_report_from_an_ended_hub_instance_is_dropped_test'),
    Seed.new(fault: "a hub port's connection change cleared by the wrong feature",
             module_path: CORE,
             anchor: 'port_change_feature(connection) -> ?ERX_USB_PORT_FEATURE_C_CONNECTION;',
             replacement: 'port_change_feature(connection) -> ?ERX_USB_PORT_FEATURE_C_ENABLE;',
             catching_case: 'a_hub_with_a_child_enumerates_it_test'),
    Seed.new(fault: "an instance's exit reason dropped, every end passed as a crash",
             module_path: BUS,
             anchor: '{noreply, handle({function_ended, Ref, Interface, Run, Reason},',
             replacement: '{noreply, handle({function_ended, Ref, Interface, Run, crashed},',
             catching_case: 'an_unusable_interface_leaves_the_others_running_test'),
    Seed.new(fault: 'a function told to go before the bus monitors it, its reason lost as noproc',
             module_path: BUS,
             anchor: "            Instance = {Ref, Interface, Run, monitor(process, Pid)},\n            ok = go(Pid),\n",
             replacement: "            ok = go(Pid),\n            timer:sleep(50),\n            Instance = {Ref, Interface, Run, monitor(process, Pid)},\n",
             catching_case: 'an_unusable_interface_leaves_the_others_running_test'),
    Seed.new(fault: "a failed start's reason dropped, every failed start counted",
             module_path: BUS,
             anchor: 'start_failure({error, Reason}) -> Reason;',
             replacement: 'start_failure({error, _Reason}) -> crashed;',
             catching_case: 'an_unusable_start_is_final_test'),
    Seed.new(fault: "the bus group's child id kept apart from its unit's name, so usb_ctl's units name no group",
         module_path: TOP,
         anchor: 'supervisor:start_child(?MODULE, #{id => ?UNIT,',
         replacement: 'supervisor:start_child(?MODULE, #{id => {controller, 0},',
         catching_case: 'usb_ctl_acts_on_the_bus_group_test'),
    Seed.new(fault: "a start of a child the supervisor does not have answered failed, so a domain without its bus group fails",
             module_path: DRIVER_CTL,
             anchor: "        {error, running} -> {error, running};\n        {error, not_found} -> absent;\n",
             replacement: "        {error, running} -> {error, running};\n",
             catching_case: 'usb_ctl_without_a_bus_group_answers_badarg_test'),
    Seed.new(fault: "a bus group's intensity a count of restarts, not derived from the controller's hold",
             module_path: BUS_SUP,
             anchor: 'intensity => erx_driver_hold:starts_within(Period, ?ERX_USB_CONTROLLER_HOLD_MS),',
             replacement: 'intensity => 3,',
             catching_case: 'a_controller_failing_at_every_reset_is_restarted_once_per_hold_test'),
    Seed.new(fault: "a hold's intensity counting a period's seconds and not the second a restart is taken at, " \
                    'so held starts exhaust the supervisor',
             module_path: HOLD,
             anchor: '((Period + 1) * 1000 + HoldMs - 1) div HoldMs.',
             replacement: '(Period * 1000 + HoldMs - 1) div HoldMs.',
             catching_case: 'starts_within_is_the_least_intensity_held_starts_never_exhaust_test'),
    Seed.new(fault: "a BOT function's pipe reset answered without resetting the pipe",
             module_path: BOT,
             anchor: '    {[], B#bot{step = {erx_usb_pipe:post_reset_pipe(In), reset_pipe}}};',
             replacement: '    {[{reset_pipe, ok}], B};',
             catching_case: 'a_stalled_data_phase_is_cleared_and_explained_test'),
    Seed.new(fault: 'a bulk-out completion counting none of the bytes written',
             module_path: PIPE,
             anchor: '{usb, Pipe, Tag, {ok, byte_size(Data)}}',
             replacement: '{usb, Pipe, Tag, {ok, 0}}',
             catching_case: 'a_stick_serves_its_medium_test'),
    Seed.new(fault: "a medium's transport linked to its function, so the transport's crash ends the function",
             module_path: BLK_USB,
             anchor: '    {ok, Transport = {Pid, _Monitor}} = gen_server:start_monitor(?MODULE, Medium, []),',
             replacement: "    {ok, Pid} = gen_server:start_link(?MODULE, Medium, []),\n    Transport = {Pid, monitor(process, Pid)},",
             catching_case: 'a_transport_crash_ends_only_its_medium_test'),
    Seed.new(fault: "the function's end_medium clause dropped, so a grant asked again ends no medium",
             module_path: BOT,
             anchor: 'handle_info({erx_blk_drive, end_medium, {Lun, Ref}}, B = #bot{units = Units}) ->',
             replacement: 'handle_info({erx_blk_drive, end_medium_dropped, {Lun, Ref}}, B = #bot{units = Units}) ->',
             catching_case: 'a_grant_asked_again_ends_its_medium_through_the_function_test'),
    Seed.new(fault: 'UNIT ATTENTION ignored: only NOT READY ends a medium',
             module_path: BOT_CORE,
             anchor: '    Ends = case Key =:= ?ERX_SCSI_SENSE_KEY_NOT_READY orelse Key =:= ?ERX_SCSI_SENSE_KEY_UNIT_ATTENTION of',
             replacement: '    Ends = case Key =:= ?ERX_SCSI_SENSE_KEY_NOT_READY of',
             catching_case: 'a_medium_swapped_ends_by_unit_attention_test'),
    Seed.new(fault: 'no attempt deadline: a silent transfer waits for the answer bound',
             module_path: BOT_CORE,
             anchor: '        #{attempt := At} when Now - At >= ?ERX_USB_BOT_ATTEMPT_MS ->',
             replacement: '        #{attempt := At} when Now - At >= ?ERX_USB_BOT_ATTEMPT_MS * 1000 ->',
             catching_case: 'a_stick_silent_mid_read_keeps_its_mount_test_'),
    Seed.new(fault: 'a class reset tells no window of its break',
             module_path: BOT,
             anchor: '    _ = [erx_blk_window:break(Window) || _Lun := #{window := Window} <- Units],',
             replacement: '    _ = Units,',
             catching_case: 'a_reset_recovery_is_a_break_test_'),
    Seed.new(fault: 'every medium of a unit logged',
             module_path: BOT,
             anchor: 'first_medium(#{media := Media}) -> Media =:= 1.',
             replacement: 'first_medium(#{media := _Media}) -> true.',
             catching_case: 'a_unit_logs_its_first_medium_alone_test'),
    Seed.new(fault: 'every unit refused, the function runs on',
             module_path: BOT,
             anchor: '            {stop, erx_usb_bus_core:unusable(Why), B};',
             replacement: '            {More, B};',
             catching_case: 'an_interface_of_another_shape_ends_unusable_test_'),
    Seed.new(fault: 'a qualifier other than 0 read as the type',
             module_path: BOT,
             anchor: 'unit(inquiring, {ok, #{qualifier := Qualifier}}) when Qualifier =/= 0 ->',
             replacement: 'unit(inquiring, {ok, #{qualifier := Qualifier}}) when Qualifier > 7 ->',
             catching_case: 'an_interface_of_another_shape_ends_unusable_test_'),
    Seed.new(fault: "a removable unit refused for its medium's block length",
             module_path: BOT,
             anchor: '    {Unit#{state := other_length, other_media := Others + 1}, {not_served, Length}};',
             replacement: "    _ = {Unit, Others},\n    {{refused, {block_length, Length}}, none};",
             catching_case: 'a_removable_units_medium_of_another_length_is_unserved_test_'),
    Seed.new(fault: 'every medium of another block length logged',
             module_path: BOT,
             anchor: 'first_other_medium(#{other_media := Others}) -> Others =:= 1.',
             replacement: 'first_other_medium(#{other_media := _Others}) -> true.',
             catching_case: 'a_removable_units_medium_of_another_length_is_unserved_test_'),
    Seed.new(fault: 'a medium of another block length asked its capacity at every poll',
             module_path: BOT,
             anchor: "unit(Unit = \#{state := other_length}, ok) ->\n    {Unit, wait};\n",
             replacement: '',
             catching_case: 'a_removable_units_medium_of_another_length_is_unserved_test_'),
    Seed.new(fault: 'a fixed unit polled for a medium of another block length',
             module_path: BOT,
             anchor: 'unit(Unit = #{state := State, removable := true, other_media := Others}',
             replacement: 'unit(Unit = #{state := State, other_media := Others}',
             catching_case: 'an_interface_of_another_shape_ends_unusable_test_')
  ].freeze

  def test_the_cases_pass
    output, status = run_cases({})
    assert status.success?, output
  end

  def test_each_seeded_fault_fails_its_case
    SEEDS.each do |seed|
      source = File.binread(File.join(ErlangBuild::ROOT, seed.module_path))
      assert_equal 1, source.scan(seed.anchor).size, "seed anchor for #{seed.fault} is not unique"
      output, status = run_cases({ seed.module_path => source.sub(seed.anchor) { seed.replacement } },
                                 only: seed.catching_case)
      refute status.success?, "#{seed.fault}: the cases passed"
      assert_match(/#{Regexp.escape(seed.catching_case)}[^\n]*\*(failed|timed out)\*/, output, seed.fault)
    end
  end

  private

  # The cases run with the logger off, so the crashes the cases cause keep each case's
  # verdict on its line, and with EUnit's per-case timeout scaled from 5 s to 60 s, above
  # the cases' own waits (WAIT_MS), so a loaded host fails no case that would pass. All
  # of them run, or with only: the one case named, which a seeded fault must fail, so a
  # seed's run spends no time on cases whose verdicts it does not read.
  def run_cases(replaced, only: nil)
    spec = only ? ErlangBuild.eunit_spec(TESTS, only) : 'erx_usb_bus_tests'
    Dir.mktmpdir('erx-usb-bus-test') do |work|
      ErlangBuild.compile(work, applications: APPLICATIONS, tests: TESTS, replaced: replaced)
      ErlangBuild.capture_eunit('gtimeout', '-k', '10', DEADLINE_SECONDS, ENV.fetch('ERX_ERL'), '-noshell',
                                '-kernel', 'logger_level', 'none', '-pa', work, *DRIVE_RECORDS,
                                '-eval', ErlangBuild.eunit_eval(spec, scale_timeouts: TIMEOUT_SCALE),
                                chdir: work, stdin_data: '')
    end
  end
end
