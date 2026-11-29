# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require 'open3'
require 'tmpdir'
require_relative '../fixtures/erlang_build'

# Runs the virtio-blk device process's deadline cases (test/erlang/erx_blk_virtio_tests.erl)
# over a device the test plays (test/erlang/stand_in/erx_device.erl), compiled from source
# on stock's emulator (ERX_ERL and ERX_ERLC, which make check supplies). erx_blk_virtio is
# compiled with its worst case and erx_blk_request with its answer bound shortened, and so the
# wait limit, and the cases are given the same values, so a case waits a fraction of a second.
# Then each seeded fault is compiled in place of the module, and the cases must fail on it.
class ErxBlkVirtioTest < Minitest::Test
  APPLICATIONS = %w[erx erx_blk].freeze
  TESTS = %w[test/erlang/stand_in/erx_device.erl test/erlang/stand_in/erx_irq_line.erl
             test/erlang/erx_blk_virtio_tests.erl].freeze
  DRIVER = 'erlang/apps/erx_blk/src/erx_blk_virtio.erl'
  CORE = 'erlang/apps/erx_blk/src/erx_blk_virtio_core.erl'
  # The contract's deadline rule, whose answer bound is shortened beside the driver's.
  REQUEST = 'erlang/apps/erx_blk/src/erx_blk_request.erl'
  ROOT = File.expand_path('../..', __dir__)
  # erx_log's NIF does not load on stock's emulator; its stand-in keeps nothing.
  LOG = 'erlang/apps/erx/src/erx_log.erl'
  LOG_STAND_IN = File.read(File.join(ROOT, 'test/fixtures/erx_log_standin.erl')).freeze
  WAIT_LIMIT_MS = 100
  ALLOWANCE_MS = 300
  ANSWER_MS = WAIT_LIMIT_MS + ALLOWANCE_MS
  # The bounds' definitions, each replaced by its shortened value.
  ANSWER_BOUND = { '-define(ANSWER_MS, ?ERX_BLK_ANSWER_MS).' => "-define(ANSWER_MS, #{ANSWER_MS})." }.freeze
  ALLOWANCE = { '-define(ALLOWANCE_MS, ?ERX_BLK_ISSUE_ALLOWANCE_MS).' => "-define(ALLOWANCE_MS, #{ALLOWANCE_MS})." }.freeze

  Fault = Data.define(:name, :from, :to, :path)
  FAULTS = [
    Fault.new(name: 'no answer deadline for a posted request',
              from: '[answer_limit(Accepted) || {_From, _Request, Accepted} <- maps:values(Pending)]',
              to: '[]', path: CORE),
    Fault.new(name: 'a posted request failed at its worst case, not the answer bound',
              from: 'answer_limit(Accepted) -> erx_blk_request:answer_by(Accepted).',
              to: 'answer_limit(Accepted) -> Accepted + ?ALLOWANCE_MS.', path: CORE),
    Fault.new(name: 'wait limit unchecked',
              from: 'fun({_From, _Medium, _Op, Accepted}) -> late(Accepted, Now) end',
              to: 'fun({_From, _Medium, _Op, Accepted}) -> late(Accepted, Now - 1000000) end', path: CORE),
    Fault.new(name: 'an event taken before the deadlines due at its time',
              from: '    case due(Core, Now) of', to: '    case {[], Core} of', path: CORE),
    Fault.new(name: "the caller's stamp ignored, so the mailbox's wait is not counted",
              from: 'Accepted = erx_blk_request:accepted(Stamp, Now),',
              to: 'Accepted = Now + 0 * Stamp,', path: DRIVER),
    Fault.new(name: 'wait limit the whole answer bound',
              from: 'erx_blk_request:issue_by(Accepted, ?ALLOWANCE_MS)',
              to: 'erx_blk_request:issue_by(Accepted, 1)', path: CORE)
  ].freeze

  def test_deadline_cases_pass_under_eunit
    output, status = run_cases({})
    assert status.success?, output
  end

  def test_each_seeded_fault_is_caught
    FAULTS.each do |fault|
      text = shortened(fault.path)
      assert_equal 1, text.scan(fault.from).size, "#{fault.name}: its text must occur once in #{fault.path}"
      output, status = run_cases({ fault.path => text.sub(fault.from, fault.to) })
      refute status.success?, "#{fault.name} passed:\n#{output}"
      assert_match(/Failed: [1-9]/, output, fault.name)
    end
  end

  private

  def shortened(path, bounds = path == CORE ? ALLOWANCE : {})
    bounds.reduce(File.read(File.join(ROOT, path))) do |text, (from, to)|
      assert_equal 1, text.scan(from).size, "#{from} must occur once in #{path}"
      text.sub(from, to)
    end
  end

  def run_cases(faulted)
    Dir.mktmpdir('erx-blk-virtio-test') do |work|
      ErlangBuild.compile(work, applications: APPLICATIONS, tests: TESTS,
                                replaced: { CORE => shortened(CORE), REQUEST => shortened(REQUEST, ANSWER_BOUND),
                                            LOG => LOG_STAND_IN }.merge(faulted),
                                defines: ["SHORT_WAIT_LIMIT_MS=#{WAIT_LIMIT_MS}", "SHORT_ANSWER_MS=#{ANSWER_MS}"])
      ErlangBuild.capture_eunit('gtimeout', '-k', '10', '120', ENV.fetch('ERX_ERL'), '-noshell', '-pa', work,
                                '-eval', ErlangBuild.eunit_eval('erx_blk_virtio_tests'),
                                chdir: work, stdin_data: '')
    end
  end
end
