# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require 'open3'
require 'tmpdir'
require_relative '../fixtures/erlang_build'
require_relative '../../tools/lib/erx/dependencies'

# The read-only F2FS volume, erx_f2fs_volume, and its erx_fs callback module erx_f2fs
# (docs/design-f2fs.md, "One process owns a volume"): its EUnit cases on stock's emulator
# (ERX_ERL and ERX_ERLC), over a real erx_blk_window and every corpus image the fetch step
# provides, then each seeded fault, running only the case that guards it, which must fail.
# A seed runs its one case, not the module: running the module once per seed would exceed
# the host-test runner's deadline for one file (TEST_FILE_DEADLINE in tools/erx).
class ErxF2fsVolumeTest < Minitest::Test
  ROOT = File.expand_path('../..', __dir__)
  F2FS = 'erlang/apps/erx_f2fs/src/erx_f2fs.erl'
  VOLUME = 'erlang/apps/erx_f2fs/src/erx_f2fs_volume.erl'
  REQUEST = 'erlang/apps/erx_f2fs/src/erx_f2fs_request.erl'
  CORE = 'erlang/apps/erx_f2fs/src/erx_f2fs_core.erl'
  CODEC = 'erlang/apps/erx_f2fs/src/erx_f2fs_codec.erl'
  VOLUME_TESTS = 'test/erlang/erx_f2fs_volume_tests.erl'
  TESTS = [*%w[test/erlang/erx_f2fs_codec_tests.erl test/erlang/erx_f2fs_corpus.erl
               test/erlang/erx_f2fs_cached.erl test/erlang/erx_f2fs_mount_tests.erl test/erlang/erx_f2fs_core_tests.erl
               test/erlang/erx_f2fs_listing.erl], VOLUME_TESTS].freeze
  CORPUS = File.join(ROOT, 'build/third_party')
  LOCK = File.join(ROOT, 'deps.lock')

  # Each fault replaces one passage of a module; the case named in caught_by, run alone,
  # must fail.
  Seed = Data.define(:fault, :source, :anchor, :replacement, :caught_by)

  SEEDS = [
    Seed.new(fault: 'a write adopted without drawing its file a version', source: VOLUME,
             anchor: '{ok, {Addresses, {Files, Written}}} -> {ok, Written, lists:zip(Addresses, Bytes), Files, Reply, Kept};',
             replacement: '{ok, {Addresses, {_Files, Written}}} -> {ok, Written, lists:zip(Addresses, Bytes), [], Reply, Kept};',
             caught_by: 'a_files_version_follows_its_data_and_size_test'),
    Seed.new(fault: 'the cache never evicting', source: VOLUME,
             anchor: "    Answer = cached(Step, Cache, Effects),\n    erx_blk_cache:trim(Cache),\n",
             replacement: "    Answer = cached(Step, Cache, Effects),\n",
             caught_by: 'corpus_trees_list_through_the_volume_as_through_the_core_test_'),
    Seed.new(fault: 'an open for truncation admitted', source: REQUEST,
             anchor: '    Truncate = Flags band ?ERX_P9_O_TRUNC =/= 0,',
             replacement: '    Truncate = false,',
             caught_by: 'every_mutation_answers_erofs_test'),
    Seed.new(fault: "a readdir's core calls bounded by the volume's blocks, not the directory's",
             source: REQUEST,
             anchor: '    case Call =< (2 * min(Held, User) + 5) div 8 + 1 of',
             replacement: '    case Call =< (2 * max(Held, User) + 5) div 8 + 1 of',
             caught_by: 'a_readdir_is_bounded_by_the_blocks_its_directory_holds_test'),
    Seed.new(fault: "an entry's qid read from the inode its \".\" slot names", source: REQUEST,
             anchor: '              <<".">> -> Dir;',
             replacement: '              <<".">> -> Ino;',
             caught_by: 'a_readdir_reads_on_through_the_core_calls_test'),
    Seed.new(fault: 'a run of blocks one block longer than the window carries', source: VOLUME,
             anchor: 'runs(First, Count, [Next | Rest], Max) when Next =:= First + Count, Count < Max ->',
             replacement: 'runs(First, Count, [Next | Rest], Max) when Next =:= First + Count, Count =< Max ->',
             caught_by: 'corpus_trees_list_through_the_volume_as_through_the_core_test_'),
    Seed.new(fault: 'a written block kept out of the cache', source: VOLUME,
             anchor: '[erx_blk_cache:written(Cache, Address, Kinds(Address), Block)',
             replacement: '[erx_blk_cache:discarded(Cache, Address, 0 * byte_size(Block))',
             caught_by: 'writes_read_back_across_checkpoints_test_'),
    Seed.new(fault: "a read judging an owner without the state's summaries", source: CORE,
             anchor: '    Volume#{dirty => Nodes, dirty_dentries => Dentries, held => Summaries, counts => Counts}.',
             replacement: '    Volume#{dirty => Nodes, dirty_dentries => Dentries, held => #{}, counts => Counts}.',
             caught_by: 'a_write_survives_fsync_unmount_and_every_cut_test_'),
    Seed.new(fault: "a read taking a dirty node's committed block", source: CORE,
             anchor: 'node_form(#{dirty := Dirty}, Nid, Ino, _Blocks) when is_map_key(Nid, Dirty) ->',
             replacement: 'node_form(#{dirty := Dirty}, Nid, Ino, _Blocks) when is_map_key(Nid, Dirty), false ->',
             caught_by: 'a_write_survives_fsync_unmount_and_every_cut_test_'),
    Seed.new(fault: "a checkpoint's phases written without the flush between them", source: VOLUME,
             anchor: 'fun(Phase, {ok, S}) -> flushed(written(Phase, Kinds, S));',
             replacement: 'fun(Phase, {ok, S}) -> written(Phase, Kinds, S);',
             caught_by: 'a_write_survives_fsync_unmount_and_every_cut_test_'),
    Seed.new(fault: "a write's first block merged over zeros, not the old bytes", source: REQUEST,
             anchor: 'Merged = <<Head/binary, Bytes/binary, Tail/binary>>,',
             replacement: 'Merged = <<0:(Lead * 8), Bytes/binary, Tail/binary>>,',
             caught_by: 'writes_read_back_across_checkpoints_test_'),
    Seed.new(fault: "a write reading the whole old block of an edge it keeps none of", source: REQUEST,
             anchor: '{ok, Bytes} ?= erx_f2fs_core:read(volume(Reader), Inode, From, Length, Blocks),',
             replacement: 'At = From rem ?BLOCK_SIZE, ' \
                          '{ok, Whole} ?= erx_f2fs_core:read(volume(Reader), Inode, From - At, ?BLOCK_SIZE, Blocks), ' \
                          'Bytes = binary:part(<<Whole/binary, 0:((?BLOCK_SIZE - byte_size(Whole)) * 8)>>, At, Length),',
             caught_by: 'a_write_reads_only_the_partial_edges_it_keeps_test_'),
    Seed.new(fault: "an append's offset taken from the request", source: REQUEST,
             anchor: "at({_Node, _Access, true}, _Offset) -> 'end';",
             replacement: 'at({_Node, _Access, true}, Offset) -> Offset;',
             caught_by: 'a_read_write_volume_appends_and_fills_gaps_with_zeros_test'),
    Seed.new(fault: "a symlink's target allowed to fill the inline area", source: CODEC,
             anchor: 'case byte_size(Content) < inline_area(Super, Inode, ExtraSize) - ?WORD of',
             replacement: 'case byte_size(Content) =< inline_area(Super, Inode, ExtraSize) - ?WORD of',
             caught_by: 'namespace_refusals_test'),
    Seed.new(fault: 'a hard link to a directory admitted', source: REQUEST,
             anchor: '        {directory, _} -> {reply, {error, eperm}};',
             replacement: '        {directory, _} -> ok;',
             caught_by: 'namespace_refusals_test'),
    Seed.new(fault: "a hard link that leaves the inode's links as they were", source: CORE,
             anchor: 'State2 = linked(dirty_inode(State1, Ino, Blocks), Ino, 1),',
             replacement: 'State2 = linked(dirty_inode(State1, Ino, Blocks), Ino, 0),',
             caught_by: 'links_symlinks_and_appends_survive_fsync_unmount_and_every_cut_test_'),
    Seed.new(fault: 'a rename of a name over another name of its own inode carried out', source: REQUEST,
             anchor: 'same_node(#{footer := #{ino := Target}}, Ino) -> Target =:= Ino.',
             replacement: 'same_node(#{footer := #{ino := _Target}}, _Ino) -> false.',
             caught_by: 'links_symlinks_and_appends_survive_fsync_unmount_and_every_cut_test_'),
    Seed.new(fault: 'a hard link to a file with no link left admitted', source: REQUEST,
             anchor: '        {_, #{i_links := 0}} -> {reply, {error, enoent}};',
             replacement: '        {_, #{i_links := 0}} -> ok;',
             caught_by: 'namespace_refusals_test'),
    Seed.new(fault: 'the truncate to the old size skipped for a write past a gap', source: REQUEST,
             anchor: '        false ?= not Raised andalso First > Size div ?BLOCK_SIZE andalso',
             replacement: '        false ?= not Raised andalso First > Size div ?BLOCK_SIZE andalso false andalso',
             caught_by: 'a_read_write_volume_appends_and_fills_gaps_with_zeros_test'),
    Seed.new(fault: "a truncate's kept block left with its tail", source: REQUEST,
             anchor: 'Zeroed = <<Old/binary, 0:((?BLOCK_SIZE - Kept) * 8)>>,',
             replacement: '{ok, Zeroed} ?= kept(Reader, Inode, Block * ?BLOCK_SIZE, ?BLOCK_SIZE, Blocks),',
             caught_by: 'the_truncate_workload_reads_back_after_unmount_test_'),
    Seed.new(fault: 'a freed node left linked from its parent', source: CORE,
             anchor: "    {gone, unlinked(ok(set_node(Released, Nid, Ino, ?ERX_F2FS_NULL_ADDR, Blocks)), Ino, Parent, Blocks),\n",
             replacement: "    {gone, element(1, {ok(set_node(Released, Nid, Ino, ?ERX_F2FS_NULL_ADDR, Blocks)), Parent}),\n",
             caught_by: 'truncates_free_what_lies_past_the_size_and_survive_every_cut_test_'),
    Seed.new(fault: 'the inode dropped from the orphans when its freeing starts', source: CORE,
             anchor: "        {more, State2} ->\n            {more, State2};",
             replacement: "        {more, State2} ->\n            {more, State2\#state{orphans = lists:delete(Ino, State2\#state.orphans)}};",
             caught_by: 'an_orphan_checkpointed_between_its_freeing_steps_is_freed_by_the_mount_test_'),
    Seed.new(fault: 'an orphan freed while a grant holds it', source: CORE,
             anchor: '    [Ino || Ino <- Orphans, not is_map_key(Ino, Held)].',
             replacement: '    [Ino || Ino <- Orphans, Held =:= Held].',
             caught_by: 'an_unlinked_file_stays_readable_until_its_last_hold_goes_test'),
    Seed.new(fault: "the mount leaving the checkpoint's orphans", source: VOLUME,
             anchor: "            case reaped(State\#{core => Core}) of\n",
             replacement: "            case {ok, State\#{core => Core}} of\n",
             caught_by: 'an_orphan_checkpointed_between_its_freeing_steps_is_freed_by_the_mount_test_'),
    Seed.new(fault: "a write's last block merged over the medium's bytes past the size", source: REQUEST,
             anchor: '{ok, Bytes} ?= erx_f2fs_core:read(volume(Reader), Inode, From, Length, Blocks),',
             replacement: '{ok, Bytes} ?= erx_f2fs_core:read(volume(Reader), ' \
                          'Inode#{i_size := (From div ?BLOCK_SIZE + 1) * ?BLOCK_SIZE}, From, Length, Blocks),',
             caught_by: 'a_write_reads_zeros_past_the_size_and_is_cut_at_64_blocks_test_'),
    Seed.new(fault: 'a write taking 65 blocks', source: REQUEST,
             anchor: '-define(WRITE_BLOCKS, 64).',
             replacement: '-define(WRITE_BLOCKS, 65).',
             caught_by: 'a_write_reads_zeros_past_the_size_and_is_cut_at_64_blocks_test_'),
    Seed.new(fault: 'a failed write leaving the volume running', source: VOLUME,
             anchor: "        {error, eio} ->\n            {ended, {error, eio}, State}\n",
             replacement: "        {error, eio} ->\n            {{error, eio}, State}\n",
             caught_by: 'a_failed_write_or_flush_ends_the_volume_with_eio_test_'),
    Seed.new(fault: "a failed fsync's checkpoint leaving the volume running", source: VOLUME,
             anchor: "        {ok, Committed} -> {ok, Committed};\n        {error, _} -> {ended, {error, eio}, State}",
             replacement: "        {ok, Committed} -> {ok, Committed};\n        {error, _} -> {{error, eio}, State}",
             caught_by: 'a_failed_write_or_flush_ends_the_volume_with_eio_test_'),
    Seed.new(fault: 'a handle answering an access it was not opened for', source: REQUEST,
             anchor: 'opened_for({Node, Access, Append}, Need) when (Access =:= Need orelse Access =:= read_write) andalso',
             replacement: 'opened_for({Node, Access, Append}, _Need) when is_atom(Access) andalso',
             caught_by: 'a_handle_answers_its_access_and_a_write_open_needs_the_owners_bits_test'),
    Seed.new(fault: 'a node resolved without its generation', source: CORE,
             anchor: "        {ok, \#{i_generation := Generation}} = Found -> Found;\n        {ok, \#{}} -> stale;\n",
             replacement: "        {ok, \#{}} = Found -> Found;\n",
             caught_by: 'stale_nodes_and_handles_never_reach_the_file_at_their_nid_test'),
    Seed.new(fault: "an open for writing admitted without the owner's bits", source: REQUEST,
             anchor: 'erx_fs:open_permitted(Mode, Access, Truncate)',
             replacement: 'erx_fs:open_permitted(Mode, read, false)',
             caught_by: 'a_handle_answers_its_access_and_a_write_open_needs_the_owners_bits_test'),
    Seed.new(fault: "an open to read admitted without the owner's read bit", source: REQUEST,
             anchor: 'erx_fs:open_permitted(Mode, Access, Truncate)',
             replacement: 'erx_fs:open_permitted(Mode bor 8#400, Access, Truncate)',
             caught_by: 'an_open_to_read_needs_the_owners_read_bit_test'),
    Seed.new(fault: "a walk admitted without the directory's search bit", source: REQUEST,
             anchor: "        ok ?= of_kind(Dir, directory, enotdir),\n        ok ?= searchable(Mode),\n",
             replacement: "        ok ?= of_kind(Dir, directory, enotdir),\n",
             caught_by: 'a_walk_needs_the_directorys_search_bit_test'),
    Seed.new(fault: "a read-write volume's statfs counting the checkpoint's user blocks", source: REQUEST,
             anchor: 'true -> {erx_f2fs_mount:offered(Volume), maps:get(counts, Volume)};',
             replacement: 'true -> {User, maps:get(counts, Volume)};',
             caught_by: 'statfs_counts_the_space_a_read_write_volume_offers_test'),
    Seed.new(fault: 'an insertion that opens a level leaving the depth', source: CORE,
             anchor: 'i_current_depth := max(Depth, Level + 1)},',
             replacement: 'i_current_depth := Depth},',
             caught_by: 'a_full_bucket_opens_the_next_level_test_'),
    Seed.new(fault: 'a removal clearing the slot after its entry', source: CORE,
             anchor: '    Slot = Position rem ?DENTRY_SLOTS,',
             replacement: '    Slot = Position rem ?DENTRY_SLOTS + 1,',
             caught_by: 'namespace_refusals_test'),
    Seed.new(fault: 'a rename keeping its source name', source: CORE,
             anchor: '    State2 = removed(Moving, Dir, Source, Time, Blocks),',
             replacement: '    State2 = Moving,',
             caught_by: 'namespace_changes_survive_fsync_unmount_and_every_cut_test_'),
    Seed.new(fault: 'a last link dropped without making the inode an orphan', source: CORE,
             anchor: "        \#{i_links := 1} = Inode ->\n            orphaned(State, Ino, Inode, Time);",
             replacement: "        \#{i_links := 1} = Inode ->\n            put_node(State, Ino, {inode, Inode\#{i_links := 0}});",
             caught_by: 'counts_return_after_removal_test'),
    Seed.new(fault: "a new directory not counted in its parent's links", source: CORE,
             anchor: "directory -> linked(edit_area(State3, Nid, 0, fun(_Empty) -> dots(Nid, Dir) end, Blocks),\n" \
                     '                                     Dir, 1)',
             replacement: "directory -> linked(edit_area(State3, Nid, 0, fun(_Empty) -> dots(Nid, Dir) end, Blocks),\n" \
                          '                                     Dir, 0)',
             caught_by: 'counts_return_after_removal_test'),
    Seed.new(fault: 'an orphan whose freeing failed tried again after the next request', source: VOLUME,
             anchor: '                end, {ok, State}, erx_f2fs_core:unheld_orphans(Core) -- maps:keys(maps:get(stuck, State)));',
             replacement: '                end, {ok, State}, erx_f2fs_core:unheld_orphans(Core));',
             caught_by: 'an_orphan_whose_freeing_fails_a_read_stays_one_for_the_mount_test_'),
    Seed.new(fault: "a move's next part run on the state before its first", source: VOLUME,
             anchor: '        {_Done, State1} -> moved(Next, State1)',
             replacement: '        {_Done, _State1} -> moved(Next, State)',
             caught_by: 'a_truncate_the_room_rule_stops_keeps_its_size_and_the_next_frees_the_rest_test_'),
    Seed.new(fault: "a freed inode's nid handed out again before the commit that records it free", source: CORE,
             anchor: 'freed = (State3#state.freed)#{Ino => Generation}}}',
             replacement: 'freed = (State3#state.freed)#{Ino => Generation}, ' \
                          'pool = gb_sets:add(Ino, State3#state.pool)}}',
             caught_by: 'freed_nids_return_at_the_next_commit_and_survive_every_cut_test_'),
    Seed.new(fault: "a new inode at a freed inode's nid keeping its generation", source: CORE,
             anchor: '#{Nid := Last} -> Last + 1;',
             replacement: '#{Nid := Last} -> Last;',
             caught_by: 'freed_nids_return_at_the_next_commit_and_survive_every_cut_test_'),
    Seed.new(fault: 'the generation taken from the epoch alone', source: CORE,
             anchor: '#{Nid := Last} -> Last + 1;',
             replacement: '#{Nid := _Last} -> Version + 1;',
             caught_by: 'freed_nids_return_at_the_next_commit_and_survive_every_cut_test_'),
    Seed.new(fault: "a hard link's target read by its nid alone", source: REQUEST,
             anchor: 'presented(Node, fun(Inode, _Reader, _Blocks) ->',
             replacement: 'step(erx_f2fs_core:ref_nid(Node), fun(Inode, _Reader, _Blocks) ->',
             caught_by: 'stale_nodes_and_handles_never_reach_the_file_at_their_nid_test'),
    Seed.new(fault: 'the checkpoint tick not sent again after its first', source: VOLUME,
             anchor: 'tick_taken(State) -> committed(ticked(State)).',
             replacement: 'tick_taken(State) -> committed(State).',
             caught_by: 'an_unsynced_write_is_in_the_checkpoint_the_timer_takes_test_'),
    Seed.new(fault: 'a checkpoint tick writing over a clean epoch', source: VOLUME,
             anchor: 'tick_taken(State) -> committed(ticked(State)).',
             replacement: 'tick_taken(State) -> commit(ticked(State), ordinary).',
             caught_by: 'an_idle_clean_volume_writes_nothing_test_'),
    Seed.new(fault: 'a frozen volume keeping its writable state', source: VOLUME,
             anchor: '{ok, (maps:without([core, tick], Committed))',
             replacement: '{ok, (maps:without([tick], Committed))',
             caught_by: 'a_frozen_volume_answers_every_mutation_erofs_test_'),
    Seed.new(fault: 'a tick that falls due during a request waits for its answer', source: VOLUME,
             anchor: 'case erlang:read_timer(Tick) of',
             replacement: 'case Tick of',
             caught_by: 'an_overdue_tick_is_taken_between_a_long_requests_steps_test_'),
    Seed.new(fault: 'the versions kept apart from the mount unbounded', source: VOLUME,
             anchor: 'map_size(Kept) > ?ERX_F2FS_VERSIONS_MAX of',
             replacement: 'map_size(Kept) > infinity of',
             caught_by: 'a_volumes_kept_versions_stay_bounded_test_'),
    Seed.new(fault: 'emptied versions falling back to the old mount value', source: VOLUME,
             anchor: 'true -> {ok, {Version, #{}}};',
             replacement: 'true -> {ok, {Stamp, #{}}};',
             caught_by: 'a_volumes_kept_versions_stay_bounded_test_'),
    Seed.new(fault: "an inline directory's i_dir_level kept at its conversion", source: CORE,
             anchor: 'D#{i_dir_level := 0, i_size := ?BLOCK_SIZE, i_current_depth := 1}',
             replacement: 'D#{i_size := ?BLOCK_SIZE, i_current_depth := 1}',
             caught_by: 'an_inline_directory_converts_with_every_entry_in_its_hash_bucket_test_'),
    Seed.new(fault: 'an inline file truncated in place, left inline', source: REQUEST,
             anchor: "rewrites(\#{inline_data := _}, _Block, _Kept, _Reader, _Blocks) ->\n    true;",
             replacement: "rewrites(\#{inline_data := _}, _Block, _Kept, _Reader, _Blocks) ->\n    false;",
             caught_by: 'inline_files_convert_to_blocks_at_their_first_change_test_'),
    Seed.new(fault: 'a mount left with orphans serving the checkpoint it mounted after its cleaning committed',
             source: VOLUME, anchor: '#{} -> {freeze, Freed}', replacement: '#{} -> {ok, State}',
             caught_by: 'read_only_from_freezes_once_the_header_moved_test'),
    Seed.new(fault: "the volume's window monitor removed", source: VOLUME,
             anchor: "            _ = monitor(process, Window),\n", replacement: '',
             caught_by: 'an_ended_window_ends_the_volume_test'),
    Seed.new(fault: "a failure constructor the classifier has no clause for", source: VOLUME,
             anchor: "errno({dir, parent}) -> eintegrity;\n", replacement: "",
             caught_by: 'every_failure_has_an_errno_test'),
    Seed.new(fault: "the classifier's wildcard back, answering eintegrity", source: VOLUME,
             anchor: "errno({refused, enametoolong}) -> enametoolong.",
             replacement: "errno({refused, enametoolong}) -> enametoolong;\nerrno(_) -> eintegrity.",
             caught_by: 'every_failure_has_an_errno_test'),
    Seed.new(fault: "a checkpoint's phases written without the flushes between them, so its commit " \
                    "may land before the data of a file renamed over another's name",
             source: VOLUME,
             anchor: 'end, {ok, State}, Plan) of',
             replacement: 'end, {ok, State}, [lists:append(Plan)]) of',
             caught_by: 'a_rename_over_a_name_is_durable_only_with_the_files_data_test_'),
    Seed.new(fault: "a grant's 9P setattr attributes handed to the volume undecoded, so a chmod answers einval",
             source: F2FS,
             anchor: '{setattr, {Target, erx_fs:setattr_changes(Attr)}}',
             replacement: '{setattr, {Target, Attr}}',
             caught_by: 'a_grant_sets_modes_times_and_sizes_test')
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

  # Runs the volume tests module, or only its case named only, against erx, erx_files,
  # erx_blk and erx_f2fs with the given sources replaced; the output and status. The 300 s
  # deadline is the bound on one run, below the longer timeouts some cases give EUnit, so a
  # hung case is killed without its verdict and fails the assertion on the output.
  # The volume is always compiled again with TEST, which exports read_only_from/2 and errno/1
  # to the cases; replaced may seed it. That copy takes the replaced modules' flags, without
  # -Werror, while the applications' own build of the same file keeps -Werror.
  def eunit(replaced, only: nil)
    Dir.mktmpdir('erx-f2fs-volume-test') do |work|
      ErlangBuild.compile(work, applications: %w[erx erx_files erx_blk erx_f2fs], tests: TESTS,
                                replaced: { VOLUME => File.read(File.join(ROOT, VOLUME)) }.merge(replaced),
                                defines: %w[TEST])
      ErlangBuild.capture_eunit({ 'ERX_F2FS_CORPUS' => CORPUS, 'ERX_DEPS_LOCK' => LOCK }, 'gtimeout', '-k', '10', '300',
                                ENV.fetch('ERX_ERL'), '-noshell', '-pa', work, '-eval', ErlangBuild.eunit_eval(ErlangBuild.eunit_spec([VOLUME_TESTS], only)),
                                chdir: work, stdin_data: '')
    end
  end
end
