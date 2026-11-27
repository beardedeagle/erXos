# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'digest'
require 'fileutils'
require 'open3'
require 'shellwords'
require 'tmpdir'
require_relative 'erlang_build'
require_relative '../../tools/lib/erx/error'
require_relative '../../tools/lib/erx/fsimg'

# The FAT interoperability test's parts (test/host/erx_fat_interop_test.rb): one
# expected tree per case (Model), the changes erXos makes to it (Scenario), the tools
# that format, populate, read and check a backing-file image, each run as a
# subprocess by argument vector with a deadline, and erXos's own side, the FAT server
# on stock OTP (test/erlang/erx_fat_interop.erl). Every reader turns an image into
# a Tree, so every tool is compared with the same model the same way.
module FatInterop
  ROOT = File.expand_path('../..', __dir__)
  SECTOR = 512
  # Where a volume starts in an image with a partition table: 1 MiB, as every
  # partitioning tool aligns it.
  PARTITION_START = 2048
  # Every tool runs with times in UTC, so FAT's local times are UTC times, and in a
  # UTF-8 locale, so mtools converts long names from UTF-8 (mtools(1), "Unicode").
  TOOL_ENV = { 'TZ' => 'UTC', 'LC_ALL' => 'en_US.UTF-8', 'MTOOLS_SKIP_CHECK' => '1' }.freeze
  DEADLINE = 300

  class Error < ::Erx::Error; end

  # A failed command: its argument vector and what it printed.
  class Failed < Error
    def initialize(argv, output) = super("#{File.basename(argv.first)} #{argv[1..].join(' ')} failed:\n#{output.lines.last(25).join}")
  end

  # The volume a case formats: FAT type 16 or 32, size in MiB, cluster in bytes, and
  # whether it lies in an MBR partition (PARTITION_START on) or fills the image.
  Geometry = Data.define(:type, :mib, :cluster, :mbr) do
    def sectors = mib * 1_048_576 / SECTOR
    def per_cluster = cluster / SECTOR
    def offset = mbr ? PARTITION_START * SECTOR : 0
  end

  # What a reader reports of one entry; a field the reader cannot see is nil and is
  # not compared.
  Entry = Data.define(:kind, :size, :md5, :mtime, :read_only)

  module_function

  # Runs argv with TOOL_ENV and the deadline; its output, or Failed.
  def run(*argv, env: {}, ok: [0])
    output, status = Open3.capture2e(TOOL_ENV.merge(env), 'gtimeout', '-k', '10', DEADLINE.to_s, *argv, stdin_data: '')
    raise Failed.new(argv, output) unless ok.include?(status.exitstatus)

    output
  end

  # The differences between Trees expected and actual, in the fields named, as lines
  # a finding prints; empty when they agree.
  def differences(expected, actual, fields:)
    (expected.keys | actual.keys).sort.filter_map do |path|
      want = expected[path]
      got = actual[path]
      next "#{path}: missing" if got.nil?
      next "#{path}: unexpected #{got.kind}" if want.nil?

      fields.filter_map do |field|
        w = want.public_send(field)
        g = got.public_send(field)
        "#{path}: #{field} #{w.inspect} != #{g.inspect}" unless w.nil? || g.nil? || w == g
      end.then { |lines| lines.empty? ? nil : lines.join('; ') }
    end
  end

  # The Tree of a host directory an extracting tool filled: names in NFC, as FAT
  # long names are written, and the host's mtime of each file.
  def host_tree(directory)
    Dir.glob('**/*', File::FNM_DOTMATCH, base: directory).reject { |path| %w[. ..].include?(File.basename(path)) }
       .to_h do |path|
      full = File.join(directory, path)
      key = path.unicode_normalize(:nfc)
      next [key, Entry.new(kind: :dir, size: nil, md5: nil, mtime: nil, read_only: nil)] if File.directory?(full)

      bytes = File.binread(full)
      [key, Entry.new(kind: :file, size: bytes.bytesize, md5: Digest::MD5.hexdigest(bytes), mtime: File.mtime(full).to_i,
                      read_only: nil)]
    end
  end

  # The expected tree: path => [kind, bytes, mtime, read_only], each a file's bytes and
  # the times and attribute the case gave it, nil where the case left them to the tool.
  class Model
    Node = Data.define(:kind, :bytes, :mtime, :read_only)

    attr_reader :nodes

    def initialize(nodes = {}) = @nodes = nodes.freeze

    def mkdir(path) = with(path => Node.new(kind: :dir, bytes: nil, mtime: nil, read_only: false))

    def file(path, bytes, mtime: nil, read_only: false)
      with(path => Node.new(kind: :file, bytes: bytes.b.freeze, mtime: mtime, read_only: read_only))
    end

    def tree
      nodes.transform_values do |node|
        bytes = node.bytes
        Entry.new(kind: node.kind, size: bytes&.bytesize, md5: bytes && Digest::MD5.hexdigest(bytes), mtime: node.mtime,
                  read_only: node.read_only)
      end
    end

    # The model after one change of a Scenario, and the result erXos answered for it.
    def after(change, result)
      case change
      in [:mkdir, path] then mkdir(path)
      in [:create, path, bytes] then file(path, bytes)
      in [:write, path, offset, bytes] then rewritten(path, written(fetch(path).bytes, offset, bytes))
      in [:append, path, bytes] then rewritten(path, fetch(path).bytes + bytes)
      in [:truncate, path, size] then rewritten(path, fetch(path).bytes.byteslice(0, size).ljust(size, "\0"))
      in [:setattr, path, changes] then with(path => fetch(path).with(**changes))
      in [:remove | :rmdir, path] then Model.new(nodes.except(path))
      in [:rename, from, to] then renamed(from, to)
      in [:fill, path, chunk]
        size = result.fetch(:filled)
        file(path, (chunk * ((size / chunk.bytesize) + 1)).byteslice(0, size))
      in [:refused, _errno, _change] then self
      end
    end

    private

    def with(changes) = Model.new(nodes.merge(changes))

    def fetch(path) = nodes.fetch(path) { raise Error, "the model has no #{path}" }

    # A write leaves the file's mtime to the server, which the model does not know.
    def rewritten(path, bytes) = with(path => fetch(path).with(bytes: bytes.freeze, mtime: nil))

    def written(old, offset, bytes) = old.ljust(offset, "\0").byteslice(0, offset) + bytes + (old.byteslice((offset + bytes.bytesize)..) || '')

    def renamed(from, to)
      Model.new(nodes.to_h do |path, node|
        moved = if path == from then to
                elsif path.start_with?("#{from}/") then to + path.delete_prefix(from)
                else path
                end
        [moved, node]
      end)
    end
  end

  # The changes erXos makes to a volume, in order: each an array whose first element
  # names the change (Model#after's patterns), with `refused` wrapping a change the
  # server must refuse with the errno given.
  module Scenario
    module_function

    # The terms test/erlang/erx_fat_interop.erl reads, one change a line; each
    # change's bytes go to a payload file in directory.
    def terms(changes, directory)
      changes.each_with_index.map do |change, index|
        "#{term(change, -> (bytes) { payload(directory, index, bytes) })}.\n"
      end.join
    end

    def term(change, payload)
      case change
      in [:refused, _errno, inner] then "{refused,#{term(inner, payload)}}"
      in [name, *arguments]
        "{#{([name.to_s] + arguments.map { |argument| value(argument, payload) }).join(',')}}"
      end
    end

    def value(argument, payload)
      case argument
      in String if argument.encoding == Encoding::BINARY then "{file,#{binary(payload.call(argument))}}"
      in String then binary(argument)
      in Integer then argument.to_s
      in Hash then "\#{#{argument.map { |key, val| "#{key} => #{val}" }.join(',')}}"
      end
    end

    def binary(string) = "<<#{string.bytes.join(',')}>>"

    def payload(directory, index, bytes)
      File.join(directory, "payload-#{index}").tap { |path| File.binwrite(path, bytes) }
    end

    # The answer each change must give, as the driver prints it.
    def expected_result(change)
      case change
      in [:refused, errno, _] then "{error,#{errno}}"
      in [:fill, *] then nil
      else 'ok'
      end
    end
  end

  # erXos's FAT server on the development host's stock OTP, compiled once.
  class Server
    APPLICATIONS = %w[erx erx_fat erx_media].freeze
    TESTS = %w[test/erlang/erx_media_volume_write_tests.erl test/erlang/erx_fat_interop.erl].freeze

    Dump = Data.define(:tree, :mount, :check)

    def initialize(work)
      @work = work
      ErlangBuild.compile(work, applications: APPLICATIONS, tests: TESTS)
    end

    # The image's tree as erx_fat reads it, its volume's mount outcome and its checker
    # verdict.
    def dump(image)
      manifest = "#{image}.erx-manifest"
      driver('dump', image, manifest)
      lines = File.binread(manifest).force_encoding(Encoding::UTF_8).lines(chomp: true).map { |line| line.split("\t") }
      verdicts, entries = lines.partition { |kind, _| %w[mount check].include?(kind) }
      fields = verdicts.to_h
      Dump.new(tree: entries.to_h { |line| entry(*line) }, mount: fields.fetch('mount'),
               check: fields.fetch('check'))
    end

    # Changes made to image by the volume process, written to out; each change's
    # result as the driver printed it.
    def apply(image, changes, out)
      ops = "#{out}.ops"
      results = "#{out}.results"
      File.write(ops, Scenario.terms(changes, File.dirname(out)))
      driver('apply', image, ops, out, results)
      File.read(results).lines(chomp: true).map { |line| line.delete_suffix('.') }
    end

    private

    def driver(*arguments)
      FatInterop.run(ENV.fetch('ERX_ERL'), '-noshell', '-pa', @work, '-run', 'erx_fat_interop', 'main', *arguments)
    end

    def entry(kind, mtime, read_only, path, size = nil, md5 = nil)
      [path, Entry.new(kind: kind.to_sym, size: size&.to_i, md5: md5, mtime: kind == 'file' ? mtime.to_i : nil,
                       read_only: read_only == 'true')]
    end
  end

  # The tools of the development host. Each formatter writes an empty volume of a
  # Geometry into a new image file; each reader answers a Tree; each checker answers
  # its output and raises Failed on a finding.
  module Local
    module_function

    def fsimg = ::Erx::Fsimg.locate(root: ROOT)

    def stack(geometry) = geometry.mbr ? "fat#{geometry.type}/mbr" : "fat#{geometry.type}"

    # fsimg writes the volume with the tree staged at directory in one step, as its
    # users make an image.
    def fsimg_create(image, geometry, staged)
      FatInterop.run(fsimg, 'cW', '-f', image, '-F', stack(geometry), '-s', "#{geometry.mib}M", '-L', 'FSIMG',
                     '-o', "cluster=#{geometry.cluster}", '-C', staged, '.')
    end

    # macOS's newfs_msdos, which formats only a path it is given whole (a bare name is
    # taken as a device under /dev), into a file of the volume's size.
    def newfs_msdos(image, geometry)
      volume_file(image, geometry) do |volume|
        FatInterop.run('newfs_msdos', '-F', geometry.type.to_s, '-s', geometry.sectors.to_s,
                       '-c', geometry.per_cluster.to_s, '-v', 'MACOS', File.expand_path(volume))
      end
    end

    def mformat(image, geometry)
      volume_file(image, geometry) do |volume|
        FatInterop.run('mformat', '-i', volume, *(geometry.type == 32 ? ['-F'] : []), '-T', geometry.sectors.to_s,
                       '-h', '64', '-s', '32', '-c', geometry.per_cluster.to_s, '-v', 'MTOOLS', '::')
      end
    end

    # A volume made by format in a file of its own, then placed in image: alone, or
    # behind an MBR whose one partition is the volume.
    def volume_file(image, geometry)
      volume = geometry.mbr ? "#{image}.volume" : image
      File.binwrite(volume, '')
      File.truncate(volume, geometry.sectors * SECTOR)
      yield volume
      FatInterop.place(volume, image, geometry) if geometry.mbr
    end

    # The tree a Model holds, copied into the volume by mtools from a staged host
    # tree, with each file's time, and the read-only attribute set by mattrib.
    def mtools_populate(image, geometry, model, staged)
      names = Dir.children(staged)
      FatInterop.run('mcopy', '-s', '-m', '-i', mtools_image(image, geometry), *names.map { |name| File.join(staged, name) }, '::')
      model.nodes.select { |_path, node| node.read_only }.each_key do |path|
        FatInterop.run('mattrib', '-i', mtools_image(image, geometry), '+r', "::#{path}")
      end
    end

    def mtools_image(image, geometry) = geometry.mbr ? "#{image}@@#{geometry.offset}" : image

    def mtools_tree(image, geometry, scratch)
      out = fresh(scratch, 'mtools')
      FatInterop.run('mcopy', '-s', '-m', '-n', '-i', mtools_image(image, geometry), '::*', out)
      FatInterop.host_tree(out)
    end

    def fsimg_tree(image, scratch)
      out = fresh(scratch, 'fsimg-extract')
      FatInterop.run(fsimg, 'x', '-f', image, '-C', out)
      # fsimg extracts into a new directory named after the image.
      FatInterop.host_tree(File.join(out, File.basename(image, '.img')))
    end

    def fsimg_verify(image) = FatInterop.run(fsimg, 'W', '-f', image)

    # macOS's own msdos file system, attached read-only without root: names and
    # bytes only, as it shows times in the host's time zone.
    def macos_tree(image, scratch)
      mount = fresh(scratch, 'macos-mount')
      attached = FatInterop.run('hdiutil', 'attach', '-readonly', '-nobrowse', '-noverify', '-mountpoint', mount,
                                '-imagekey', 'diskimage-class=CRawDiskImage', image)
      device = attached[%r{/dev/disk\d+}] or raise Error, "hdiutil attached no disk:\n#{attached}"
      begin
        FatInterop.host_tree(mount)
      ensure
        FatInterop.run('hdiutil', 'detach', device, ok: [0, 1])
      end
    end

    def fsck_msdos(image, geometry) = FatInterop.with_volume(image, geometry) { |volume| FatInterop.run('fsck_msdos', '-n', volume) }

    def fresh(scratch, name)
      File.join(scratch, name).tap do |directory|
        FileUtils.rm_rf(directory)
        FileUtils.mkdir_p(directory)
      end
    end
  end

  # The FreeBSD test host's tools over ssh, named by ERX_FAT_INTEROP_FREEBSD: its
  # newfs_msdos (which writes a file with -C) and fsck_msdosfs. Its login shell may be
  # any, so each command runs under sh -c, its words quoted.
  class Remote
    def initialize(host) = @host = host

    def newfs_msdos(image, geometry)
      remote(geometry, image) do |file|
        ['newfs_msdos', '-C', "#{geometry.sectors * SECTOR}", '-F', geometry.type.to_s, '-c', geometry.per_cluster.to_s,
         '-L', 'FREEBSD', file]
      end
    end

    def fsck_msdosfs(image, geometry)
      FatInterop.with_volume(image, geometry) do |volume|
        scratch = make_scratch
        begin
          FatInterop.run('scp', '-q', '-o', 'BatchMode=yes', volume, "#{@host}:#{scratch}/volume.img")
          shell('fsck_msdosfs', '-n', "#{scratch}/volume.img")
        ensure
          shell('rm', '-rf', scratch)
        end
      end
    end

    private

    def remote(geometry, image)
      scratch = make_scratch
      volume = geometry.mbr ? "#{image}.volume" : image
      begin
        shell(*yield("#{scratch}/volume.img"))
        FatInterop.run('scp', '-q', '-o', 'BatchMode=yes', "#{@host}:#{scratch}/volume.img", volume)
      ensure
        shell('rm', '-rf', scratch)
      end
      FatInterop.place(volume, image, geometry) if geometry.mbr
    end

    # The remote scratch directory, from mktemp's standard output alone, so nothing ssh
    # or a login script prints can become part of a path that rm -rf is given.
    def make_scratch
      output, status = Open3.capture2(FatInterop::TOOL_ENV, 'gtimeout', '-k', '10', DEADLINE.to_s, 'ssh', '-o', 'BatchMode=yes',
                                      @host, "sh -c 'mktemp -d /tmp/erx-fat-interop.XXXXXX'", stdin_data: '')
      scratch = output.strip
      raise Error, "no remote scratch directory: #{output}" unless status.success? && scratch.match?(%r{\A/tmp/erx-fat-interop\.\w+\z})

      scratch
    end

    def shell(*words)
      FatInterop.run('ssh', '-o', 'BatchMode=yes', @host, "sh -c #{Shellwords.escape(Shellwords.join(words))}")
    end
  end

  # volume placed in image behind an MBR whose one partition, type 0x0C (FAT32, LBA)
  # or 0x0E (FAT16, LBA), starts at PARTITION_START and holds the volume whole.
  def place(volume, image, geometry)
    entry = [0x00, 0xfe, 0xff, 0xff, geometry.type == 32 ? 0x0c : 0x0e, 0xfe, 0xff, 0xff, PARTITION_START,
             geometry.sectors].pack('C8V2')
    mbr = ("\0".b * 446) + entry + ("\0".b * 48) + "\x55\xAA".b
    File.open(image, 'wb') do |out|
      out.write(mbr.ljust(PARTITION_START * SECTOR, "\0"))
      File.open(volume, 'rb') { |input| IO.copy_stream(input, out) }
    end
    File.delete(volume)
  end

  # The volume of image alone in a file, for a checker that takes no partition, or
  # the image itself.
  def with_volume(image, geometry)
    return yield image unless geometry.mbr

    volume = "#{image}.slice"
    File.open(volume, 'wb') do |out|
      File.open(image, 'rb') { |input| IO.copy_stream(input, out, geometry.sectors * SECTOR, geometry.offset) }
    end
    begin
      yield volume
    ensure
      File.delete(volume)
    end
  end

  # The model written as a host tree under directory, each file with its time.
  def stage(model, directory)
    model.nodes.sort.each do |path, node|
      full = File.join(directory, path)
      if node.kind == :dir
        FileUtils.mkdir_p(full)
      else
        FileUtils.mkdir_p(File.dirname(full))
        File.binwrite(full, node.bytes)
        File.utime(node.mtime, node.mtime, full) if node.mtime
        # fsimg sets the read-only attribute of a file whose host mode has no write bit.
        File.chmod(0o444, full) if node.read_only
      end
    end
    directory
  end
end
