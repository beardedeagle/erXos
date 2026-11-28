# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require 'open3'
require 'tmpdir'
require_relative '../fixtures/erlang_build'

# Runs test/erlang/erx_uart_sup_tests.erl, the cases of the line groups (erx_uart_sup):
# one group, and so one owner, for each interrupt line the system domain's host link and
# line UARTs use (docs/design-shared-devices.md, "Lines inside a domain"), and seeds that
# give one line two groups and take a configured domain's line service's grants; and the
# paced restarts (docs/design-recovery.md, "Restarts are paced"), with seeds that remove
# a service's hold or fix the services supervisor's intensity.
class ErxUartSupTest < Minitest::Test
  APPLICATIONS = %w[erx_uart].freeze
  TESTS = %w[test/erlang/erx_uart_sup_tests.erl].freeze
  DEADLINE_SECONDS = '120'
  SUP = 'erlang/apps/erx_uart/src/erx_uart_sup.erl'
  LINE = 'erlang/apps/erx_uart/src/erx_line.erl'
  HOSTLINK = 'erlang/apps/erx_uart/src/erx_hostlink.erl'
  ANCHOR = '|| Line <- lists:uniq([line(Spec) || {_Role, Spec} <- Members])].'

  def test_the_cases_pass
    output, status = run_cases({})
    assert status.success?, output
    assert_match(/(?:\d+ tests|Test) passed/, output)
  end

  # A group for each record rather than each line: line 153 gets two groups, two owners.
  def test_a_group_for_each_record_fails_the_shared_line_case
    source = File.binread(File.join(ErlangBuild::ROOT, SUP))
    assert_equal 1, source.scan(ANCHOR).size
    output, status = run_cases({ SUP => source.sub(ANCHOR) { '|| Line <- [line(Spec) || {_Role, Spec} <- Members]].' } })
    refute status.success?, 'the cases passed'
    assert_match(/one_owner_binds_a_shared_line_test[^\n]*\*failed\*/, output)
  end

  # The grants of a service named line whatever its server, a configured domain's too.
  def test_line_grants_of_any_server_fail_the_server_case
    source = File.binread(File.join(ErlangBuild::ROOT, SUP))
    anchor = '{_Grantee, line, system, #{device := Device} = Grant} <- Grants}.'
    assert_equal 1, source.scan(anchor).size
    output, status = run_cases({ SUP => source.sub(anchor) { '{_Grantee, line, _Server, #{device := Device} = Grant} <- Grants}.' } })
    refute status.success?, 'the cases passed'
    assert_match(/line_grants_are_the_system_s_line_service_s_test[^\n]*\*failed\*/, output)
  end

  # A line tree with no hold: a tree that ends at every start spins its supervisor out.
  def test_a_line_without_its_hold_fails_the_crash_loop_case
    assert_seed_fails(LINE, "terminate(_Reason, #line{started = Started}) ->\n    erx_uart_sup:hold(Started).",
                      "terminate(_Reason, #line{started = _Started}) ->\n    ok.",
                      /line_tree_crash_loop[^\n]*\*failed\*/)
  end

  # A host link with no hold: one that cannot run ends at once.
  def test_a_host_link_without_its_hold_fails_its_hold_case
    assert_seed_fails(HOSTLINK, "terminate(_Reason, {starting, _Spec, Started}) ->\n    erx_uart_sup:hold(Started);",
                      "terminate(_Reason, {starting, _Spec, _Started}) ->\n    ok;",
                      /the_host_link_lives_its_hold_test_[^\n]*\*failed\*/)
  end

  # The services supervisor's intensity fixed rather than taken from the holds: a held tree
  # that ends at every start still exhausts it, and the host link with it.
  def test_a_fixed_services_intensity_fails_the_crash_loop_case
    assert_seed_fails(SUP, 'intensity => length(Members) * starts_within(?PERIOD_S),',
                      'intensity => 3 + 0 * length(Members) * starts_within(?PERIOD_S),',
                      /line_tree_crash_loop[^\n]*\*failed\*/)
  end

  private

  def assert_seed_fails(path, anchor, seeded, failed)
    source = File.binread(File.join(ErlangBuild::ROOT, path))
    assert_equal 1, source.scan(anchor).size
    output, status = run_cases({ path => source.sub(anchor) { seeded } })
    refute status.success?, 'the cases passed'
    assert_match(failed, output)
  end

  def run_cases(replaced)
    Dir.mktmpdir('erx-uart-sup-test') do |work|
      ErlangBuild.compile(work, applications: APPLICATIONS, tests: TESTS, replaced: replaced)
      ErlangBuild.capture_eunit('gtimeout', '-k', '10', DEADLINE_SECONDS, ENV.fetch('ERX_ERL'), '-noshell',
                                '-kernel', 'logger_level', 'none', '-pa', work,
                                '-eval', ErlangBuild.eunit_eval('erx_uart_sup_tests'),
                                chdir: work, stdin_data: '')
    end
  end
end
