# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require 'open3'
require 'tmpdir'
require_relative '../fixtures/erlang_build'

# Runs test/erlang/erx_bench_boot_tests.erl, the EUnit cases of the system set's starter
# (docs/design-bench.md, "The system set's tests"), against bench/erx_bench_boot.erl
# compiled with TEST on stock's emulator (ERX_ERL and ERX_ERLC, which make check supplies).
#
# Seeded: the reset asked as off, which on the board would halt it; a line written in two
# calls, its text and its newline, which a log line could land between; and the
# deadline's timer not started (an infinite timeout, which max/2 makes of any number), so a stalled guest would hold the boot until the walk's
# end deadline.
class ErxBenchBootTest < Minitest::Test
  STARTER = 'bench/erx_bench_boot.erl'
  TESTS = [STARTER, 'test/erlang/erx_bench_boot_tests.erl'].freeze
  RESET = 'Machine(reset, <<"root">>)'
  WHOLE = 'Write([<<"\n">>, Text, <<"\n">>])'
  DEADLINE = 'after Deadline ->'
  ANNOUNCED = 'announce(#{argument := Argument, write := Write}) ->'
  NAMED = 'a_named_boot_writes_each_line_whole_and_resets_as_root_test'
  SEEDS = {
    'the reset asked as off' => [RESET, 'Machine(off, <<"root">>)', NAMED],
    'a line written in two calls' => [WHOLE, 'Write([<<"\n">>, Text]), Write(<<"\n">>)', NAMED],
    'announce built on the boot path' => [ANNOUNCED, "announce(Map) -> _ = fun announce_old/1, run(Map).\nannounce_old(\#{argument := Argument, write := Write}) ->",
                                           'announce_writes_the_naming_line_once_and_asks_no_reset_test'],
    "the deadline's timer not started" => [DEADLINE, 'after max(Deadline, infinity) ->', 'a_work_that_never_answers_meets_the_deadline_test']
  }.freeze

  def test_the_starter_cases_pass_under_eunit
    output, status = eunit
    assert status.success?, output
    assert_match(/All \d+ tests passed/, output)
  end

  SEEDS.each_pair do |label, (from, to, guarded)|
    define_method("test_#{label.tr(' ', '_').delete("'")}_fails_the_cases") do
      source = File.read(File.join(ErlangBuild::ROOT, STARTER))
      assert_equal 1, source.scan(from).size, from
      output, status = eunit(replaced: { STARTER => source.sub(from, to) })
      refute status.success?, output
      assert_match(/#{guarded}\.\.\.\*(?:failed|timed out)\*/, output)
    end
  end

  private

  def eunit(replaced: {})
    Dir.mktmpdir('erx-bench-boot-test') do |work|
      ErlangBuild.compile(work, applications: [], tests: TESTS, replaced: replaced, defines: ['TEST'])
      Open3.capture2e('gtimeout', '-k', '10', '120', ENV.fetch('ERX_ERL'), '-noshell', '-pa', work,
                      '-eval', 'halt(case eunit:test([erx_bench_boot_tests], [verbose]) of ok -> 0; _ -> 1 end)',
                      chdir: work, stdin_data: '')
    end
  end
end
