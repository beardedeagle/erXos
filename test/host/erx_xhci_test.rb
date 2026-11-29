# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require 'open3'
require 'tmpdir'
require_relative '../fixtures/erlang_build'

# Runs test/erlang/erx_xhci_tests.erl, the controller process of docs/design-usb.md
# ("The controller process"), erx_xhci, over erx_device's stand-in for a device the test
# process plays and erx_irq_line's stand-in, on stock's emulator (ERX_ERL and ERX_ERLC,
# which make check supplies).
class ErxXhciTest < Minitest::Test
  APPLICATIONS = %w[erx_usb].freeze
  TESTS = %w[
    test/erlang/stand_in/erx_device.erl
    test/erlang/stand_in/erx_irq_line.erl
    test/erlang/stand_in/erx.erl
    test/erlang/erx_xhci_tests.erl
  ].freeze
  DEADLINE_SECONDS = '120'
  XHCI = 'erlang/apps/erx_usb/src/erx_xhci.erl'
  BUS_SUP = 'erlang/apps/erx_usb/src/erx_usb_bus_sup.erl'

  # A fault the cases must catch: the source a seed replaces its anchor in, and the case
  # that must then fail (docs/design-usb.md, "Host tests of the cores").
  Seed = Data.define(:fault, :module_path, :anchor, :replacement, :catching_case)
  SEEDS = [
    Seed.new(fault: "the pci facet's open moved back before the controller's start returns",
             module_path: XHCI,
             anchor: '    {ok, #controller{place = place(Spec), started = erx_driver_hold:started()}, ' \
                     '{continue, {open, Spec}}}.',
             replacement: "    ok = pci(Spec, open),\n" \
                          '    {ok, #controller{place = place(Spec), started = erx_driver_hold:started()}, ' \
                          '{continue, {open, Spec}}}.',
             catching_case: 'a_pci_facet_that_is_unavailable_is_asked_once_per_hold_test'),
    Seed.new(fault: "the controller's shutdown a kill, which ends it before its hold is out",
             module_path: BUS_SUP,
             anchor: 'shutdown => ?ERX_USB_CONTROLLER_HOLD_MS + ?SHUTDOWN_MARGIN_MS},',
             replacement: 'shutdown => brutal_kill},',
             catching_case: 'an_operators_stop_waits_out_the_hold_test')
  ].freeze

  def test_xhci_process_cases_pass_under_eunit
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

  def run_cases(replaced, only: nil)
    spec = only ? ErlangBuild.eunit_spec(TESTS, only) : 'erx_xhci_tests'
    Dir.mktmpdir('erx-xhci-test') do |work|
      ErlangBuild.compile(work, applications: APPLICATIONS, tests: TESTS, replaced: replaced)
      ErlangBuild.capture_eunit('gtimeout', '-k', '10', DEADLINE_SECONDS, ENV.fetch('ERX_ERL'), '-noshell',
                                '-pa', work, '-eval', ErlangBuild.eunit_eval(spec),
                                chdir: work, stdin_data: '')
    end
  end
end
