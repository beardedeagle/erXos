# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require 'open3'
require 'tmpdir'
require_relative '../fixtures/erlang_build'

# The log sink on stock's emulator (ERX_ERL and ERX_ERLC, which make check supplies):
# test/erlang/erx_log_sink_tests.erl, the EUnit cases of erx_log_h's records and of the
# lines the log service makes of them, and logger_simple_h's early log (edit 43 of
# docs/design-runtime.md), compiled from the tree (outside the applications, it is a
# test module of its own run) and loaded in place of stock's, which
# must show an event with a tab, an escape sequence and a newline as one line of tokens.
class ErxLogSinkTest < Minitest::Test
  ROOT = File.expand_path('../..', __dir__)
  # The application the sink lives in, compiled whole (ErlangBuild).
  APPLICATIONS = %w[erx].freeze
  SINK_TESTS = %w[test/erlang/erx_log_sink_tests.erl].freeze
  # The tree's logger_simple_h, which stands on erx_text from the application.
  SIMPLE_HANDLER = %w[otp/lib/kernel/src/logger_simple_h.erl].freeze
  # Replaces stock's logger_simple_h with the tree's, makes it the only handler, logs one
  # event and waits for the handler's process to print it.
  SIMPLE_EVAL = <<~ERLANG
    code:unstick_mod(logger_simple_h),
    {module, logger_simple_h} = code:load_abs("logger_simple_h"),
    ok = logger:remove_handler(default),
    ok = logger:add_handler(simple, logger_simple_h, maps:new()),
    logger:error("tab\\there esc\\e[31mred nl~s", ["\\nend"]),
    timer:sleep(500),
    halt(0).
  ERLANG

  # A logger_formatter that always fails, which sends the handler to its raw display
  # (a formatter that takes too long does the same).
  FAILING_FORMATTER = { 'test/host/stub/logger_formatter.erl' => <<~ERLANG }.freeze
    -module(logger_formatter).
    -export([format/2]).
    format(_Event, _Config) -> exit(boom).
  ERLANG
  # SIMPLE_EVAL on the failing formatter, logging Call.
  RAW_EVAL = lambda do |call|
    <<~ERLANG
      code:unstick_mod(logger_formatter),
      {module, logger_formatter} = code:load_abs("logger_formatter"),
      #{SIMPLE_EVAL.sub(/^logger:error.*$/) { call }}
    ERLANG
  end

  def test_sink_cases_pass_under_eunit
    Dir.mktmpdir('erx-log-sink-test') do |work|
      ErlangBuild.compile(work, applications: APPLICATIONS, tests: SINK_TESTS)
      output = run_erl(work, ErlangBuild.eunit_eval('erx_log_sink_tests'))
      assert_match(ErlangBuild::EUNIT_SUMMARY, output)
    end
  end

  def test_the_early_log_shows_an_event_on_one_escaped_line
    Dir.mktmpdir('erx-log-simple-test') do |work|
      ErlangBuild.compile(work, applications: APPLICATIONS, tests: SIMPLE_HANDLER)
      output = run_erl(work, SIMPLE_EVAL)
      assert_match(/ error: tab<U\+0009>here esc<U\+001B>\[31mred nl, end\r\n/, output)
      refute_includes output, "\e"
    end
  end

  # The raw display, which a failing or slow formatter sends the handler to, applies the
  # event's format string to its arguments as the rich display does, and shows the
  # result as one escaped line.
  def test_the_raw_early_log_formats_the_message
    output = raw_early_log('logger:error("date ~s, tab\\there esc\\e[31mred nl~s", ["2026-11-19", "\\nend"]),')
    assert_match(/ date 2026-11-19, tab<U\+0009>here esc<U\+001B>\[31mred nl<U\+000A>end\r\n/, output)
    refute_includes output, "\e"
  end

  # A format string its arguments do not fit is shown as it came, unformatted.
  def test_the_raw_early_log_shows_an_unformattable_message_as_it_came
    assert_match(/ bad ~s #Ref</, raw_early_log('logger:error("bad ~s", [make_ref()]),'))
  end

  # A binary format string is formatted too, and a message that formats to an enormous
  # text does not stop the handler: the next event is shown.
  def test_the_raw_early_log_formats_a_binary_format_string
    assert_match(/ bin 7\r\n/, raw_early_log('logger:error(<<"bin ~w">>, [7]),'))
  end

  def test_the_raw_early_log_survives_a_deeply_nested_message
    deep = 'lists:foldl(fun(_, T) -> [T, x] end, [], lists:seq(1, 20000))'
    output = raw_early_log("logger:error(\"deep ~p\", [#{deep}]), logger:error(\"after ~w\", [1]),")
    assert_match(/ after 1\r\n/, output)
  end

  private

  # What the simple handler prints for one logger call when its formatter fails.
  def raw_early_log(call)
    Dir.mktmpdir('erx-log-raw-test') do |work|
      ErlangBuild.compile(work, applications: APPLICATIONS, tests: [*SIMPLE_HANDLER, *FAILING_FORMATTER.keys],
                                replaced: FAILING_FORMATTER)
      run_erl(work, RAW_EVAL.call(call))
    end
  end

  def run_erl(work, eval)
    output, status = Open3.capture2e('gtimeout', '-k', '10', '120', ENV.fetch('ERX_ERL'), '-noshell', '-pa', work,
                                     '-eval', eval, chdir: work, stdin_data: '')
    assert status.success?, output
    output
  end
end
