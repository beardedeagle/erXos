# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'digest'
require 'fileutils'
require 'json'
require 'securerandom'
require 'tmpdir'
require_relative 'dependencies'
require_relative 'error'
require_relative 'genode_fetch'
require_relative 'guest_build'
require_relative 'output_directory'
require_relative 'peer_bench'

module Erx
  # `tools/erx build genode` (docs/design-bench.md, "Genode's guest"): Genode's base-hw
  # kernel for QEMU's virt machine with erx_peer_bench as a component, built by Genode's
  # own tools inside the oracle's amd64 toolchain image, offline and as a non-root user,
  # and the boot image brought back with its build record. It runs on the x86-64 host
  # whose engine the docker context names by its local UNIX socket.
  #
  # Genode is AGPL-3.0 and a test oracle: its tree, its tool chain, its ports' archives
  # and the Debian tool packages are untrusted data that nothing on the host runs or
  # reads. A first container, offline and as uid 0 with no capabilities, unpacks the
  # pinned tool archives at its root with the image's own tar and dpkg-deb; its root is
  # committed as the image the build's container starts from, offline and as the
  # non-root user (GuestBuild.prepare_steps). Genode's run tool takes a Tcl script, which
  # run_script writes from erXos's own values into the container's inputs; no Tcl file
  # is in erXos's tree.
  #
  # The decisions are pure (run_script, plan, record); build stages the inputs and the
  # tool archives, runs the plan's docker commands (GuestBuild.execute) and always
  # removes the containers, the committed image and its work directory.
  module GenodeBuild
    LABEL = "Genode's build"
    TAG = 'genode-build'
    IMAGE_ID = 'oracle-toolchain-amd64'
    PLATFORM = 'linux/amd64'
    SCRIPT = 'bench/genode/build.sh'
    TARGET = 'bench/genode/target.mk'
    KERNEL = 'hw'
    BOARD = 'virt_qemu_arm_v8a'
    # What base-hw on BOARD needs of QEMU and gives a program at the pinned release, as
    # the guest's boots showed (docs/design-bench.md, "Genode's guest"): its image prints
    # only when QEMU enters it at the hypervisor's level (virtualization), which under
    # HVF it does not, so it boots under TCG alone; its bootstrap starts four CPUs
    # whatever QEMU offers, so every boot has four; its C library answers
    # pthread_setaffinity_np "not implemented", so its program runs unpinned; and it does
    # not power off when its program exits, so the harness ends the boot at its last
    # checkpoint, the program's done line, as at any guest that does not end the machine
    # itself (Qemu#run's machine_end); and its LOG service prints a message longer than
    # log_line_bytes characters as several lines of that many, each behind the
    # component's label, so the program writes its lines in pieces that fit (piece_bytes).
    # The guest, its build and the session read these, and no caller passes any of them.
    Machine = Data.define(:accelerators, :cpus, :virtualization, :pinned, :powers_off, :log_line_bytes) do
      # The longest piece of a line the program writes (ERX_PEER_PIECE_BYTES): one byte
      # short of log_line_bytes, whether or not Genode counts the newline, which is
      # unverified.
      def piece_bytes = log_line_bytes - 1
    end
    MACHINE = Machine.new(accelerators: %w[tcg].freeze, cpus: 4, virtualization: true, pinned: false, powers_off: false,
                          log_line_bytes: 231)
    # The component's name: its target, its start node and its run script's.
    PROGRAM = 'erx_peer_bench'
    # What of erXos's tree the component's one C file includes, staged at its tree paths
    # (the program's directory, the bench guest's helpers and the one liberx header they
    # take), so its includes resolve as under the Linux guest's -I of the tree.
    SOURCES = %w[bench/peer test/guest/bench liberx/backend/core/mem.h].freeze
    # The component's RAM: the posix rows' two 16 MiB files and untar's extraction live in
    # its /tmp, a file system in its memory.
    PROGRAM_RAM = '192M'
    OUTPUT = 'build/genode'
    # What the container script leaves in /tmp/out, each with the most bytes it may hold.
    OUTPUTS = { 'image.elf' => 64 << 20, 'compiler' => 4096 }.freeze
    DEADLINE = 4 * 3600
    ARCHIVE_BYTES = OUTPUTS.values.sum + (64 << 10)
    # What the unpack container runs as root at the image's root, with the pinned archives
    # in /tmp/tools (stage_tools): the image's tar extracts the tool chain's archive, its
    # files owned by root, since root without capabilities cannot give them the
    # archive's owners; the image's dpkg-deb extracts each tool package's files and
    # nothing else of it, so none of its maintainer scripts runs.
    UNPACK = ['/bin/sh', '-eu', '-c',
              'tar -x -J -f /tmp/tools/toolchain.tar.xz -C / --no-same-owner --no-same-permissions; ' \
              'for package in /tmp/tools/*.deb; do dpkg-deb -x "$package" /; done'].freeze
    UNPACK_ENVIRONMENT = ['PATH=/usr/bin:/bin', 'LANG=C.UTF-8'].freeze
    UNPACK_DEADLINE = 1800

    module_function

    # Where the build for a boot of cpus CPUs is published, relative to the root.
    def output(cpus) = File.join(OUTPUT, "#{cpus}cpu")

    # The program's arguments in the image: a posix run on MACHINE's CPUs, pinned as it allows.
    def arguments = PeerBench.arguments('posix', cpus: MACHINE.cpus, pinned: MACHINE.pinned)

    # Genode's run script for erx_peer_bench given arguments: the depot's archives the
    # probe of Genode's tools built, the component built from erXos's target description,
    # and init's configuration in the notation Genode Foundations 26.05 documents ("The
    # init component"): the component's log on Genode's LOG, a /tmp in its memory, and an
    # affinity space of the boot's cpus CPUs in a row, all of it the component's, so that
    # the program's CPU n is the boot's ("Affinities" of the same chapter).
    def run_script(arguments:, cpus:)
      words = [PROGRAM, *arguments]
      raise Error, "#{LABEL}: program arguments must be words of letters, digits, '.', '_' or '-'" unless
        words.all? { |word| word.match?(/\A[A-Za-z0-9._-]+\z/) }
      raise Error, "#{LABEL}: a boot has 1 to 8 CPUs, not #{cpus.inspect}" unless cpus.is_a?(Integer) && cpus.between?(1, 8)

      <<~TCL
        create_boot_directory
        import_from_depot [depot_user]/src/[base_src] [depot_user]/src/init [depot_user]/src/libc \\
                          [depot_user]/src/vfs [depot_user]/src/posix
        build { app/#{PROGRAM} }
        install_config {
        config
        + parent-provides
          + service PD
          + service ROM
          + service CPU
          + service LOG
          + service IRQ
          + service IO_MEM
        + default-route
          + service Timer | + child timer
          + any-service | + parent
        + affinity-space | width: #{cpus} | height: 1
        + default | caps: 100
        + start timer | ram: 2M
          + provides | + service Timer
        + start #{PROGRAM} | ram: #{PROGRAM_RAM} | caps: 1000
          + affinity | xpos: 0 | ypos: 0 | width: #{cpus} | height: 1
          + config
            + vfs
              + dir dev | + log
              + dir tmp | + ram
            + libc | stdout: /dev/log | stderr: /dev/log
        #{words.map { |word| "    + arg | : #{word}" }.join("\n")}
        -
        }
        build_boot_image [build_artifacts]
      TCL
    end

    # The docker commands of one build on the engine at endpoint: the unpack of the tool
    # archives in the host directory tools (GuestBuild.prepare_steps), committed as the
    # image the build's container starts from (GuestBuild.container_steps), with the
    # copies that feed the build's container: the tree to /tmp/<directory> with its two
    # directories the build writes, and the inputs to /tmp/inputs.
    def plan(endpoint:, name:, image:, inputs:, tree:, directory:, writable:, tools:, archive:, jobs:, toolchain:)
      genode = "/tmp/#{directory}"
      unpacked = "#{name}:prepared"
      environment = ['HOME=/tmp/home', "PATH=/usr/local/genode/tool/#{toolchain}/bin:/usr/local/bin:/usr/bin:/bin",
                     'LANG=C.UTF-8']
      copy = ->(from, to) { GuestBuild.copy_step(endpoint: endpoint, name: name, tag: TAG, from: from, to: to) }
      unpack = GuestBuild.prepare_steps(endpoint: endpoint, name: name, tag: TAG, platform: PLATFORM, image: image,
                                        environment: UNPACK_ENVIRONMENT, command: UNPACK, files: tools, to: '/tmp/tools',
                                        jobs: jobs, deadline: UNPACK_DEADLINE, committed: unpacked)
      GuestBuild.container_steps(endpoint: endpoint, name: name, tag: TAG, platform: PLATFORM, image: unpacked,
                                 environment: environment, command: ['/bin/sh', '/tmp/inputs/build.sh', jobs.to_s, genode],
                                 jobs: jobs, deadline: DEADLINE, archive: archive, archive_bytes: ARCHIVE_BYTES)
                .merge(unpack: unpack,
                       copies: [copy.call(tree, genode), copy.call("#{writable}/.", genode), copy.call(inputs, '/tmp/inputs')])
    end

    # What a build for a posix run of arguments on cpus CPUs stages from erXos into the
    # container's /tmp/inputs, by path under it, sorted: the container script, and erXos's
    # Genode repository (the component's target description; its flags, PeerBench.flags
    # and MACHINE's piece_bytes; every regular file under SOURCES at its tree path under
    # the component's root/; and the run script). The build writes exactly this map and its
    # record names its digest (staged_sha256), so a boot recomputes it from the tree and
    # refuses an image staged from anything else.
    def staged_inputs(root, arguments:, cpus:)
      app = "repo/src/app/#{PROGRAM}"
      sources = SOURCES.flat_map { |path| tree_files(root, path) }
                       .to_h { |path| ["#{app}/root/#{path}", tree_file(root, path)] }
      { 'build.sh' => tree_file(root, SCRIPT), "#{app}/target.mk" => tree_file(root, TARGET),
        "#{app}/flags.mk" => "CC_OPT += #{[*PeerBench.flags(accel: deadline_accelerator), "-DERX_PEER_PIECE_BYTES=#{MACHINE.piece_bytes}u"].join(' ')}\n",
        "repo/run/#{PROGRAM}.run" => run_script(arguments: arguments, cpus: cpus), **sources }.sort.to_h
    end

    # The accelerator whose run deadline the program is built with: the image is built
    # once for MACHINE, so its alarm is the longest deadline of MACHINE's accelerators.
    def deadline_accelerator = MACHINE.accelerators.max_by { |accel| PeerBench.run_deadline(accel) }

    # The SHA-256 of a staged map: each path with its bytes' SHA-256.
    def staged_sha256(staged)
      Digest::SHA256.hexdigest(JSON.generate(staged.map { |path, bytes| [path, Digest::SHA256.hexdigest(bytes)] }))
    end

    # The tree paths of the regular files at path under root: path itself, or the files
    # beneath it, leaving out dotfiles, which no build reads.
    def tree_files(root, path)
      tree = File.join(root, path)
      return [path] unless File.directory?(tree)

      Dir.glob('**/*', base: tree).map { |name| File.join(path, name) }.reject { |name| File.directory?(File.join(root, name)) }
    end
    private_class_method :tree_files

    # The bytes of the tree file at path, which must be a regular file and not a link,
    # so nothing outside the tree reaches the image.
    def tree_file(root, path)
      name = File.join(root, path)
      raise Error, "Genode's build stages #{path}, which is not a regular file of the tree" unless
        File.file?(name) && !File.symlink?(name)

      File.binread(name)
    end
    private_class_method :tree_file

    # The build record (docs/design-bench.md, "The record"): the pins of every source,
    # the image, the tool chain's compiler, the kernel and board, the program's arguments,
    # the SHA-256 of what the build staged from erXos (staged_sha256), of the run script,
    # which holds init's configuration the boot image carries, and of the boot image; cpus
    # is the boot's CPU count the script was written for.
    def record(sources:, image:, out:, arguments:, cpus:, script:, staged_sha256:)
      {
        'sources' => sources.to_h { |source| [source.fetch('id'), source.fetch('kind') == 'git' ? source.fetch('commit') : source.fetch('sha256')] },
        'image' => image, 'platform' => PLATFORM, 'kernel' => KERNEL, 'board' => BOARD,
        'compiler' => GuestBuild.text(out, 'compiler', label: LABEL).lines.first.to_s.strip,
        'compiler_flags' => "Genode's own for this board, and erx_peer_bench's (bench/genode/target.mk)",
        'arguments' => arguments, 'cpus' => cpus, 'staged_sha256' => staged_sha256,
        'run_script_sha256' => Digest::SHA256.hexdigest(script),
        'image_sha256' => Digest::SHA256.file(File.join(out, 'image.elf')).hexdigest
      }
    end

    # Builds Genode's guest for a posix run on MACHINE's CPUs on the engine of the docker
    # context, leaving image.elf and the build record in build/genode/<cpus>cpu.
    # Returns image.elf's path.
    def build(root:, runner:, context:, jobs:)
      raise Error, 'Genode build jobs must be 1 to 64' unless jobs.is_a?(Integer) && jobs.between?(1, 64)

      cpus = MACHINE.cpus
      arguments = self.arguments
      script = run_script(arguments: arguments, cpus: cpus)
      dependencies = Dependencies.new(root: root, runner: runner, docker_context: context)
      endpoint = dependencies.local_docker_connection.fetch('endpoint')
      fetched = GenodeFetch.lock(root: root, runner: runner)
      image = dependencies.image_for(IMAGE_ID).fetch('reference')
      work = OutputDirectory.prepare(root: root, path: File.join(root, 'build/genode-work'))
      directory = Dir.mktmpdir('build-', work)
      staged = staged_inputs(root, arguments: arguments, cpus: cpus)
      inputs = stage_inputs(staged: staged, fetched: fetched, directory: directory)
      writable = File.join(directory, 'writable')
      %w[contrib depot].each do |name|
        FileUtils.mkdir_p(File.join(writable, name))
        File.chmod(0o1777, File.join(writable, name))
      end
      genode = fetched.sources.find { |source| source.fetch('id') == 'genode' }
      toolchain = fetched.sources.find { |source| source.fetch('id') == 'genode-toolchain' }.fetch('version')
      name = "erx-genode-build-#{SecureRandom.hex(8)}"
      archive = File.join(directory, 'out.tar')
      steps = plan(endpoint: endpoint, name: name, image: image, inputs: inputs, tree: fetched.fetched_tree('genode'),
                   directory: genode.fetch('directory'), writable: writable,
                   tools: stage_tools(fetched: fetched, directory: directory),
                   archive: archive, jobs: jobs, toolchain: toolchain)
      GuestBuild.execute(runner: runner, steps: steps, feeds: steps.fetch(:copies), prepare: steps.fetch(:unpack),
                         label: LABEL)
      out = File.join(directory, 'out')
      GuestBuild.unpack(archive: archive, out: out, outputs: OUTPUTS, label: LABEL)
      publish(root: root, out: out, record: record(sources: fetched.sources, image: image, out: out, arguments: arguments,
                                                         cpus: cpus, script: script,
                                                         staged_sha256: staged_sha256(staged)))
    ensure
      FileUtils.rm_rf(directory) if directory
    end

    # The container's /tmp/inputs: what staged_inputs names, and each port's archive under
    # ports/<port>/ with the name Genode's port tool asks for.
    def stage_inputs(staged:, fetched:, directory:)
      inputs = File.join(directory, 'inputs')
      staged.each do |path, bytes|
        FileUtils.mkdir_p(File.dirname(File.join(inputs, path)))
        File.binwrite(File.join(inputs, path), bytes)
      end
      fetched.sources.select { |source| GenodeFetch::PORT.match?(source.fetch('id')) }.each do |source|
        port = File.join(inputs, 'ports', source.fetch('id').delete_prefix('genode-port-'))
        FileUtils.mkdir_p(port)
        FileUtils.copy_file(fetched.fetched_file(source.fetch('id')), File.join(port, source.fetch('filename')))
      end
      inputs
    end
    private_class_method :stage_inputs

    # The host directory the unpack container's /tmp/tools is copied from: the tool
    # chain's archive as toolchain.tar.xz and each tool package as <id>.deb, each the file
    # the fetch step checked against its pinned SHA-256. Nothing of them is read or run
    # on the host.
    def stage_tools(fetched:, directory:)
      tools = File.join(directory, 'tools')
      FileUtils.mkdir_p(tools)
      FileUtils.copy_file(fetched.fetched_file('genode-toolchain'), File.join(tools, 'toolchain.tar.xz'))
      fetched.sources.select { |source| source.fetch('id').start_with?(GenodeFetch::TOOL) }.each do |source|
        FileUtils.copy_file(fetched.fetched_file(source.fetch('id')), File.join(tools, "#{source.fetch('id')}.deb"))
      end
      tools
    end
    private_class_method :stage_tools

    def publish(root:, out:, record:)
      destination = OutputDirectory.prepare(root: root, path: File.join(root, output(record.fetch('cpus'))))
      FileUtils.rm_f(Dir.glob(File.join(destination, '*')))
      FileUtils.copy_file(File.join(out, 'image.elf'), File.join(destination, 'image.elf'))
      File.write(File.join(destination, 'record.json'), JSON.pretty_generate(record) + "\n")
      File.join(destination, 'image.elf')
    end
    private_class_method :publish
  end
end
