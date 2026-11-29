# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'tmpdir'
require_relative 'generated_abi'
require_relative 'block_image'
require_relative 'error'

module Erx
  # A disk image laid out by the boot medium's layout of the ABI file (abi/medium.txt,
  # docs/design-storage.md, "The boot medium's table"): the master boot record and the
  # four extended boot records at the sectors the layout fixes, each entry encoded through
  # the ABI codec's erx_mbr_entry, the first boot's marks (docs/design-storage.md, "The
  # first boot") and the pieces its caller places inside the windows. The marks are the
  # fresh sector, medium_fresh_both and zeros at medium_record_fresh_start of the record
  # partition, which names both the vault's and the data partition as having no volume of
  # this installation yet, and the partition stamp, medium_partition_stamp 128 times, over
  # the first 8 KiB of each of those two partitions, so no earlier volume there survives
  # the medium's writing. The stamps are written before the pieces, so a volume a writer
  # places in a partition replaces its stamp; the records and the fresh sector after, so
  # a piece over the whole record partition, its FAT volume, keeps the fresh sector in its
  # reserved area. Every other sector is a hole in a sparse file, which reads as zeros, so
  # a medium of the layout's full size costs only the blocks its pieces fill.
  #
  # Two kinds of medium use the one writer, create: the block device suite's, whose
  # pieces (probes) are the host's pattern (BlockImage.pattern, which names its sector's
  # index) in the first and last sector of every window, and the release medium
  # (ReleaseMedium), whose pieces are slot A's bootable file and EROFS images.
  #
  # This writer and the driver's parser, erx_blk_table, share the layout and nothing
  # else, so the tests check one against the other.
  module MediumImage
    CODEC = ABI::Generated::CODEC
    SECTOR_BYTES = BlockImage::SECTOR_BYTES
    # The data partition's length in the suite's medium: the layout's minimum and one
    # MiB more, so the length the medium chooses is not the minimum.
    SUITE_DATA_SECTORS = CODEC.constant('medium_data_sectors_min') + 2048
    # The data partition's length in a medium as packed, the Raspberry Pi's card and QEMU's
    # release media alike: the layout's minimum, and the medium ends with it
    # (docs/design-storage.md, "The boot medium's table").
    PACKED_DATA_SECTORS = CODEC.constant('medium_data_sectors_min')
    # A bound on what the suite's checker reads: the layout and 4 GiB of data partition.
    MAX_SECTORS = CODEC.constant('medium_data_start') + (1 << 23)
    ROLES = %i[record boot_a boot_b vault data].freeze
    # The fresh sector as the packer writes it, naming both partitions, and the 8 KiB
    # partition stamp, the stamp's 64-byte line 128 times.
    FRESH_SECTOR = CODEC.fixed_bytes('medium_fresh_both').b.ljust(SECTOR_BYTES, "\0").freeze
    STAMP = (CODEC.fixed_bytes('medium_partition_stamp').b * 128).freeze

    # One window: its role, its first sector on the medium and its length.
    Window = Data.define(:role, :start, :sectors) do
      def last = start + sectors - 1
    end
    # A piece of a medium taken from the regular host file at path, whose length its
    # caller measured once; the writer copies exactly that many bytes and refuses a file
    # that has changed length since.
    FilePiece = Data.define(:path, :length)

    # The extended partition's logical partitions in medium order, each behind its
    # extended boot record: the record's sector, then the partition's type, start and
    # length, for a medium whose data partition has data_sectors sectors.
    Logical = Data.define(:ebr, :type, :start, :sectors) do
      def last = start + sectors - 1
    end

    module_function

    def constant(name) = CODEC.constant("medium_#{name}")

    # The windows of a medium whose data partition has data_sectors sectors, in the
    # order erx_blk_table admits them: every partition's but the two system partitions'.
    # The system window the boot value adds lies on one of those, so it is not listed.
    def windows(data_sectors: SUITE_DATA_SECTORS)
      [Window.new(role: :record, start: constant('record_start'), sectors: constant('record_sectors')),
       Window.new(role: :boot_a, start: constant('boot_a_start'), sectors: constant('boot_sectors')),
       Window.new(role: :boot_b, start: constant('boot_b_start'), sectors: constant('boot_sectors')),
       Window.new(role: :vault, start: constant('vault_start'), sectors: constant('vault_sectors')),
       Window.new(role: :data, start: constant('data_start'), sectors: data_sectors)].freeze
    end

    # Every partition a piece may lie in: the windows and the two system partitions.
    def partitions(data_sectors:)
      windows(data_sectors: data_sectors) +
        [Window.new(role: :system_a, start: constant('system_a_start'), sectors: constant('system_sectors')),
         Window.new(role: :system_b, start: constant('system_b_start'), sectors: constant('system_sectors'))]
    end

    # The fresh sector, by its sector on the medium.
    def fresh = { constant('record_start') + constant('record_fresh_start') => FRESH_SECTOR }.freeze

    # The partition stamps, by sector: over the first 8 KiB of the vault's and the data
    # partition.
    def stamps = { constant('vault_start') => STAMP, constant('data_start') => STAMP }.freeze

    # The medium's length in sectors: through the end of the data partition.
    def sectors(data_sectors: SUITE_DATA_SECTORS) = constant('data_start') + data_sectors

    def logicals(data_sectors: SUITE_DATA_SECTORS)
      [Logical.new(ebr: constant('system_a_ebr'), type: 'system_type', start: constant('system_a_start'),
                   sectors: constant('system_sectors')),
       Logical.new(ebr: constant('system_b_ebr'), type: 'system_type', start: constant('system_b_start'),
                   sectors: constant('system_sectors')),
       Logical.new(ebr: constant('vault_ebr'), type: 'vault_type', start: constant('vault_start'),
                   sectors: constant('vault_sectors')),
       Logical.new(ebr: constant('data_ebr'), type: 'data_type', start: constant('data_start'),
                   sectors: data_sectors)].freeze
    end

    # The five records, by sector. The extended partition starts at the first logical
    # partition's record and ends with the data partition. An extended boot record's
    # first entry starts relative to its own sector; its link to the next record starts
    # relative to the extended partition and spans that record and its partition; the
    # data partition's record has no link.
    def records(data_sectors: SUITE_DATA_SECTORS)
      chain = logicals(data_sectors: data_sectors)
      extended = chain.first.ebr
      mbr = record([entry('record_type', constant('record_start'), constant('record_sectors')),
                    entry('boot_type', constant('boot_a_start'), constant('boot_sectors')),
                    entry('boot_type', constant('boot_b_start'), constant('boot_sectors')),
                    entry('extended_type', extended, sectors(data_sectors: data_sectors) - extended)])
      links = chain.drop(1).map { |logical| [entry('link_type', logical.ebr - extended, logical.last + 1 - logical.ebr)] }
      chain.zip(links + [[]]).to_h do |logical, link|
        [logical.ebr, record([entry(logical.type, logical.start - logical.ebr, logical.sectors), *link])]
      end.merge(0 => mbr).freeze
    end

    # Writes the medium as name in directory, which the caller made with OutputDirectory
    # and owns; an existing name or a link is refused. pieces maps a sector to the bytes
    # written from it, a string or a FilePiece; each must lie inside one partition
    # (partitions) and overlap no other. The medium is written under a private name beside it and linked
    # to name whole, so a failed write leaves nothing at name. Returns its path.
    def create(directory:, name:, pieces:, data_sectors: SUITE_DATA_SECTORS)
      raise Error, 'a disk image name is a plain file name' unless name.is_a?(String) && BlockImage::NAME.match?(name)
      raise Error, 'the disk image directory is not a directory' unless directory.is_a?(String) && File.directory?(directory)

      lengths = piece_lengths(pieces, data_sectors: data_sectors)
      path = File.join(File.realpath(directory), name)
      Dir.mktmpdir('.erx-medium-', File.dirname(path)) do |workspace|
        temporary = File.join(workspace, name)
        File.open(temporary, File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW, 0o600) do |output|
          output.binmode
          stamps.each { |index, bytes| output.pwrite(bytes, index * SECTOR_BYTES) }
          pieces.sort_by(&:first).each { |index, piece| put(output, index, piece, length: lengths.fetch(index)) }
          records(data_sectors: data_sectors).merge(fresh).each { |index, bytes| output.pwrite(bytes, index * SECTOR_BYTES) }
          output.truncate(sectors(data_sectors: data_sectors) * SECTOR_BYTES)
        end
        File.link(temporary, path)
      end
      path
    rescue SystemCallError, IOError => error
      raise Error, "cannot create disk image: #{error.message}"
    end

    # The block device suite's pieces: the host's pattern in each window's first and last
    # sector.
    def probes(data_sectors)
      windows(data_sectors: data_sectors).flat_map { |window| [window.start, window.last] }
                                         .to_h { |index| [index, BlockImage.pattern(index, tag: BlockImage::HOST_TAG)] }
    end

    # Each piece's length in bytes, by sector, once every piece is found to lie inside
    # one window and to overlap no other piece. Pure: a file piece carries its length.
    def piece_lengths(pieces, data_sectors:)
      lengths = pieces.to_h { |index, piece| [index, piece.is_a?(FilePiece) ? piece.length : piece.bytesize] }
      areas = partitions(data_sectors: data_sectors)
      lengths.sort.each_cons(2) do |(first, length), (second, _)|
        raise Error, "the pieces at sectors #{first} and #{second} overlap" if first + sectors_of(length) > second
      end
      lengths.each do |index, length|
        last = index + sectors_of(length) - 1
        unless length.is_a?(Integer) && length.positive? && areas.any? { |window| index >= window.start && last <= window.last }
          raise Error, "the piece at sector #{index} does not lie inside one partition"
        end
      end
      lengths
    end

    def put(output, index, piece, length:)
      return output.pwrite(piece, index * SECTOR_BYTES) unless piece.is_a?(FilePiece)

      File.open(piece.path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |input|
        raise Error, "#{piece.path} is not a regular file of #{length} bytes" unless input.stat.file? && input.stat.size == length

        output.seek(index * SECTOR_BYTES)
        copied = IO.copy_stream(input, output, length)
        raise Error, "the file #{piece.path} changed while it was written" unless copied == length && input.eof?
      end
    end

    def sectors_of(bytes) = (bytes + SECTOR_BYTES - 1) / SECTOR_BYTES

    def entry(type, start, count)
      CODEC.encode_layout('erx_mbr_entry', 'status' => CODEC.constant('mbr_status_inactive'), 'chs_first' => [0, 0, 0],
                                           'type' => constant(type), 'chs_last' => [0, 0, 0], 'lba_start' => start,
                                           'lba_sectors' => count)
    end

    # A record: zeros, the entries from the entries' offset, unused entries zero, and the
    # signature.
    def record(entries)
      bytes = "\0".b * CODEC.constant('mbr_sector_size')
      bytes[CODEC.constant('mbr_entries_offset'), entries.sum(&:bytesize)] = entries.join
      bytes[CODEC.constant('mbr_signature_offset'), 2] = [CODEC.constant('mbr_signature')].pack('v')
      bytes.freeze
    end
    private_class_method :partitions, :logicals, :entry, :record, :piece_lengths, :put, :sectors_of
  end
end
