# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'fileutils'
require 'json'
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
# walk runs on the stand-in's clock, which moves only when the board has nothing more to
# say, to the walk's next deadline or the board's next timed reply, so the walk's own
# deadlines hold and a timed-out entry costs no real time.
class BoardTypedTest < Minitest::Test
  Fuzz = Erx::BenchLineFuzz
  Measurement = Erx::BenchMeasurement
  BENCH = Erx::BoardFiles::Identity.new(**Fuzz::BENCH_BUILD)
  ROOT = File.expand_path('../..', __dir__)
  CODEC = Erx::ABI::Codec.new(Erx::ABI::Generator.plan(root: ROOT).schema)
  CPUS = 12
  SYSTEM_BANNER = 'rc: the command shell; erl starts the Erlang shell'
  CLOSE = "\e\\\e[0m"
  OPERATIONS = Fuzz::BOARD_OPERATIONS

  # The test's clock: seconds that pass only when advanced.
  class Clock
    def initialize
      @now = 0.0
      @lock = Mutex.new
    end

    def call = @lock.synchronize { @now }
    def advance(seconds) = @lock.synchronize { @now += seconds }
    def advance_to(at) = @lock.synchronize { @now = [@now, at].max }
  end

  # The stand-in board: each boot request boots the queue's next entry, or the found pair
  # after the last. fault(boot, name) gives the boot's fault (a Hash, empty for none).
  class Board
    attr_reader :system_input, :typed

    def initialize(io, names:, fault:, clock:)
      @io = io
      @names = names
      @fault = fault
      @clock = clock
      @boots = Queue.new
      @asked = Queue.new
      @booted = -1
      @system_input = +''.b
      @typed = []
      @input = +''.b
      @late = nil
      @due = nil
      @thread = Thread.new { serve }
    end

    def boot = @boots << :boot
    def alive? = @thread.alive?

    # Puts the time of the board's next timed reply, or nil, on reply once the board has
    # read everything sent to it and said everything it has to say until then.
    def idle(reply) = @asked << reply

    def stop
      @thread.kill
      @thread.join
    end

    private

    def serve
      loop do
        restart until @boots.empty?
        if @io.wait_readable(0.002) then received(@io.read_nonblock(4096))
        elsif @due && @clock.call >= @due.first then @due.last.each { |text| say(text) }.then { @due = nil }
        elsif @boots.empty? && !@asked.empty? then @asked.pop << @due&.first
        end
      end
    rescue IOError, SystemCallError
      nil
    end

    def say(text) = @io.write("#{text}\r\n")

    def restart
      @boots.pop
      # A run the walk gave up on prints its lines before the reset, or after the next banner.
      (@late&.fetch(:before) ? @late.fetch(:lines) : []).each { |text| say(text) }
      late_after = @late && !@late.fetch(:before) ? @late.fetch(:lines) : []
      @late = nil
      @due = nil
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
      return @due = [@clock.call + @current[:fault][:slow], lines] if @current&.dig(:fault, :slow)

      lines.each { |output| say(output) }
    end

    # The stand-in program's lines for words, or nil for its usage line: a BENCH line per
    # operation and the CLOCK line, each followed by a naming line. A fault may change one
    # digit of the first BENCH line, of the CLOCK line, or of the name the lines print.
    def run(words)
      return nil unless words.size == 3 && words[0] == 'posix' && words[1].match?(/\A[1-9][0-9]*\z/) &&
                        Erx::SystemBench::BOOT_NAME.match?(words[2])

      damage = @current&.dig(:fault, :damage)
      name = damage == :name ? words[2].sub(/.\z/) { |digit| digit == '0' ? '1' : '0' } : words[2]
      bench = OPERATIONS.map { |operation| Fuzz.line(operation) }
      bench[0] = bench[0].sub('"frequency_hz":24000000', '"frequency_hz":25000000') if damage == :bench
      clock = Fuzz.clock_line(arguments: words)
      clock = clock.sub('"wait_rounding":24', '"wait_rounding":25') if damage == :clock
      naming = "erx: bench: boot #{name}"
      [*[*bench, clock].flat_map { |text| [naming, text] }, naming, 'erx: bench: done', "#{naming} done"]
    end
  end

  # The walk's shell: each reboot is asked of the stand-in board, and ssh answers at once.
  class Shell
    Status = Data.define(:ok) do
      def success? = ok
    end

    attr_reader :asked

    def initialize(board)
      @board = board
      @asked = 0
    end

    def reboot = @board.boot || true
    def sensors = nil

    def start_reboot(at:)
      @asked += 1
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

  # The stand-in board's shell whose reboot's ssh fails as the board reboots: by the time
  # it returns, the board has printed the next boot's banner, so the walk reads ssh's end
  # and that banner in one read.
  class DroppedShell < Shell
    def start_reboot(at:)
      @asked += 1
      @board.boot
      Queue.new.tap { |reply| @board.idle(reply) }.pop
      reader, writer = IO.pipe
      writer.close
      Erx::BoardRun::Ssh::Reboot.new(io: reader, waiter: Thread.new { Status.new(ok: false) }, until_at: at + 30)
    end
  end

  # The stand-in board's shell whose reboot's ssh cannot be started.
  class SpawnlessShell < Shell
    def start_reboot(at:)
      Erx::BoardRun::Ssh.new('root@board', start: ->(*_argv) { raise Errno::ENOENT, 'ssh' }).start_reboot(at: at)
    end
  end

  # The stand-in board's shell whose reboot's ssh reboots the board, then hangs: its output
  # never ends, and it fails at its deadline.
  class HangingShell < Shell
    def start_reboot(at:)
      @asked += 1
      @board.boot
      reader, writer = IO.pipe
      (@writers ||= []) << writer
      Erx::BoardRun::Ssh::Reboot.new(io: reader, waiter: Thread.new { Status.new(ok: false) },
                                     until_at: at + Erx::BoardRun::Ssh::DEADLINE_SECONDS)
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
    File.write(@record, JSON.generate(receipt))
    @ran = []
    @clock = Clock.new
  end

  def teardown
    @board&.stop
    FileUtils.remove_entry(@directory)
  end

  # A set's build record as BootPartition writes one, with what the record reads.
  def receipt
    { 'version' => 1, 'kind' => 'assembled',
      'components' => %w[kernel8.img start4.elf fixup4.dat].map.with_index(1) { |file, digit| { 'path' => "boot/#{file}", 'sha256' => digit.to_s * 64 } },
      'source' => { 'commit' => 'ab' * 20, 'dirty' => false },
      'inputs' => { 'platform' => 'raspi4b',
                    'firmware' => [{ 'id' => 'rpi-firmware-start4', 'filename' => 'start4.elf' },
                                   { 'id' => 'rpi-firmware-fixup4', 'filename' => 'fixup4.dat' }],
                    'bl31' => { 'compiler' => 'clang 21' } },
      'arm_clock_hz' => 1_500_000_000, 'total_mem_mib' => 1024 }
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

  # The asked of a typed entry on the stand-in: the cells it prints, its pair, and the
  # words of the line typed for it.
  def typed_asked
    cells = OPERATIONS.map { |operation| Erx::BenchSuite::LandingCell.new(operation: operation, load: 'idle', placement: 'same-cpu', parameters: {}) }
    wake = Measurement::Wanted.new(benchmark: Fuzz::WAKE, profiles: Fuzz::PROFILES, cells: cells)
    Erx::BoardLog::Typed.new(asked: lambda do |name|
      Measurement::Asked.new(benchmarks: [wake], clock: 'counter', pairs: [[0, 1]],
                             arguments: Erx::SystemBench.typed_arguments('posix', cpus: CPUS, boot_name: name))
    end)
  end

  # A read's wait on the stand-in's clock: the IOs ready as they come; once the board is
  # idle with nothing ready, the clock moves to the wait's end, or to the board's next
  # timed reply when that comes first, and nothing is ready.
  def wait(ios, seconds)
    reply = Queue.new
    @board.idle(reply)
    loop do
      ready = IO.select(ios, nil, nil, 0.005)&.first
      return ready if ready
      raise 'the stand-in board stopped' unless @board.alive?
      next if reply.empty?

      ready = IO.select(ios, nil, nil, 0)&.first
      return ready if ready

      @clock.advance_to([@clock.call + seconds, reply.pop].compact.min)
      return nil
    end
  end

  # Walks runs entries on the stand-in, each boot's fault from fault; answers the walk and
  # BoardLog's read of its log. real runs the walk on the real clock, with short deadlines.
  def walk(runs, shell: Shell, real: false, &fault)
    host, far = UNIXSocket.pair
    clock = real ? -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) } : @clock
    @board = Board.new(far, names: -> { @names }, fault: fault || ->(*) { {} }, clock: clock)
    @shell = shell.new(@board)
    console = lambda do |log:|
      Erx::BoardConsole.new(host, log: File.open(log, 'wb'), clock: clock, pause: ->(_seconds) {},
                                  wait: real ? Erx::BoardConsole::SELECT : method(:wait))
    end
    deadlines = real ? { boot_seconds: 2, session_seconds: 0.4 } : {}
    board = Erx::BoardRun.new(root: @root, www: @link, shell: @shell, prepare: method(:prepare), console: console,
                              clock: clock, out: ->(line) { (@said ||= []) << line }, record: ->(ran) { @ran << ran }, codec: CODEC,
                              pause: real ? ->(_seconds) {} : @clock.method(:advance), cpus: CPUS, **deadlines)
    walk = board.call(benchmark: 'posix', subjects: [subject], runs: runs, key: '/keys/signing.pem')
    ran = @ran.fetch(0)
    log = File.binread(File.join(ran.directory, Erx::BoardRun::LOG))
    [walk, Erx::BoardLog.read(log, queue: ran.queue, asked: [typed_asked], walk: walk), log]
  end

  def statuses(read) = read.boots.map { |boot| boot.cells.map(&:status).uniq }
  def said(walk, read) = [walk.outcomes, reasons(read)].inspect
  def reasons(read) = read.boots.map { |boot| boot.cells.map(&:reason).uniq }
  def run_line = Erx::SystemBench.steps('posix', cpus: CPUS, boot_name: '0' * 32).fetch(0).line

  def test_a_run_line_typed_whole_is_measured_and_the_board_returns
    walk, read, = walk(2)
    assert_equal %w[ended ended], walk.outcomes
    assert_equal 'returned', walk.ending
    assert_equal [['measured'], ['measured']], statuses(read), [reasons(read), read.boots.map(&:refused)].inspect
    assert_equal '', @board.system_input
  end

  def test_a_byte_dropped_anywhere_in_the_run_line_measures_nothing_and_the_next_entry_typed_whole_is_measured
    walk, read, = walk(run_line.bytesize + 1) { |boot, _name| boot < run_line.bytesize ? { drop: boot } : {} }
    *dropped, whole = statuses(read)
    dropped.each_with_index do |status, position|
      refute_includes status, 'measured', "the byte at #{position} dropped"
      assert_includes [['timed_out'], ['rejected']], status, "the byte at #{position} dropped"
    end
    assert_equal ['measured'], whole, said(walk, read)
    assert_equal 'returned', walk.ending
  end

  # One BENCH line damaged costs its cell alone, among the entry's others; the CLOCK line
  # damaged costs the run.
  def test_a_damaged_bench_line_costs_its_cell_and_a_damaged_clock_line_the_run
    walk, read, = walk(3) { |boot, _name| { 0 => { damage: :bench }, 1 => { damage: :clock } }.fetch(boot, {}) }
    assert_equal [%w[rejected measured measured], %w[rejected] * 3, %w[measured] * 3],
                 read.boots.map { |boot| boot.cells.map(&:status) }, said(walk, read)
    assert_equal ['the run did not report its arguments'], reasons(read)[1]
  end

  # The wait for the run's first naming line passes on the test's clock: the walk asks one
  # reboot per entry and types none on the console.
  def test_a_lost_line_or_carriage_return_times_the_entry_out_and_the_walk_goes_on
    walk, read, = walk(3) { |boot, _name| { 0 => { swallow: run_line.bytesize }, 1 => { drop: run_line.bytesize - 1 } }.fetch(boot, {}) }
    assert_equal %w[timed_out timed_out ended], walk.outcomes
    assert_equal [['timed_out'], ['timed_out'], ['measured']], statuses(read), said(walk, read)
    assert_equal 'returned', walk.ending
    assert_equal 3, @shell.asked
    refute_includes @board.typed.join, Erx::BoardRun::CONSOLE_REBOOT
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

  # A late reply whose name was changed on its way into another name, of no entry, is the
  # tail too: the walk goes on.
  def test_a_late_reply_whose_name_was_changed_is_the_tail
    walk, read, = walk(2) { |boot, _name| boot.zero? ? { late: :before, damage: :name } : {} }
    assert_equal [%w[timed_out ended], 'returned', [['timed_out'], ['measured']]], [walk.outcomes, walk.ending, statuses(read)],
                 said(walk, read)
  end

  # The reboot's ssh reboots the board, then hangs to its deadline, which passes while the
  # next entry runs: the walk types no reboot on the console, since the board has booted
  # since the request.
  def test_a_reboot_ssh_that_fails_after_the_board_booted_again_types_nothing
    walk, read, = walk(2, shell: HangingShell) { |boot, _name| boot == 1 ? { slow: 2 * Erx::BoardRun::Ssh::DEADLINE_SECONDS } : {} }
    assert_equal [%w[ended ended], [['measured'], ['measured']]], [walk.outcomes, statuses(read)], said(walk, read)
    refute_includes @board.typed.join, Erx::BoardRun::CONSOLE_REBOOT
  end

  # An ssh that cannot be started has failed: the walk types the console's reboot and goes
  # on, and writes its walk.json at its end.
  def test_a_reboot_ssh_that_cannot_be_started_is_typed_on_the_console
    walk, read, = walk(2, shell: SpawnlessShell)
    assert_equal [%w[ended ended], 'returned', [['measured'], ['measured']]], [walk.outcomes, walk.ending, statuses(read)],
                 said(walk, read)
    assert_equal 2, @board.typed.join.scan(Erx::BoardRun::CONSOLE_REBOOT).size
    assert_equal walk, Erx::BoardFiles.read_walk(File.join(@ran.fetch(0).directory, Erx::BoardFiles::WALK))
  end

  # The reboot's ssh fails in the same read as the next boot's banner: the walk reads the
  # banner first, so it types no reboot on the console.
  def test_a_reboot_ssh_that_fails_in_the_read_of_the_next_banner_types_nothing
    walk, read, = walk(2, shell: DroppedShell)
    assert_equal [%w[ended ended], [['measured'], ['measured']]], [walk.outcomes, statuses(read)], said(walk, read)
    refute_includes @board.typed.join, Erx::BoardRun::CONSOLE_REBOOT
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

  # The import of ran's files into a new, empty history repository, the separate
  # repository a history is: the run directories it wrote.
  def import(ran)
    history = File.join(File.realpath(@directory), 'history')
    _, status = Open3.capture2e(Erx::GitEnvironment.isolated, 'git', 'init', '-q', history, stdin_data: '')
    assert status.success?
    Erx::BoardRecord.import('posix', environment: Erx::BoardRun::ENVIRONMENT, queue: File.join(ran.directory, Erx::BoardFiles::QUEUE),
                                     log: File.join(ran.directory, Erx::BoardRun::LOG), root: ROOT, history: history)
  end

  # The import takes the walk's outcomes from walk.json: the entry the walk timed out stays
  # timed_out, though its late reply is whole in the log.
  def test_a_typed_walk_is_imported_with_its_walk_json
    walk(2) { |boot, _name| boot.zero? ? { late: :before } : {} }
    record = Erx::BenchRecord.read(import(@ran.fetch(0)).fetch(0))
    first, second = record.boots.map { |boot| boot.cells.map(&:status).uniq }
    assert_equal [%w[timed_out], %w[timed_out ended]], [first, record.boots.map { |boot| boot.details.fetch('outcome') }]
    refute_includes second, 'timed_out'
  end

  def test_a_typed_walk_without_its_walk_json_is_not_imported
    walk(1) { |_boot, _name| { late: :before } }
    ran = @ran.fetch(0)
    File.delete(File.join(ran.directory, Erx::BoardFiles::WALK))
    error = assert_raises(Erx::Error) { import(ran) }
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
  # at once, woken by ssh's end, not at a deadline. This case runs on the real clock, since
  # what wakes the read is a real child's end.
  def test_a_reboot_ssh_fails_at_once_is_typed_on_the_console_at_once
    real = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
    started = real.call
    walk, read, = walk(1, shell: FailingShell, real: true)
    assert_equal [%w[ended], [['measured']]], [walk.outcomes, statuses(read)], said(walk, read)
    assert_includes @board.typed.join, Erx::BoardRun::CONSOLE_REBOOT
    assert_operator real.call - started, :<, 3, 'the console reboot was typed only at a deadline'
  end

  # A boot's lines cut into two reads at every byte: the walk types the run line once, at
  # the session's banner, wherever the cut falls.
  def test_the_run_line_is_typed_once_at_the_sessions_banner_however_the_reads_are_cut
    name = '0' * 32
    plan = Erx::BoardWalk::Plan.new(names: [name], identities: [BENCH], return_identity: nil,
                                    deadlines: Erx::BoardWalk::Deadlines.new(boot_seconds: 180, end_seconds: 600, return_seconds: 180,
                                                                             session_seconds: 120),
                                    byte_limit: Erx::BenchRecord::LOG_BYTES,
                                    steps: [Erx::SystemBench.steps('posix', cpus: CPUS, boot_name: name)])
    text = "#{Fuzz.banner(**Fuzz::BENCH_BUILD)}\r\nerx: bench: boot #{name}\r\n#{SYSTEM_BANNER}\r\n% #{CLOSE}\r\n" \
           "#{Erx::ConsoleLines::SESSION_BANNER}\r\n% ".b
    banner_end = text.index(Erx::ConsoleLines::SESSION_BANNER) + Erx::ConsoleLines::SESSION_BANNER.bytesize + 2
    (1...text.bytesize).each do |cut|
      acts = typed_acts(plan, [text[0, cut], text[cut..]])
      assert_equal [[cut < banner_end ? 1 : 0, plan.steps[0][0].line]], acts.map { |read, act| [read, act.text] }, "cut at #{cut}"
    end
  end

  # The acts a walk of plan makes as the console reads pieces, each [the read it came in, the act].
  def typed_acts(plan, pieces)
    host, far = UNIXSocket.pair
    console = Erx::BoardConsole.new(host, log: File.open(File::NULL, 'wb'), clock: -> { 0 }, wait: ->(ios, _seconds) { ios })
    state = Erx::BoardWalk.start(plan, at: 0)
    pieces.each_with_index.flat_map do |piece, read|
      far.write(piece)
      sleep 0.001 until host.wait_readable(0)
      console.read(1).filter_map do |event|
        before = state.act
        state = Erx::BoardWalk.step(plan, state, event)
        [read, state.act] unless state.act.equal?(before)
      end
    end
  ensure
    console&.close
    far&.close
  end
end
