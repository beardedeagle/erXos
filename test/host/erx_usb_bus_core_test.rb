# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require 'open3'
require 'tmpdir'
require_relative '../fixtures/erlang_build'

# Runs test/erlang/erx_usb_bus_core_tests.erl, the bus core explored to a fixed point
# against a simulated bus and its traces, against the module compiled from source on
# stock's emulator (ERX_ERL and ERX_ERLC, which make check supplies). Then each seeded
# fault of docs/design-usb.md's bus core row that this module carries, applied to a
# copy of the module, must fail what it names: one case, or the exploration at the
# smallest depth that catches it, so the seeds cost seconds; every depth named is
# within one of the module's own, so the unseeded run explores every path it does.
class ErxUsbBusCoreTest < Minitest::Test
  APPLICATIONS = %w[erx_usb].freeze
  CORE = 'erlang/apps/erx_usb/src/erx_usb_bus_core.erl'
  TESTS = %w[test/erlang/erx_usb_bus_core_tests.erl test/erlang/erx_usb_desc_tests.erl
             test/erlang/erx_hid_desc_tests.erl].freeze
  DEADLINE_SECONDS = '900'

  Seed = Data.define(:fault, :anchor, :replacement, :catching)

  # A port's enumeration under the core's next fresh reference, and the fault that names
  # instead, after a port reset, the reference handed out just before it: in a trace of
  # one device, the one its port reset retired.
  REATTACH_FRESH = "enumerate(Id, N, Speed, State0 = \#{next := Ref = {device, Next}}) ->\n"
  REATTACH_REUSED = "enumerate(Id, N, Speed, State0 = \#{next := {device, Next}}) ->\n" \
                    "    Ref = case history(Id, N, State0) of\n" \
                    "              \#{kept := none} -> {device, Next};\n" \
                    "              \#{} -> {device, Next - 1}\n" \
                    "          end,\n"

  SEEDS = [
    Seed.new(fault: "the translator's hub named by its slot, which a device can take after the hub detached",
             anchor: "tt := TT}, \#{hubs := Hubs}) ->\n" \
                     "    Translator = case TT of\n" \
                     "                     none ->\n" \
                     "                         none;\n" \
                     "                     {HubRef, Port} ->\n" \
                     "                         \#{multi_tt := Multi} = maps:get(HubRef, Hubs),\n" \
                     "                         \#{hub => HubRef, port => Port, multi => Multi}\n",
             replacement: "tt := TT}, \#{hubs := Hubs, devices := Devices}) ->\n" \
                          "    Translator = case TT of\n" \
                          "                     none ->\n" \
                          "                         none;\n" \
                          "                     {HubRef, Port} ->\n" \
                          "                         \#{multi_tt := Multi} = maps:get(HubRef, Hubs),\n" \
                          "                         \#{hub => maps:get(slot, maps:get(HubRef, Devices)), port => Port,\n" \
                          "                           multi => Multi}\n",
             catching: [3, 0, 0]),
    Seed.new(fault: "a translator's failed clear ignored, so its hub stays attached",
             anchor: "translator_failed(Hub, Reason, State = \#{devices := Devices}) when is_map_key(Hub, Devices) ->\n" \
                     "    fail_device(Hub, {hub, {tt_clear, Reason}}, retry, State);\n",
             replacement: '',
             catching: 'a_failed_translator_clear_detaches_its_hub_test'),
    Seed.new(fault: 'a connection change with the port still connected not detaching the occupant',
             anchor: 'false -> set_port(Id, N, {settling, Now + ?ERX_USB_POWER_UP_DELAY_MS}, State)',
             replacement: 'false when Port =/= empty -> {[], State}; ' \
                          'false -> set_port(Id, N, {settling, Now + ?ERX_USB_POWER_UP_DELAY_MS}, State)',
             catching: [3, 0, 0]),
    Seed.new(fault: "the address-zero turn released at the reset's end instead of the address",
             anchor: "holds_turn({recovering, _At, _Speed}) -> true;\n" \
                     'holds_turn({enumerating, _Ref, Step}) -> Step =:= enabling_slot orelse Step =:= addressing;',
             replacement: "holds_turn({recovering, _At, _Speed}) -> false;\n" \
                          'holds_turn({enumerating, _Ref, _Step}) -> false;',
             catching: [2, 0, 0]),
    Seed.new(fault: 'the turn released when Address Device is sent, before its answer',
             anchor: 'holds_turn({enumerating, _Ref, Step}) -> Step =:= enabling_slot orelse Step =:= addressing;',
             replacement: 'holds_turn({enumerating, _Ref, Step}) -> Step =:= enabling_slot;',
             catching: [2, 0, 0]),
    Seed.new(fault: "a port's status read before the hub's power-good time",
             anchor: 'next_read(Id, Hub = #{pending := [Target | _], power := good}) ->',
             replacement: 'next_read(Id, Hub = #{pending := [Target | _]}) ->',
             catching: 'the_root_hub_powers_its_ports_before_reading_them_test'),
    Seed.new(fault: 'a hub detached before the devices below it',
             anchor: '{Actions ++ [{detach, Ref}],',
             replacement: '{[{detach, Ref} | Actions],',
             catching: 'a_hub_detached_during_its_childs_enumeration_test'),

    Seed.new(fault: 'a port given up with its device still enabled, the turn handed on',
             anchor: '{disabling, Reason, Verdict, holds_turn_below(Old, State)}',
             replacement: '{disabled, Reason, final}',
             catching: [2, 1, 0]),
    Seed.new(fault: 'a port given up after its address keeping the turn, so two ports hold it',
             anchor: '{disabling, Reason, Verdict, holds_turn_below(Old, State)}',
             replacement: '{disabling, Reason, Verdict, true}',
             catching: [2, 1, 0]),
    Seed.new(fault: "a port's new state dropping its occupant without detaching it",
             anchor: 'case occupant(Old) -- occupant(New) of',
             replacement: 'case occupant(Old) -- occupant(Old) of',
             catching: [2, 0, 0]),
    Seed.new(fault: "a hub given up handing on the turn a port below it held",
             anchor: 'holds_turn_below(Old, State)}',
             replacement: 'holds_turn(Old)}',
             catching: 'a_hub_given_up_keeps_its_childs_turn_test'),
    Seed.new(fault: "a full-speed device's EP0 packet size left at 8 when its descriptor says otherwise",
             anchor: 'Packet -> request(Ref, ep0_packet, {evaluate_context, #{ep0_packet => Packet}}, State)',
             replacement: '_Packet -> read_device(Ref, State)',
             catching: [1, 0, 0]),
    Seed.new(fault: 'the step an answer echoes ignored, so a stale answer is taken at the step awaiting its kind',
             anchor: 'device_answered(Ref, Step, Kind, Result, Now, State = #{devices := Devices}) ->',
             replacement: 'device_answered(Ref, _Echoed, Kind, Result, Now, State = #{devices := Devices}) ->',
             catching: [1, 0, 0]),
    Seed.new(fault: "a hub configured without its hub descriptor, so it never enters the bus",
             anchor: "\#{alternate := 0} ->\n            read_hub_descriptor(Ref, State);",
             replacement: "\#{alternate := 0} ->\n            configure_endpoints(Ref, State);",
             catching: [1, 0, 0]),
    Seed.new(fault: "a device's first request sent at its address answer, without FreeBSD's settle",
             anchor: 'set_step(Ref, {address_settle, Now + ?ERX_USB_SET_ADDRESS_SETTLE_MS}, State);',
             replacement: 'first_read(Ref, State);',
             catching: [1, 0, 0]),
    Seed.new(fault: 'a hub six tiers below the root powering its ports',
             anchor: 'hub_power(Route) when length(Route) > ?ERX_USB_HUB_DEPTH_MAX -> unpowered;',
             replacement: 'hub_power(Route) when length(Route) > ?ERX_USB_HUB_DEPTH_MAX + 1 -> unpowered;',
             catching: 'a_hub_past_the_depth_limit_keeps_its_ports_off_test'),
    Seed.new(fault: 'the attempt throttle removed, so a settled port always starts an attempt',
             anchor: 'erx_usb_pace:admit(Attempts, Now, ?ERX_USB_PORT_ATTEMPTS_MAX, ?ERX_USB_PORT_ATTEMPT_WINDOW_MS)',
             replacement: 'erx_usb_pace:admit(Attempts, Now, 1 bsl 30, ?ERX_USB_PORT_ATTEMPT_WINDOW_MS)',
             catching: 'a_port_starts_at_most_three_attempts_a_minute_test'),
    Seed.new(fault: "a port's attempts never leaving the window",
             anchor: 'erx_usb_pace:admit(Attempts, Now, ?ERX_USB_PORT_ATTEMPTS_MAX, ?ERX_USB_PORT_ATTEMPT_WINDOW_MS)',
             replacement: 'erx_usb_pace:admit(Attempts, Now, ?ERX_USB_PORT_ATTEMPTS_MAX, 1 bsl 60)',
             catching: 'a_port_starts_at_most_three_attempts_a_minute_test'),
    Seed.new(fault: 'an over-current change logged on every change',
             anchor: '{[{log, Id, N, over_current} || not Logged],',
             replacement: '{[{log, Id, N, over_current} || is_boolean(Logged)],',
             catching: 'over_current_changes_are_logged_once_per_attempt_test'),
    Seed.new(fault: 'the over-current log not rearmed by an attempt',
             anchor: 'History#{attempts := Admitted, over_current_logged := false}',
             replacement: 'History#{attempts := Admitted}',
             catching: 'over_current_changes_are_logged_once_per_attempt_test'),
    Seed.new(fault: "a function restarted before its pipes' resets answer, so the new instance meets a " \
                    'transfer its predecessor posted',
             anchor: "reset_next_or_start(Ref, Interface, [Address || \#{address := Address} <- Pipes],\n",
             replacement: "reset_next_or_start(Ref, Interface, [],\n",
             catching: [1, 0, 1]),
    Seed.new(fault: "a pipe's failed reset keeping the device",
             anchor: '{error, Reason} -> fail_device(Ref, {function, Interface, {reset_pipe, Reason}}, retry, State)',
             replacement: '{error, _Reason} -> reset_next_or_start(Ref, Interface, Left, Current, State)',
             catching: [1, 1, 1]),
    Seed.new(fault: "the restart bound removed, so a function that keeps ending is restarted forever",
             anchor: 'erx_usb_pace:admit(Ends, Now, ?ERX_USB_FUNCTION_RESTARTS_MAX, ?ERX_USB_FUNCTION_RESTART_WINDOW_MS)',
             replacement: 'erx_usb_pace:admit(Ends, Now, 1 bsl 30, ?ERX_USB_FUNCTION_RESTART_WINDOW_MS)',
             catching: 'a_function_past_its_restarts_is_held_then_restarted_test'),
    Seed.new(fault: 'an end past the bound detaching its device instead of holding the next restart',
             anchor: "        {refused, Until} ->\n            \#{port := {Id, N}}",
             replacement: "        {refused, Until} when Until > 0 ->\n" \
                          "            fail_device(Ref, {function, Interface, Name}, retry, State);\n" \
                          "        {refused, Until} ->\n            \#{port := {Id, N}}",
             catching: 'a_function_past_its_restarts_is_held_then_restarted_test'),
    Seed.new(fault: 'a held restart not started when the oldest end leaves the window',
             anchor: 'lists:foldl(fun(Ref, Acc) -> release(Ref, Now, Acc) end, {Actions0, State0},',
             replacement: 'lists:foldl(fun(_Ref, Acc) -> Acc end, {Actions0, State0},',
             catching: 'a_function_past_its_restarts_is_held_then_restarted_test'),
    Seed.new(fault: 'every failure a final verdict, so a port given up is never tried again',
             anchor: 'disabled(Reason, retry, Now) -> {disabled, Reason, {retry, Now + ?ERX_USB_POWER_UP_DELAY_MS}}.',
             replacement: 'disabled(Reason, retry, _Now) -> {disabled, Reason, final}.',
             catching: 'a_device_failing_every_attempt_is_tried_again_at_the_paced_rate_test'),
    Seed.new(fault: 'a device none of whose functions is usable kept on its port',
             anchor: '[] -> fail_device(Ref, no_usable_function, final, State);',
             replacement: '[] -> {[], State};',
             catching: 'a_device_with_no_usable_function_is_disabled_for_good_test'),
    Seed.new(fault: 'a device none of whose functions is usable tried again, though no attempt changes it',
             anchor: '[] -> fail_device(Ref, no_usable_function, final, State);',
             replacement: '[] -> fail_device(Ref, no_usable_function, retry, State);',
             catching: 'a_device_with_no_usable_function_is_disabled_for_good_test'),
    Seed.new(fault: 'a configuration a rule of the design refuses tried again at every attempt',
             anchor: 'claimed({refused, Reason}) -> refuse(Reason, final);',
             replacement: 'claimed({refused, Reason}) -> refuse(Reason, retry);',
             catching: 'a_device_the_design_refuses_is_disabled_for_good_test'),
    Seed.new(fault: 'a hub at SuperSpeed tried again at every attempt',
             anchor: 'refuse(superspeed_hub, final)',
             replacement: 'refuse(superspeed_hub, retry)',
             catching: 'a_device_the_design_refuses_is_disabled_for_good_test'),
    Seed.new(fault: 'an unusable end taken as a failure, so the function is restarted and counted toward ' \
                    'the bound',
             anchor: "ended(Ref, Interface, {shutdown, {unusable, Why}}, Current, _Now, State0) ->\n" \
                     "    State = put_run(Ref, Interface, Current\#{state := {unusable, Why}}, State0),\n" \
                     "    case [I || I := \#{state := S} <- runs(Ref, State), not is_tuple(S) orelse element(1, S) =/= unusable] of\n" \
                     "        [] -> fail_device(Ref, no_usable_function, final, State);\n" \
                     "        [_ | _] -> {[], State}\n" \
                     "    end;\n",
             replacement: '',
             catching: [1, 0, 1]),
    Seed.new(fault: "an end from a function's earlier instance taken, so a late end resets the running " \
                    "instance's pipes and starts it again",
             anchor: 'Current = #{state := running, number := Run} ->',
             replacement: 'Current = #{state := running} when is_integer(Run) ->',
             catching: [1, 0, 1]),
    Seed.new(fault: "a report from a hub function's ended instance taken, so it queues reads and takes " \
                    "`handled` from its successor",
             anchor: "\#{state := running, number := Run} ->\n            {[], with_hub(Ref,",
             replacement: "\#{state := running} when is_integer(Run) ->\n            {[], with_hub(Ref,",
             catching: 'a_report_from_an_ended_hub_instance_changes_nothing_test'),
    Seed.new(fault: "a hub function's ended instance's report taken while its pipe is still being reset",
             anchor: "\#{state := running, number := Run} ->\n            {[], with_hub(Ref,",
             replacement: "\#{number := Run} ->\n            {[], with_hub(Ref,",
             catching: [1, 0, 1]),
    Seed.new(fault: "the report an ended hub instance was handling kept, so `handled` goes to it",
             anchor: "\#{driver := erx_usb_hub} -> with_hub(Ref, fun(Hub) -> Hub\#{reporter := none} end, State);",
             replacement: "\#{driver := erx_usb_hub} -> State;",
             catching: [1, 0, 1]),
    Seed.new(fault: "a port's failure logged at every move into a failure state, not once per connection",
             anchor: '{none, {failed, Reason}} -> [{log, Id, N, {failed, Reason}}];',
             replacement: '{_, {failed, Reason}} -> [{log, Id, N, {failed, Reason}}];',
             catching: 'a_device_with_no_usable_function_is_disabled_for_good_test'),
    # A lost unplug is found by the read after the next attempt's reset, so only a lost
    # plug shows: a device plugged, unplugged and plugged again before the clear, which
    # leaves a quiet bus with an empty port and a device on it, three stimuli deep.
    Seed.new(fault: 'a read that saw changes taking its port off the queue, so a change latched before ' \
                    'their clear is lost',
             anchor: 'Hub#{pending := queued([Target], P -- [Target]),',
             replacement: 'Hub#{pending := P -- [Target],',
             catching: [3, 0, 0]),
    Seed.new(fault: 'a request for a port reset answered by pipe resets alone, so a stick only a port reset ' \
                    'revives stays wedged',
             anchor: "restart_by({shutdown, {reset_port, _Rung, _Why}}, _Claimed) -> port;",
             replacement: "restart_by({shutdown, {reset_port_never, _Rung, _Why}}, _Claimed) -> port;",
             catching: 'a_port_reset_carries_the_runs_to_a_fresh_reference_test'),
    Seed.new(fault: 'a function kept across a port reset starting again as a first instance',
             anchor: 'next_run(Run = #{number := Number}, _Now) -> Run#{state := running, number := Number + 1}.',
             replacement: 'next_run(Run = #{number := _Number}, _Now) -> Run#{state := running, number := 1}.',
             catching: 'a_port_reset_carries_the_runs_to_a_fresh_reference_test'),
    Seed.new(fault: 'a request for a port reset not counted toward the restarts',
             anchor: 'reset_port(Ref, Now, put_run(Ref, Interface, Taken, State));',
             replacement: 'reset_port(Ref, Now, put_run(Ref, Interface, ' \
                          'Taken#{ends := lists:droplast(maps:get(ends, Taken))}, State));',
             catching: 'a_port_reset_carries_the_runs_to_a_fresh_reference_test'),
    Seed.new(fault: 'a taken end leaving its run held, so a released port reset carries the hold to the reattach',
             anchor: 'Taken = Current#{ends := Admitted, state := running},',
             replacement: 'Taken = Current#{ends := Admitted},',
             catching: 'a_released_port_reset_starts_the_function_after_the_reattach_test'),
    Seed.new(fault: 'a connection change on a port holding the address-zero turn handing it on before the port ' \
                    'is disabled',
             anchor: 'case holds_turn_below(Port, State) of',
             replacement: 'case false of',
             catching: 'a_replug_during_a_reset_keeps_the_turn_until_its_port_is_disabled_test'),
    Seed.new(fault: 'a request for a port reset past the restarts resetting the port at once',
             anchor: "        {refused, Until} ->\n            \#{port := {Id, N}}",
             replacement: "        {refused, _Until} when By =:= port ->\n" \
                          "            reset_port(Ref, Now, State);\n" \
                          "        {refused, Until} ->\n            \#{port := {Id, N}}",
             catching: 'a_port_reset_past_the_restarts_is_held_test'),
    Seed.new(fault: 'a device that answers its port reset as another taking the runs the port kept',
             anchor: '#{identity := Identity, runs := KeptRuns} -> KeptRuns;',
             replacement: '#{runs := KeptRuns} -> KeptRuns;',
             catching: 'a_port_reset_finds_another_device_new_test'),
    Seed.new(fault: 'a reattach enumerated under the reference its device had before the port reset',
             anchor: REATTACH_FRESH,
             replacement: REATTACH_REUSED,
             catching: 'a_port_reset_carries_the_runs_to_a_fresh_reference_test'),
    Seed.new(fault: 'a reattach enumerated under the reference its device had before the port reset, ' \
                    'in the exploration',
             anchor: REATTACH_FRESH,
             replacement: REATTACH_REUSED,
             catching: [1, 0, 1]),
    Seed.new(fault: 'a connection change keeping what the port kept for a reattach',
             anchor: '{true, true} -> connected(Id, N, Port, Now, forget_kept(Id, N, State));',
             replacement: '{true, true} -> connected(Id, N, Port, Now, State);',
             catching: 'a_replug_before_the_port_reset_forgets_the_kept_device_test'),
    Seed.new(fault: 'a disconnect read keeping what the port kept for a reattach',
             anchor: '{true, false} -> set_port(Id, N, empty, forget_kept(Id, N, State));',
             replacement: '{true, false} -> set_port(Id, N, empty, State);',
             catching: 'a_replug_before_the_port_reset_forgets_the_kept_device_test'),
    Seed.new(fault: "a port's reset left waiting past its deadline",
             anchor: "expire_port(Id, N, {resetting, At, _Phase}, Now, State) when At =< Now ->\n" \
                     '    give_up(Id, N, reset_timeout, retry, State);',
             replacement: "expire_port(_Id, _N, {resetting, At, _Phase}, Now, State) when At =< Now ->\n" \
                          '    {[], State};',
             catching: 'a_port_reset_past_its_deadline_gives_the_port_up_test'),
    Seed.new(fault: "a BOT function restarted by its pipes' resets alone, so its replacement meets the " \
                    "command its predecessor left and its CBW lands as that write's data",
             anchor: "restart_by(_End, \#{driver := erx_usb_bot}) -> port;\n",
             replacement: '',
             catching: 'a_bot_functions_replacement_starts_after_its_ports_reset_test'),
    Seed.new(fault: 'a hold that fell due during a reattach kept held at the configuration, so its end ' \
                    'resets the port the device was just configured on',
             anchor: "_Name}, number := Number, ends := Ends}, Now) when At =< Now ->\n",
             replacement: "_Name}, number := Number, ends := Ends}, Now) when At =< Now, false ->\n",
             catching: 'a_held_restart_due_in_a_reattach_is_that_restart_test')
  ].freeze

  def test_bus_core_cases_pass_under_eunit
    output, status = run_cases
    assert status.success?, output
  end

  # Every seed is run, and the test fails once with each seed its case missed, so one
  # run names them all.
  def test_each_seeded_fault_fails_its_case
    source = File.binread(File.join(ErlangBuild::ROOT, CORE))
    SEEDS.each { |seed| assert_equal 1, source.scan(seed.anchor).size, "seed anchor for #{seed.fault} is not unique" }
    missed = SEEDS.filter_map do |seed|
      output, status = run_cases(replaced: { CORE => source.sub(seed.anchor) { seed.replacement } },
                                 cases: cases(seed.catching))
      why = missed_because(seed, output, status)
      "#{seed.fault}: #{seed.catching} #{why}" if why
    end
    assert_empty missed, missed.join("\n")
  end

  private

  # Why the case a seed names did not fail on it as it must, or nil when it did.
  def missed_because(seed, output, status)
    if status.success? then 'passed'
    elsif !output.match?(/Failed: 1\./) then "did not fail exactly one case:\n#{output.lines.last(40).join}"
    elsif seed.catching.is_a?(String) && !output.match?(/#{seed.catching}[^\n]*\*failed\*/) then 'failed another case'
    elsif output.match?(/no_such_function|undef/) then 'failed on an undefined function'
    end
  end

  # The eunit test a seed names: a case by its name, or the exploration at a depth of
  # connects or disconnects, failed answers and functions' ends.
  def cases(catching)
    case catching
    in [Integer => stimuli, Integer => errors, Integer => ends]
      "{timeout, 600, fun() -> erx_usb_bus_core_tests:explored(#{stimuli}, #{errors}, #{ends}) end}"
    in String => name
      "{test, erx_usb_bus_core_tests, #{name}}"
    end
  end

  def run_cases(replaced: {}, cases: 'erx_usb_bus_core_tests')
    Dir.mktmpdir('erx-usb-bus-core-test') do |work|
      ErlangBuild.compile(work, applications: APPLICATIONS, tests: TESTS, replaced: replaced)
      ErlangBuild.capture_eunit('gtimeout', '-k', '10', DEADLINE_SECONDS, ENV.fetch('ERX_ERL'), '-noshell', '-pa', work,
                                '-eval', ErlangBuild.eunit_eval(cases),
                                chdir: work, stdin_data: '')
    end
  end
end
