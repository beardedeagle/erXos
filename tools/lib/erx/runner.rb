# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'fileutils'
require 'json'
require 'time'
require_relative 'error'
require_relative 'output_directory'
require_relative 'process_group'

module Erx
  # All child output stays in logs. Diagnostics quote paths through Terminal.
  module Terminal
    def self.escape(value)
      value.to_s.dup.force_encoding(Encoding::UTF_8).scrub
           .each_codepoint.map do |point|
        if point.between?(0x20, 0x7e)
          point.chr
        else
          format('\\u{%x}', point)
        end
      end.join
    end

    def self.puts(value)
      $stderr.puts(escape(value))
    end
  end

  class CommandError < Error
    attr_reader :result

    def initialize(result)
      @result = result
      super("command #{result.fetch('state')}; log: #{result.fetch('log')}")
    end
  end

  class Runner
    # The wait between looks at a running command starts at FIRST_POLL_SECONDS and doubles
    # up to POLL_SECONDS, so a short command, as most compiles are, costs no idle 50 ms.
    FIRST_POLL_SECONDS = 0.001
    POLL_SECONDS = 0.05
    PROGRESS_SECONDS = 30
    # The deadline tool's wait between its TERM and its KILL (gtimeout -k).
    KILL_GRACE_SECONDS = 10
    # A command's name, which names its log and report files.
    COMMAND_NAME = /\A[a-z0-9][a-z0-9_.-]*\z/.freeze

    # The located deadline tool, for a caller that spawns its own child (BenchBoot) and
    # wraps it the same way.
    attr_reader :timeout_program

    # timeout_program, the deadline tool every command runs under, is found once on this
    # process's PATH, so a command's own environment (a build's constructed PATH) cannot
    # change or hide it. A name not found there is kept, and running it then fails.
    def initialize(owner_root:, log_dir:, timeout_program: 'gtimeout')
      @log_dir = OutputDirectory.prepare(root: owner_root, path: log_dir)
      @timeout_program = locate(timeout_program)
    end

    # Success predicates are for a persistent guest whose transcript is done.
    # They receive only a log path and must never print its untrusted contents.
    # output_limit is for read-only tools: the child file-size limit also caps
    # any other regular file they write, and disables their core dumps.
    # The command reads standard input from stdin, a path or a writer, or from
    # the null device. A writer is a callable that receives the write end of a
    # pipe to the command, on a thread of its own; the pipe closes when the writer
    # returns or the command ends, and a command that stops reading is no failure,
    # as in a shell pipeline. A writer still running when the command ends, or when
    # the success or cancelled predicate ends the run, is killed where it stands. A
    # writer that fails raises Error once the command is cleaned up, ahead of the
    # command's own failure; the command meanwhile reads end of file. The command writes standard output to stdout, a path
    # it creates owner-only or truncates, or to the log with its standard error. The command
    # inherits this process's environment with env applied, or with clear_env
    # only env, which must then name PATH for the command to be found.
    def run(argv, name:, deadline:, chdir: Dir.pwd, env: {}, clear_env: false, success: nil, cancelled: nil,
            output_limit: nil, stdin: nil, stdout: nil)
      validate(argv, name: name, deadline: deadline)
      unless output_limit.nil? || (output_limit.is_a?(Integer) && output_limit.between?(1, 1 << 40))
        raise Error, 'output limit must be a positive byte count at most 1 TiB'
      end
      raise Error, 'a command\'s standard input is a path or a writer' unless stdin.nil? || stdin.respond_to?(:call) || path?(stdin)
      raise Error, 'a command\'s standard output is a path' unless stdout.nil? || path?(stdout)
      file_limit = [output_limit, *Process.getrlimit(Process::RLIMIT_FSIZE)].min if output_limit
      record = reserve_record(name, argv: argv, deadline: deadline)
      record['output_limit_bytes'] = file_limit if output_limit
      started = monotonic
      pid = nil
      status = nil
      feed = nil
      reader = nil
      sink = nil
      feed_error = nil
      next_progress = started + PROGRESS_SECONDS
      poll = FIRST_POLL_SECONDS

      begin
        File.open(record.fetch('log'), 'wb') do |log|
          output = stdout ? [stdout, File::WRONLY | File::CREAT | File::TRUNC, 0o600] : log
          reader, sink = IO.pipe if stdin.respond_to?(:call)
          spawn_options = { chdir: chdir, in: reader || stdin || File::NULL, out: output, err: log,
                            pgroup: true, close_others: true, unsetenv_others: clear_env }
          if output_limit
            spawn_options.merge!(rlimit_fsize: [file_limit, file_limit], rlimit_core: [0, 0])
          end
          pid = Process.spawn(env, @timeout_program, '-k', KILL_GRACE_SECONDS.to_s,
                              deadline.to_s, *argv, **spawn_options)
          reader&.close
          feed = start_feed(stdin, sink) if sink
          record['pid'] = pid
          save(record)
          loop do
            waited = Process.waitpid2(pid, Process::WNOHANG)
            if waited
              status = waited.last
              record['state'] = classify(status, elapsed: monotonic - started, deadline: deadline)
              break
            end
            if success && success.call(record.fetch('log'))
              record['state'] = 'succeeded'
              break
            end
            if cancelled && cancelled.call
              record['state'] = 'cancelled'
              break
            end
            if monotonic >= next_progress
              progress(record, monotonic - started)
              next_progress += PROGRESS_SECONDS
            end
            sleep(poll)
            poll = [poll * 2, POLL_SECONDS].min
          end
        end
      rescue Errno::ENOENT => error
        record['state'] = 'setup_error'
        raise Error, "missing tool or working directory: #{error.message}"
      ensure
        original_error = $!
        begin
          record['state'] = 'cancelled' if record['state'] == 'running'
          ProcessGroup.terminate(pid) if pid
          feed_error = stop_feed(feed, reader, sink)
          record['elapsed_seconds'] = monotonic - started
          record['exit_status'] = status&.exitstatus
          record['signal'] = status&.termsig
          save(record)
        rescue StandardError => cleanup_error
          # A cleanup failure must not hide the command's original failure.
          raise Error, "command cleanup failed: #{cleanup_error.message}" unless original_error
          Terminal.puts("command cleanup failed: #{cleanup_error.message}")
        end
      end

      raise Error, "standard input writer failed: #{feed_error.class}: #{feed_error.message}" if feed_error
      raise CommandError, record unless record['state'] == 'succeeded'

      record
    end

    private

    def path?(value)
      value.is_a?(String) && !value.empty? && !value.include?("\0")
    end

    # The writer runs on its own thread, so a writer that waits (a typed session
    # with pauses) leaves the deadline and the child's end to run's poll loop.
    # The thread's value is the error that ended the writer, or nil. Any Exception
    # is kept, so that a writer that calls exit or raises a ScriptError cannot
    # skip run's cleanup when the thread is collected.
    def start_feed(writer, sink)
      Thread.new do
        Thread.current.report_on_exception = false
        writer.call(sink)
        nil
      rescue Errno::EPIPE
        nil
      rescue Exception => error
        error
      ensure
        sink.close unless sink.closed?
      end
    end

    # Ends the writer after the command's group is gone, closes the pipe ends
    # that spawn and the writer left open (the writer never ran if spawn failed),
    # and returns the writer's error or nil.
    def stop_feed(feed, *pipes)
      feed&.kill
      feed&.value
    ensure
      pipes.each { |pipe| pipe.close if pipe && !pipe.closed? }
    end

    def locate(program)
      return program if program.include?('/')

      ENV.fetch('PATH', '').split(File::PATH_SEPARATOR).map { |directory| File.join(directory, program) }
         .find { |candidate| File.file?(candidate) && File.executable?(candidate) }&.then { |found| File.expand_path(found) } || program
    end

    def validate(argv, name:, deadline:)
      unless argv.is_a?(Array) && !argv.empty? &&
             argv.all? { |argument| argument.is_a?(String) && !argument.include?("\0") }
        raise Error, 'command must be a nonempty string argument vector'
      end
      raise Error, 'invalid command name' unless COMMAND_NAME.match?(name)
      unless deadline.is_a?(Integer) && deadline.positive? && deadline <= 86_400
        raise Error, 'deadline must be between 1 and 86400 seconds'
      end
    end

    def reserve_record(name, argv:, deadline:)
      # Exclusive creation gives concurrent invocations distinct log names.
      loop do
        stem = File.join(@log_dir, "#{name}-#{Process.pid}-#{Random.bytes(8).unpack1('H*')}")
        begin
          File.open("#{stem}.log", File::WRONLY | File::CREAT | File::EXCL, 0o600) {}
          return { 'argv' => argv.map { |argument| argument.dup.freeze }.freeze,
                   'started_at' => Time.now.utc.iso8601,
                   'deadline_seconds' => deadline, 'state' => 'running',
                   'log' => "#{stem}.log", 'report' => "#{stem}.json" }
        rescue Errno::EEXIST
          next
        end
      end
    end

    def classify(status, elapsed:, deadline:)
      return 'succeeded' if status.success?
      return 'timed_out' if status.exitstatus == 124 && elapsed >= deadline
      # Past the grace the tool KILLs its whole process group, itself included.
      return 'timed_out' if status.termsig == Signal.list.fetch('KILL') && elapsed >= deadline + KILL_GRACE_SECONDS

      'failed'
    end

    def save(record)
      path = record.fetch('report')
      temporary = "#{path}.tmp"
      File.open(temporary, 'w', 0o600) { |file| file.write(JSON.pretty_generate(record) + "\n") }
      File.rename(temporary, path)
    end

    def progress(record, age)
      Terminal.puts("running #{record.fetch('argv').first}: age #{age.round}s, " \
                    "deadline #{record.fetch('deadline_seconds')}s; #{record.fetch('log')}")
      # Read once to establish log progress without rendering guest bytes.
      record['log_bytes'] = File.size(record.fetch('log'))
      save(record)
    end

    def monotonic
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end
end
