# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require 'rbconfig'
require 'tmpdir'

# ErlangBuild.capture_eunit when the test process is stopped mid-run, as the gate's
# per-file deadline stops it: the command's whole process group ends with it, so no erl
# outlives the test file, and the file ends at once instead of waiting out the command.
class ErlangBuildCaptureTest < Minitest::Test
  FIXTURE = File.expand_path('../fixtures/erlang_build', __dir__)

  def test_a_stopped_capture_ends_the_command_group
    Dir.mktmpdir('erx-capture') do |directory|
      ready = File.join(directory, 'ready')
      # The command stands in for a nested deadline tool and its erl: gtimeout leads a
      # process group of its own, which the test file's group signal does not reach.
      child = Process.spawn(RbConfig.ruby, '-e', <<~RUBY, pgroup: true, in: File::NULL, %i[out err] => File.join(directory, 'log'))
        require #{FIXTURE.dump}
        ErlangBuild.capture_eunit('gtimeout', '-k', '10', '60', 'sh', '-c',
                                  'echo $$ > #{ready}.tmp && mv #{ready}.tmp #{ready} && exec sleep 60',
                                  stdin_data: '')
      RUBY
      inner = wait_for(ready)
      begin
        Process.kill('TERM', child)
        assert ended_within?(child, 5), 'the test process waited out its command'
        assert gone?(inner), 'the command outlived the test process'
        refute_match(/IOError/, File.read(File.join(directory, 'log')))
      ensure
        [child, inner].each { |pid| stop_group(pid) }
      end
    end
  end

  private

  def wait_for(path)
    deadline = monotonic + 60
    sleep(0.05) until File.exist?(path) || monotonic > deadline
    Integer(File.read(path))
  end

  def ended_within?(pid, seconds)
    deadline = monotonic + seconds
    loop do
      return true if Process.waitpid(pid, Process::WNOHANG)
      return false if monotonic > deadline

      sleep(0.05)
    end
  end

  def gone?(pid)
    deadline = monotonic + 2
    loop do
      Process.kill(0, pid)
      return false if monotonic > deadline

      sleep(0.05)
    end
  rescue Errno::ESRCH
    true
  end

  def stop_group(pid)
    Process.kill('KILL', -Process.getpgid(pid))
  rescue Errno::ESRCH, Errno::EPERM
    nil
  end

  def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)
end
