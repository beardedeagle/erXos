# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require 'rbconfig'
require 'tmpdir'
# Required here too, so build/gen is brought up to date under this file's deadline and
# the child's own require finds nothing to do.
require_relative '../fixtures/erlang_build'

# ErlangBuild.capture_eunit when the test process is stopped mid-run, as the gate's
# per-file deadline stops it: the command's whole process group ends with it, so no erl
# outlives the test file, and the file ends at once instead of waiting out the command.
class ErlangBuildCaptureTest < Minitest::Test
  FIXTURE = File.expand_path('../fixtures/erlang_build', __dir__)
  # The child, given the fixture and the ready file's path: a test process whose capture
  # stands in for a nested deadline tool and its erl. gtimeout leads a process group of
  # its own, which a signal to the test process's group does not reach. The command
  # writes its pid, as sh's $$, to the ready file once it runs.
  CHILD = <<~'RUBY'
    require ARGV.fetch(0)
    ErlangBuild.capture_eunit('gtimeout', '-k', '10', '60', 'sh', '-c',
                              'echo $$ > "$1.tmp" && mv "$1.tmp" "$1" && exec sleep 60', 'sh', ARGV.fetch(1),
                              stdin_data: '')
  RUBY

  def test_a_stopped_capture_ends_the_command_group
    Dir.mktmpdir('erx-capture') do |directory|
      ready = File.join(directory, 'ready')
      log = File.join(directory, 'log')
      child = Process.spawn(RbConfig.ruby, '-e', CHILD, FIXTURE, ready, in: File::NULL, %i[out err] => log)
      @child_reaped = false
      command_group = nil
      begin
        command_group = command_group_of(read_ready_pid(ready, child, log))
        Process.kill('TERM', child)
        assert ended_within?(child, 5), 'the test process waited out its command'
        assert group_gone?(command_group), 'the command outlived the test process'
        command_group = nil
        refute_match(/IOError/, File.read(log))
      ensure
        # Only what is known to be ours and alive: a reaped pid may name another process.
        signal('KILL', -command_group) if command_group
        unless @child_reaped
          signal('KILL', child)
          Process.waitpid(child)
        end
      end
    end
  end

  private

  # The command's pid once it has written it; fails, naming the child's log, when the
  # child ends first or a minute passes.
  def read_ready_pid(path, child, log)
    deadline = monotonic + 60
    until File.exist?(path)
      flunk("the child ended before its command ran: #{File.read(log)}") if reaped?(child)
      flunk('the command never ran') if monotonic > deadline
      sleep(0.05)
    end
    Integer(File.read(path))
  end

  # Read while the command is known to run, so the group is still the command's.
  def command_group_of(pid) = Process.getpgid(pid)

  # Reaps the child if it has ended, and remembers that it did, so cleanup never
  # signals a pid that may name another process by then.
  def reaped?(child)
    @child_reaped ||= !Process.waitpid(child, Process::WNOHANG).nil?
  end

  def ended_within?(child, seconds)
    deadline = monotonic + seconds
    loop do
      return true if reaped?(child)
      return false if monotonic > deadline

      sleep(0.05)
    end
  end

  def group_gone?(group)
    deadline = monotonic + 2
    loop do
      Process.kill(0, -group)
      return false if monotonic > deadline

      sleep(0.05)
    end
  rescue Errno::ESRCH, Errno::EPERM
    true
  end

  def signal(name, target)
    Process.kill(name, target)
  rescue Errno::ESRCH, Errno::EPERM
    nil
  end

  def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)
end
