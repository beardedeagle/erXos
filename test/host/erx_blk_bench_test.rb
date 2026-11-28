# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require 'open3'
require 'tmpdir'
require_relative '../fixtures/erlang_build'

# Runs test/erlang/erx_blk_bench_tests.erl, the EUnit cases of the blk benchmark's guest,
# against bench/erx_blk_bench.erl compiled with TEST (which exports its pure parts and one
# sample of each operation), erx_bench_hist and the erx_blk application compiled from
# source on stock's emulator (ERX_ERL and ERX_ERLC, which make check supplies). The cases
# drive a real data window over a stand-in device process, so they need no hosted build.
#
# Seeded: a rand-write that writes zeros in place of the bytes its untimed read took,
# which would leave the partition changed, fails the write-back case.
class ErxBlkBenchTest < Minitest::Test
  APPLICATIONS = %w[erx erx_blk].freeze
  GUEST = 'bench/erx_blk_bench.erl'
  TESTS = ['bench/erx_bench_hist.erl', GUEST, 'test/erlang/erx_blk_bench_tests.erl'].freeze
  WRITE_BACK = '{time(fun() -> write(Window, Sector, Saved) end), Next}'
  ZEROS = '{time(fun() -> write(Window, Sector, binary:copy(<<0>>, byte_size(Saved))) end), Next}'

  def test_the_guest_cases_pass_under_eunit
    output, status = eunit
    assert status.success?, output
    assert_match(/All \d+ tests passed/, output)
  end

  def test_a_rand_write_that_does_not_put_back_its_bytes_fails
    source = File.read(File.join(ErlangBuild::ROOT, GUEST))
    assert_includes source, WRITE_BACK
    output, status = eunit(replaced: { GUEST => source.sub(WRITE_BACK, ZEROS) })
    refute status.success?, output
    assert_match(/every_write_lands_in_the_region_and_puts_back_what_it_read\.\.\.\*failed\*/, output)
    assert_match(/Failed: 1\./, output)
  end

  private

  def eunit(replaced: {})
    Dir.mktmpdir('erx-blk-bench-test') do |work|
      ErlangBuild.compile(work, applications: APPLICATIONS, tests: TESTS, replaced: replaced, defines: ['TEST'])
      Open3.capture2e('gtimeout', '-k', '10', '60', ENV.fetch('ERX_ERL'), '-noshell', '-pa', work,
                      '-eval', 'halt(case eunit:test([erx_blk_bench_tests], [verbose]) of ok -> 0; _ -> 1 end)',
                      chdir: work, stdin_data: '')
    end
  end
end
