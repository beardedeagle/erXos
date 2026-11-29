# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require 'open3'
require 'tmpdir'
require_relative '../fixtures/erlang_build'

# Runs test/erlang/erx_fs_bench_tests.erl, the EUnit cases of the fs benchmark's guest,
# against bench/erx_fs_bench.erl and erx_bench_hist compiled on stock's emulator
# (ERX_ERL and ERX_ERLC, which make check supplies) over a scratch directory of the host.
#
# Seeded: a guest that leaves its scratch directory behind fails the removal case.
class ErxFsBenchTest < Minitest::Test
  GUEST = 'bench/erx_fs_bench.erl'
  TESTS = ['bench/erx_bench_hist.erl', GUEST, 'test/erlang/erx_fs_bench_tests.erl'].freeze
  CLEANUP = "    after\n        _ = file:del_dir_r(Directory)\n    end"
  LEFT_BEHIND = "    after\n        ok\n    end"

  def test_the_guest_cases_pass_under_eunit
    output, status = eunit
    assert status.success?, output
    assert_match(/All \d+ tests passed/, output)
  end

  def test_a_guest_that_leaves_its_directory_behind_fails
    source = File.read(File.join(ErlangBuild::ROOT, GUEST))
    assert_includes source, CLEANUP
    output, status = eunit(replaced: { GUEST => source.sub(CLEANUP, LEFT_BEHIND) })
    refute status.success?, output
    assert_match(/the scratch directory is gone after the run.*\*failed\*/, output)
  end

  private

  def eunit(replaced: {})
    Dir.mktmpdir('erx-fs-bench-test') do |work|
      ErlangBuild.compile(work, applications: [], tests: TESTS, replaced: replaced, defines: ['TEST'])
      Open3.capture2e('gtimeout', '-k', '10', '60', ENV.fetch('ERX_ERL'), '-noshell', '-pa', work,
                      '-eval', 'halt(case eunit:test([erx_fs_bench_tests], [verbose]) of ok -> 0; _ -> 1 end)',
                      chdir: work, stdin_data: '')
    end
  end
end
