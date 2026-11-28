# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'rubygems/package'
require_relative 'dependencies'
require_relative 'error'
require_relative 'json_input'
require_relative 'oracle_container'

module Erx
  # What the container builds of the comparison guests share (docs/design-bench.md, "L4Re's
  # guest" and "Genode's guest"): a guest's build runs its own build system inside a
  # container the oracle's confinement flags create, as the non-root user USER, on an
  # engine reached by its local UNIX socket, and only an archive of its outputs comes back.
  # A build whose tools must sit at the image's root (Genode's) first prepares them in a
  # container of its own, under the same flags but as ROOT, and its build's container
  # starts from the image that container's root is committed as (prepare_steps). This
  # module owns the docker commands of each container, the check of each created
  # container, the reader of the exported archive and the removal of the containers and
  # the image; L4ReBuild and GenodeBuild each own their plan, inputs and build record.
  module GuestBuild
    USER = '1000:1000'
    # The user a preparing container runs as: uid 0, holding no capability, since the
    # confinement flags drop them all and forbid gaining any.
    ROOT = '0:0'

    # One docker command of a build: its run name, arguments, deadline, the most bytes it
    # may write (Runner's output_limit), the path its standard output goes to and the path
    # its standard input comes from.
    Step = Data.define(:name, :argv, :deadline, :limit, :stdout, :stdin) do
      def initialize(name:, argv:, deadline: 600, limit: nil, stdout: nil, stdin: nil) = super
    end

    # The most bytes a build's attached run may log.
    RUN_LOG_BYTES = 64 << 20

    module_function

    # The docker commands every guest build runs on the engine at endpoint, each named
    # "<tag>-<step>": the container name's create (as USER), inspect, start and removal
    # (container), and the stream of its /tmp/out to archive as a tar of at most
    # archive_bytes.
    def container_steps(endpoint:, name:, tag:, platform:, image:, environment:, command:, jobs:, deadline:,
                        archive:, archive_bytes:)
      docker = ['docker', '--host', endpoint]
      container(docker, name: name, tag: tag, platform: platform, image: image, user: USER, environment: environment,
                        command: command, jobs: jobs, deadline: deadline)
        .merge(export: Step.new(name: "#{tag}-export", argv: [*docker, 'cp', "#{name}:/tmp/out", '-'],
                                limit: archive_bytes, stdout: archive))
    end

    # The docker commands of a build's preparation on the engine at endpoint, each named
    # "<tag>-prepare-<step>": the container "<name>-prepare" (container) from image as
    # ROOT, the copy of the host directory files into its new directory to, and the commit
    # of its root, once command ran, as the image committed, from which the build's
    # container is created; with the removal of that image after the container's own.
    def prepare_steps(endpoint:, name:, tag:, platform:, image:, environment:, command:, files:, to:, jobs:,
                      deadline:, committed:)
      docker = ['docker', '--host', endpoint]
      prepare = "#{name}-prepare"
      steps = container(docker, name: prepare, tag: "#{tag}-prepare", platform: platform, image: image, user: ROOT,
                                environment: environment, command: command, jobs: jobs, deadline: deadline)
      steps.merge(copy: Step.new(name: "#{tag}-prepare-copy", argv: [*docker, 'cp', "#{files}/.", "#{prepare}:#{to}"],
                                 deadline: 1800),
                  commit: Step.new(name: "#{tag}-prepare-commit", argv: [*docker, 'commit', prepare, committed],
                                   deadline: 1800),
                  removals: [*steps.fetch(:removals),
                             Step.new(name: "#{tag}-prepare-remove-image",
                                      argv: [*docker, 'image', 'rm', '--force', committed], deadline: 120)])
    end

    # The steps of the container name: its user; its create from image for platform,
    # confined, as user, with jobs CPUs and twice that many GiB, starting command under
    # env -i with only environment and a deadline; its inspect; its attached start; and
    # its removal.
    def container(docker, name:, tag:, platform:, image:, user:, environment:, command:, jobs:, deadline:)
      memory = "#{2 * jobs}g"
      {
        user: user,
        create: Step.new(name: "#{tag}-create", argv: [
          *docker, 'create', '--pull', 'never', '--platform', platform, '--name', name,
          *OracleContainer::CONFINEMENT, '--user', user, '--workdir', '/tmp', '--pids-limit', '4096',
          '--cpus', jobs.to_s, '--memory', memory, '--memory-swap', memory,
          '--entrypoint', '/usr/bin/env', image, '-i', *environment,
          '/usr/bin/timeout', '-k', '10', deadline.to_s, *command
        ]),
        inspect: Step.new(name: "#{tag}-inspect", argv: [*docker, 'inspect', '--type', 'container', name,
                                                          '--format', '{{json .}}'], limit: 1 << 20),
        start: Step.new(name: "#{tag}-run", argv: [*docker, 'start', '--attach', name], deadline: deadline + 60,
                        limit: RUN_LOG_BYTES),
        removals: [Step.new(name: "#{tag}-remove", argv: [*docker, 'rm', '--force', name], deadline: 120)]
      }
    end
    private_class_method :container

    # A docker cp into the container name from a host path.
    def copy_step(endpoint:, name:, tag:, from:, to:)
      Step.new(name: "#{tag}-copy", argv: ['docker', '--host', endpoint, 'cp', from, "#{name}:#{to}"])
    end

    # Runs a build's steps (container_steps, with feeds the copies into its container),
    # after prepare (prepare_steps) when the build has one: brings up each container
    # (bring_up), commits the prepared root and exports the build's outputs. It always
    # runs every removal, the build's container first, also on an interrupt; a failed
    # removal raises only when nothing else propagates.
    def execute(runner:, steps:, feeds:, label:, prepare: nil)
      if prepare
        bring_up(runner, prepare, feeds: [prepare.fetch(:copy)], label: "#{label}'s preparation")
        run(runner, prepare.fetch(:commit))
      end
      bring_up(runner, steps, feeds: feeds, label: label)
      run(runner, steps.fetch(:export))
    ensure
      failures = [*steps.fetch(:removals), *prepare&.fetch(:removals)].filter_map { |step| removal_failure(runner, step) }
      raise failures.first if $!.nil? && failures.any?
    end

    # Creates the container of steps, refuses it unless check_container holds for its
    # user, copies feeds into it and runs it.
    def bring_up(runner, steps, feeds:, label:)
      run(runner, steps.fetch(:create))
      log = run(runner, steps.fetch(:inspect)).fetch('log')
      check_container(JsonInput.parse(File.binread(log), max_bytes: 1 << 20, label: "#{label} container"),
                      user: steps.fetch(:user), label: label)
      feeds.each { |step| run(runner, step) }
      run(runner, steps.fetch(:start))
    end
    private_class_method :bring_up

    def run(runner, step)
      runner.run(step.argv, name: step.name, deadline: step.deadline, env: Dependencies::DOCKER_ENVIRONMENT,
                            output_limit: step.limit, stdout: step.stdout, stdin: step.stdin)
    end

    # Refuses the created container unless the engine holds it as created: offline, with
    # an init and private IPC, cgroup, process and user namespaces, no capability,
    # privilege, device or mount, as user. An engine or daemon setting that dropped a flag
    # would otherwise go unseen. label names the build.
    def check_container(value, user:, label:)
      host = value.is_a?(Hash) ? value['HostConfig'] : nil
      config = value.is_a?(Hash) ? value['Config'] : nil
      confined = host.is_a?(Hash) && config.is_a?(Hash) && host['NetworkMode'] == 'none' &&
                 host['Init'] == true && host['Privileged'] == false && host['CapDrop'] == ['ALL'] &&
                 [nil, []].include?(host['CapAdd']) && host['SecurityOpt'] == ['no-new-privileges'] &&
                 host['IpcMode'] == 'private' && host['CgroupnsMode'] == 'private' && host['PidMode'] == '' &&
                 host['UsernsMode'] == '' && [nil, []].include?(host['Devices']) &&
                 [nil, []].include?(host['Binds']) && value['Mounts'] == [] && config['User'] == user
      raise Error, "the engine does not hold #{label} container as created (offline, unprivileged, unmounted)" unless confined
    end

    # The text output name of out, refused unless it is printable ASCII lines: the
    # container wrote it, and the record and the terminal show it.
    def text(out, name, label:)
      bytes = File.binread(File.join(out, name))
      raise Error, "#{label} exported #{name} with bytes other than printable ASCII lines" unless
        bytes.match?(/\A[\t\n -~]*\z/n)

      bytes.force_encoding(Encoding::US_ASCII)
    end

    # Writes outputs (name => most bytes) from archive, the tar docker cp streamed of
    # /tmp/out, into the new directory out, once the whole archive is read and checked.
    def unpack(archive:, out:, outputs:, label:)
      files = read_outputs(archive, outputs: outputs, label: label)
      Dir.mkdir(out, 0o700)
      files.each { |name, bytes| File.binwrite(File.join(out, name), bytes) }
    end

    # The outputs archive holds, as name => bytes. The container wrote it, so it is refused
    # unless it holds the directory out and exactly outputs in it, each a regular file
    # within its bound with all its bytes present, and ends in tar's zero block: no link,
    # device, extended header, other name or truncated archive is accepted.
    def read_outputs(archive, outputs:, label:)
      File.open(archive, 'rb') do |io|
        files = Gem::Package::TarReader.new(io).filter_map do |entry|
          path = entry.full_name
          next if entry.directory? && path.delete_suffix('/') == 'out'

          name = path.delete_prefix('out/')
          bound = entry.header.typeflag == '0' && path == "out/#{name}" && outputs[name]
          raise Error, "#{label} exported an entry other than out/ and its regular files within their bounds" unless
            bound && entry.header.size <= bound

          bytes = entry.read.to_s
          raise Error, "#{label} exported a truncated archive" unless bytes.bytesize == entry.header.size

          [name, bytes]
        end
        raise Error, "#{label} exported an archive without tar's end" unless ended?(io)
        raise Error, "#{label} exported #{files.size} outputs, not once each of #{outputs.keys.join(', ')}" unless
          files.map(&:first).sort == outputs.keys.sort

        files.to_h
      end
    rescue Gem::Package::Error
      raise Error, "#{label} exported an archive that is not a tar"
    end
    private_class_method :read_outputs

    # Whether the reader stopped at tar's zero block, not at the end of a cut archive.
    def ended?(io) = io.pos >= 512 && io.pread(512, io.pos - 512) == "\0".b * 512
    private_class_method :ended?

    # Runs a removal step, returning its Error instead of raising it, so every removal
    # runs; nil when it succeeds.
    def removal_failure(runner, step)
      run(runner, step)
      nil
    rescue Error => e
      e
    end
    private_class_method :removal_failure
  end
end
