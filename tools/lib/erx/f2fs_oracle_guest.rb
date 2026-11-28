# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'digest'
require 'fileutils'
require 'stringio'
require 'zlib'
require_relative 'error'
require_relative 'json_input'
require_relative 'line_escape'
require_relative 'output_directory'
require_relative 'platform'
require_relative 'qemu'
require_relative 'side_lock'

module Erx
  # The F2FS oracle guest (docs/design-f2fs.md, "The Linux oracle guest"): Ubuntu's arm64
  # cloud image as the root disk, booted by its own kernel and initrd under HVF, through
  # QEMU's own UEFI firmware since the kernel is an EFI application, the disk a
  # snapshot QEMU discards at exit, so every batch starts from the pinned image, with no
  # network device. Its one other disk, read-only, is the batch: the script
  # test/f2fs/oracle_guest.sh with its calls appended, f2fs-tools' package and the images,
  # each at a MiB-aligned offset. Per image the guest runs `fsck.f2fs -f --dry-run`,
  # answering no to every question, an `ro,norecovery` mount and a record of the
  # mounted tree, and prints each step's output, its size and SHA-256 and its status on
  # the serial console; per probe it first formats a blank image with Linux's own
  # `mkfs.f2fs` and prints the image too; per churn it copies one of the batch's images
  # to a scratch tmpfs, mounts the copy read-write, churns it, checks it as above and
  # prints it too. The reader and judge here decide what the
  # lines mean; erx_f2fs_listing reads a mounted tree's record (record_reader/1). A batch holds images of one origin, so a hostile image that ends the guest
  # never takes erXos's verdicts with it. Linux and f2fs-tools are GPL and run
  # only as black boxes in the guest. Its pins are its own lock, test/f2fs/deps.lock,
  # fetched on demand (`tools/erx fetch --f2fs-oracle`).
  module F2fsOracleGuest
    LABEL = 'f2fs-oracle'
    LOCK = 'test/f2fs/deps.lock'
    WORKSPACE = 'build/f2fs-oracle-sources'
    ROOT_DISK = 'ubuntu-cloudimg-arm64'
    KERNEL = 'ubuntu-cloudimg-arm64-vmlinuz'
    INITRD = 'ubuntu-cloudimg-arm64-initrd'
    TOOLS = 'ubuntu-f2fs-tools'
    SCRIPT = 'test/f2fs/oracle_guest.sh'
    BATCH_SERIAL = 'erxbatch'
    # The image's root file system by its label; cloud-init off, since no datasource is
    # attached; no status lines from systemd and no login prompt on the console, which
    # would break the batch's lines; the batch run as systemd's one transient service, the
    # machine powered off whatever its end.
    COMMAND_LINE = ['root=LABEL=cloudimg-rootfs', 'ro', 'console=ttyAMA0', 'panic=-1', 'cloud-init=disabled',
                    'systemd.show_status=0', 'systemd.mask=serial-getty@ttyAMA0.service',
                    "systemd.run=\"/bin/bash /dev/disk/by-id/virtio-#{BATCH_SERIAL}\"",
                    'systemd.run_success_action=poweroff', 'systemd.run_failure_action=poweroff'].join(' ').freeze
    ALIGN = 1 << 20
    # The script and its calls fit the batch's first extent.
    SCRIPT_BYTES = ALIGN
    MEMORY_MIB = 2048
    CPUS = 2
    # A batch's deadlines: the boot, then each image's and probe's checks. A boot takes
    # under a minute and a batch of 19 corpus images under one more. The guest test's
    # file runs its formats batch of six names in 180 s at most, boot included, its corpus
    # batch of 19 images in 310 s, its batch of erXos's five written images and a probe in
    # 180 s, its churn batch of an image, a probe and a churn in 270 s, and its seven runs
    # of erXos's side in 60 s each but one of 180 s, 1480 s in all, so the file passes the
    # test runner's 900 s (TEST_FILE_DEADLINE in tools/erx) only when steps near their
    # deadlines. A churn writes about 30 MiB and checks and prints a whole image.
    BOOT_SECONDS = 120
    IMAGE_SECONDS = 10
    CHURN_SECONDS = 120
    # The serial log read, at most: a 1 GiB probe's gzipped image is about 1.5 MiB of lines.
    SERIAL_BYTES = 64 << 20
    # A QEMU report read back after a boot ended, at most.
    REPORT_BYTES = 1 << 20
    # A regular file's SHA-256 in a listing covers its first HASHED_BYTES, so a sparse file
    # of many GiB lists in seconds.
    HASHED_BYTES = 64 << 20
    PREFIX = 'erx-f2fs: '
    # Image names are the host's own, one token on a line.
    NAME = /\A[a-z0-9][a-z0-9_.-]{0,63}\z/
    RELEASE = /\A[0-9A-Za-z.+_~-]{1,64}\z/
    BASE64 = %r{\A[A-Za-z0-9+/]+=*\z}
    STEPS = %w[mkfs churn image fsck mount dmesg list].freeze
    STATUS_STEPS = %w[mkfs churn fsck mount list].freeze
    # Where a batch's images come from: erXos's own writes, or images made elsewhere,
    # hostile ones among them.
    ORIGINS = %i[erxos foreign].freeze
    # fsck.f2fs repairs some faults in check mode and still exits 0, so its output is
    # judged too (docs/design-f2fs.md, "The Linux oracle guest").
    FSCK_FAILURE = /\A(\[ASSERT\]|\[FIX\]|\[Fail\]|\[FSCK\] fixing)|Reconnect/

    # One image of a batch: its name in the guest's lines, its file and its origin.
    Image = Data.define(:name, :path, :origin) do
      def initialize(name:, path:, origin: :erxos)
        raise Error, "f2fs oracle: image name #{name.inspect} is not a short lowercase token" unless name.is_a?(String) && name.match?(NAME)
        raise Error, "f2fs oracle: no image #{path}" unless File.file?(path)
        raise Error, "f2fs oracle: image #{path} is empty or not whole sectors" unless File.size(path).positive? && (File.size(path) % 512).zero?
        raise Error, "f2fs oracle: an image's origin is one of #{ORIGINS.join(', ')}" unless ORIGINS.include?(origin)

        super
      end
    end

    # One format of Linux's own in a batch: mkfs.f2fs's image of mib MiB, made with the
    # arguments (each a plain option or number), named name in the guest's lines.
    Probe = Data.define(:name, :mib, :arguments) do
      def initialize(name:, mib:, arguments: [])
        raise Error, "f2fs oracle: probe name #{name.inspect} is not a short lowercase token" unless name.is_a?(String) && name.match?(NAME)
        raise Error, 'f2fs oracle: a probe is 1 MiB to 2 GiB' unless mib.is_a?(Integer) && mib.between?(1, 2048)
        raise Error, 'f2fs oracle: probe arguments are plain options' unless arguments.all? { |argument| argument.match?(/\A-?[A-Za-z0-9]{1,16}\z/) }

        super(name: name, mib: mib, arguments: arguments.dup.freeze)
      end
    end

    # One churn of a batch: Linux's read-write mount and churn of a copy of image from,
    # which the batch must hold, its results and the churned image under name.
    Churn = Data.define(:name, :from) do
      def initialize(name:, from:)
        raise Error, "f2fs oracle: churn name #{name.inspect} is not a short lowercase token" unless name.is_a?(String) && name.match?(NAME)
        raise Error, 'f2fs oracle: a churn starts from an image' unless from.is_a?(Image)

        super
      end
    end

    # What the guest printed for one image: each step's output (bytes) it printed whole,
    # and each exit status.
    Result = Data.define(:outputs, :statuses)
    # A batch's lines read: the kernel release, each image's Result, and whether the
    # guest reached its end.
    Batch = Data.define(:kernel, :results, :done)
    # What the guest printed for an image it never reached.
    NOTHING = Result.new(outputs: {}.freeze, statuses: {}.freeze)
    # Linux's observation of one image in a hostile-image guest: :mounted, :unlisted (its
    # tree's record failed), :refused, or its batch's end during it, :ended_timed_out at
    # its deadline or :ended_failed with a kernel that stopped; and what the guest printed
    # for it, fsck.f2fs's output and status among them.
    Observed = Data.define(:linux, :result)

    module_function

    # The lock's sources over their own workspace.
    def lock(root:, runner:)
      SideLock.dependencies(root: root, runner: runner, lock: LOCK, workspace: WORKSPACE, label: LABEL)
    end

    # Fetches every source the lock pins, from cache when given. Answers what was done.
    def fetch(root:, runner:, cache: nil)
      SideLock.fetch(lock(root: root, runner: runner), root: root, label: LABEL, cache: cache)
    end

    # Why the guest cannot boot: the sources of its lock not fetched, or nil.
    def refusal(root:, runner:)
      dependencies = lock(root: root, runner: runner)
      missing = dependencies.sources.map { |source| source.fetch('id') }.reject { |id| dependencies.fetched?(id) }
      "the F2FS oracle guest needs #{missing.join(', ')}: run `#{SideLock.fetch_command(LABEL)}`" unless missing.empty?
    end

    # The pins a record of a batch keeps: each source's id, version and SHA-256.
    def pins(root:, runner:)
      lock(root: root, runner: runner).sources.map { |source| source.slice('id', 'version', 'sha256') }
    end

    # The script with its calls: the bytes a listing hashes, tools' extent, a check of each
    # image's, each probe, each churn of its image's extent and the end.
    def script(body, tools:, images:, probes: [], churns: [])
      extent = images.to_h
      calls = ["hashed=#{HASHED_BYTES}", "tools #{tools.first} #{tools.last}",
               *images.map { |image, (offset, size)| "check #{image.name} #{offset} #{size}" },
               *probes.map { |probe| ['probe', probe.name, probe.mib, *probe.arguments].join(' ') },
               *churns.map { |churn| ['churn', churn.name, *churn_extent(extent, churn)].join(' ') }, 'finish']
      text = "#{body}#{calls.join("\n")}\n"
      raise Error, 'f2fs oracle: the batch script outgrows its extent' if text.bytesize > SCRIPT_BYTES

      text
    end

    def churn_extent(extents, churn)
      extents.fetch(churn.from) { raise Error, 'f2fs oracle: a churn starts from an image of its batch' }
    end

    # The extents [offset, size] of files laid out one after another from offset first,
    # each at a MiB-aligned offset.
    def extents(sizes, first:)
      sizes.each_with_object([]) do |size, placed|
        offset = placed.empty? ? first : align(placed.last.sum)
        placed << [offset, size]
      end
    end

    def align(offset) = (offset + ALIGN - 1) / ALIGN * ALIGN

    # Writes the batch disk at path: the script, f2fs-tools' package and images. An
    # all-zero MiB of an image is left a hole.
    def write_batch(path, body:, tools:, images:, probes: [], churns: [])
      tools_extent, *image_extents = extents([tools, *images.map(&:path)].map { |file| File.size(file) }, first: SCRIPT_BYTES)
      text = script(body, tools: tools_extent, images: images.zip(image_extents), probes: probes, churns: churns)
      File.open(path, 'wb') do |disk|
        disk.write(text)
        [[tools, tools_extent], *images.map(&:path).zip(image_extents)].each do |file, (offset, size)|
          disk.seek(offset)
          copy_sparse(file, disk)
          disk.truncate(offset + size) if disk.size < offset + size
        end
      end
    end

    def copy_sparse(file, disk)
      File.open(file, 'rb') do |input|
        while (chunk = input.read(ALIGN))
          chunk.count("\0") == chunk.bytesize ? disk.seek(chunk.bytesize, IO::SEEK_CUR) : disk.write(chunk)
        end
      end
    end

    # Boots one batch of images, probes and churns, its files in directory, which the
    # caller owns; answers the Batch read from the serial log and the QEMU report.
    def run(root:, runner:, images:, directory:, probes: [], churns: [], accel: 'hvf')
      names = [*images, *probes, *churns].map(&:name)
      report = boot(root: root, runner: runner, images: images, directory: directory, probes: probes, churns: churns, accel: accel)
      [read(serial_log(report.fetch('serial_log')), names: names), report]
    end

    # Linux's observation of each image, made in hostile-image guests (docs/design-f2fs.md,
    # "Hostile images"): images, all of foreign origin, are booted in batches, each a fresh
    # boot from a snapshot of the pinned root disk, its own directory under directory and
    # discarded after it, so what a crafted image does to Linux or fsck.f2fs reaches only
    # its own batch's observations. A batch the guest leaves unfinished, at its deadline or
    # with a kernel that stopped, ends the observation of the image it was examining as
    # :ended when that image's mount had begun (fsck.f2fs, which the guest bounds by its
    # own deadline, reported its status) or when it was the batch's first, and the images
    # after it go to a new batch; otherwise the end may be an earlier image's spent budget
    # or a stop between images, and the image starts the next batch. Each batch so
    # observes or ends one image at least. Answers each image's name with its Observed;
    # refused when a batch ends before the guest reports its kernel, which observes no
    # image. boot is the one batch's boot, hostile_batch's arguments and answer.
    def hostile(root:, runner:, images:, directory:, accel: 'hvf', boot: method(:hostile_batch))
      raise Error, 'f2fs oracle: a hostile-image batch holds foreign images alone' unless images.all? { |image| image.origin == :foreign }

      observed = {}
      pending = images
      # Each batch examines one image at least, so there are at most as many as images.
      (1..).each do |number|
        break if pending.empty?

        batch, state = boot.call(root: root, runner: runner, images: pending, accel: accel,
                                 directory: OutputDirectory.fresh(root: root, path: File.join(directory, "batch-#{number}")))
        booted = pending
        pending.each do |image|
          result = batch.results.fetch(image.name, NOTHING)
          kind = observation(result)
          observed[image.name] = Observed.new(linux: kind, result: result) if kind
        end
        pending = pending.reject { |image| observed.key?(image.name) }
        next if pending.empty?
        raise Error, "f2fs oracle: the guest finished its batch without examining #{pending.first.name}" if batch.done

        stopped = batch.results.fetch(pending.first.name, NOTHING)
        next unless stopped.statuses.key?('fsck') || pending.first == booted.first

        observed[pending.first.name] = Observed.new(linux: :"ended_#{state}", result: stopped)
        pending = pending.drop(1)
      end
      observed
    end

    # One hostile-image batch: its Batch, read from the serial log whatever ended the boot,
    # and the QEMU report's state. A boot that ends early or at its deadline raises in
    # Qemu#run after the report is written, so the report is read back from its
    # directory, which the caller made empty; any other failure is no observation and
    # propagates. The batch disk is removed once the boot is over.
    def hostile_batch(root:, runner:, images:, directory:, accel:, boot: method(:boot))
      cause = nil
      report = begin
        boot.call(root: root, runner: runner, images: images, directory: directory, accel: accel)
      rescue Error => error
        cause = error
        path = File.join(directory, 'qemu', 'report.json')
        raise unless File.file?(path)

        ended = JsonInput.parse(File.binread(path, REPORT_BYTES + 1), max_bytes: REPORT_BYTES, label: 'QEMU report')
        raise unless %w[timed_out failed].include?(ended['state']) && ended['serial_log']

        ended
      ensure
        FileUtils.rm_f(File.join(directory, 'batch.img'))
      end
      finished = report['state'] == 'passed'
      serial = serial_log(report.fetch('serial_log'))
      # An unfinished boot's log may end inside a line, which is dropped.
      serial = serial[0, (serial.rindex("\n") || -1) + 1] unless finished
      batch = read(serial, names: images.map(&:name), finished: finished)
      raise Error, "f2fs oracle: the hostile-image guest ended (#{report['state']}) before it reported its kernel: #{cause&.message}" if batch.kernel.nil?

      [batch, report.fetch('state')]
    end

    # Linux's observation in one image's Result: :mounted with a record, :unlisted when the
    # mount succeeded and the record did not, :refused, or nil until the guest printed the
    # image's last step, the kernel's messages. Refused when a status the guest prints
    # before that step is missing, so a status line the console lost never reads as
    # another observation.
    def observation(result)
      return nil unless result.outputs.key?('dmesg')

      statuses = result.statuses
      mounted = statuses['mount'] == 0
      whole = statuses.key?('fsck') && statuses.key?('mount') && statuses.key?('list') == mounted
      raise Error, "f2fs oracle: the guest printed an image's messages without its statuses: #{statuses.keys.join(', ')}" unless whole
      return :refused unless mounted

      statuses['list'] == 0 ? :mounted : :unlisted
    end

    # Writes the batch disk in directory and boots it; answers QEMU's report. Raises when
    # the boot ends early or passes a deadline.
    def boot(root:, runner:, images:, directory:, probes: [], churns: [], accel: 'hvf')
      names = [*images, *probes, *churns].map(&:name)
      raise Error, 'f2fs oracle: a batch names each image, probe and churn once' unless names.uniq.size == names.size
      raise Error, 'f2fs oracle: a batch holds images of one origin' unless images.map(&:origin).uniq.size <= 1
      raise Error, 'f2fs oracle: a churn starts from an image of its batch' unless churns.all? { |churn| images.include?(churn.from) }
      refused = refusal(root: root, runner: runner)
      raise Error, refused if refused

      dependencies = lock(root: root, runner: runner)
      batch = File.join(directory, 'batch.img')
      write_batch(batch, body: File.binread(File.join(root, SCRIPT)), tools: dependencies.fetched_file(TOOLS), images: images,
                         probes: probes, churns: churns)
      disks = [QemuPlan::Disk.new(path: dependencies.fetched_file(ROOT_DISK), format: 'qcow2', access: :snapshot),
               QemuPlan::Disk.new(path: batch, access: :read, serial: BATCH_SERIAL)]
      checkpoints = [{ name: 'f2fs-oracle-kernel', pattern: /\Aerx-f2fs: kernel /n, seconds: BOOT_SECONDS },
                     { name: 'f2fs-oracle-done', pattern: /\Aerx-f2fs: done/n,
                       seconds: (IMAGE_SECONDS * names.size) + (CHURN_SECONDS * churns.size) }]
      Qemu.new(root: root, runner: runner).run(
        platform: Platform.development(root), accel: accel, cpus: CPUS, memory_mib: MEMORY_MIB,
        image: dependencies.fetched_file(KERNEL), initrd: dependencies.fetched_file(INITRD),
        hostlink: QemuPlan::NO_HOSTLINK, command_line: COMMAND_LINE, disks: disks, checkpoints: checkpoints, bios: firmware,
        machine_end: true, directory: File.join(directory, 'qemu')
      )
    end

    # QEMU's own UEFI firmware for AArch64, beside the qemu-system-aarch64 on PATH.
    def firmware
      program = ENV.fetch('PATH', '').split(':').map { |dir| File.join(dir, 'qemu-system-aarch64') }.find { |path| File.executable?(path) }
      raise Error, 'f2fs oracle: no qemu-system-aarch64 on PATH' unless program

      path = File.expand_path('../share/qemu/edk2-aarch64-code.fd', File.dirname(File.realpath(program)))
      raise Error, "f2fs oracle: no UEFI firmware at #{path}" unless File.file?(path)

      path
    end

    # The serial log at path, refused past SERIAL_BYTES: at most that and one byte are read.
    def serial_log(path)
      bytes = File.open(path, 'rb') { |log| log.read(SERIAL_BYTES + 1) } || ''
      raise Error, "f2fs oracle: the serial log outgrows #{SERIAL_BYTES} bytes" if bytes.bytesize > SERIAL_BYTES

      bytes
    end

    # The guest's lines in serial, a log of untrusted bytes, read into a Batch for the
    # images and probes names. Other lines are the boot's. Refused: a line with the prefix
    # not of the grammar, the prefix anywhere but at a line's start, any line after
    # `done`, a name the batch never asked for, a step or status printed twice, and a
    # step whose chunks do not decode to the bytes its size line states, or that has no
    # size line, so a line the console lost or broke never passes as a shorter output.
    # A boot that did not finish (finished: false) leaves its last step unprinted when its
    # last guest line is one of that step's chunks: that step alone is left out.
    def read(serial, names:, finished: true)
      chunks = Hash.new { |hash, key| hash[key] = +'' }
      outputs = Hash.new { |hash, key| hash[key] = {} }
      statuses = Hash.new { |hash, key| hash[key] = {} }
      kernel = nil
      done = false
      asked = ->(name, step, steps) { names.include?(name) && steps.include?(step) }
      printing = nil
      guest_lines(serial).each do |line|
        refuse(line, 'after the batch ended') if done
        printing = nil
        case line.delete_prefix(PREFIX).split(/ /, -1)
        in ['kernel', release] if kernel.nil? && release.match?(RELEASE) then kernel = release
        in ['out', name, step, chunk] if asked.(name, step, STEPS) && !outputs[name].key?(step) && chunk.match?(BASE64)
          chunks[[name, step]] << chunk
          printing = [name, step]
        in ['size', name, step, bytes, sha256] if asked.(name, step, STEPS) && !outputs[name].key?(step) &&
                                                  bytes.match?(/\A\d{1,12}\z/) && sha256.match?(/\A[0-9a-f]{64}\z/)
          outputs[name][step] = output(chunks.delete([name, step]) || '', bytes: Integer(bytes, 10), sha256: sha256, line: line)
        in ['exit', name, step, code] if asked.(name, step, STATUS_STEPS) && !statuses[name].key?(step) && code.match?(/\A\d{1,3}\z/)
          statuses[name][step] = Integer(code, 10)
        in ['done'] then done = true
        else refuse(line, 'of no known form')
        end
      end
      chunks.delete(printing) unless finished
      lost = chunks.keys.map { |name, step| "#{name} #{step}" }
      raise Error, "f2fs oracle: the guest printed no size line for #{lost.join(', ')}" unless lost.empty?

      silent = statuses.flat_map { |name, codes| (codes.keys - outputs[name].keys).map { |step| "#{name} #{step}" } }
      raise Error, "f2fs oracle: the guest printed a status but no output for #{silent.join(', ')}" unless silent.empty?

      results = (outputs.keys | statuses.keys).to_h do |name|
        [name, Result.new(outputs: outputs[name].dup.freeze, statuses: statuses[name].dup.freeze)]
      end
      Batch.new(kernel: kernel, results: results, done: done)
    end

    # The lines of serial that carry the prefix, each at its start.
    def guest_lines(serial)
      lines = serial.b.split(/\r?\n/).map { |line| line.delete("\r") }
      broken = lines.find { |line| line.include?(PREFIX) && !line.start_with?(PREFIX) }
      refuse(broken, 'with the prefix inside it') if broken
      lines.select { |line| line.start_with?(PREFIX) }
    end

    # A step's bytes from its base64 text, refused unless they are the bytes its size
    # line states.
    def output(text, bytes:, sha256:, line:)
      decoded = text.unpack1('m0')
      refuse(line, "after #{decoded.bytesize} bytes of output") unless decoded.bytesize == bytes && Digest::SHA256.hexdigest(decoded) == sha256
      decoded
    rescue ArgumentError
      refuse(line, 'after output that is not base64')
    end

    def refuse(line, why)
      raise Error, "f2fs oracle: the guest printed a line #{why}: #{LineEscape.escape(line[0, 200])}"
    end

    # fsck.f2fs's verdict on one image against its control, the same boot's fresh image of
    # Linux's own mkfs.f2fs at the same size: :pass, or the reason it fails. A failing
    # line passes only if the control printed it verbatim too: fsck.f2fs 1.16.0 prints
    # `[FSCK] fixing SIT types` on Linux's own fresh images (history record
    # notes/f2fs-oracle-2026-11-27), so such a line says nothing about the image, while one
    # only the image prints fails it. A fault fsck reports with a line the control prints
    # too stays hidden. A control judged against itself is judged by its exit status alone.
    def fsck_verdict(result, control:)
      code = result.statuses['fsck']
      return 'fsck.f2fs did not report its exit status' if code.nil?
      return "fsck.f2fs exited #{code}" unless code.zero?

      failed = failing_lines(result) - failing_lines(control)
      failed.empty? ? :pass : "fsck.f2fs printed #{failed.size} failing lines, the first #{LineEscape.escape(failed.first[0, 200])}"
    end

    def failing_lines(result) = result.outputs.fetch('fsck', '').split("\n").grep(FSCK_FAILURE)

    # The image a probe or churn printed, gunzipped: refused unless it is exactly bytes
    # long, at most bytes and one more read, so a guest's gzip bomb never fills the
    # host's memory.
    def unpacked(result, bytes:)
      image = Zlib::GzipReader.wrap(StringIO.new(result.outputs.fetch('image', ''))) { |gzip| gzip.read(bytes + 1) } || ''
      raise Error, "f2fs oracle: the guest's image is not #{bytes} bytes" unless image.bytesize == bytes

      image
    rescue Zlib::Error
      raise Error, "f2fs oracle: the guest's image is not gzip"
    end
  end
end
