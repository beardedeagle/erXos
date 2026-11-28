# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require 'open3'
require 'tmpdir'
require_relative '../fixtures/erlang_build'

# Runs test/erlang/erx_web_conn_tests.erl, the EUnit cases of the web front
# end's connection core (docs/design-web.md, "The connection core"), against
# erx_web_conn and the generated erx_web_proto, compiled from source with
# warnings as errors on stock's emulator (ERX_ERL and ERX_ERLC, which make
# check supplies).
class ErxWebConnTest < Minitest::Test
  APPLICATIONS = %w[erx erx_web].freeze
  TESTS = %w[test/erlang/erx_web_conn_tests.erl].freeze

  def test_connection_cases_pass_under_eunit
    Dir.mktmpdir('erx-web-conn-test') do |work|
      ErlangBuild.compile(work, applications: APPLICATIONS, tests: TESTS)
      output, status = ErlangBuild.capture_eunit('gtimeout', '-k', '10', '300', ENV.fetch('ERX_ERL'), '-noshell', '-pa', work,
                                                 '-eval', ErlangBuild.eunit_eval('erx_web_conn_tests'),
                                                 chdir: work, stdin_data: '')
      assert status.success?, output
    end
  end
end
