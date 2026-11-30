# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require 'rbconfig'
require_relative '../../tools/lib/erx/runner'

class RunnerTest < Minitest::Test
  def test_log_creation_does_not_follow_a_linked_build_branch
    Dir.mktmpdir do |temporary|
      project = File.join(temporary, 'project')
      outside = File.join(temporary, 'outside')
      FileUtils.mkdir_p([project, outside])
      File.write(File.join(outside, 'sentinel'), 'unchanged')
      File.symlink(outside, File.join(project, 'build'))
      begin
        Erx::Runner.new(owner_root: project, log_dir: File.join(project, 'build/logs'))
      rescue Erx::Error
        # Refusal must happen before any write through the linked branch.
      end
      assert_equal ['sentinel'], Dir.children(outside)
    end
  end

  def setup
    @directory = Dir.mktmpdir('erx-runner-')
    @runner = Erx::Runner.new(owner_root: @directory, log_dir: @directory)
  end

  def teardown
    FileUtils.remove_entry(@directory)
  end

  def ruby(source, **options)
    @runner.run([RbConfig.ruby, '-e', source], name: 'fixture',
                deadline: 3, **options)
  end

  def test_closed_stdin_and_preserved_arguments
    result = ruby('abort unless STDIN.read.empty?; print ARGV.inspect',
                  env: { 'ERX_TEST' => 'safe' })
    assert_equal 'succeeded', result.fetch('state')
    assert_equal '[]', File.read(result.fetch('log'))
    assert_equal 0o600, File.stat(result.fetch('log')).mode & 0o777
  end

  # Seeded fault: spawn without unsetenv_others, so the caller's variable leaks.
  def test_a_cleared_environment_holds_only_what_the_caller_names
    ENV['ERX_RUNNER_LEAK'] = 'leaked'
    result = ruby('print ENV.keys.grep(/\AERX_/).sort.inspect',
                  env: { 'PATH' => ENV.fetch('PATH'), 'ERX_NAMED' => '1' }, clear_env: true)
    assert_equal '["ERX_NAMED"]', File.read(result.fetch('log'))
  ensure
    ENV.delete('ERX_RUNNER_LEAK')
  end

  def test_no_shell_interpretation
    argument = '$(touch SHOULD_NOT_EXIST); `false`'
    result = @runner.run([RbConfig.ruby, '-e', 'print ARGV.fetch(0)', argument],
                         name: 'literal', deadline: 3, chdir: @directory)
    assert_equal argument, File.read(result.fetch('log'))
    refute File.exist?(File.join(@directory, 'SHOULD_NOT_EXIST'))
  end

  def test_failure_retains_evidence
    error = assert_raises(Erx::CommandError) { ruby('warn "failed"; exit 7') }
    assert_equal 7, error.result.fetch('exit_status')
    assert_equal 'failed', error.result.fetch('state')
    report = JSON.parse(File.read(error.result.fetch('report')))
    assert_equal error.result, report
  end

  def test_output_limit_is_enforced_by_the_child_before_oversized_writes
    error = assert_raises(Erx::CommandError) do
      ruby('STDOUT.sync = true; 100.times { STDOUT.write("x" * 1024) }',
            output_limit: 4096, chdir: @directory)
    end
    assert_equal 'failed', error.result.fetch('state')
    assert_operator File.size(error.result.fetch('log')), :<=, 4096
    assert_equal 4096, JSON.parse(File.read(error.result.fetch('report'))).fetch('output_limit_bytes')
    assert_empty Dir.glob(File.join(@directory, 'core*'))
  end

  def test_output_limited_commands_cannot_create_core_files
    result = ruby('print Process.getrlimit(Process::RLIMIT_CORE).inspect', output_limit: 4096)
    assert_equal '[0, 0]', File.read(result.fetch('log'))
  end

  def test_output_limit_does_not_raise_an_inherited_file_size_limit
    source = <<~RUBY
      Process.setrlimit(Process::RLIMIT_FSIZE, 8192, 8192)
      require #{File.expand_path('../../tools/lib/erx/runner', __dir__).dump}
      runner = Erx::Runner.new(owner_root: #{@directory.dump}, log_dir: #{File.join(@directory, 'nested').dump})
      begin
        runner.run([#{RbConfig.ruby.dump}, '-e', 'STDOUT.sync=true; 100.times { STDOUT.write("x" * 1024) }'],
                   name: 'inherited-limit', deadline: 2, output_limit: 65536)
      rescue Erx::CommandError => error
        print error.result.fetch('output_limit_bytes')
      end
    RUBY
    result = ruby(source, chdir: @directory)
    assert_equal '8192', File.read(result.fetch('log'))
  end

  def test_timeout_exit_code_without_deadline_is_failure
    error = assert_raises(Erx::CommandError) { ruby('exit 124') }
    assert_equal 'failed', error.result.fetch('state')
  end

  def test_timeout_is_an_error
    error = assert_raises(Erx::CommandError) do
      @runner.run([RbConfig.ruby, '-e', 'sleep 20'], name: 'timeout', deadline: 1)
    end
    assert_equal 'timed_out', error.result.fetch('state')
    # Killed at its deadline, not run to its end: short of the child's 20 s, not a speed bound.
    assert_operator error.result.fetch('elapsed_seconds'), :<, 15
  end

  # A command that outlives its TERM is KILLed with its whole process group, the deadline
  # tool among them, so the runner sees the tool end by SIGKILL rather than exit 137.
  def test_timeout_past_the_grace_is_an_error
    error = assert_raises(Erx::CommandError) do
      # Long enough for ruby to set its trap before the TERM, on a loaded host too.
      @runner.run([RbConfig.ruby, '--disable-gems', '-e', 'trap("TERM") {}; sleep 30'],
                  name: 'timeout-killed', deadline: 3)
    end
    assert_equal 'timed_out', error.result.fetch('state')
    assert_equal Signal.list.fetch('KILL'), error.result.fetch('signal')
  end

  def test_success_predicate_stops_guest
    result = ruby('STDOUT.sync = true; puts "banner"; sleep 20',
                  success: ->(path) { File.read(path).include?("banner\n") })
    assert_equal 'succeeded', result.fetch('state')
    assert_operator result.fetch('elapsed_seconds'), :<, 3
  end

  def test_descendant_is_killed_after_parent_exits
    marker = File.join(@directory, 'survivor')
    source = "fork { trap('TERM') {}; sleep 0.7; File.write(ARGV[0], 'alive') }; exit! 0"
    @runner.run([RbConfig.ruby, '-e', source, marker], name: 'descendant', deadline: 3)
    sleep 0.8
    refute File.exist?(marker), 'child survived completion of its command'
  end

  def test_callback_failure_cleans_up
    assert_raises(RuntimeError) do
      ruby('sleep 20', success: ->(_path) { raise 'fixture failure' })
    end
    report = JSON.parse(File.read(Dir.glob(File.join(@directory, '*.json')).fetch(0)))
    assert_equal 'cancelled', report.fetch('state')
  end

  def test_missing_tool_has_diagnostic
    runner = Erx::Runner.new(owner_root: @directory, log_dir: @directory, timeout_program: '/nonexistent/gtimeout')
    error = assert_raises(Erx::Error) do
      runner.run(['true'], name: 'missing', deadline: 1)
    end
    assert_match(/missing tool/, error.message)
  end

  # A writer feeds the command through a pipe, here with a pause between lines.
  def test_a_writer_feeds_the_commands_standard_input
    writer = lambda do |pipe|
      pipe.write("one\n")
      sleep 0.1
      pipe.write("two\n")
    end
    result = ruby("print STDIN.read.upcase", stdin: writer)
    assert_equal "ONE\nTWO\n", File.read(result.fetch("log"))
  end

  # The command ends while the writer still waits: the writer is stopped and the
  # run neither hangs nor fails.
  def test_a_writer_still_waiting_when_the_command_ends_is_stopped
    reached = false
    writer = lambda do |pipe|
      pipe.write("go\n")
      sleep 30
      reached = true
    end
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    result = ruby("STDIN.gets; exit 0", stdin: writer)
    assert_equal "succeeded", result.fetch("state")
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 3
    refute reached
  end

  # A command that stops reading is a broken pipe for the writer, not a failure.
  def test_a_command_that_stops_reading_is_no_writer_failure
    writer = ->(pipe) { loop { pipe.write("x" * 4096) } }
    result = ruby("exit 0", stdin: writer)
    assert_equal "succeeded", result.fetch("state")
  end

  # An OS error in the writer is the tool failing, not the command: a typed
  # Erx::Error that is no CommandError, with the command cleaned up.
  def test_a_writer_that_fails_raises_a_tool_error_not_a_command_error
    writer = ->(_pipe) { raise Errno::EIO }
    error = assert_raises(Erx::Error) { ruby("STDIN.read", stdin: writer) }
    refute_kind_of Erx::CommandError, error
    assert_match(/standard input writer failed/, error.message)
    report = JSON.parse(File.read(Dir.glob(File.join(@directory, "*.json")).fetch(0)))
    refute_equal "running", report.fetch("state")
  end

  def test_standard_input_is_a_path_or_a_writer
    assert_raises(Erx::Error) { ruby("exit", stdin: 5) }
  end

  # A writer that ends in an error no StandardError covers (exit, a ScriptError)
  # still gets the command cleaned up and its report finished.
  def test_a_writer_that_exits_leaves_no_running_report
    writer = ->(_pipe) { exit 3 }
    assert_raises(Erx::Error) { ruby("STDIN.read", stdin: writer) }
    report = JSON.parse(File.read(Dir.glob(File.join(@directory, "*.json")).fetch(0)))
    refute_equal "running", report.fetch("state")
  end

  # The writer failure comes ahead of the command failure it may have caused.
  def test_a_writer_failure_takes_precedence_over_a_failed_command
    writer = ->(_pipe) { raise Errno::EIO }
    error = assert_raises(Erx::Error) { ruby("exit 3", stdin: writer) }
    refute_kind_of Erx::CommandError, error
  end

  def test_invalid_deadline_and_name
    assert_raises(Erx::Error) { ruby('exit', deadline: 0) }
    assert_raises(Erx::Error) { ruby('exit', name: '../escape') }
    assert_raises(Erx::Error) { ruby('exit', name: '.hidden') }
  end

  # A fetch names its run after the source's id, and an id may hold a dot, as a Debian
  # package's name does (genode-tool-tcl8.6).
  def test_a_run_may_be_named_after_a_dotted_source_id
    assert_equal 'succeeded', ruby('exit', name: 'fetch-genode-tool-tcl8.6').fetch('state')
  end

  def test_terminal_escapes_controls_and_unicode
    assert_equal 'safe\\u{1b}\\u{a}\\u{202e}\\u{fffd}',
                 Erx::Terminal.escape("safe\e\n\u202e\xff".b)
  end
end
