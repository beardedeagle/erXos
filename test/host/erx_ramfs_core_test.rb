# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require 'open3'
require 'tmpdir'
require_relative '../fixtures/erlang_build'

# Runs test/erlang/erx_ramfs_core_tests.erl, the EUnit cases of the pure tree behind
# /tmp, against erx_ramfs_core compiled from source on stock's emulator (ERX_ERL and
# ERX_ERLC, which make check supplies). Then each seeded fault of docs/design-tmp.md's
# "Core, on the host" item, applied to a copy of the module, must fail the case named for it, which
# shows that case runs the code the fault breaks.
class ErxRamfsCoreTest < Minitest::Test
  ROOT = File.expand_path('../..', __dir__)
  # The application holding the module (compiled whole, ErlangBuild), the module and the suite.
  APPLICATIONS = %w[erx_files].freeze
  MODULE = 'erlang/apps/erx_files/src/erx_ramfs_core.erl'
  MODULE_SOURCE = File.join(ROOT, MODULE)
  TESTS = %w[test/erlang/erx_ramfs_core_tests.erl].freeze

  Seed = Data.define(:fault, :anchor, :replacement, :catching_case)

  SEEDS = [
    Seed.new(fault: 'a rename that does not lower the replaced node links',
             anchor: "    drop_name(Replaced, NewDir, Now,\n              update(NewDir, " \
                     "fun(P) -> remove_entry(P, NewName) end, Tree)).",
             replacement: '    update(NewDir, fun(P) -> remove_entry(P, NewName) end, Tree).',
             catching_case: 'rename_over_a_file_frees_the_replaced_test'),
    Seed.new(fault: 'an ancestor check that compares only the immediate parent',
             anchor: 'ancestor(Ancestor, Parent, Fuel - 1, Tree);',
             replacement: 'Ancestor =:= Parent;',
             catching_case: 'rename_into_grandchild_is_einval_test'),
    Seed.new(fault: 'a write that charges every touched chunk',
             anchor: 'New = length([I || I <- Touched, not is_map_key(I, Chunks)]),',
             replacement: 'New = length(Touched),',
             catching_case: 'overwrite_costs_nothing_test'),
    Seed.new(fault: 'a name stored without copying',
             anchor: 'Stored = binary:copy(Name),',
             replacement: 'Stored = Name,',
             catching_case: 'stored_binaries_are_copies_test'),
    Seed.new(fault: 'a chunk written whole and stored without copying',
             anchor: '            binary:copy(New);',
             replacement: '            New;',
             catching_case: 'chunks_are_built_alone_test'),
    Seed.new(fault: 'a write that keeps the file version',
             anchor: "mtime = Now, ctime = Now, version = Stamp},\n        {done, {ok, byte_size(Bytes), At},",
             replacement: "mtime = Now, ctime = Now, version = N#node.version},\n        " \
                          '{done, {ok, byte_size(Bytes), At},',
             catching_case: 'write_sets_mtime_ctime_and_version_test'),
    Seed.new(fault: 'a rename that leaves the new directory times and version',
             anchor: 'fun(T) -> update(NewDir, fun(P) -> changed(P, Stamp, Now) end, T) end]',
             replacement: 'fun(T) -> T end]',
             catching_case: 'rename_changes_both_directories_and_the_nodes_test'),
    Seed.new(fault: 'a remove that takes whatever the name names now',
             anchor: 'still_names({node, Ino}, Found) when Ino =/= Found -> {error, enoent};',
             replacement: 'still_names({node, Ino}, Found) when Ino =/= Found, Ino < 0 -> {error, enoent};',
             catching_case: 'unlink_of_a_node_removes_the_name_only_while_it_names_that_node_test'),
    Seed.new(fault: 'an open of a directory with no name left',
             anchor: "not_a_removed_directory(#node{data = {directory, none, _, _, _}}) ->\n    {error, enoent};",
             replacement: "not_a_removed_directory(#node{data = {directory, nothing, _, _, _}}) ->\n    {error, enoent};",
             catching_case: 'a_file_with_no_name_opens_and_a_directory_does_not_test')
  ].freeze

  def test_core_cases_pass_under_eunit
    output, status = eunit(File.binread(MODULE_SOURCE))
    assert status.success?, output
  end

  def test_each_seeded_fault_fails_its_case
    source = File.binread(MODULE_SOURCE)
    SEEDS.each do |seed|
      assert source.include?(seed.anchor), "no anchor for #{seed.fault} in #{MODULE_SOURCE}"
      output, status = eunit(source.sub(seed.anchor, seed.replacement))
      refute status.success?, "#{seed.fault} passed every case:\n#{output}"
      assert_match(/#{seed.catching_case}\.\.\.(\[[^\]]*\] )?\*failed\*/, output,
                   "#{seed.catching_case} did not catch #{seed.fault}")
    end
  end

  private

  def eunit(module_text)
    Dir.mktmpdir('erx-ramfs-core-test') do |work|
      ErlangBuild.compile(work, applications: APPLICATIONS, tests: TESTS, replaced: { MODULE => module_text })
      ErlangBuild.capture_eunit('gtimeout', '-k', '10', '120', ENV.fetch('ERX_ERL'), '-noshell', '-pa', work,
                                '-eval', ErlangBuild.eunit_eval('erx_ramfs_core_tests'),
                                chdir: work, stdin_data: '')
    end
  end
end
