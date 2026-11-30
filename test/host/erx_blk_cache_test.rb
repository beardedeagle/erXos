# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require 'open3'
require 'tmpdir'
require_relative '../fixtures/erlang_build'

# Runs test/erlang/erx_blk_cache_tests.erl, the EUnit cases of the metadata cache
# (docs/design-storage.md, "The metadata cache"), against erx_blk compiled from source on
# stock's emulator, then plants each fault the design names and checks that its case fails.
class ErxBlkCacheTest < Minitest::Test
  ROOT = File.expand_path('../..', __dir__)
  CACHE = 'erlang/apps/erx_blk/src/erx_blk_cache.erl'
  TESTS = %w[test/erlang/erx_blk_cache_tests.erl].freeze

  Seed = Data.define(:fault, :anchor, :replacement, :failure)

  SEEDS = [
    Seed.new(fault: 'a write that leaves the entry it covers in place',
             anchor: "        Segment -> enter(Cache, Address, own(Bytes), Segment, \#{})",
             replacement: '        Segment -> case ets:member(Cache#cache.entries, Address) of true -> ok; ' \
                          "false -> enter(Cache, Address, own(Bytes), Segment, \#{}) end",
             failure: /model_run_test[^\n]*failed/),
    Seed.new(fault: 'a written block entering with the form held before it',
             anchor: "        Segment -> enter(Cache, Address, own(Bytes), Segment, \#{})",
             replacement: '        Segment -> Old = case ets:lookup(Cache#cache.entries, Address) of ' \
                          "[{entry, _, _, _, F, _}] -> F; [] -> \#{} end, enter(Cache, Address, own(Bytes), Segment, Old)",
             failure: /model_run_test[^\n]*failed/),
    Seed.new(fault: "an eviction that leaves the block's bytes counted",
             anchor: "            ets:delete(Order, Place),\n            count(Cache, Segment, -byte_size(Bytes), -Weight),",
             replacement: "            ets:delete(Order, Place),\n            _ = {Segment, Bytes, Weight},",
             failure: /model_run_test[^\n]*failed/),
    Seed.new(fault: 'a read block decoded before it is copied out of its run',
             anchor: '            Form = decode(Cache, Kind, Own),',
             replacement: '            Form = decode(Cache, Kind, Bytes),',
             failure: /admitted_block_keeps_no_run_alive_test[^\n]*failed/),
    Seed.new(fault: 'a single least-recently-used order',
             anchor: '        false -> move(Cache, Entry, protected), demote(Cache)',
             replacement: '        false -> move(Cache, Entry, probation), demote(Cache)',
             failure: /walk_passes_through_probation_test[^\n]*failed/),
    Seed.new(fault: "protected held to three quarters of the share in block bytes alone",
             anchor: '{counter, protected}, ?COUNTER_WEIGHT) > Share',
             replacement: '{counter, protected}, ?COUNTER_BYTES) > Share',
             failure: /large_forms_leave_probation_room_test[^\n]*failed/),
    Seed.new(fault: 'a step kind kept as metadata',
             anchor: '        {step, _} -> step',
             replacement: '        {step, _} -> probation',
             failure: /step_block_leaves_at_trim_test[^\n]*failed/),
    Seed.new(fault: 'a hit that reads the entry again to move it',
             anchor: "touch(Cache, #entry{place = {protected, _}} = Entry) ->\n    move(",
             replacement: "touch(Cache, #entry{place = {protected, _}} = Entry) ->\n    " \
                          "ets:lookup(Cache#cache.entries, Entry#entry.address),\n    move(",
             failure: /hit_cost_test[^\n]*failed/),
    Seed.new(fault: 'the tables made public',
             anchor: '-define(ACCESS, private).',
             replacement: '-define(ACCESS, public).',
             failure: /other_process_is_refused_test[^\n]*failed/)
  ].freeze

  def test_eunit_cases_pass
    output, status = eunit({})
    assert status.success?, output
  end

  def test_each_seeded_fault_fails_its_case
    text = File.read(File.join(ROOT, CACHE))
    SEEDS.each do |seed|
      assert_equal 1, text.scan(seed.anchor).size, "the seed no longer applies: #{seed.fault}"
      output, status = eunit({ CACHE => text.sub(seed.anchor, seed.replacement) })
      refute status.success?, "#{seed.fault} passed:\n#{output}"
      assert_match seed.failure, output, seed.fault
    end
  end

  private

  # Runs the EUnit cases against erx and erx_blk with the given sources replaced; the
  # output and status.
  def eunit(replaced)
    Dir.mktmpdir('erx-blk-cache-test') do |work|
      ErlangBuild.compile(work, applications: %w[erx erx_blk], tests: TESTS, replaced: replaced)
      ErlangBuild.capture_eunit('gtimeout', '-k', '10', '300', ENV.fetch('ERX_ERL'), '-noshell', '-pa', work,
                                '-eval', ErlangBuild.eunit_eval('erx_blk_cache_tests'),
                                chdir: work, stdin_data: '')
    end
  end
end
