# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

# The host tests' EUnit judge, ErlangBuild.capture_eunit, fails a run with a case that was
# cancelled rather than failed: one whose process died with a server it called, whose
# setup crashed, or that ran past its deadline: EUnit returns error for such a run, which
# the eval turns into exit 1, so a module cannot pass with a case that did not run. It
# also fails a run whose VM a case halted with status 0, which leaves no EUnit summary
# line. The judge rests on that behaviour of the oracle's EUnit; this pins it.

require 'minitest/autorun'
require 'open3'
require 'tmpdir'
require_relative '../fixtures/erlang_build'

class EunitCancelTest < Minitest::Test
  FIXTURE_PATH = 'test/fixtures/eunit_cancel_tests.erl'
  FIXTURE = File.join(ErlangBuild::ROOT, FIXTURE_PATH)
  # Each case of the fixture and what EUnit prints when it cancels it.
  CANCELLED = {
    'linked_server_crash_test' => /unexpected termination of test process.*function_clause/m,
    'setup_crash_test_' => /context setup failed.*setup_crashed/m,
    'timeout_test_' => /\*timed out\*/
  }.freeze

  def test_each_cancelled_case_fails_the_run_with_its_reason
    Dir.mktmpdir('erx-eunit-cancel') do |work|
      compile(work)
      CANCELLED.each do |name, reason|
        output, status = eunit(work, ErlangBuild.eunit_spec([FIXTURE_PATH], name))
        assert_equal 1, status.exitstatus, "#{name} did not fail the judge:\n#{output}"
        assert_match(/One or more tests were cancelled/, output, name)
        assert_match(reason, output, name)
      end
    end
  end

  # A case that halts the VM with status 0 ends the run before EUnit reports, so the
  # exit status alone passes it; the judge needs the summary line too.
  def test_a_case_that_halts_the_vm_fails_the_run
    Dir.mktmpdir('erx-eunit-halt') do |work|
      compile(work)
      output, status = eunit(work, ErlangBuild.eunit_spec([FIXTURE_PATH], 'halting_test'))
      assert_equal 0, status.exitstatus, output
      refute status.success?, output
    end
  end

  private

  def compile(work)
    output, status = Open3.capture2e('gtimeout', '-k', '10', '60', ENV.fetch('ERX_ERLC'), *ErlangBuild::TEST_FLAGS,
                                     '-o', work, FIXTURE, stdin_data: '')
    assert status.success?, output
  end

  def eunit(work, spec)
    ErlangBuild.capture_eunit('gtimeout', '-k', '10', '60', ENV.fetch('ERX_ERL'), '-noshell', '-pa', work,
                              '-eval', ErlangBuild.eunit_eval(spec), chdir: work, stdin_data: '')
  end
end
