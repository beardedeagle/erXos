# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require_relative '../fixtures/erlang_build'

# erXos's supervisor:restarts/1 on stock's emulator (ERX_ERL and ERX_ERLC, which make
# check supplies): test/erlang/erx_supervisor_tests.erl over erXos's supervisor,
# compiled from otp/lib/stdlib/src and loaded over stock's, which the boot loaded.
class ErxSupervisorTest < Minitest::Test
  TESTS = %w[otp/lib/stdlib/src/supervisor.erl test/erlang/erx_supervisor_tests.erl].freeze
  # supervisor.erl includes kernel's logger.hrl by its quoted name, as OTP's own build finds it.
  INCLUDES = %w[otp/lib/kernel/include].freeze

  def test_the_cases_pass
    Dir.mktmpdir('erx-supervisor-test') do |work|
      ErlangBuild.compile(work, applications: [], tests: TESTS, includes: INCLUDES)
      output, status = ErlangBuild.capture_eunit(
        'gtimeout', '-k', '10', '120', ENV.fetch('ERX_ERL'), '-noshell', '-pa', work, '-eval',
        ErlangBuild.eunit_eval('erx_supervisor_tests', before: ErlangBuild.load_ours('supervisor')),
        chdir: work, stdin_data: ''
      )
      assert status.success?, output
    end
  end
end
