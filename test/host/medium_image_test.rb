# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require_relative '../../tools/lib/erx/block_device'

# The medium the block device suite's second boot attaches, and how the suite judges that
# boot. These tests write media into a temporary directory and boot nothing.
class MediumImageTest < Minitest::Test
  Device = Erx::BlockDevice
  Medium = Erx::MediumImage
  Image = Erx::BlockImage
  CODEC = Erx::ABI::Generated::CODEC

  def entries(path, sector)
    bytes = File.open(path, 'rb') { |file| file.pread(512, sector * 512) }
    assert_equal "\x55\xaa".b, bytes.byteslice(510, 2)
    (0...4).map do |index|
      entry = CODEC.decode_layout('erx_mbr_entry', bytes.byteslice(446 + (16 * index), 16))
      [entry.fetch('type'), entry.fetch('lba_start'), entry.fetch('lba_sectors')]
    end
  end

  def test_the_medium_is_sparse_and_holds_the_layouts_table
    Dir.mktmpdir('erx-medium-') do |directory|
      path = Medium.create(directory: directory, name: 'medium.img', pieces: Medium.probes(Medium::SUITE_DATA_SECTORS))
      assert_equal Medium.sectors * 512, File.size(path)
      windows = Medium.windows.to_h { |window| [window.role, window] }
      data_end = windows[:data].start + windows[:data].sectors
      c = ->(name) { CODEC.constant("medium_#{name}") }
      extended = c.call('system_a_ebr')
      assert_equal [[0x0e, windows[:record].start, windows[:record].sectors],
                    [0x0c, windows[:boot_a].start, windows[:boot_a].sectors],
                    [0x0c, windows[:boot_b].start, windows[:boot_b].sectors],
                    [0x0f, extended, data_end - extended]], entries(path, 0)
      # Each logical partition from its own record, each link from the extended partition's
      # start through the next partition's end, and no link after the data partition's.
      chain = [[c.call('system_a_ebr'), c.call('system_a_start'), c.call('system_sectors')],
               [c.call('system_b_ebr'), c.call('system_b_start'), c.call('system_sectors')],
               [c.call('vault_ebr'), windows[:vault].start, windows[:vault].sectors],
               [c.call('data_ebr'), windows[:data].start, windows[:data].sectors]]
      chain.each_with_index do |(ebr, start, sectors), index|
        link = chain[index + 1]&.then { |(next_ebr, next_start, next_sectors)| [0x05, next_ebr - extended, next_start + next_sectors - next_ebr] }
        assert_equal [[0x83, start - ebr, sectors], link || [0, 0, 0], [0, 0, 0], [0, 0, 0]], entries(path, ebr),
                     "the record at sector #{ebr}"
      end
      assert_operator Medium::SUITE_DATA_SECTORS, :>, CODEC.constant('medium_data_sectors_min')
    end
  end

  # The first boot's marks (docs/design-storage.md, "The first boot"), written out here
  # rather than taken from abi/medium.txt, so a wrong row fails the case: the fresh sector,
  # the sector after the boot sector of the record partition, names both partitions,
  # and the vault's and the data partition's first 8 KiB hold the partition stamp, whose
  # every sector is the same eight lines and none is zero, so a writer that skips zero
  # runs still writes it. A piece over the whole record partition, as the record volume
  # is, keeps the fresh sector; a medium without the stamps would leave an earlier
  # volume's superblock where the old card had it.
  FRESH_BOTH = "erxos fresh partitions: vault data\n"
  STAMP_LINE = "erxos partition stamp: no volume yet; the first boot makes one.\n"

  def test_the_packer_writes_the_fresh_sector_and_both_stamps
    Dir.mktmpdir('erx-medium-') do |directory|
      record = Medium.windows.find { |window| window.role == :record }
      blank = Medium.create(directory: directory, name: 'blank.img', pieces: {})
      covered = Medium.create(directory: directory, name: 'covered.img',
                              pieces: { record.start => "\0".b * (record.sectors * 512) })
      fresh = FRESH_BOTH.b + ("\0".b * (512 - FRESH_BOTH.bytesize))
      stamp_sector = STAMP_LINE.b * 8
      [blank, covered].each do |path|
        File.open(path, 'rb') do |file|
          assert_equal fresh, file.pread(512, (record.start + 1) * 512), path
          %i[vault data].each do |role|
            start = Medium.windows.find { |window| window.role == role }.start
            sectors = (0...16).map { |index| file.pread(512, (start + index) * 512) }
            assert_equal [stamp_sector] * 16, sectors, "#{path}: the #{role} partition's stamp"
            refute_includes sectors, "\0".b * 512
          end
        end
      end
    end
  end

  def test_a_medium_is_never_written_over_a_file_or_through_a_link
    Dir.mktmpdir('erx-medium-') do |directory|
      Medium.create(directory: directory, name: 'medium.img', pieces: Medium.probes(Medium::SUITE_DATA_SECTORS))
      assert_raises(Erx::Error) { Medium.create(directory: directory, name: 'medium.img', pieces: Medium.probes(Medium::SUITE_DATA_SECTORS)) }
      File.symlink(File.join(directory, 'elsewhere'), File.join(directory, 'link.img'))
      assert_raises(Erx::Error) { Medium.create(directory: directory, name: 'link.img', pieces: {}) }
      assert_raises(Erx::Error) { Medium.create(directory: directory, name: '../medium.img', pieces: {}) }
    end
  end

  def test_the_expected_lines_name_every_window_in_role_order
    lines = Device.medium_expected_lines
    assert_equal "blk: capacity #{Medium.sectors} sectors", lines.first
    assert_equal 'blk: done', lines.last
    assert_equal Medium::ROLES.map { |role| "blk: window #{role} sectors" },
                 lines.grep(/sectors \d+\z/).map { |line| line.sub(/ \d+\z/, '') }
    vault = Medium.windows.find { |window| window.role == :vault }
    assert_includes lines, "blk: window vault sector #{vault.sectors - 1} holds host #{vault.last}"
    # The data window's first block holds the packer's stamp, which the first boot formats over (BlockDevice::STAMPED).
    assert_empty lines.grep(/\Ablk: window data sector 0 /)
    # The test module's lines reach the serial line as debug log records of the system domain.
    record = ->(line) { "#1 1.000000 debug space 0: #{line}\r\n" }
    assert_nil Device.line_difference(lines.map(&record).join, expected: lines)
    assert_match(/driver line 2:/, Device.line_difference(record[lines.first] + record['blk: done'], expected: lines))
  end

  def test_the_medium_after_a_good_run_is_as_expected_and_a_missed_write_is_reported
    data = Medium.windows.find { |window| window.role == :data }
    Dir.mktmpdir('erx-medium-') do |directory|
      path = Medium.create(directory: directory, name: 'medium.img', pieces: Medium.probes(Medium::SUITE_DATA_SECTORS))
      assert_equal "medium sectors not as expected: #{data.last} differ", Device.medium_image_difference(path)
      File.open(path, 'r+b') { |file| file.pwrite(Image.pattern(data.last, tag: Image::GUEST_TAG), data.last * 512) }
      assert_nil Device.medium_image_difference(path)
      data_ebr = CODEC.constant(%q(medium_data_ebr))
      File.open(path, %q(r+b)) { |file| file.pwrite(Image.pattern(0, tag: Image::GUEST_TAG), data_ebr * 512) }
      assert_equal %Q(medium sectors not as expected: #{data_ebr} record), Device.medium_image_difference(path)
    end
  end
end
