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
  GRANTS = 'erlang/apps/erx_files/src/erx_fs_grants.erl'
  CASES = 'test/erlang/erx_storage_data_tests.erl'
  # erx_f2fs_volume_tests starts the volumes, and needs the modules its helpers call.
  TESTS = [*%w[test/erlang/erx_f2fs_codec_tests.erl test/erlang/erx_f2fs_corpus.erl
               test/erlang/erx_f2fs_mount_tests.erl test/erlang/erx_f2fs_core_tests.erl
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
             caught_by: 'a_state_tree_reaches_only_its_own_test')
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
  def eunit(replaced, only: nil)
    Dir.mktmpdir('erx-storage-data-test') do |work|
      ErlangBuild.compile(work, applications: %w[erx erx_files erx_blk erx_f2fs erx_storage], tests: TESTS,
                                replaced: replaced)
      ErlangBuild.capture_eunit({ 'ERX_DEPS_LOCK' => LOCK }, 'gtimeout', '-k', '10', '120',
                                ENV.fetch('ERX_ERL'), '-noshell', '-pa', work,
                                '-eval', ErlangBuild.eunit_eval(ErlangBuild.eunit_spec([CASES], only)),
                                chdir: work, stdin_data: '')
    end
  end
end
