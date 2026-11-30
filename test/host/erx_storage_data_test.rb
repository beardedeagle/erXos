# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require_relative '../fixtures/erlang_build'

# The data partition's layout, erx_storage_data (docs/design-f2fs.md, "The switch"), over
# erXos's F2FS on a RAM window: its EUnit cases on stock's emulator (ERX_ERL and ERX_ERLC),
# then each seeded fault, running only the case that guards it, which must fail. The same
# cases run over littlefs in test/host/erx_littlefs_test.rb.
class ErxStorageDataTest < Minitest::Test
  ROOT = File.expand_path('../..', __dir__)
  LAYOUT = 'erlang/apps/erx_storage/src/erx_storage_data.erl'
  F2FS = 'erlang/apps/erx_f2fs/src/erx_f2fs.erl'
  VOLUME = 'erlang/apps/erx_f2fs/src/erx_f2fs_volume.erl'
  GRANTS = 'erlang/apps/erx_files/src/erx_fs_grants.erl'
  CASES = 'test/erlang/erx_storage_data_tests.erl'
  # erx_f2fs_volume_tests starts the volumes, and needs the modules its helpers call.
  TESTS = [*%w[test/erlang/erx_f2fs_codec_tests.erl test/erlang/erx_f2fs_corpus.erl
               test/erlang/erx_f2fs_cached.erl test/erlang/erx_f2fs_mount_tests.erl test/erlang/erx_f2fs_core_tests.erl
               test/erlang/erx_f2fs_listing.erl test/erlang/erx_f2fs_volume_tests.erl], CASES].freeze
  LOCK = File.join(ROOT, 'deps.lock')

  # Each fault replaces one passage of a module; the case named in caught_by, run alone,
  # must fail.
  Seed = Data.define(:fault, :source, :anchor, :replacement, :caught_by)

  SEEDS = [
    Seed.new(fault: "the home rule answering the volume's root", source: LAYOUT,
             anchor: "            ok = made(make_path(Module, Volume, Home), Home),\n            {ok, Home};",
             replacement: "            ok = made(make_path(Module, Volume, Home), Home),\n            {ok, <<\"/\">>};",
             caught_by: 'a_home_reaches_only_its_own_test'),
    Seed.new(fault: "a rooted grant keeping its tree's rules", source: GRANTS,
             anchor: '{ok, Root} -> {ok, {Volume, Root, #{}}};',
             replacement: '{ok, Root} -> {ok, {Volume, Root, Rules}};',
             caught_by: 'a_tree_reaches_only_its_own_test'),
    Seed.new(fault: "a grant's root path not walked", source: F2FS,
             anchor: 'names({_Volume, Root}) -> binary:split(Root, <<"/">>, [global, trim_all]);',
             replacement: 'names({_Volume, _Root}) -> [];',
             caught_by: 'a_state_tree_reaches_only_its_own_test'),
    Seed.new(fault: 'a mount step that formats on any failed mount', source: LAYOUT,
             anchor: 'recovery(_Role, _Mode, _Recovery) -> none.',
             replacement: 'recovery(_Role, _Mode, _Recovery) -> format.',
             caught_by: 'a_partition_without_a_volume_is_refused_and_written_nothing_test'),
    Seed.new(fault: 'the recovery option ignored on a failed mount', source: LAYOUT,
             anchor: 'recovery(data, read_write, format) -> format;',
             replacement: 'recovery(data, read_write, format) -> none;',
             caught_by: 'a_data_partition_that_fails_its_mount_is_formatted_under_the_option_test'),
    Seed.new(fault: 'the recovery option reaching the vault', source: LAYOUT,
             anchor: 'recovery(data, read_write, format) -> format;',
             replacement: 'recovery(_Role, read_write, format) -> format;',
             caught_by: 'the_option_formats_only_the_data_window_read_write_test'),
    Seed.new(fault: 'the recovery option reaching a trial boot', source: LAYOUT,
             anchor: 'recovery(data, read_write, format) -> format;',
             replacement: 'recovery(data, _Mode, format) -> format;',
             caught_by: 'the_option_formats_only_the_data_window_read_write_test'),
    Seed.new(fault: 'the recovery option formatting a volume that mounts', source: LAYOUT,
             anchor: '    case {started(Window, Mode), Recovery} of',
             replacement: '    case {case Recovery of format -> {error, seeded}; none -> started(Window, Mode) end, Recovery} of',
             caught_by: 'a_volume_that_mounts_is_not_formatted_under_the_option_test'),
    Seed.new(fault: "the recovery's warning after its first write", source: LAYOUT,
             anchor: '            logger:warning("storage: data partition does not mount',
             replacement: '            ok = formatted(Window), logger:warning("storage: data partition does not mount',
             caught_by: 'a_data_partition_that_fails_its_mount_is_formatted_under_the_option_test'),
    Seed.new(fault: 'the recovery clearing the fresh flag', source: LAYOUT,
             anchor: "            volume(started(Window, Mode));\n",
             replacement: "            Recovered = volume(started(Window, Mode)), _ = erx_blk_window:clear_fresh(Window), Recovered;\n",
             caught_by: 'a_data_partition_that_fails_its_mount_is_formatted_under_the_option_test'),
    Seed.new(fault: 'the make step left out after a format', source: LAYOUT,
             anchor: '                 read_write -> make_layout(?FS, Volume);',
             replacement: '                 read_write when Fresh -> ok; read_write -> make_layout(?FS, Volume);',
             caught_by: 'a_fresh_partition_is_formatted_mounted_and_laid_out_once_test'),
    Seed.new(fault: 'the flag cleared before the mount', source: LAYOUT,
             anchor: "    ok = formatted(Window),\n    Volume = volume(started(Window, read_write)),\n",
             replacement: "    ok = formatted(Window),\n    ok = erx_blk_window:clear_fresh(Window),\n" \
                          "    Volume = volume(started(Window, read_write)),\n",
             caught_by: 'a_fresh_partition_is_formatted_mounted_and_laid_out_once_test'),
    Seed.new(fault: 'a trial boot mounting read-write', source: LAYOUT,
             anchor: '        [_ | _] -> read_only', replacement: '        [_ | _] -> read_write',
             caught_by: 'a_trial_boot_mounts_read_only_test'),
    Seed.new(fault: 'a trial formatting a fresh partition', source: LAYOUT,
             anchor: '                 {true, read_only} -> refused(erofs);',
             replacement: '                 {true, read_only} -> first_mount(Window, Sectors);',
             caught_by: 'a_trial_boot_mounts_read_only_test'),
    Seed.new(fault: 'a failed clear leaving the volume running', source: LAYOUT,
             anchor: "    unlink(Volume),\n    exit(Volume, kill),\n", replacement: "    unlink(Volume),\n",
             caught_by: 'a_failed_clear_ends_the_volume_test'),
    Seed.new(fault: 'the recovery formatting a volume whose reads failed', source: LAYOUT,
             anchor: '        {{error, {refused, eintegrity}}, format} ->', replacement: '        {{error, _}, format} ->',
             caught_by: 'a_mount_that_fails_its_reads_is_not_formatted_under_the_option_test'),
    Seed.new(fault: "the recovery formatting on any eintegrity, not the mount reader's alone", source: LAYOUT,
             anchor: '        {{error, {refused, eintegrity}}, format} ->',
             replacement: '        {{error, Reason}, format} when Reason =:= eintegrity; Reason =:= {refused, eintegrity} ->',
             caught_by: 'an_orphan_whose_freeing_fails_a_check_is_not_formatted_under_the_option_test'),
    Seed.new(fault: "the recovery formatting on a mount checkpoint's eintegrity", source: LAYOUT,
             anchor: '        {{error, {refused, eintegrity}}, format} ->',
             replacement: '        {{error, Reason}, format} when Reason =:= eintegrity; Reason =:= {refused, eintegrity} ->',
             caught_by: 'a_check_the_mount_checkpoint_fails_is_not_formatted_under_the_option_test'),
    Seed.new(fault: "an orphan's failed read taken for a failed check", source: VOLUME,
             anchor: '{ok, S1#{stuck := Stuck#{Ino => Failed}}};',
             replacement: '{ok, S1#{stuck := Stuck#{Ino => eintegrity}}};',
             caught_by: 'an_orphan_whose_freeing_fails_a_read_is_not_formatted_under_the_option_test'),
    Seed.new(fault: "a writer's rule classified as a failed check", source: VOLUME,
             anchor: "errno({sit, summary}) -> eio;", replacement: "errno({sit, summary}) -> eintegrity;",
             caught_by: 'a_writer_rule_the_mount_checkpoint_breaks_is_not_formatted_under_the_option_test'),
    Seed.new(fault: "a window shorter than its volume taken for a failed check", source: VOLUME,
             anchor: "errno({partition, short}) -> eio;", replacement: "errno({partition, short}) -> eintegrity;",
             caught_by: 'a_window_shorter_than_its_volume_is_not_formatted_under_the_option_test'),
    Seed.new(fault: "the format's phases written without their flushes", source: F2FS,
             anchor: "runs_written([], Window) ->\n    case erx_blk_window:flush(Window) of",
             replacement: "runs_written([], _Window) ->\n    case ok of",
             caught_by: 'a_fresh_partition_is_formatted_mounted_and_laid_out_once_test')
  ].freeze

  def test_eunit_cases_pass
    output, status = eunit({})
    assert status.success?, output
  end

  SEEDS.each_with_index do |seed, index|
    define_method(:"test_seeded_fault_#{index}_fails_its_case") do
      text = File.read(File.join(ROOT, seed.source))
      assert_equal 1, text.scan(seed.anchor).size, "the seed no longer applies: #{seed.fault}"
      output, status = eunit({ seed.source => text.sub(seed.anchor, seed.replacement) }, only: seed.caught_by)
      refute status.success?, "#{seed.fault} passed:\n#{output}"
      assert_match(/#{Regexp.escape(seed.caught_by)}.*?(\*failed\*|unexpected termination)/m, output, seed.fault)
    end
  end

  private

  # Runs the layout's cases, or only the one named only, with the given sources replaced;
  # the output and status, under a 120 s deadline.
  # The volume is always compiled again with TEST, whose test hook lets a case answer the
  # mount checkpoint's plan; replaced may seed it.
  def eunit(replaced, only: nil)
    Dir.mktmpdir('erx-storage-data-test') do |work|
      ErlangBuild.compile(work, applications: %w[erx erx_files erx_blk erx_f2fs erx_storage], tests: TESTS,
                                replaced: { VOLUME => File.read(File.join(ROOT, VOLUME)) }.merge(replaced),
                                defines: %w[TEST])
      ErlangBuild.capture_eunit({ 'ERX_DEPS_LOCK' => LOCK }, 'gtimeout', '-k', '10', '120',
                                ENV.fetch('ERX_ERL'), '-noshell', '-pa', work,
                                '-eval', ErlangBuild.eunit_eval(ErlangBuild.eunit_spec([CASES], only)),
                                chdir: work, stdin_data: '')
    end
  end
end
