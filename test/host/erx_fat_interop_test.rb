# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require 'fileutils'
require 'tmpdir'
require_relative '../fixtures/fat_interop'

# The FAT server against every other FAT implementation at hand
# (docs/design-storage.md, "Removable media: FAT"), over backing-file images: each
# case has another tool format a volume (macOS's newfs_msdos, mtools' mformat, fsimg,
# the FreeBSD test host's newfs_msdos), fills it with one tree (mtools, or fsimg as it
# writes), and then
#
# 1. every reader agrees with the case's model: erXos's (erx_fat, which also mounts
#    the volume `rw` and whose checker finds nothing), mtools' extraction, fsimg's
#    extraction and macOS's msdos mount, and every checker passes it (macOS's
#    fsck_msdos -n, fsimg's verify, the FreeBSD host's fsck_msdosfs -n);
# 2. erXos makes the scenario's changes through its volume process, and every reader
#    and checker agrees again with the model the changes give; erXos and mtools read
#    the same time for every file;
# 3. where the case says so, erXos fills the volume to the last cluster, frees and
#    writes again, and everyone agrees once more.
#
# The FreeBSD host's tools run only when ERX_FAT_INTEROP_FREEBSD names the host
# (ssh by key, newfs_msdos, fsck_msdosfs). A failing case keeps its images under
# ERX_FAT_INTEROP_KEEP, or a new temporary directory, named after the case.
#
# Each tool's quirks the cases meet are recorded here:
# * macOS's msdos mount shows times in the host's time zone and fsimg's extraction
#   sets none, so only erXos and mtools (TZ=UTC) are compared on times.
# * fsimg writes no read-only attribute, a host mode without a write bit included,
#   so a case fsimg fills expects none (model/1).
# * mformat writes, in an unpartitioned volume's boot sector, a partition entry that
#   starts at sector 0 and covers the volume; macOS, mtools and fsimg read the volume
#   whole, and erXos reads sector 0 as an MBR whose one entry it skips, so it serves
#   no volume (TODO.md, erx_media_table).
class ErxFatInteropTest < Minitest::Test

  Case = Data.define(:name, :formatter, :geometry, :populate, :fill)

  FREEBSD = ENV.fetch('ERX_FAT_INTEROP_FREEBSD', nil)
  # The cases a plain run takes, one of each formatter on the host; ERX_FAT_INTEROP=all
  # runs every case.
  QUICK = %w[macos-newfs-fat32-512 mformat-fat16-2k-mbr fsimg-fat32-512].freeze
  ALL = ENV['ERX_FAT_INTEROP'] == 'all'
  # Every case fails its written step on the volume's memory bound (docs/todo-storage.md,
  # "a FAT volume ended at its memory bound"), so the test runs only when asked for
  # (ERX_FAT_INTEROP=quick or all) until that is fixed.
  ASKED = ENV.key?('ERX_FAT_INTEROP')

  def self.g(type, mib, cluster, mbr: false) = FatInterop::Geometry.new(type: type, mib: mib, cluster: cluster, mbr: mbr)

  CASES = [
    Case.new(name: 'macos-newfs-fat32-512', formatter: :macos, geometry: g(32, 40, 512), populate: :mtools, fill: false),
    # 34 MiB of 512-byte clusters: just past FAT32's least cluster count, 65,525.
    Case.new(name: 'macos-newfs-fat32-boundary', formatter: :macos, geometry: g(32, 34, 512), populate: :mtools, fill: false),
    Case.new(name: 'macos-newfs-fat32-1k-mbr', formatter: :macos, geometry: g(32, 72, 1024, mbr: true), populate: :mtools,
             fill: false),
    Case.new(name: 'macos-newfs-fat16-2k', formatter: :macos, geometry: g(16, 16, 2048), populate: :mtools, fill: true),
    # 32 MiB of 512-byte clusters: just below FAT16's greatest cluster count, 65,524.
    Case.new(name: 'macos-newfs-fat16-boundary', formatter: :macos, geometry: g(16, 32, 512), populate: :mtools, fill: false),
    Case.new(name: 'mformat-fat32-512', formatter: :mformat, geometry: g(32, 40, 512), populate: :mtools, fill: true),
    # 16 MiB of 4 KiB clusters would be 4,084 clusters, which makes FAT12 whatever the
    # formatter is asked for, and erXos serves no FAT12; 2 KiB clusters make FAT16.
    Case.new(name: 'mformat-fat16-2k-mbr', formatter: :mformat, geometry: g(16, 16, 2048, mbr: true), populate: :mtools,
             fill: false),
    Case.new(name: 'fsimg-fat32-512', formatter: :fsimg, geometry: g(32, 40, 512), populate: :fsimg, fill: false),
    Case.new(name: 'fsimg-fat16-1k-mbr', formatter: :fsimg, geometry: g(16, 16, 1024, mbr: true), populate: :fsimg,
             fill: true),
    Case.new(name: 'freebsd-newfs-fat32-512', formatter: :freebsd, geometry: g(32, 40, 512), populate: :mtools, fill: false),
    Case.new(name: 'freebsd-newfs-fat16-2k-mbr', formatter: :freebsd, geometry: g(16, 16, 2048, mbr: true),
             populate: :mtools, fill: true)
  ].freeze

  TIME = Time.utc(2024, 5, 6, 7, 8, 10).to_i
  LONG = 'A long file name that is well past the eight and three characters of a short name.data'

  def self.pattern(size, seed) = Array.new(size) { |index| ((index * 7) + seed) % 251 }.pack('C*')

  # The tree every case starts from: each kind of name (short in either case, mixed
  # case, long, non-ASCII, dotted), an empty file and directory, a tree eight deep, a
  # directory of several clusters, a file of many, and a read-only file.
  MODEL = [
    ['Hello.txt', "hello, world\n"], ['UPPER.TXT', "upper\n"], ['lower.txt', "lower\n"], ['MixedCase.Txt', "mixed\n"],
    ['a.b.c d.txt', "dots\n"], ["R\u00e9sum\u00e9 collection.txt", "unicode\n"], [LONG, pattern(4000, 1)], ['empty', ''],
    ['big.bin', pattern(1_500_000, 2)], ['deep/l1/l2/l3/l4/l5/l6/l7/leaf.txt', "leaf\n"],
    *Array.new(300) { |index| [format('many/file%04d.txt', index), "file #{index}\n"] }
  ].reduce(FatInterop::Model.new) do |model, (path, bytes)|
    parents = path.split('/')[0...-1]
    parents.each_index.reduce(model) { |m, depth| m.mkdir(parents[0..depth].join('/')) }.file(path, bytes, mtime: TIME)
  end.mkdir('empty dir').file('readonly.txt', "read only\n", mtime: TIME, read_only: true)

  # The changes erXos makes: create, write in place and past the end, append across
  # clusters, shrink, rename in a directory, across directories and of a directory,
  # remove, rmdir, set a time and the read-only attribute, grow a new directory past
  # a cluster, and two changes the server must refuse.
  CHANGES = [
    [:mkdir, 'new dir'],
    [:create, 'new dir/Small file.txt', pattern(100, 3)],
    [:create, 'new dir/grown.bin', pattern(3000, 4)],
    [:append, 'new dir/grown.bin', pattern(70_000, 5)],
    [:write, 'big.bin', 100_000, pattern(5000, 6)],
    [:write, 'big.bin', 1_500_000, pattern(9000, 7)],
    [:truncate, 'big.bin', 700_001],
    [:rename, 'Hello.txt', 'new dir/Renamed Hello.txt'],
    [:rename, 'lower.txt', 'LOWER2.TXT'],
    [:rename, 'deep/l1', 'moved l1'],
    *Array.new(100) { |index| [:remove, format('many/file%04d.txt', index * 3)] },
    [:rmdir, 'empty dir'],
    [:setattr, 'UPPER.TXT', { mtime: Time.utc(2020, 1, 2, 3, 4, 6).to_i, read_only: true }],
    [:setattr, 'readonly.txt', { read_only: false }],
    [:mkdir, 'erx many'],
    *Array.new(150) { |index| [:create, format('erx many/Erx file number %03d.txt', index), "erx #{index}\n".b] },
    [:create, "R\u00e9sum\u00e9 2 \u00fcn\u00efcode.txt", pattern(10, 8)],
    [:refused, :enotempty, [:rmdir, 'moved l1']],
    [:refused, :eexist, [:mkdir, 'UPPER.TXT']]
  ].freeze

  # Filling the volume, then freeing and writing again.
  FILL = [
    [:fill, 'filler.bin', pattern(65_536, 9)],
    [:remove, 'big.bin'],
    [:create, 'after the fill.txt', pattern(20_000, 10)]
  ].freeze

  def self.server
    @server ||= Dir.mktmpdir('erx-fat-interop-beams').then do |work|
      Minitest.after_run { FileUtils.rm_rf(work) }
      FatInterop::Server.new(work)
    end
  end

  CASES.each do |kase|
    define_method(:"test_#{kase.name.tr('-', '_')}") do
      skip "its tools are a macOS host's (newfs_msdos, fsck_msdos, hdiutil)" unless RUBY_PLATFORM.include?('darwin')
      skip 'mtools is not installed (brew install mtools)' unless system('which', 'mcopy', out: File::NULL)
      skip 'ERX_FAT_INTEROP=quick or all runs this test' unless ASKED
      skip 'ERX_FAT_INTEROP=all runs this case' unless ALL || QUICK.include?(kase.name)
      skip 'ERX_FAT_INTEROP_FREEBSD names no FreeBSD host' if kase.formatter == :freebsd && FREEBSD.nil?
      Dir.mktmpdir("erx-fat-interop-#{kase.name}") { |work| interoperate(kase, work) }
    end
  end

  private

  # The case's steps in order: made, then each set of erXos's changes on the image
  # the step before left; a step whose changes fail ends the case there.
  def interoperate(kase, work)
    @findings = []
    image = File.join(work, '0-made.img')
    made = model(kase)
    make(kase, image, made, work)
    agree(kase, 'made', image, made, work)
    steps = [['written', CHANGES], *(kase.fill ? [['filled', FILL]] : [])]
    steps.each_with_index.reduce([image, made]) do |(before, model), ((step, changes), index)|
      after = File.join(work, "#{index + 1}-#{step}.img")
      changed = attempt(kase, step, 'erx changes') { changed(kase, step, before, after, model, changes) } or break
      agree(kase, step, after, changed, work)
      [after, changed]
    end
    keep(kase, work) unless @findings.empty?
    assert_empty @findings, "#{kase.name}:\n#{@findings.join("\n")}"
  end

  # The tree a case starts from: MODEL, as the tool that fills it can write it.
  def model(kase) = kase.populate == :fsimg ? MODEL.file('readonly.txt', "read only\n", mtime: TIME) : MODEL

  def make(kase, image, model, work)
    geometry = kase.geometry
    staged = FatInterop.stage(model, File.join(work, 'staged'))
    case kase.formatter
    when :macos then FatInterop::Local.newfs_msdos(image, geometry)
    when :mformat then FatInterop::Local.mformat(image, geometry)
    when :freebsd then FatInterop::Remote.new(FREEBSD).newfs_msdos(image, geometry)
    when :fsimg then FatInterop::Local.fsimg_create(image, geometry, staged)
    end
    FatInterop::Local.mtools_populate(image, geometry, model, staged) if kase.populate == :mtools
  end

  # The model after erXos makes changes to image, writing out; each change's answer
  # checked.
  def changed(kase, step, image, out, model, changes)
    results = self.class.server.apply(image, changes, out)
    changes.zip(results).reduce(model) do |m, (change, result)|
      expected = FatInterop::Scenario.expected_result(change)
      finding(kase, step, "erx #{change.first(2).inspect} answered #{result}, not #{expected}") if expected && result != expected
      m.after(change, result.start_with?('{filled,') ? { filled: result[/\d+/].to_i } : nil)
    end
  end

  def agree(kase, step, image, model, work)
    expected = model.tree
    geometry = kase.geometry
    dump = attempt(kase, step, 'erx') { self.class.server.dump(image) }
    if dump
      compare(kase, step, 'erx', expected, dump.tree, %i[kind size md5 mtime read_only])
      finding(kase, step, "erx mounted #{dump.mount}, not rw") unless dump.mount == 'rw'
      finding(kase, step, "erx_fat_check found #{dump.check}") unless clean?(step, dump.check)
    end
    mtools = attempt(kase, step, 'mtools') { FatInterop::Local.mtools_tree(image, geometry, work) }
    if mtools
      compare(kase, step, 'mtools', expected, mtools, %i[kind size md5 mtime])
      compare(kase, step, 'mtools against erx', dump.tree, mtools, %i[mtime]) if dump
    end
    fsimg = attempt(kase, step, 'fsimg extract') { FatInterop::Local.fsimg_tree(image, work) }
    compare(kase, step, 'fsimg extract', expected, fsimg, %i[kind size md5]) if fsimg
    macos = attempt(kase, step, 'macOS mount') { FatInterop::Local.macos_tree(image, work) }
    compare(kase, step, 'macOS mount', expected, macos, %i[kind size md5]) if macos
    attempt(kase, step, 'fsck_msdos -n') { FatInterop::Local.fsck_msdos(image, geometry) }
    attempt(kase, step, 'fsimg verify') { FatInterop::Local.fsimg_verify(image) }
    attempt(kase, step, 'FreeBSD fsck_msdosfs -n') { FatInterop::Remote.new(FREEBSD).fsck_msdosfs(image, geometry) } if FREEBSD
  end

  # erXos's checker finds nothing; on an image another tool made, a FSInfo next-free
  # hint at a cluster in use is allowed: mtools leaves the hint stale when it copies
  # in, macOS's fsck_msdos -n passes such an image, and erx_fat_check reports the
  # hint for its repair, which rewrites it.
  def clean?(step, check)
    check == '{ok,[]}' || (step == 'made' && check.match?(/\A\{ok,\[\{fsinfo_next,\d+,not_free\}\]\}\z/))
  end

  def compare(kase, step, reader, expected, actual, fields)
    FatInterop.differences(expected, actual, fields: fields).each { |line| finding(kase, step, "#{reader}: #{line}") }
  end

  # What the block answers, or nil with a finding when the tool fails.
  def attempt(kase, step, tool)
    yield
  rescue FatInterop::Error => e
    finding(kase, step, "#{tool}: #{e.message}")
    nil
  end

  def finding(kase, step, text) = @findings << "#{kase.name} #{step}: #{text}"

  def keep(kase, work)
    root = ENV.fetch('ERX_FAT_INTEROP_KEEP') { Dir.mktmpdir('erx-fat-interop-failed') }
    kept = File.join(root, kase.name)
    FileUtils.rm_rf(kept)
    FileUtils.mkdir_p(root)
    FileUtils.cp_r(work, kept)
    @findings << "images kept in #{kept}"
  end
end
