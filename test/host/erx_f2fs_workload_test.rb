# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require_relative '../fixtures/erlang_build'

# The workloads of F2FS's host slice (docs/design-f2fs.md, "Testing on the host" and
# "Where each test runs"): erx_f2fs_workload's fixed cells and seeds run through
# erx_f2fs_interp on the reference model and on erXos's F2FS, on stock's emulator (ERX_ERL
# and ERX_ERLC), then the design's seeded fault for the slice, planted in the volume,
# which the interpreter must report as a disagreement.
class ErxF2fsWorkloadTest < Minitest::Test
  ROOT = File.expand_path('../..', __dir__)
  CORE = 'erlang/apps/erx_f2fs/src/erx_f2fs_core.erl'
  SLICE = 'test/erlang/erx_f2fs_slice_tests.erl'
  TESTS = [*%w[test/erlang/erx_f2fs_corpus.erl test/erlang/erx_f2fs_listing.erl
               test/erlang/erx_f2fs_volume_tests.erl test/erlang/erx_f2fs_cached.erl
               test/erlang/erx_f2fs_model.erl
               test/erlang/erx_f2fs_workload.erl test/erlang/erx_f2fs_interp.erl
               test/erlang/erx_f2fs_backend_model.erl test/erlang/erx_f2fs_backend_volume.erl],
           SLICE].freeze
  # The slice's budget in the design is 30 s for every part together; this part reports
  # what it took.
  BUDGET_SECONDS = 30

  # erXos places a write block by block, so no fault is particular to a write that spans an
  # edge: the seed shifts every block past the inode's address array one slot on the write
  # path alone, so the part of a write past the inode's edge lands one slot from where a read
  # finds it, which only the node_tree cell reaches.
  # Each fault replaces one passage of a module; the case named in caught_by, run alone,
  # must fail with the interpreter's disagreement.
  Seed = Data.define(:fault, :source, :anchor, :replacement, :caught_by)

  SEEDS = [
    Seed.new(fault: "a write that spans a direct node's edge maps its second part one slot off",
             source: CORE,
             anchor: "            case place(Block - byte_size(Addresses) div 4) of\n                none -> fail({file, unmapped});",
             replacement: "            case place(Block - byte_size(Addresses) div 4 + 1) of\n                none -> fail({file, unmapped});",
             caught_by: 'cells_agree_with_the_model_test_')
  ].freeze

  def test_slice_cells_agree_with_the_model
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    output, status = eunit({})
    took = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    assert status.success?, output
    puts format('F2FS workload slice: %.1f s of the slice budget of %d s', took, BUDGET_SECONDS)
  end

  SEEDS.each_with_index do |seed, index|
    define_method(:"test_seeded_fault_#{index}_fails_its_case") do
      text = File.read(File.join(ROOT, seed.source))
      assert_equal 1, text.scan(seed.anchor).size, "the seed no longer applies: #{seed.fault}"
      output, status = eunit({ seed.source => text.sub(seed.anchor, seed.replacement) }, only: seed.caught_by)
      refute status.success?, "#{seed.fault} passed:\n#{output}"
      assert_match(/disagreement/, output, seed.fault)
    end
  end

  private

  # Runs the slice's tests module, or only its case named only, against erx, erx_files,
  # erx_blk and erx_f2fs with the given sources replaced; the output and status.
  def eunit(replaced, only: nil)
    Dir.mktmpdir('erx-f2fs-workload-test') do |work|
      ErlangBuild.compile(work, applications: %w[erx erx_files erx_blk erx_f2fs], tests: TESTS,
                                replaced: replaced)
      ErlangBuild.capture_eunit('gtimeout', '-k', '10', '600', ENV.fetch('ERX_ERL'), '-noshell', '-pa', work,
                                '-eval', ErlangBuild.eunit_eval(ErlangBuild.eunit_spec([SLICE], only)),
                                chdir: work, stdin_data: '')
    end
  end
end
