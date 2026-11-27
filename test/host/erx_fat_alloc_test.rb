# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require 'fileutils'
require 'open3'
require 'tmpdir'
require_relative '../fixtures/erlang_build'
require_relative '../fixtures/fat_volumes'
require_relative '../../tools/lib/erx/fsimg'

# The FAT server's allocator (docs/design-storage.md, "Removable media: FAT"):
# test/erlang/erx_fat_alloc_tests.erl runs on stock's emulator (ERX_ERL and ERX_ERLC,
# which make check supplies) over volumes it builds and over the FAT16 and FAT32
# volumes fsimg writes of FatVolumes' tree, whose results fsimg's verify checks,
# against erx_fat_alloc as it is and against each seeded fault below, where the named
# case must fail.
class ErxFatAllocTest < Minitest::Test
  ROOT = File.expand_path('../..', __dir__)
  CORE = 'erlang/apps/erx_fat/src/erx_fat_alloc.erl'
  APPLICATIONS = %w[erx erx_fat].freeze
  TESTS = %w[test/erlang/erx_fat_alloc_tests.erl].freeze

  Fault = Data.define(:name, :from, :to, :caught_by)

  # Each fault replaces one passage of erx_fat_alloc; the case named in caught_by must fail.
  FAULTS = [
    Fault.new(name: 'linking before preparation',
              from: '-define(STEPS, [preparation, linking, cutting]).',
              to: '-define(STEPS, [linking, preparation, cutting]).',
              caught_by: 'batches_keep_every_chain_whole_at_every_cut_test_'),
    Fault.new(name: 'a cut written before the size shrinks',
              from: '{false, true} -> cutting;', to: '{false, true} -> linking;',
              caught_by: 'batches_keep_every_chain_whole_at_every_cut_test_'),
    Fault.new(name: "a cut cluster's link to a longer new run written after the size grows",
              from: 'case ends_within(Alloc, Old, New) of true -> linking; false -> cutting end',
              to: 'cutting', caught_by: 'batches_keep_every_chain_whole_at_every_cut_test_'),
    Fault.new(name: 'a new run written with the link that publishes it',
              from: 'false -> [{preparation, Cluster, Value}]',
              to: 'false -> [{linking, Cluster, Value}]',
              caught_by: 'batches_keep_every_chain_whole_at_every_cut_test_'),
    Fault.new(name: 'the release written before the steps that take references away',
              from: 'Steps ++ [{release, fat_writes(Alloc, Released)}]',
              to: '[{release, fat_writes(Alloc, Released)} | Steps]',
              caught_by: 'batches_keep_every_chain_whole_at_every_cut_test_'),
    Fault.new(name: 'a release in the same batch as an allocation of the same cluster',
              from: 'case not is_map_key(Cluster, Batch) andalso Value =:= ?FREE of',
              to: 'case (not is_map_key(Cluster, Batch) andalso Value =:= ?FREE) ' \
                  'orelse lists:keymember(Cluster, 1, Alloc#alloc.waiting) of',
              caught_by: 'a_freed_cluster_is_not_allocated_again_in_its_batch_test'),
    Fault.new(name: 'the release not bounded by the batch',
              from: '#{} when map_size(Sectors) >= ?BATCH_SECTORS ->', to: '#{} when false ->',
              caught_by: 'a_round_names_at_most_a_batch_of_fat_sectors_test'),
    Fault.new(name: 'a waiting chain released without its budget',
              from: "round(_Alloc, _BySector, [{_Cluster, 0, _How} | _Rest], _Sectors, _Waits) ->\n    fail(does_not_read);\n",
              to: '', caught_by: 'a_release_ends_on_a_medium_that_forgets_its_writes_test_'),
    Fault.new(name: 'a round keeping clusters past the room for the chains it leaves waiting',
              from: 'when map_size(Waits) + length(Walk) >= ?BATCH_SECTORS ->', to: 'when false ->',
              caught_by: 'a_round_leaves_at_most_a_batch_of_chains_waiting_test'),
    Fault.new(name: 'a chain freed across FAT sectors in one round',
              from: 'NextHow = case entry_sector(Alloc, Next) of Index -> free; _ -> keep end,',
              to: 'NextHow = free,', caught_by: 'a_release_cut_anywhere_passes_the_ownership_check_test_'),
    Fault.new(name: 'a cluster a chain enters from another FAT sector kept without its end-of-chain mark',
              from: 'keep -> {eoc(Alloc), Waits#{Cluster => 1}}',
              to: 'keep -> {?FREE, Waits#{Cluster => 1}}',
              caught_by: 'a_release_cut_anywhere_passes_the_ownership_check_test_'),
    Fault.new(name: 'a copy of the FAT left unwritten',
              from: 'erx_fat_plan:copies(FatStart + Index, FatSectors, Fats)',
              to: 'erx_fat_plan:copies(FatStart + Index, FatSectors, 1)',
              caught_by: 'batches_keep_every_chain_whole_at_every_cut_test_'),
    Fault.new(name: "FAT32's top bits dropped",
              from: 'encode(32, Old, Value) -> (Old band ?RESERVED_32) bor (Value band ?VALUE_32).',
              to: 'encode(32, _Old, Value) -> Value band ?VALUE_32.',
              caught_by: 'the_dirty_and_clean_steps_keep_the_top_bits_and_set_the_hints_test'),
    Fault.new(name: 'the dirty flag set in every FAT in one step',
              from: '[{dirty, Read}, {dirty_mirrors, Mirrors ++ fsinfo_writes(Alloc, ?UNKNOWN)}]',
              to: '[{dirty, Read ++ Mirrors ++ fsinfo_writes(Alloc, ?UNKNOWN)}]',
              caught_by: 'the_dirty_and_clean_steps_keep_the_top_bits_and_set_the_hints_test'),
    Fault.new(name: "a view's FAT sector rebuilt once for each of its entries",
              from: 'iolist_to_binary([Parts, binary:part(Sector, End, ?SECTOR - End)]).',
              to: 'lists:foldl(fun({C, V}, S) -> put_entry(Alloc, C, V, S) end, Sector, Entries).',
              caught_by: 'a_view_read_builds_its_fat_sector_once_test')
  ].freeze

  def self.images
    @images ||= Dir.mktmpdir('erx-fat-alloc-images').tap do |directory|
      FatVolumes.write(directory, root: ROOT)
      Minitest.after_run { FileUtils.rm_rf(directory) }
    end
  end

  def test_the_cases_pass
    output, status = FatVolumes.with_second_opinion('erx_fat_alloc', root: ROOT) do |second|
      eunit(File.read(File.join(ROOT, CORE)), second: second)
    end
    assert status.success?, output
  end

  FAULTS.each_with_index do |fault, index|
    define_method(:"test_seeded_fault_#{index}_is_caught") do
      original = File.read(File.join(ROOT, CORE))
      assert_equal 1, original.scan(fault.from).size, "#{fault.name}: passage not found once"
      output, status = eunit(original.sub(fault.from) { fault.to })
      refute status.success?, "#{fault.name}: the tests passed\n#{output}"
      assert_match(/#{Regexp.escape(fault.caught_by)}.*?\*failed\*/m, output, fault.name)
    end
  end

  private

  # Compiles the allocator as core_text, with erx_fat and the suite, and runs the suite.
  # second is Erx::FatSecondOpinion's environment, or none.
  def eunit(core_text, second: { 'ERX_FAT_KEEP' => nil })
    Dir.mktmpdir('erx-fat-alloc-test') do |work|
      ErlangBuild.compile(work, applications: APPLICATIONS, tests: TESTS, replaced: { CORE => core_text })
      environment = { 'ERX_FAT_IMAGES' => self.class.images, 'ERX_FSIMG' => Erx::Fsimg.locate(root: ROOT), **second }
      ErlangBuild.capture_eunit(environment, 'gtimeout', '-k', '10', '900', ENV.fetch('ERX_ERL'), '-noshell', '-pa', work,
                                '-eval', ErlangBuild.eunit_eval('erx_fat_alloc_tests'),
                                chdir: work, stdin_data: '')
    end
  end
end
