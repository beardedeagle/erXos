# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require 'open3'
require 'tmpdir'
require_relative '../fixtures/erlang_build'

# Runs test/erlang/erx_virtio_tests.erl, the EUnit cases of the virtio-mmio drivers' shared
# transport check, against erx_virtio compiled from source on stock's emulator (ERX_ERL and
# ERX_ERLC, which make check supplies).
class ErxVirtioTest < Minitest::Test
  # The application holding the module, compiled whole (ErlangBuild), and the cases.
  APPLICATIONS = %w[erx].freeze
  TESTS = %w[test/erlang/erx_virtio_tests.erl].freeze

  def test_transport_check_cases_pass_under_eunit
    Dir.mktmpdir('erx-virtio-test') do |work|
      ErlangBuild.compile(work, applications: APPLICATIONS, tests: TESTS)
      output, status = ErlangBuild.capture_eunit('gtimeout', '-k', '10', '60', ENV.fetch('ERX_ERL'), '-noshell', '-pa', work,
                                                 '-eval', ErlangBuild.eunit_eval('erx_virtio_tests'),
                                                 chdir: work, stdin_data: '')
      assert status.success?, output
    end
  end
end
