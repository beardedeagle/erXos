# frozen_string_literal: true

# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause

# Runs the exploration and the named cases of the virtio-blk device process's pure core
# (test/erlang/erx_blk_virtio_core_tests.erl) under EUnit, then each seeded fault: the core
# with one rule of the medium's handoff (docs/design-drives.md, "A drive and its medium")
# removed must fail them.

require 'minitest/autorun'
require 'tmpdir'
require_relative '../fixtures/erlang_build'

class ErxBlkVirtioCoreTest < Minitest::Test
  APPLICATIONS = %w[erx erx_blk].freeze
  TESTS = %w[test/erlang/erx_blk_virtio_core_tests.erl].freeze
  CORE = 'erlang/apps/erx_blk/src/erx_blk_virtio_core.erl'
  ROOT = File.expand_path('../..', __dir__)

  Fault = Data.define(:name, :from, :to)
  FAULTS = [
    Fault.new(name: 'the device ignores the reference',
              from: '{false, false} -> {error, {device, gone}};', to: '{false, false} -> post;'),
    Fault.new(name: 'a renew answered before the issued requests finish',
              from: 'when From =/= none, map_size(Pending) =:= 0 ->', to: 'when From =/= none ->'),
    Fault.new(name: 'held requests posted while a medium ends',
              from: 'pump(_Now, Effects, Core = #core{ending = Ending}) when Ending =/= none ->',
              to: 'pump(_Now, Effects, Core = #core{ending = Ending}) when Ending =:= never ->')
  ].freeze

  def test_core_cases_pass_under_eunit
    output, status = run_cases({})
    assert status.success?, output
  end

  def test_each_seeded_fault_is_caught
    text = File.read(File.join(ROOT, CORE))
    FAULTS.each do |fault|
      assert_equal 1, text.scan(fault.from).size, "#{fault.name}: its text must occur once in #{CORE}"
      output, status = run_cases({ CORE => text.sub(fault.from, fault.to) })
      refute status.success?, "#{fault.name} passed:\n#{output}"
      assert_match(/Failed: [1-9]/, output, fault.name)
    end
  end

  private

  def run_cases(replaced)
    Dir.mktmpdir('erx-blk-virtio-core-test') do |work|
      ErlangBuild.compile(work, applications: APPLICATIONS, tests: TESTS, replaced: replaced)
      ErlangBuild.capture_eunit('gtimeout', '-k', '10', '600', ENV.fetch('ERX_ERL'), '-noshell', '-pa', work,
                                '-eval', ErlangBuild.eunit_eval('erx_blk_virtio_core_tests'),
                                chdir: work, stdin_data: '')
    end
  end
end
