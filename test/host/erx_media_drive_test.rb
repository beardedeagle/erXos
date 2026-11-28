# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require 'open3'
require 'tmpdir'
require_relative '../fixtures/erlang_build'

# Runs test/erlang/erx_media_drive_tests.erl, the EUnit cases of the media domain's drive
# process, erx_media_drive, against erx and erx_media compiled from source on stock's
# emulator (ERX_ERL and ERX_ERLC, which make check supplies). The cases stand a fake facet
# and proxy in front of the process, so they need no registry and no hosted build.
class ErxMediaDriveTest < Minitest::Test
  APPLICATIONS = %w[erx erx_media].freeze
  TESTS = %w[test/erlang/erx_media_drive_tests.erl].freeze

  def test_drive_process_cases_pass_under_eunit
    Dir.mktmpdir('erx-media-drive-test') do |work|
      ErlangBuild.compile(work, applications: APPLICATIONS, tests: TESTS)
      output, status = ErlangBuild.capture_eunit('gtimeout', '-k', '10', '60', ENV.fetch('ERX_ERL'), '-noshell', '-pa', work,
                                                 '-eval', ErlangBuild.eunit_eval('[erx_media_drive_tests]'),
                                                 chdir: work, stdin_data: '')
      assert status.success?, output
    end
  end
end
