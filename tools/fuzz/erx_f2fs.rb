# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true
# erx-gate: fuzz seeded deadline=900

require 'open3'
require 'optparse'
require 'tmpdir'
require_relative '../lib/erx/generated'

# The fuzz target of erx_f2fs_codec, F2FS's codec (test/erlang/erx_f2fs_fuzz.erl,
# docs/design-f2fs.md, "Reading the medium"): every reader over mutations of the
# codec tests' fixtures and of the corpus images' superblocks and checkpoint packs,
# the checksums mostly fixed up, fail every malformed block with an error naming the
# rule, never a crash; a mutated read-write volume carried through its state and a
# checkpoint plan (erx_f2fs_core, erx_f2fs_plan) commits over no block the old checkpoint
# keeps, and the medium mounts the new one.
# The corpus images are decoded from the files the fetch step put in build/third_party
# (or ERX_F2FS_CORPUS) and checked against their deps.lock pins, so the target fails,
# naming the image, until every corpus source is fetched. Compiled
# from source with erx_abi_packed, which the ABI generator writes into build/gen, and
# run on stock's emulator (ERX_ERL and ERX_ERLC, the oracle's). It runs the codec as it
# is, then each seeded fault the design names for these readers applied to a copy,
# which the target must fail with the failure named for it.
module ErxF2fsFuzz
  ROOT = File.expand_path('../..', __dir__)
  Erx::Generated.ensure(root: ROOT)
  # The modules a seeded fault may change, by name.
  TARGETS = { codec: File.join(ROOT, 'erlang/apps/erx_f2fs/src/erx_f2fs_codec.erl'),
              mount: File.join(ROOT, 'erlang/apps/erx_f2fs/src/erx_f2fs_mount.erl'),
              core: File.join(ROOT, 'erlang/apps/erx_f2fs/src/erx_f2fs_core.erl'),
              plan: File.join(ROOT, 'erlang/apps/erx_f2fs/src/erx_f2fs_plan.erl') }.freeze
  SOURCES = [File.join(Erx::Generated::OUTPUT, 'erlang/apps/erx/src/generated/erx_abi_packed.erl'),
             *%w[erx_f2fs_format].map { |name| File.join(ROOT, "erlang/apps/erx_f2fs/src/#{name}.erl") },
             File.join(ROOT, 'erlang/apps/erx_blk/src/erx_blk_cache.erl'),
             *%w[erx_f2fs_codec_tests erx_f2fs_cached erx_f2fs_mount_tests erx_f2fs_core_tests erx_f2fs_corpus
                 erx_f2fs_fuzz].map do |name|
               File.join(ROOT, "test/erlang/#{name}.erl")
             end].freeze
  # The fetched corpus, or ERX_F2FS_CORPUS's directory when a worktree has none of its own.
  CORPUS = ENV.fetch('ERX_F2FS_CORPUS', File.join(ROOT, 'build/third_party'))
  LOCK = File.join(ROOT, 'deps.lock')
  INCLUDE = File.join(Erx::Generated::OUTPUT, 'erlang/apps/erx/include')
  # Each run, inside tools/erx check-fuzz's 900 s for the target: the codec's own runs
  # every case, and a seeded fault's ends at its first failure.
  DEADLINE_SECONDS = '280'

  # failure names what the target reports for the fault, or a list of what it may report when
  # which case meets the fault first is the seed's draw.
  Seed = Data.define(:fault, :target, :anchor, :replacement, :failure) do
    def initialize(target: :codec, **fields) = super
  end

  SEEDS = [
    Seed.new(fault: 'the area-boundary rule of [F 14] dropped',
             anchor: "    check_areas(Super),\n", replacement: '', failure: 'areas'),
    Seed.new(fault: "the checkpoint header bitmaps' room check removed",
             anchor: '            require(SitBytes + NatBytes =< HeaderRoom, bitmap_room),',
             replacement: '            ok,', failure: 'crash'),
    Seed.new(fault: "the NAT journal's count bound off by one",
             anchor: '    require(Count =< ?ERX_F2FS_NAT_JOURNAL_ENTRIES, entry_count),',
             replacement: '    require(Count =< ?ERX_F2FS_NAT_JOURNAL_ENTRIES + 1, entry_count),',
             failure: 'size'),
    Seed.new(fault: "the SIT count's comparison with the map's set bits dropped",
             anchor: "    require(Valid =:= set_bits(Map), valid_map),\n",
             replacement: '', failure: 'valid_map'),
    Seed.new(fault: "a directory's hash depth read past 63",
             anchor: '    Inode#{i_current_depth := min(Depth, ?ERX_F2FS_DIR_HASH_DEPTH_MAX)};',
             replacement: '    Inode#{i_current_depth := Depth};', failure: 'current_depth'),
    Seed.new(fault: "i_extra_isize's multiple-of-4 rule dropped",
             anchor: '    require(Size rem ?ERX_F2FS_EXTRA_ISIZE_ALIGN =:= 0 andalso',
             replacement: '    require(true andalso', failure: 'extra_isize'),
    Seed.new(fault: "a long name's run allowed past the last slot",
             anchor: '            require(Run =< 1 + bit_size(Bits), name_run),',
             replacement: '            ok,', failure: 'crash'),
    Seed.new(fault: "a NAT entry's node allowed outside the main area", target: :core,
             anchor: '    require(block_kind(Volume, Address) =:= node, {nat, block_addr}),',
             replacement: '    ok,', failure: 'partition'),
    Seed.new(fault: "a slot's data address allowed in a node log's segment", target: :core,
             anchor: '                block_kind(Volume, Address) =:= data,',
             replacement: '                block_kind(Volume, Address) =/= none,', failure: 'kind'),
    # Every slot reaches the owner check through checked_slot, so an address outside the main area
    # that the dropped check lets through fails a slot case as kind and crashes a read or symlink case.
    Seed.new(fault: "a slot's data address check dropped", target: :core,
             anchor: '    require(Address =:= ?ERX_F2FS_NULL_ADDR orelse Address =:= ?ERX_F2FS_NEW_ADDR orelse',
             replacement: '    require(true orelse', failure: ['kind', 'crash: {walk,']),
    Seed.new(fault: "a dentry area's slot count running past its block",
             anchor: '    8 * Bytes div (8 * (?ERX_F2FS_DIR_ENTRY_SIZE + ?ERX_F2FS_NAME_SLOT_SIZE) + 1).',
             replacement: '    8 * Bytes div (8 * (?ERX_F2FS_DIR_ENTRY_SIZE + ?ERX_F2FS_NAME_SLOT_SIZE) + 1) + 1.',
             failure: 'crash'),
    Seed.new(fault: "a summary block's entry_type written as 0",
             anchor: '                            entry_type => Type, check_sum => 0}).',
             replacement: '                            entry_type => 0 * Type, check_sum => 0}).',
             failure: 'round_trip'),
    Seed.new(fault: "a slot's summary owner check dropped", target: :core,
             anchor: "                          require(names(maps:get(Segno, Summaries), Offset, Nid, Index), {data, owner})",
             replacement: "                          require(is_tuple(maps:get(Segno, Summaries)) orelse Offset + Nid + Index < 0, {data, owner})", failure: 'owner'),
    Seed.new(fault: "the summary rebuild's entries running past its segment's last block", target: :core,
             anchor: '                        end || I <- lists:seq(0, ?BLOCKS_PER_SEG - 1)])',
             replacement: '                        end || I <- lists:seq(0, ?BLOCKS_PER_SEG)])', failure: 'crash'),
    Seed.new(fault: "the checkpoint's copy written over the superblock", target: :plan,
             anchor: '        {ok, [Phase1, [{Last, Copy}]], ',
             replacement: '        {ok, [Phase1, [{0 * Last, Copy}]], ', failure: 'plan'),
    Seed.new(fault: 'a log resuming in a segment of another type without entering it', target: :core,
             anchor: '                #{type := Type} when NextSegno =:= Segno -> put_log(State, Type, Next);',
             replacement: '                #{} when NextSegno =:= Segno -> put_log(State, Type, Next);',
             failure: 'remount'),
    Seed.new(fault: "the checkpoint's copy written blank, so the mount falls back to the old pack", target: :plan,
             anchor: '        {ok, [Phase1, [{Last, Copy}]], ',
             replacement: '        {ok, [Phase1, [{Last, binary:copy(<<0>>, byte_size(Copy))}]], ', failure: 'remount'),
    Seed.new(fault: "a dirty node written over the block before its allocation, the walk's end", target: :plan,
             anchor: '        NodeWrites = [{Address, erx_f2fs_core:encode_node(Super, completed(',
             replacement: '        NodeWrites = [{Address - 1, erx_f2fs_core:encode_node(Super, completed(', failure: 'plan'),
    Seed.new(fault: "a NAT block written over its current copy", target: :plan,
             anchor: '    Writes = [{erx_f2fs_codec:table_block(nat, Super, 1 - erx_f2fs_codec:bit(Bitmap, Index), Index),',
             replacement: '    Writes = [{erx_f2fs_codec:table_block(nat, Super, erx_f2fs_codec:bit(Bitmap, Index), Index),',
             failure: 'plan'),
    Seed.new(fault: "a dirty node written two blocks before its allocation, over a block the SIT holds valid",
             target: :plan,
             anchor: '        NodeWrites = [{Address, erx_f2fs_core:encode_node(Super, completed(',
             replacement: '        NodeWrites = [{Address - 2, erx_f2fs_core:encode_node(Super, completed(', failure: 'plan'),
    Seed.new(fault: "a SIT block written over its current copy", target: :plan,
             anchor: '    Writes = [{erx_f2fs_codec:table_block(sit, Super, 1 - erx_f2fs_codec:bit(Bitmap, Index), Index),',
             replacement: '    Writes = [{erx_f2fs_codec:table_block(sit, Super, erx_f2fs_codec:bit(Bitmap, Index), Index),',
             failure: 'plan'),
    Seed.new(fault: "the checkpoint written over its live pack", target: :plan,
             anchor: '        NewPack = other_pack(Super, Pack),',
             replacement: '        NewPack = Pack,', failure: 'plan'),
    Seed.new(fault: "a dirty node's NAT entry left at its old block", target: :plan,
             anchor: '    {{Nid, Address, Next}, result(erx_f2fs_core:set_node(State1, Nid, Ino, Address, Blocks))}.',
             replacement: '    {{Nid, Address, Next}, State1}.', failure: 'remount')
  ].freeze

  module_function

  def run(seed:, cases:)
    sources = TARGETS.transform_values { |path| File.binread(path) }
    SEEDS.each do |fault|
      unless sources.fetch(fault.target).scan(fault.anchor).size == 1
        raise "no anchor for #{fault.fault} in #{TARGETS.fetch(fault.target)}"
      end
    end
    output, status = fuzz(sources, seed: seed, cases: cases)
    abort(output) unless status.success? && output.match?(/^fuzz: \d+ cases ok$/)
    SEEDS.each do |fault|
      faulty = sources.merge(fault.target => sources.fetch(fault.target).sub(fault.anchor, fault.replacement))
      output, status = fuzz(faulty, seed: seed, cases: cases)
      caught = Array(fault.failure).any? { |failure| output.include?("fuzz failure: #{failure}") }
      abort("#{fault.fault} passed:\n#{output}") if status.success? || !caught
    end
    puts "erx_f2fs_codec, erx_f2fs_mount, erx_f2fs_core and erx_f2fs_plan fail every mutated record, volume, " \
         "file and commit " \
         "cleanly over #{cases} " \
         "cases, and each of #{SEEDS.size} seeded faults fails"
  end

  # In a directory of its own, which also takes the crash dump of a failed run; sources maps each
  # target to the text it is compiled from.
  def fuzz(sources, seed:, cases:)
    Dir.mktmpdir('erx-f2fs-fuzz') do |work|
      targets = sources.map do |target, text|
        File.join(work, File.basename(TARGETS.fetch(target))).tap { |path| File.binwrite(path, text) }
      end
      output, status = Open3.capture2e(ENV.fetch('ERX_ERLC'), '-I', INCLUDE, '-o', work, *targets, *SOURCES,
                                       stdin_data: '')
      raise output unless status.success?

      Open3.capture2e('gtimeout', '-k', '10', DEADLINE_SECONDS, ENV.fetch('ERX_ERL'), '-noshell', '-pa', work,
                      '-run', 'erx_f2fs_fuzz', 'run', seed.to_s, cases.to_s, CORPUS, LOCK,
                      chdir: work, stdin_data: '')
    end
  end
end

if $PROGRAM_NAME == __FILE__
  options = { seed: 1, cases: 200_000 }
  OptionParser.new do |flags|
    flags.on('--seed N', Integer) { |value| options[:seed] = value }
    flags.on('--cases N', Integer) { |value| options[:cases] = value }
  end.parse!
  ErxF2fsFuzz.run(**options)
end
