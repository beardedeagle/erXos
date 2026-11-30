# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require_relative '../fixtures/erlang_build'

# The power-cut harness (docs/design-f2fs.md, "The power-cut harness" and "Where each test
# runs"): erx_f2fs_harness_tests's cases on stock's emulator (ERX_ERL and ERX_ERLC), the host
# slice's part, then the harness's table of seeded faults, each planted in the volume, its
# format, its cleaner or the harness's backend and run on the case that guards it, which must
# fail with a state the crash rule refuses or a reply the model disagrees with.
# ERX_F2FS_DEEP=1 also runs the host runs' part, erx_f2fs_harness_tests:deep/0, and reports
# what it took.
class ErxF2fsHarnessTest < Minitest::Test
  ROOT = File.expand_path('../..', __dir__)
  VOLUME = 'erlang/apps/erx_f2fs/src/erx_f2fs_volume.erl'
  FORMAT = 'erlang/apps/erx_f2fs/src/erx_f2fs_format.erl'
  CASES = 'test/erlang/erx_f2fs_harness_tests.erl'
  TESTS = [*%w[test/erlang/erx_f2fs_corpus.erl test/erlang/erx_f2fs_listing.erl
               test/erlang/erx_f2fs_volume_tests.erl test/erlang/erx_f2fs_cached.erl
               test/erlang/erx_f2fs_model.erl
               test/erlang/erx_f2fs_workload.erl test/erlang/erx_f2fs_interp.erl
               test/erlang/erx_f2fs_backend_model.erl test/erlang/erx_f2fs_backend_volume.erl
               test/erlang/erx_f2fs_harness.erl],
           CASES].freeze
  # The host slice's budget in the design is 30 s for every part together; this part
  # reports what it took.
  BUDGET_SECONDS = 30

  # A seeded fault replaces passages of one module, each found exactly once; the case named
  # in caught_by, run alone, must fail as failure matches. A deep seed's caught_by names a
  # function of the host runs' part instead, run only under ERX_F2FS_DEEP=1.
  Edit = Data.define(:anchor, :replacement)
  Seed = Data.define(:fault, :source, :edits, :caught_by, :failure, :deep) do
    def initialize(deep: false, **fields) = super(deep:, **fields)
  end
  BACKEND = 'test/erlang/erx_f2fs_backend_volume.erl'
  CLEAN = 'erlang/apps/erx_f2fs/src/erx_f2fs_clean.erl'

  # A write's state adopted before its blocks are written: the step answers with its slots
  # set and its blocks held back, and the next checkpoint sends them with its last block, past
  # the flush that should cover them. The medium ends whole, so only a cut that keeps the
  # last block and loses a data sector shows the slot naming a block its write never reached.
  SEEDS = [
    Seed.new(fault: 'an address installed before its write is answered',
             source: VOLUME,
             edits: [
               Edit.new(anchor: "    case written(Writes, kinds(Core, data), State) of\n        {ok, State1} -> {Reply, State1\#{core := Core}};",
                        replacement: "    put(seeded_held, case get(seeded_held) of undefined -> Writes; H -> H ++ Writes end),\n" \
                                     "    case {ok, State} of\n        {ok, State1} -> {Reply, State1\#{core := Core}};"),
               Edit.new(anchor: "                             end, {ok, State}, Plan) of",
                        replacement: "                             end, {ok, State}, case erase(seeded_held) of\n" \
                                     "                                 undefined -> Plan;\n" \
                                     "                                 Held -> lists:droplast(Plan) ++ [Held ++ lists:last(Plan)]\n" \
                                     "                             end) of")
             ],
             caught_by: 'no_stale_block_after_a_cut_test_',
             failure: /cut_failed.*failure =>\s*\{read_only,/m),
    # The format's superblocks written with the body, so a cut of the second phase that keeps
    # them and loses part of the body mounts a volume the format never finished.
    Seed.new(fault: 'the superblocks written in the second phase',
             source: FORMAT,
             edits: [
               Edit.new(anchor: "                               ++ root(Layout, Super, Version, Time, Zero)),\n" \
                                "              [{1, SuperBlock}],\n" \
                                '              [{0, SuperBlock}]]}',
                        replacement: "                               ++ root(Layout, Super, Version, Time, Zero))\n" \
                                     "              ++ [{1, SuperBlock}, {0, SuperBlock}],\n" \
                                     "              [],\n" \
                                     '              []]}')
             ],
             caught_by: 'a_cut_format_test_',
             failure: /cut_failed.*failure =>\s*\{mounted,/m),
    # A read-only mount that takes the read-write path writes its mount checkpoint, which the
    # harness's read-only mounts refuse: their device fails every write and flush.
    Seed.new(fault: 'a read-only mount that writes its mount checkpoint',
             source: VOLUME,
             edits: [
               Edit.new(anchor: "writable(read_only, _Role, _Volume) ->\n    false;",
                        replacement: "writable(read_only, _Role, _Volume) ->\n    true;")
             ],
             caught_by: 'no_stale_block_after_a_cut_test_',
             failure: /cut_failed.*failure =>\s*\{read_only_mount,/m),
    # The backend's request funnel forgetting nothing: every walk a request makes keeps its
    # node, so the unlinked files stay orphans and the fifth file's writes answer enospc.
    Seed.new(fault: 'the request funnel forgets no walk',
             source: BACKEND,
             edits: [
               Edit.new(anchor: 'erx_f2fs_core:walked(Core, self())',
                        replacement: '[N || N <- erx_f2fs_core:walked(Core, self()), N =:= none]')
             ],
             caught_by: 'unlinked_files_make_room_after_a_cut_test_',
             failure: /disagreement.*\{error,\s*enospc\}/m),
    # A cleaner never due: the churn's overwrites run the log out of free sections.
    Seed.new(fault: 'the cleaner never due',
             source: CLEAN,
             edits: [
               Edit.new(anchor: "due(State) ->\n    length(",
                        replacement: "due(State) ->\n    State =:= never andalso length(")
             ],
             caught_by: 'churn',
             failure: /harness failed: .*disagreement.*\{error,\s*enospc\}/m,
             deep: true)
  ].freeze

  def test_harness_cases_pass
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    output, status = eunit({})
    took = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    assert status.success?, output
    puts output.scan(/harness .*: \d+ phases, \d+ states enumerated, \d+ sampled/)
    puts format('F2FS power-cut harness slice: %.1f s of the slice budget of %d s', took, BUDGET_SECONDS)
  end

  def test_harness_deep_runs
    skip 'the host runs: set ERX_F2FS_DEEP=1' unless ENV['ERX_F2FS_DEEP'] == '1'
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    output, status = eunit({}, eval: 'erx_f2fs_harness_tests:deep()', deadline: 7200)
    took = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    assert_equal 0, status.exitstatus, output
    puts output.scan(/harness .*: \d+ phases, \d+ states enumerated, \d+ sampled/)
    puts format('F2FS power-cut harness host runs: %.1f s', took)
  end

  SEEDS.each_with_index do |seed, index|
    define_method(:"test_seeded_fault_#{index}_fails_its_case") do
      text = File.read(File.join(ROOT, seed.source))
      planted = seed.edits.reduce(text) do |source, edit|
        assert_equal 1, source.scan(edit.anchor).size, "the seed no longer applies: #{seed.fault}"
        source.sub(edit.anchor) { edit.replacement }
      end
      skip 'a seed of the host runs: set ERX_F2FS_DEEP=1' if seed.deep && ENV['ERX_F2FS_DEEP'] != '1'
      output, status = if seed.deep
                         eunit({ seed.source => planted }, eval: "erx_f2fs_harness_tests:#{seed.caught_by}()",
                                                           deadline: 7200)
                       else
                         eunit({ seed.source => planted }, only: seed.caught_by)
                       end
      refute status.success?, "#{seed.fault} passed:\n#{output}"
      assert_match(seed.failure, output, seed.fault)
    end
  end

  private

  # Runs the harness's cases, or only the case named only, or the expression eval, against
  # erx, erx_files, erx_blk and erx_f2fs with the given sources replaced; the output and status.
  def eunit(replaced, only: nil, eval: nil, deadline: 900)
    Dir.mktmpdir('erx-f2fs-harness-test') do |work|
      ErlangBuild.compile(work, applications: %w[erx erx_files erx_blk erx_f2fs], tests: TESTS,
                                replaced: replaced)
      expression = eval ? "#{eval}, halt(0)." : ErlangBuild.eunit_eval(ErlangBuild.eunit_spec([CASES], only))
      ErlangBuild.capture_eunit('gtimeout', '-k', '10', deadline.to_s, ENV.fetch('ERX_ERL'), '-noshell',
                                '-pa', work, '-eval', expression, chdir: work, stdin_data: '')
    end
  end
end
