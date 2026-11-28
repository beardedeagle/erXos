# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require 'json'
require 'tmpdir'
require_relative '../../tools/lib/erx/genode_build'

# `tools/erx build genode` (docs/design-bench.md, "Genode's guest"): the run script erXos
# writes for Genode's run tool, the plan of docker commands (the unpack container that
# extracts the tool archives as root, then the build's container as the non-root user)
# and the order in which they run. The containers themselves run only in the build on
# the x86-64 host.
class GenodeBuildTest < Minitest::Test
  ENDPOINT = 'unix:///run/engine.sock'
  IMAGE = "example.org/image@sha256:#{'a' * 64}"
  NAME = 'erx-genode-build-1'
  # What keeps a container offline and without capabilities, spelled out here rather
  # than taken from OracleContainer::CONFINEMENT, so a flag dropped there fails too.
  WALLS = [%w[--network none], %w[--cap-drop ALL], %w[--security-opt no-new-privileges]].freeze

  def plan
    Erx::GenodeBuild.plan(endpoint: ENDPOINT, name: NAME, image: IMAGE, inputs: '/w/inputs',
                          tree: '/trees/genode', directory: 'genode-d18ee9e', writable: '/w/writable',
                          tools: '/w/tools', archive: '/w/out.tar', jobs: 8, toolchain: '25.05')
  end

  # Whether argv passes flag with value as two adjacent arguments.
  def passes?(argv, flag, value) = argv.each_cons(2).include?([flag, value])

  # The run script carries the program's arguments into init's configuration, and only
  # words: a brace or a space would end the Tcl word or the configuration's attribute.
  def test_the_run_script_gives_the_program_its_arguments_and_refuses_other_text
    script = Erx::GenodeBuild.run_script(arguments: %w[posix 2], cpus: 2)
    assert_includes script, 'build { app/erx_peer_bench }'
    assert_includes script, "\n+ affinity-space | width: 2 | height: 1\n"
    assert_includes script, "caps: 1000\n  + affinity | xpos: 0 | ypos: 0 | width: 2 | height: 1\n"
    assert_includes script, "    + libc | stdout: /dev/log | stderr: /dev/log\n    + arg | : erx_peer_bench\n    + arg | : posix\n    + arg | : 2\n-\n}"
    assert script.start_with?("create_boot_directory\n")
    assert script.end_with?("build_boot_image [build_artifacts]\n")
    ['posix }', 'a b', "x\n", '[exec]'].each do |word|
      assert_raises(Erx::Error) { Erx::GenodeBuild.run_script(arguments: [word], cpus: 1) }
    end
    [0, 9, '2'].each do |cpus|
      assert_raises(Erx::Error) { Erx::GenodeBuild.run_script(arguments: %w[posix], cpus: cpus) }
    end
  end

  # The tool archives are unpacked at the root of a first container, offline and as uid
  # 0 with no capabilities, by the image's own tar and dpkg-deb; the host only copies the
  # pinned files in, and the unpacked root is committed as the image the build starts from.
  def test_the_tools_are_unpacked_as_root_offline_and_without_capabilities
    unpack = plan.fetch(:unpack)
    create = unpack.fetch(:create).argv
    WALLS.each { |flag, value| assert passes?(create, flag, value), "the unpack container lacks #{flag} #{value}" }
    { '--user' => '0:0', '--pull' => 'never', '--platform' => 'linux/amd64', '--name' => "#{NAME}-prepare",
      '--entrypoint' => '/usr/bin/env' }.each { |flag, value| assert passes?(create, flag, value), flag }
    refute create.any? { |argument| argument.start_with?('--mount', '--volume', '-v', '--privileged', '--cap-add', '--env') }
    assert_equal IMAGE, create[create.index('/usr/bin/env') + 1]
    assert_equal Erx::GenodeBuild::UNPACK, create.last(Erx::GenodeBuild::UNPACK.size)
    assert_equal ['/w/tools/.', "#{NAME}-prepare:/tmp/tools"], unpack.fetch(:copy).argv.last(2)
    assert_equal ['docker', '--host', ENDPOINT, 'commit', "#{NAME}-prepare", "#{NAME}:prepared"], unpack.fetch(:commit).argv
    assert_equal [['docker', '--host', ENDPOINT, 'rm', '--force', "#{NAME}-prepare"],
                  ['docker', '--host', ENDPOINT, 'image', 'rm', '--force', "#{NAME}:prepared"]], unpack.fetch(:removals).map(&:argv)
  end

  # The build's container starts from the unpacked image, confined, as the non-root user,
  # under env -i with the tool chain on its path; trees reach it by copy, never by a
  # mount, and the export is the only thing streamed out.
  def test_the_build_runs_as_the_user_from_the_unpacked_image_fed_only_by_copies
    steps = plan
    create = steps.fetch(:create).argv
    WALLS.each { |flag, value| assert passes?(create, flag, value), "the build's container lacks #{flag} #{value}" }
    { '--user' => '1000:1000', '--pull' => 'never', '--platform' => 'linux/amd64', '--memory' => '16g',
      '--memory-swap' => '16g', '--entrypoint' => '/usr/bin/env' }.each do |flag, value|
      assert passes?(create, flag, value), flag
    end
    refute create.any? { |argument| argument.start_with?('--mount', '--volume', '-v', '--privileged', '--cap-add', '--env') }
    assert_equal "#{NAME}:prepared", create[create.index('/usr/bin/env') + 1]
    assert_includes create, 'PATH=/usr/local/genode/tool/25.05/bin:/usr/local/bin:/usr/bin:/bin'
    assert_equal ['/bin/sh', '/tmp/inputs/build.sh', '8', '/tmp/genode-d18ee9e'], create.last(4)
    assert_equal [['/trees/genode', "#{NAME}:/tmp/genode-d18ee9e"], ['/w/writable/.', "#{NAME}:/tmp/genode-d18ee9e"],
                  ['/w/inputs', "#{NAME}:/tmp/inputs"]], steps.fetch(:copies).map { |step| step.argv.last(2) }
    assert(steps.fetch(:copies).all? { |step| step.stdin.nil? })
    assert_equal '/w/out.tar', steps.fetch(:export).stdout
  end

  # A runner that records each command and answers an inspect with the engine's view of
  # the container it names: as created, unless held names another user for it.
  class Recorder
    attr_reader :commands

    def initialize(dir, held: {})
      @dir = dir
      @held = held
      @commands = []
    end

    def run(argv, name:, **)
      @commands << argv
      log = File.join(@dir, "#{name}.log")
      File.write(log, JSON.generate(view(argv[argv.index('inspect') + 3]))) if argv.include?('inspect')
      { 'log' => log }
    end

    def view(container)
      user = @held.fetch(container) { container.end_with?('-prepare') ? '0:0' : '1000:1000' }
      { 'HostConfig' => { 'NetworkMode' => 'none', 'Init' => true, 'Privileged' => false, 'CapDrop' => ['ALL'],
                          'CapAdd' => nil, 'SecurityOpt' => ['no-new-privileges'], 'IpcMode' => 'private',
                          'CgroupnsMode' => 'private', 'PidMode' => '', 'UsernsMode' => '', 'Devices' => [], 'Binds' => nil },
        'Config' => { 'User' => user }, 'Mounts' => [] }
    end
  end

  def execute(runner, steps)
    Erx::GuestBuild.execute(runner: runner, steps: steps,
                            feeds: steps.fetch(:copies), prepare: steps.fetch(:unpack), label: 'a build')
  end

  # The unpack container is created, checked, fed, run and committed before the build's
  # container exists; both containers and the committed image are always removed.
  def test_the_unpack_runs_and_is_committed_before_the_build_and_everything_is_removed
    Dir.mktmpdir do |dir|
      runner = Recorder.new(dir)
      steps = plan
      execute(runner, steps)
      unpack = steps.fetch(:unpack)
      assert_equal [unpack.fetch(:create), unpack.fetch(:inspect), unpack.fetch(:copy), unpack.fetch(:start), unpack.fetch(:commit),
                    steps.fetch(:create), steps.fetch(:inspect), *steps.fetch(:copies), steps.fetch(:start),
                    steps.fetch(:export)].map(&:argv) +
                   [['docker', '--host', ENDPOINT, 'rm', '--force', NAME], *unpack.fetch(:removals).map(&:argv)],
                   runner.commands
    end
  end

  # A removal that fails does not keep the others from running, and it fails a build
  # that otherwise succeeded.
  def test_a_failed_removal_still_runs_the_others_and_fails_the_build
    Dir.mktmpdir do |dir|
      runner = Recorder.new(dir)
      def runner.run(argv, name:, **)
        result = super
        raise Erx::Error, 'engine gone' if name == 'genode-build-remove'

        result
      end
      steps = plan
      assert_raises(Erx::Error) { execute(runner, steps) }
      assert_equal steps.fetch(:unpack).fetch(:removals).map(&:argv), runner.commands.last(2)
    end
  end

  # An unpack container the engine does not hold as created (here one running as the
  # build's user) is refused before anything is copied in, and still removed.
  def test_an_unpack_container_held_otherwise_is_refused_and_removed
    Dir.mktmpdir do |dir|
      runner = Recorder.new(dir, held: { "#{NAME}-prepare" => '1000:1000' })
      steps = plan
      assert_raises(Erx::Error) { execute(runner, steps) }
      unpack = steps.fetch(:unpack)
      assert_equal [unpack.fetch(:create).argv, unpack.fetch(:inspect).argv, ['docker', '--host', ENDPOINT, 'rm', '--force', NAME],
                    *unpack.fetch(:removals).map(&:argv)], runner.commands
    end
  end

  # The record names the boot image and the configuration it was made from by SHA-256,
  # and refuses a compiler line the container wrote with control bytes.
  def test_the_record_names_the_image_and_configuration
    Dir.mktmpdir do |out|
      File.write(File.join(out, 'image.elf'), 'ELF')
      File.write(File.join(out, 'compiler'), "genode-aarch64-gcc (GCC) 14.2.0\n")
      record = Erx::GenodeBuild.record(sources: [{ 'id' => 'genode', 'kind' => 'git', 'commit' => 'c' * 40 }],
                                       image: IMAGE, out: out, arguments: %w[posix 1], cpus: 1,
                                       script: Erx::GenodeBuild.run_script(arguments: %w[posix 1], cpus: 1),
                                       staged_sha256: 'd' * 64)
      assert_equal Digest::SHA256.hexdigest('ELF'), record.fetch('image_sha256')
      assert_equal Digest::SHA256.hexdigest(Erx::GenodeBuild.run_script(arguments: %w[posix 1], cpus: 1)), record.fetch('run_script_sha256')
      assert_equal 'genode-aarch64-gcc (GCC) 14.2.0', record.fetch('compiler')
      assert_equal 'd' * 64, record.fetch('staged_sha256')
      assert_equal({ 'genode' => 'c' * 40 }, record.fetch('sources'))
      File.write(File.join(out, 'compiler'), "gcc\e[31m\n")
      assert_raises(Erx::Error) { Erx::GenodeBuild.record(sources: [], image: IMAGE, out: out, arguments: [], cpus: 1, script: '', staged_sha256: '') }
    end
  end

  # What a build stages is one map: the script, the target description, the flags, the
  # run script for its arguments and CPUs, and the source files under the component's
  # root/; its digest follows any of them, and a link in the tree is refused.
  def test_the_staged_inputs_are_one_map
    root = File.expand_path('../..', __dir__)
    staged = Erx::GenodeBuild.staged_inputs(root, arguments: %w[posix 4 unpinned], cpus: 4)
    app = 'repo/src/app/erx_peer_bench'
    assert_equal staged.keys.sort, staged.keys
    assert_equal [], ['build.sh', "#{app}/target.mk", "#{app}/flags.mk", 'repo/run/erx_peer_bench.run',
                      "#{app}/root/bench/peer/erx_peer_bench.c", "#{app}/root/test/guest/bench/bench_clock.h",
                      "#{app}/root/liberx/backend/core/mem.h"] - staged.keys
    assert_equal Erx::GenodeBuild.run_script(arguments: %w[posix 4 unpinned], cpus: 4), staged.fetch('repo/run/erx_peer_bench.run')
    other = Erx::GenodeBuild.staged_inputs(root, arguments: %w[posix 2 unpinned], cpus: 2)
    refute_equal Erx::GenodeBuild.staged_sha256(staged), Erx::GenodeBuild.staged_sha256(other)
    Dir.mktmpdir do |tree|
      [Erx::GenodeBuild::SCRIPT, Erx::GenodeBuild::TARGET, 'liberx/backend/core/mem.h', 'test/guest/bench/a.h'].each do |path|
        FileUtils.mkdir_p(File.join(tree, File.dirname(path)))
        File.write(File.join(tree, path), path)
      end
      FileUtils.mkdir_p(File.join(tree, 'bench/peer'))
      File.symlink('/etc/hosts', File.join(tree, 'bench/peer/hosts.c'))
      assert_raises(Erx::Error) { Erx::GenodeBuild.staged_inputs(tree, arguments: %w[posix 4], cpus: 4) }
    end
  end
end
