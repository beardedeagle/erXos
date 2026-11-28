# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require 'open3'
require 'tmpdir'
require_relative '../fixtures/erlang_build'

# Runs test/erlang/erx_device_record_tests.erl, the EUnit cases of the device record parse,
# against erx_device_record compiled from source on stock's emulator (ERX_ERL and ERX_ERLC,
# which make check supplies). The module calls nothing of erx_device, so it needs no hosted build.
class ErxDeviceRecordTest < Minitest::Test
  APPLICATIONS = %w[erx].freeze
  TESTS = %w[test/erlang/erx_device_record_tests.erl].freeze

  def test_device_record_cases_pass_under_eunit
    Dir.mktmpdir('erx-device-record-test') do |work|
      ErlangBuild.compile(work, applications: APPLICATIONS, tests: TESTS)
      output, status = ErlangBuild.capture_eunit('gtimeout', '-k', '10', '60', ENV.fetch('ERX_ERL'), '-noshell', '-pa', work,
                                                 '-eval', ErlangBuild.eunit_eval('erx_device_record_tests'),
                                                 chdir: work, stdin_data: '')
      assert status.success?, output
    end
  end
end
