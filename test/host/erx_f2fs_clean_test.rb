# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require_relative '../fixtures/erlang_build'

# F2FS's cleaner, erx_f2fs_clean (docs/design-f2fs.md, "The cleaner"), on its own and as
# erx_f2fs_volume runs it: its EUnit cases on stock's emulator (ERX_ERL and ERX_ERLC) over
# volumes erx_f2fs_format makes, then each seeded fault, running only the case that guards
# it, which must fail.
class ErxF2fsCleanTest < Minitest::Test
  ROOT = File.expand_path('../..', __dir__)
  CLEAN = 'erlang/apps/erx_f2fs/src/erx_f2fs_clean.erl'
  VOLUME = 'erlang/apps/erx_f2fs/src/erx_f2fs_volume.erl'
  CORE = 'erlang/apps/erx_f2fs/src/erx_f2fs_core.erl'
  PLAN = 'erlang/apps/erx_f2fs/src/erx_f2fs_plan.erl'
  SUITES = %w[test/erlang/erx_f2fs_clean_tests.erl test/erlang/erx_f2fs_clean_volume_tests.erl].freeze
  # The volume cases start volumes through the volume tests' recording device.
  TESTS = [*SUITES, *%w[test/erlang/erx_f2fs_volume_tests.erl test/erlang/erx_f2fs_codec_tests.erl
                        test/erlang/erx_f2fs_corpus.erl test/erlang/erx_f2fs_cached.erl
                        test/erlang/erx_f2fs_mount_tests.erl
                        test/erlang/erx_f2fs_core_tests.erl test/erlang/erx_f2fs_listing.erl]].freeze
  LOCK = File.join(ROOT, 'deps.lock')
  CHURN = 'filling_and_churning_at_every_format_size_keeps_need_covered_test_'

  # Each fault replaces one passage of a module; the case named in caught_by, run alone,
  # must fail.
  Seed = Data.define(:fault, :anchor, :replacement, :caught_by, :source) do
    def initialize(fault:, anchor:, replacement:, caught_by:, source: CLEAN) = super
  end

  SEEDS = [
    Seed.new(fault: 'victims restricted to full segments',
             anchor: '<- Closed, Valid < Full])', replacement: '<- Closed, Valid =:= Full])',
             caught_by: CHURN),
    Seed.new(fault: 'a cleaner that never moves a block',
             anchor: '{ok, cleaned(State, Section, Blocks)}',
             replacement: '{ok, none}', caught_by: CHURN),
    Seed.new(fault: 'a step that moves the whole victim',
             anchor: '{Kind, Moves, _Waits} -> {Kind, Moves}',
             replacement: '{Kind, Moves, _Waits} -> {Kind, Moves ++ lists:append(' \
                          '[element(2, classified(State, G, Blocks)) || G <- Segnos])}',
             caught_by: 'filling_and_churning_with_wide_sections_moves_a_segment_a_step_test_'),
    Seed.new(fault: "a data block moved whatever its summary's slot holds",
             anchor: 'erx_f2fs_core:value_slot(Value, Index) =:= Address].', replacement: 'true].',
             caught_by: 'a_block_is_moved_only_while_its_summary_slot_holds_it_test'),
    Seed.new(fault: "a dirty node's block moved again rather than waiting for the checkpoint",
             anchor: '{Nid, #{dirty := false, value := Value}} <- Live',
             replacement: '{Nid, #{value := Value}} <- Live', caught_by: CHURN),
    Seed.new(fault: 'a passed section chosen as a victim again',
             anchor: 'not gb_sets:is_element(Section, Passed)]', replacement: 'true]',
             caught_by: 'a_block_is_moved_only_while_its_summary_slot_holds_it_test'),
    Seed.new(fault: "a failed cleaning step's passing over not adopted", source: VOLUME,
             anchor: '{passed, State#{core := Passed}};', replacement: '{passed, State};',
             caught_by: 'a_failed_cleaning_step_passes_its_section_over_test_'),
    Seed.new(fault: 'no cleaning step, so foreground rounds only checkpoint', source: VOLUME,
             anchor: '    erx_f2fs_clean:due(Core) andalso cleaned(State).',
             replacement: '    false andalso erx_f2fs_clean:due(Core) andalso cleaned(State).',
             caught_by: 'filling_churning_and_deleting_makes_room_again_test_'),
    Seed.new(fault: 'a passed section kept passed over after the commit that frees it', source: CORE,
             anchor: 'passed = gb_sets:subtract(Passed, gb_sets:from_list(Free))}.',
             replacement: 'passed = Passed}.',
             caught_by: 'a_victim_ends_with_the_commit_that_frees_it_test'),
    Seed.new(fault: 'the shared-section test dropped from the mount checkpoint', source: CORE,
             anchor: '    Shared = length([L || L <- LogSections, L =:= Sec]) > 1,',
             replacement: '    Shared = false,',
             caught_by: 'filling_churning_and_deleting_with_wide_sections_test_'),
    Seed.new(fault: "a checkpoint's dirty dentry block placed in the hot data log", source: PLAN,
             anchor: '{[Address], State1} = allocate(State, ?WARM_DATA),',
             replacement: '{[Address], State1} = allocate(State, 0),',
             caught_by: 'filling_churning_and_deleting_makes_room_again_test_')
  ].freeze

  def test_eunit_cases_pass
    output, status = eunit({})
    assert status.success?, output
  end

  SEEDS.each_with_index do |seed, index|
    define_method(:"test_seeded_fault_#{index}_fails_its_case") do
      text = File.read(File.join(ROOT, seed.source))
      assert_equal 1, text.scan(seed.anchor).size, "the seed no longer applies: #{seed.fault}"
      output, status = eunit({ seed.source => text.sub(seed.anchor) { seed.replacement } }, only: seed.caught_by)
      refute status.success?, "#{seed.fault} passed:\n#{output}"
      assert_match(/#{Regexp.escape(seed.caught_by)}.*?(\*failed\*|unexpected termination)/m, output, seed.fault)
    end
  end

  private

  # Runs the cleaner's EUnit cases, or only the one named only, against erx and erx_f2fs
  # with the given sources replaced; the output and status. The 600 s deadline bounds one
  # run, so a hung case is killed without its verdict and fails the assertion on the output.
  def eunit(replaced, only: nil)
    Dir.mktmpdir('erx-f2fs-clean-test') do |work|
      ErlangBuild.compile(work, applications: %w[erx erx_files erx_blk erx_f2fs], tests: TESTS, replaced: replaced)
      ErlangBuild.capture_eunit({ 'ERX_DEPS_LOCK' => LOCK }, 'gtimeout', '-k', '10', '600',
                                ENV.fetch('ERX_ERL'), '-noshell', '-pa', work, '-eval',
                                ErlangBuild.eunit_eval(ErlangBuild.eunit_spec(SUITES, only)),
                                chdir: work, stdin_data: '')
    end
  end
end
