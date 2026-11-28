# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require 'open3'
require 'tmpdir'
require_relative '../fixtures/erlang_build'

# Runs test/erlang/erx_cmd_mount_tests.erl, the EUnit cases of the command
# shell's `mount` (docs/design-files.md, "Building, binding and mounting"),
# against the erx_shell application and the file servers whose statfs it
# names, compiled from source with warnings as errors on stock's emulator
# (ERX_ERL and ERX_ERLC, which make check supplies). The `p9_magic` values
# come from the generated erx_abi.hrl in build/gen.
class ErxCmdMountTest < Minitest::Test
  # The applications the command and the servers run in, compiled whole (ErlangBuild).
  APPLICATIONS = %w[erx erx_shell erx_files erx_storage].freeze
  TESTS = %w[test/erlang/erx_cmd_mount_tests.erl test/erlang/erx_ns_prim_stub.erl
             test/erlang/erx_fs_test_tree.erl].freeze
  NS = 'erlang/apps/erx/src/erx_ns.erl'
  ROOT = File.expand_path('../..', __dir__)

  def test_mount_cases_pass_under_eunit
    output, status = eunit
    assert status.success?, output
  end

  # Seeded fault: a bind that no longer walks its source binds a place that is not there.
  def test_a_bind_that_skips_the_directory_check_is_caught
    text = File.read(File.join(ROOT, NS))
    check = "        ok ?= directory(Holder, Prim),\n"
    assert_equal 1, text.scan(check).size, "erx_ns has no #{check.strip} to seed"
    output, status = eunit(NS => text.sub(check) { '' })
    refute status.success?, output
    assert_match(/a_source_that_is_not_a_directory_is_refused.*\*failed\*/, output)
    assert_match(/every_bind_refuses_a_source_that_is_not_a_directory.*\*failed\*/, output)
  end

  private

  def eunit(seeded = {})
    Dir.mktmpdir('erx-cmd-mount-test') do |work|
      ErlangBuild.compile(work, applications: APPLICATIONS, tests: TESTS,
                                replaced: { ErlangBuild::FILE_REMOTE => ErlangBuild.stand_in_fid, **seeded },
                                includes: %w[otp/lib/kernel/include])

      ErlangBuild.capture_eunit('gtimeout', '-k', '10', '120', ENV.fetch('ERX_ERL'), '-noshell', '-pa', work,
                                '-eval', ErlangBuild.eunit_eval('erx_cmd_mount_tests'),
                                chdir: work, stdin_data: '')
    end
  end
end
