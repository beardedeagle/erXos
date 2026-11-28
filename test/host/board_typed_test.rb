# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'fileutils'
require 'minitest/autorun'
require 'open3'
require 'rbconfig'
require 'socket'
require 'tmpdir'
require_relative '../../tools/fuzz/bench_line'
require_relative '../../tools/lib/erx/board_run'

# A typed walk on a stand-in board (docs/design-bench.md, "The program rows on the board",
# "The program rows' tests"): BoardRun drives BoardWalk over a BoardConsole on one end of a
# socket pair, and a stand-in board on the other end announces each entry, prints the
# system shell's banner and prompt, the console's close and root's session's banner, holds
# what is typed until its shell reads it, echoes it, and runs a stand-in of erx_peer_bench
# that takes the CPU count and name as the program does. BoardLog then judges the log. The
# walk's boot and session deadlines are short, so a timed-out entry costs a fraction of a
# second.
class BoardTypedTest < Minitest::Test
  Fuzz = Erx::BenchLineFuzz
  Measurement = Erx::BenchMeasurement
  BENCH = Erx::BoardFiles::Identity.new(**Fuzz::BENCH_BUILD)
  ROOT = File.expand_path('../..', __dir__)
  CODEC = Erx::ABI::Codec.new(Erx::ABI::Generator.plan(root: ROOT).schema)
  CPUS = 12
  SYSTEM_BANNER = 'rc: the command shell; erl starts the Erlang shell'
  CLOSE = "\e\\\e[0m"
  OPERATION = 'wake-same-cpu'

  # The stand-in board: each boot request boots the queue's next entry, or the found pair
  # after the last. fault(boot, name) gives the boot's fault (a Hash, empty for none).
  class Board
    attr_reader :system_input, :typed

    def initialize(io, names:, fault:)
      @io = io
      @names = names
      @fault = fault
      @boots = Queue.new
      @booted = -1
      @system_input = +''.b
      @typed = []
      @input = +''.b
      @late = nil
      @thread = Thread.new { serve }
    end

    def boot = @boots << :boot

    def stop
      @thread.kill
      @thread.join
    end

    private

    def serve
      loop do
        restart while (@boots.pop(true) rescue nil) # rubocop:disable Style/RescueModifier
        received(@io.read_nonblock(4096)) if @io.wait_readable(0.002)
      end
    rescue IOError, SystemCallError
      nil
    end

    def say(text) = @io.write("#{text}\r\n")

    def restart
      # A run the walk gave up on prints its lines before the reset, or after the next banner.
      (@late&.fetch(:before) ? @late.fetch(:lines) : []).each { |text| say(text) }
      late_after = @late && !@late.fetch(:before) ? @late.fetch(:lines) : []
      @late = nil
      @booted += 1
      @input = +''.b
      @received = 0
      name = @names.call[@booted]
      # The machine ends a boot on a line of its own, whatever the console held.
      say("\r\nerx: end reset") unless @booted.zero?
      say(Fuzz.banner(**(name ? Fuzz::BENCH_BUILD : Fuzz::FOUND)))
      late_after.each { |text| say(text) }
      return unless name

      @current = { name: name, fault: @fault.call(@booted, name) }
      session = !@current[:fault][:not_admitted]
      say("erx: bench: boot #{name}") unless @current[:fault][:session_first]
      say(SYSTEM_BANNER)
      @io.write('% ')
      @holder = :system
      if session
        say(CLOSE)
        say(Erx::ConsoleLines::SESSION_BANNER)
        @io.write('% ')
        @holder = :session
      else
        say('erx_console: the login session did not start: {error,no_budget}')
        @io.write('% ')
      end
      say("\r\nerx: bench: boot #{name}") if @current[:fault][:session_first] # announce opens with a newline
      return unless @current[:fault][:ends_before_run]

      say("% #{CLOSE}")
      say('session root_1 ended: {halt,0}')
      @io.write('% ')
      @holder = :system
    end

    # Bytes typed at the board, as its UART takes them: a fault may drop one at a position
    # of the boot's input, or the whole first line, or its carriage return.
    def received(bytes)
      @typed << bytes
      bytes.each_byte do |byte|
        position = @received
        @received += 1
        next if byte == 3 && (@input = +''.b)
        next if @current && @current[:fault][:drop] == position
        next if @current && @current[:fault][:swallow] && position < @current[:fault][:swallow]

        @input << byte
        line(@input.delete_suffix("\r")).then { @input = +''.b } if byte == 13
      end
    end

    def line(text)
      @system_input << text << "\n" if @holder == :system
      say(text)
      return boot if text == 'reboot'

      words = text.split(' ')
      return unless words.first == 'erx_peer_bench'

      lines = run(words.drop(1))
      return say('usage: erx_peer_bench posix CPUS [unpinned] [NAME]') if lines.nil?
      return @late = { before: @current[:fault][:late] == :before, lines: lines } if @current&.dig(:fault, :late)

      lines.each { |output| say(output) }
    end

    # The stand-in program's lines for words, or nil for its usage line.
    def run(words)
      return nil unless words.size == 3 && words[0] == 'posix' && words[1].match?(/\A[1-9][0-9]*\z/) &&
                        Erx::SystemBench::BOOT_NAME.match?(words[2])

      name = words[2]
      bench = Fuzz.line(OPERATION)
      bench = bench.sub('"frequency_hz":24000000', '"frequency_hz":25000000') if @current&.dig(:fault, :damage) == :bench
      clock = Fuzz.clock_line(arguments: words)
      clock = clock.sub('"wait_rounding":24', '"wait_rounding":25') if @current&.dig(:fault, :damage) == :clock
      naming = "erx: bench: boot #{name}"
      [naming, bench, naming, clock, naming, 'erx: bench: done', "#{naming} done"]
    end
  end

  # The walk's shell: each reboot is asked of the stand-in board, and ssh answers at once.
  class Shell
    Status = Data.define(:ok) do
      def success? = ok
    end

    def initialize(board) = @board = board

    def reboot = @board.boot || true
    def sensors = nil

    def start_reboot(at:)
      @board.boot
      reader, writer = IO.pipe
      writer.close
      Erx::BoardRun::Ssh::Reboot.new(io: reader, waiter: Thread.new { Status.new(ok: true) }, until_at: at + 30)
    end
  end

  # The stand-in board's shell whose reboot's ssh exits with status 255 at once.
  class FailingShell < Shell
    def start_reboot(at:)
      Erx::BoardRun::Ssh.new('root@board', deadline: 5, start: ->(*_argv) { Open3.popen2e(RbConfig.ruby, '-e', 'exit 255') })
                        .start_reboot(at: at)
    end
  end

  def setup
    @directory = Dir.mktmpdir
    @root = File.join(@directory, 'erxos')
    Dir.mkdir(@root)
    @link = File.join(@directory, 'erxos-http')
    @found = "#{@link}.00112233445566aa"
    FileUtils.mkdir_p(File.join(@found, '1'))
    File.symlink(File.basename(@found), @link)
    @record = File.join(@directory, 'set', Erx::BootPartition::SET_RECORD)
    FileUtils.mkdir_p(File.dirname(@record))
    File.write(@record, '{}')
    @ran = []
  end

  def teardown
    @board&.stop
    FileUtils.remove_entry(@directory)
  end

  def subject = Erx::BoardRun::Subject.new(set: Erx::Netboot::BootSet.new(directory: File.dirname(@record), digests: {}, source: {}),
                                           record: @record, identity: BENCH, deadline_seconds: 10, root_flags: [], typed: true)

  def prepare(root:, sets:, names:, key:, found:)
    @names = names
    queue = "#{root}.ffeeddccbbaa9988"
    (1..(names.size + 1)).each do |number|
      FileUtils.mkdir_p(File.join(queue, number.to_s))
      File.write(File.join(queue, number.to_s, Erx::NetbootEntry::IMAGE), "image #{number}")
    end
    queue
  end

  # The asked of a typed entry on the stand-in: the one cell it prints, its pair, and the
  # words of the line typed for it.
  def typed_asked
    wake = Measurement::Wanted.new(benchmark: Fuzz::WAKE, profiles: Fuzz::PROFILES,
                                   cells: [Erx::BenchSuite::LandingCell.new(operation: OPERATION, load: 'idle', placement: 'same-cpu', parameters: {})])
    Erx::BoardLog::Typed.new(asked: lambda do |name|
      Measurement::Asked.new(benchmarks: [wake], clock: 'counter', pairs: [[0, 1]],
                             arguments: Erx::SystemBench.typed_arguments('posix', cpus: CPUS, boot_name: name))
    end)
  end

  # Walks runs entries on the stand-in, each boot's fault from fault; answers the walk and
  # BoardLog's read of its log.
  def walk(runs, shell: Shell, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }, &fault)
    host, far = UNIXSocket.pair
    @board = Board.new(far, names: -> { @names }, fault: fault || ->(*) { {} })
    console = ->(log:) { Erx::BoardConsole.new(host, log: File.open(log, 'wb'), clock: clock, pause: ->(_seconds) {}) }
    board = Erx::BoardRun.new(root: @root, www: @link, shell: shell.new(@board), prepare: method(:prepare), console: console,
                              clock: clock, out: ->(line) { (@said ||= []) << line }, record: ->(ran) { @ran << ran }, codec: CODEC, pause: ->(_seconds) {}, cpus: CPUS,
                              boot_seconds: 2, session_seconds: 0.4)
    walk = board.call(benchmark: 'posix', subjects: [subject], runs: runs, key: '/keys/signing.pem')
    ran = @ran.fetch(0)
    log = File.binread(File.join(ran.directory, Erx::BoardRun::LOG))
    [walk, Erx::BoardLog.read(log, queue: ran.queue, asked: [typed_asked], walk: walk), log]
  end

  def statuses(read) = read.boots.map { |boot| boot.cells.map(&:status).uniq }
  def said(walk, read) = [walk.outcomes, reasons(read)].inspect
  def reasons(read) = read.boots.map { |boot| boot.cells.map(&:reason).uniq }

  def test_a_run_line_typed_whole_is_measured_and_the_board_returns
    walk, read, = walk(2)
    assert_equal %w[ended ended], walk.outcomes
    assert_equal 'returned', walk.ending
    assert_equal [["measured"], ["measured"]], statuses(read), [reasons(read), read.boots.map(&:refused)].inspect
    assert_equal '', @board.system_input
  end

  def test_a_byte_dropped_anywhere_in_the_run_line_measures_nothing_and_the_next_entry_typed_whole_is_measured
    line = Erx::SystemBench.steps('posix', cpus: CPUS, boot_name: '0' * 32).fetch(0).line
    walk, read, = walk(line.bytesize + 1) { |boot, _name| boot < line.bytesize ? { drop: boot } : {} }
    *dropped, whole = statuses(read)
    dropped.each_with_index do |status, position|
      refute_includes status, 'measured', "the byte at #{position} dropped"
      assert_includes [['timed_out'], ['rejected']], status, "the byte at #{position} dropped"
    end
    assert_equal ['measured'], whole, said(walk, read)
    assert_equal 'returned', walk.ending
  end

  def test_a_damaged_bench_line_costs_its_cell_and_a_damaged_clock_line_the_run
    walk, read, = walk(3) { |boot, _name| { 0 => { damage: :bench }, 1 => { damage: :clock } }.fetch(boot, {}) }
    assert_equal [['rejected'], ['rejected'], ['measured']], statuses(read), said(walk, read)
    assert_equal ["the run did not report its arguments"], reasons(read)[1]
  end

  def test_a_lost_line_or_carriage_return_times_the_entry_out_and_the_walk_goes_on
    line = Erx::SystemBench.steps('posix', cpus: CPUS, boot_name: '0' * 32).fetch(0).line
    walk, read, = walk(3) { |boot, _name| { 0 => { swallow: line.bytesize }, 1 => { drop: line.bytesize - 1 } }.fetch(boot, {}) }
    assert_equal %w[timed_out timed_out ended], walk.outcomes
    assert_equal [['timed_out'], ['timed_out'], ['measured']], statuses(read), said(walk, read)
    assert_equal 'returned', walk.ending
  end

  def test_a_late_reply_before_the_next_banner_is_the_tail_and_after_it_a_boot_repeated
    walk, read, = walk(2) { |boot, _name| boot.zero? ? { late: :before } : {} }
    assert_equal [%w[timed_out ended], [['timed_out'], ['measured']]], [walk.outcomes, statuses(read)], said(walk, read)
    @ran.clear
    @board.stop
    walk, read, = walk(2) { |boot, _name| boot.zero? ? { late: :after } : {} }
    assert_equal 'booted_again', walk.ending
    assert_equal ['rejected'], statuses(read).first
  end

  def test_the_walk_types_after_the_sessions_banner_in_either_order
    walk, read, = walk(2) { |boot, _name| boot.zero? ? { session_first: true } : {} }
    assert_equal [%w[ended ended], [['measured'], ['measured']]], [walk.outcomes, statuses(read)], said(walk, read)
    assert_equal '', @board.system_input
  end

  def test_a_session_not_admitted_gets_nothing_typed_and_times_out
    walk, read, = walk(2) { |boot, _name| boot.zero? ? { not_admitted: true } : {} }
    assert_equal [%w[timed_out ended], [['timed_out'], ['measured']]], [walk.outcomes, statuses(read)], said(walk, read)
    assert_equal '', @board.system_input
  end

  def test_a_session_that_ends_before_the_run_rejects_the_entry
    walk, read, = walk(1) { |_boot, _name| { ends_before_run: true } }
    assert_equal %w[ended], walk.outcomes
    refute_empty @board.system_input
    assert_equal [['rejected']], statuses(read), said(walk, read)
    assert_equal [['the console line left the root session']], reasons(read)
  end

  def test_a_typed_walk_without_its_walk_json_is_not_imported
    walk(1) { |_boot, _name| { late: :before } }
    ran = @ran.fetch(0)
    File.delete(File.join(ran.directory, Erx::BoardFiles::WALK))
    error = assert_raises(Erx::Error) do
      Erx::BoardRecord.import('posix', environment: Erx::BoardRun::ENVIRONMENT, queue: File.join(ran.directory, Erx::BoardFiles::QUEUE),
                                       log: File.join(ran.directory, Erx::BoardRun::LOG), root: @root, history: @directory)
    end
    assert_includes error.message, 'a typed walk is imported only with its walk.json'
  end

  def test_a_typed_walk_takes_one_set
    error = assert_raises(Erx::Error) do
      Erx::BoardRun.new(root: @root, www: @link, shell: nil, prepare: nil, console: nil, clock: nil, out: nil, record: nil, codec: CODEC)
                   .call(benchmark: 'posix', subjects: [subject, subject], runs: 1, key: '/keys/signing.pem')
    end
    assert_includes error.message, 'a typed walk runs one set'
  end

  # ssh that fails at once on a silent board: the run types the console's reboot request
  # at once, woken by ssh's end, not at a deadline.
  def test_a_reboot_ssh_fails_at_once_is_typed_on_the_console_at_once
    real = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
    started = real.call
    walk, read, = walk(1, shell: FailingShell)
    assert_equal [%w[ended], [['measured']]], [walk.outcomes, statuses(read)], said(walk, read)
    assert_includes @board.typed.join, Erx::BoardRun::CONSOLE_REBOOT
    assert_operator real.call - started, :<, 3, 'the console reboot was typed only at a deadline'
  end
end
