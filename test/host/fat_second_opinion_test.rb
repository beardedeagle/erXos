# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require 'zlib'
require_relative '../fixtures/fat_volumes'

# The second opinion on FAT volumes (Erx::FatSecondOpinion, docs/design-storage.md):
# what counts as a finding in a checker's output, and, on a host with a BSD checker,
# that a volume fsimg writes has none, that one with a lost cluster has one, and that
# the report over kept volumes names that one and keeps it for reading.
class FatSecondOpinionTest < Minitest::Test
  ROOT = File.expand_path('../..', __dir__)
  Verdict = Erx::FatSecondOpinion::Verdict

  # FreeBSD's checker under -n declines a repair and exits 0: the declined repair is a
  # finding all the same. The phase headings and the closing count, macOS's or
  # FreeBSD's, are none.
  def test_a_declined_repair_is_a_finding_whatever_the_status
    declined = "** v.img\nInvalid signature in fsinfo block\nFix? no\n** Phase 1 - Read FAT\n" \
               "9 files, 39 MiB free (80611 clusters)\n"
    verdict = Verdict.new(checker: '/sbin/fsck_msdosfs', status: 0, output: declined)
    refute verdict.clean?
    assert_equal ['Invalid signature in fsinfo block', 'Fix? no'], verdict.findings
    assert_equal 'fsck_msdosfs -n exits 0: Invalid signature in fsinfo block; Fix? no', verdict.summary
    assert Verdict.new(checker: '/sbin/fsck_msdos', status: 0,
                       output: "** v.img\n** Phase 3 - Checking\nWarning: 6 files, 8134 KiB free (8134 clusters)\n").clean?
    refute Verdict.new(checker: '/sbin/fsck_msdos', status: 8, output: '').clean?
  end

  # macOS's warning that FAT32's free count is unset, which the FAT server writes as the
  # specification allows, is counted apart; anything beside it is still a finding.
  def test_an_unset_free_count_is_counted_apart_from_the_findings
    unset = "Warning: Free space in FSInfo block is unset (should be 80610)\nFix?\n: no\n"
    alone = Verdict.new(checker: '/sbin/fsck_msdos', status: 0, output: "** Phase 3\n#{unset}Warning: 6 files, 1 KiB free (1 clusters)\n")
    assert alone.clean?
    assert alone.unset_free_count?
    beside = Verdict.new(checker: '/sbin/fsck_msdos', status: 0, output: "#{unset}Lost cluster chain at cluster 9\n")
    refute beside.clean?
    assert_equal ['Lost cluster chain at cluster 9'], beside.findings
  end

  # The checker's lines reach the report escaped: a name in the volume is the volume's.
  def test_the_summary_escapes_the_checker_s_lines
    verdict = Verdict.new(checker: '/sbin/fsck_msdos', status: 8, output: "/A\e[2Jb has too many clusters\n")
    refute_includes verdict.summary, "\e"
  end

  def test_the_host_s_checker_tells_a_lost_cluster_from_a_clean_volume
    skip Erx::FatSecondOpinion::UNAVAILABLE if Erx::FatSecondOpinion.checker.nil?

    Dir.mktmpdir('erx-fat-second-opinion') do |directory|
      FatVolumes.write(directory, root: ROOT)
      clean = File.binread(File.join(directory, 'fat16.img'))
      assert Erx::FatSecondOpinion.check(File.join(directory, 'fat16.img')).clean?

      kept = File.join(directory, 'kept')
      Erx::FatSecondOpinion.environment(kept)
      [clean, lost_cluster(clean)].each_with_index do |bytes, index|
        File.binwrite(File.join(kept, "#{index}.img.gz"), Zlib.gzip(bytes))
      end
      head, *flagged = Erx::FatSecondOpinion.report(kept)
      assert_match(/2 volumes kept in .*, 1 with findings, 0 with an unset FSInfo free count/, head)
      assert_equal 1, flagged.size
      assert flagged.first.start_with?("#{File.join(kept, '1.img.gz')}: "), flagged.first
      assert_equal %w[0.img.gz 1.img.gz], Dir.children(kept).sort
    end
  end

  private

  # The FAT16 volume bytes with cluster 1000, free in the volume fsimg writes of the small
  # tree, an end of chain in every FAT: a cluster no name reaches.
  def lost_cluster(bytes)
    reserved, copies, fat_sectors = bytes.unpack('@14v C @22v')
    entry = 1000 * 2
    (0...copies).reduce(bytes.dup) do |volume, copy|
      volume.tap { |edited| edited[((reserved + (copy * fat_sectors)) * 512) + entry, 2] = "\xff\xff".b }
    end
  end
end
