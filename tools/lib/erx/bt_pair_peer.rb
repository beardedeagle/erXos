# frozen_string_literal: true

# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause

require_relative 'error'
require_relative 'process_group'

module Erx
  # The harness's side of the pairing peer, test/bt/peer/pair_peer.py
  # (docs/design-bluetooth.md, "On QEMU against Bumble", stage 4), and the console steps
  # of the stage's display, nodisplay, reconnection, forget and copier rows (Cells).
  #
  # The peer runs under the runner's deadline tool in a process group of its own, standard
  # input closed, standard output in STEM.out and standard error, where Bumble's warnings
  # go, in STEM.log. The harness talks to it over two pipes it owns: control lines written
  # to the peer's fd 3, event lines read from its fd 4 (the protocol in pair_peer.py's
  # docstring). The events are another program's bytes, so the harness reads them as
  # untrusted input: at most LINE_MAX octets a line, each read bounded by a deadline, and
  # parsed against the closed grammar of Protocol, anything else refused with the line
  # escaped. Every line either way goes to STEM.protocol, escaped, in order.
  module BtPairPeer
    SCRIPT = 'test/bt/peer/pair_peer.py'
    # One line with its newline, either way, passed to the peer as --line-max.
    LINE_MAX = 128
    CONTROL_FD = 3
    EVENT_FD = 4
    # The peer's own deadline: its scan, connection, a pairing's longest wait and the
    # console steps between control lines, with a margin; the deadline tool kills it then.
    SECONDS = 900
    KILL_AFTER_SECONDS = 10
    # How long the peer may take to exit once it said its last event.
    EXIT_SECONDS = 15
    MODES = %i[keyboard none reconnect stranger copier].freeze
    # A pairing peer's flags: a request without Secure Connections, and an address copied
    # from a bonded peer with an empty key store (pair_peer.py's docstring).
    FLAGS = { no_sc: '--no-sc', copied: '--copied' }.freeze
    # A pairing's and an encryption's levels; a read's also `none`, a link with no key's.
    LEVELS = %w[authenticated unauthenticated].freeze
    READ_LEVELS = [*LEVELS, 'none'].freeze

    # One peer's identity, reused whole by a reconnection: its static random address, the
    # address's type, stated rather than implied, and its own Bumble key store, an absolute
    # path, which the cell's directory holds.
    Identity = Data.define(:address, :address_type, :keystore) do
      def initialize(address:, address_type:, keystore:)
        raise Error, "the key store #{keystore.inspect} is not an absolute path" unless File.absolute_path?(keystore)
        raise Error, "#{address.inspect} is not a static random address" unless
          address.match?(/\A(?:[0-9A-F]{2}:){5}[0-9A-F]{2}\z/) && address[0, 2].to_i(16).allbits?(0xC0)
        raise Error, "the peer takes only a random address, not #{address_type.inspect}" unless address_type == 'random'

        super
      end
    end

    # An event the peer said: kind, a Symbol, and its word: a level for paired, encrypted
    # and read (READ_LEVELS), an HCI reason for disconnected, Bumble's name of a Pairing
    # Failed reason for refused, the reason for failed, nil for the rest.
    Event = Data.define(:kind, :word)

    # The closed grammar of the peer's events and the harness's control lines.
    module Protocol
      PRINTABLE = /\A[ -~]*\n\z/n
      LEVEL = Regexp.union(LEVELS)
      READ_LEVEL = Regexp.union(READ_LEVELS)
      CODE = /\A[0-9]{1,3}\z/n
      SMP_REASON = /\A[A-Z_]{1,48}\z/n
      REASON = /\A[ -~]{1,#{LINE_MAX - 'failed '.bytesize - 1}}\z/n
      PASSKEY = /\A[0-9]{6}\z/

      module_function

      # The Event a line, newline included, holds; Error, with the line escaped, for any
      # line the grammar does not make.
      def parse(line)
        bytes = line.b
        raise Error, "the peer said #{bytes.inspect}, which is no event" unless
          bytes.bytesize <= LINE_MAX && PRINTABLE.match?(bytes)

        case bytes.chomp.split(/ /, 2)
        in ['ready' | 'subscribed' | 'passed' => kind] then Event.new(kind: kind.to_sym, word: nil)
        in ['paired' | 'encrypted' => kind, /\A#{LEVEL}\z/ => level] then Event.new(kind: kind.to_sym, word: level)
        in ['read', /\A#{READ_LEVEL}\z/ => level] then Event.new(kind: :read, word: level)
        in ['disconnected', CODE => code] then Event.new(kind: :disconnected, word: code)
        in ['refused', SMP_REASON => reason] then Event.new(kind: :refused, word: reason)
        in ['failed', REASON => reason] then Event.new(kind: :failed, word: reason)
        else raise Error, "the peer said #{bytes.inspect}, which is no event"
        end
      end

      # A control line: :pair, :read, :end, or [:passkey, DIGITS].
      def control(word)
        case word
        in :pair | :read | :end then "#{word}\n"
        in [:passkey, PASSKEY => digits] then "passkey #{digits}\n"
        else raise Error, "#{word.inspect} is no control line"
        end
      end
    end

    # Lines from a pipe, each at most LINE_MAX octets with its newline, read before a
    # deadline. A read takes at most what fits under the bound, so the buffer never holds
    # more than LINE_MAX octets.
    class Reader
      def initialize(io)
        @io = io
        @buffer = String.new(encoding: Encoding::BINARY)
        @ended = false
      end

      # The next line with its newline, or nil when the pipe ends at a line's boundary.
      # Error when LINE_MAX octets hold no newline, the pipe ends inside a line, or the
      # monotonic deadline passes first.
      def line(deadline:)
        loop do
          newline = @buffer.index("\n")
          return @buffer.slice!(0, newline + 1) if newline
          raise Error, "the peer said #{LINE_MAX} octets without a newline" if @buffer.bytesize >= LINE_MAX
          raise Error, "the peer ended inside a line: #{@buffer.inspect}" if @ended && !@buffer.empty?
          return nil if @ended

          fill(deadline)
        end
      end

      private

      def fill(deadline)
        remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        raise Error, 'the peer said nothing before its deadline' unless remaining.positive? && @io.wait_readable(remaining)

        @buffer << @io.read_nonblock(LINE_MAX - @buffer.bytesize)
      rescue IO::WaitReadable
        nil
      rescue EOFError
        @ended = true
      end
    end

    # One running peer: say control lines, await events, finish. Opened by Peers, which
    # ends its process group however the cell ends.
    class Session
      attr_reader :name

      # Spawns the peer argv names, its pipes on CONTROL_FD and EVENT_FD, its files under
      # directory named by stem. Everything that can fail but the spawn comes first, so the
      # spawned peer is always a Session's; the caller masks interrupts (Peers#start).
      def self.spawn(argv, directory:, stem:)
        files = %w[out log protocol].to_h { |suffix| [suffix.to_sym, File.join(directory, "#{stem}.#{suffix}")] }
        protocol = File.open(files.fetch(:protocol), 'w', 0o600)
        control_in, control = IO.pipe
        events, events_out = IO.pipe
        pid = Process.spawn(*argv, in: File::NULL, out: [files.fetch(:out), 'w', 0o600],
                                   err: [files.fetch(:log), 'w', 0o600], CONTROL_FD => control_in,
                                   EVENT_FD => events_out, pgroup: true, close_others: true)
        new(pid: pid, control: control, events: events, protocol: protocol, files: files, name: stem)
      rescue SystemCallError => e
        [protocol, control, events].each { |io| io&.close }
        raise Error, "the peer #{stem} did not start: #{e.message}"
      ensure
        [control_in, events_out].each { |io| io&.close }
      end

      def initialize(pid:, control:, events:, protocol:, files:, name:)
        @pid = pid
        @control = control
        @events = events
        @reader = Reader.new(events)
        @protocol = protocol
        @files = files
        @name = name
        @status = nil
      end

      # Writes one control line (Protocol.control).
      def say(word)
        line = Protocol.control(word)
        @protocol.puts("> #{line.chomp}")
        @control.write(line)
        @control.flush
      rescue Errno::EPIPE
        raise Error, "the peer #{@name} ended before it heard #{line.chomp.inspect}; see #{@files.fetch(:log)}"
      end

      # The next event, which must be of kind; a `failed` event, the link's end where kind
      # is not :disconnected, any other kind, the pipe's end or the deadline raises Error
      # naming the peer's log.
      def await(kind, seconds:)
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
        line = @reader.line(deadline: deadline)
        raise Error, "the peer #{@name} ended without saying #{kind}; see #{@files.fetch(:log)}" unless line

        @protocol.puts("< #{line.chomp.inspect}")
        event = Protocol.parse(line)
        raise Error, "the peer #{@name} failed: #{event.word}; see #{@files.fetch(:log)}" if event.kind == :failed
        raise Error, "the peer #{@name}'s link ended, HCI reason #{event.word}, where #{kind} was due" if
          event.kind == :disconnected && kind != :disconnected
        raise Error, "the peer #{@name} said #{[event.kind, event.word].compact.join(' ')} where #{kind} was due" unless
          event.kind == kind

        event
      rescue Error => e
        @protocol.puts("! #{e.message}")
        raise
      end

      # `end`, then `passed`, then the peer's exit with status 0 within EXIT_SECONDS.
      def finish(seconds:)
        say(:end)
        await(:passed, seconds: seconds)
        limit = Process.clock_gettime(Process::CLOCK_MONOTONIC) + EXIT_SECONDS
        until (@status = Process.wait2(@pid, Process::WNOHANG)&.last)
          raise Error, "the peer #{@name} did not exit within #{EXIT_SECONDS} s of passing" if
            Process.clock_gettime(Process::CLOCK_MONOTONIC) > limit

          sleep(ProcessGroup::POLL_SECONDS)
        end
        raise Error, "the peer #{@name} exited #{@status.exitstatus.inspect} after passing" unless @status.success?
      end

      # Ends the peer's process group unless it exited, and closes the pipes and the
      # protocol log. Safe to call twice.
      def close
        Thread.handle_interrupt(Object => :never) do
          ProcessGroup.terminate(@pid) unless @status
          @status ||= :ended
          [@control, @events, @protocol].each { |io| io.close unless io.closed? }
        end
      end
    end

    # The peers of one cell, each under a name; the block's end closes every one.
    class Peers
      # spawner answers a Session for (name, mode, identity, subscribe, flags).
      def self.serve(spawner)
        peers = new(spawner)
        yield peers
      ensure
        peers&.close
      end

      def initialize(spawner)
        @spawner = spawner
        @sessions = {}
      end

      # Spawns and keeps the peer in one step no interrupt splits, so no peer runs that
      # close would miss.
      def start(name, mode:, identity:, subscribe: false, flags: [])
        raise Error, "the peer #{name} already ran in this cell" if @sessions.key?(name)
        raise Error, "#{mode.inspect} is no peer mode" unless MODES.include?(mode)
        raise Error, "#{flags.inspect} are no pairing peer's flags" unless
          flags.all? { |flag| FLAGS.key?(flag) } && (flags.empty? || %i[keyboard none].include?(mode))

        Thread.handle_interrupt(Object => :never) do
          @sessions[name] = @spawner.call(name, mode: mode, identity: identity, subscribe: subscribe, flags: flags)
        end
      end

      def fetch(name) = @sessions.fetch(name)

      def close = @sessions.each_value(&:close)
    end

    module_function

    # The peer's command line: its mode, flags, identity and the controllers' peer port,
    # under timeout_program with SECONDS and its kill's grace. Peers#start refuses a flag
    # on a mode that does not pair.
    def argv(environment, root:, port:, mode:, identity:, subscribe:, timeout_program:, flags: [])
      words = [*(%i[keyboard none].include?(mode) ? ['--io', mode.to_s] : ["--#{mode}"]),
               *flags.map { |flag| FLAGS.fetch(flag) }]
      [timeout_program, '-k', KILL_AFTER_SECONDS.to_s, SECONDS.to_s,
       *environment.argv(File.join(root, SCRIPT), *words, '--address', identity.address,
                         '--address-type', identity.address_type, '--keystore', identity.keystore,
                         '--line-max', LINE_MAX.to_s,
                         *(subscribe ? %w[--subscribe] : []), "tcp-client:127.0.0.1:#{port}")]
    end

    # The console steps of the stage 4 rows at the command shell, as QEMU checkpoints. A
    # window's lines come one per line after the typed command (erx_cmd_btpair); a
    # checkpoint's verify drives the row's peer between them. The bonds the windows make
    # go into the cell's Bonds, which a later step, the reconnection, reads as it runs.
    module Cells
      Bond = Data.define(:id, :address, :type, :level)
      # The control tree's files (docs/design-bluetooth.md, "The control tree").
      BONDS = '/svc/bluetooth/bonds'
      CTL = '/svc/bluetooth/ctl'
      # One pairing row: the peer's name, mode and identity, the window's mode word and
      # the level its bond must have.
      Row = Data.define(:name, :mode, :identity, :window, :level)
      # A refusal row: its peer's Row and flags, the reason its window's `failed` line must
      # give (nil for the no-window row, which has none) and the Pairing Failed reason the
      # peer must hear, by Bumble's name.
      Refusal = Data.define(:row, :flags, :reason, :answer)

      # The bonds a cell's windows made, by row name: each kept once, by its window's
      # outcome, and fetched by the steps after it while the boot runs.
      class Bonds
        def initialize
          @bonds = {}
        end

        def keep(name, bond)
          raise Error, "the row #{name} bonded twice" if @bonds.key?(name)

          @bonds[name] = bond
        end

        def fetch(name) = @bonds.fetch(name) { raise Error, "the row #{name} made no bond before its use" }
      end

      ADDRESS = /(?:[0-9A-F]{2}:){5}[0-9A-F]{2}/
      # A window's lines a step waits for, each with the lines that end a window early or
      # say `btpair` opened none, so a step fails on those at once, with their words.
      ENDED = 'failed |closed |\[invalid\]|btpair: '
      WAITING_STEP = /\A(?:waiting\r*\n\z|#{ENDED})/n
      PASSKEY_STEP = /\A(?:passkey |#{ENDED})/n
      OUTCOME_STEP = /\A(?:bonded |#{ENDED})/n
      # The forget line's answer: `forgot` and the bonds left, each a bonds record's four
      # words (erx_bt_pair:format_bond/1), and nothing else.
      RECORD = / [0-9a-f]{32} #{ADDRESS} (?:public|random) (?:#{Regexp.union(LEVELS)})/n
      FORGOT_STEP = /\Aforgot(?:#{RECORD})*\r*\n\z/n
      FORGOT = /\Aforgot((?:#{RECORD})*)\r*\n\z/n
      WAITING = /\Awaiting\r*\n\z/n
      PASSKEY = /\Apasskey ([0-9]{6}) (#{ADDRESS})\r*\n\z/n
      BONDED = /\Abonded ([0-9a-f]{32}) (#{ADDRESS}) (public|random) (#{Regexp.union(LEVELS)})\r*\n\z/n
      FAILED = /\Afailed (#{ADDRESS}) ([a-z_]{1,40})\r*\n\z/n
      # A window's first line: the pairing wait's seconds left, or `waiting` when none is.
      WAIT_STEP = /\A(?:wait |waiting\r*\n\z|#{ENDED})/n
      WAIT = /\Await ([0-9]{1,2})\r*\n\z/n
      # The repeat row's window follows the third failure since the domain's start
      # (legacy's, copied's and its own first window's), whose wait is four times the
      # first's 2 s: 8 s, shown as 7 or 8 once the window opens. More than the second
      # failure's 4 s shows the wait both kept and doubled across windows, and a change
      # of the rows' order fails here rather than looking like the seeded fault.
      WAIT_FLOOR = 5
      # A peer's step: connecting after a scan, or a pairing.
      STEP_SECONDS = 180
      # A window's line, or a peer's reads and its end.
      WINDOW_SECONDS = 60
      # The outcome's longest verify: the pairing, the reads, the peer's end and exit, and
      # the next row's peer connecting.
      OUTCOME_SECONDS = (2 * STEP_SECONDS) + (2 * WINDOW_SECONDS) + EXIT_SECONDS
      # The reconnection's longest check: its connection, its encryption, its reads, its end
      # and exit.
      RECONNECT_SECONDS = (2 * STEP_SECONDS) + (2 * WINDOW_SECONDS) + EXIT_SECONDS
      # The held reconnection before the forget: its connection, encryption and reads.
      HOLD_SECONDS = (2 * STEP_SECONDS) + WINDOW_SECONDS
      # The forget's check: the held link's end and its peer's, then the stranger's and the
      # copier's runs, each a connection and its reads, end and exit; a window to spare.
      FORGET_SECONDS = (3 * WINDOW_SECONDS) + EXIT_SECONDS + (2 * (STEP_SECONDS + (2 * WINDOW_SECONDS) + EXIT_SECONDS))

      module_function

      # The pairing rows' checkpoints, appended to the last of points, the command shell the
      # windows are typed at, which types nothing yet: the first row's peer connects there
      # and its window is typed; each row's window then runs (window), and its outcome hands
      # over to the next row, whose peer connects before its window is typed.
      def pairing(points, peers:, rows:, bonds:)
        raise Error, 'the checkpoints type at the shell the windows are typed at' if points.last.key?(:type)
        raise Error, 'the shell the windows are typed at already checks a line' if points.last.key?(:verify)

        first = rows.first
        [*points[0...-1],
         points.last.merge(verify: ->(_line) { connect(peers, first) }, verify_seconds: STEP_SECONDS, type: typed(first)).freeze,
         *rows.zip(rows.drop(1)).flat_map { |row, following| window(peers, row, bonds: bonds, following: following) }].freeze
      end

      # The reconnection row's check: a peer named name with row's identity and kept keys
      # connects, answers erXos's Security Request by encrypting, never pairing, and reads
      # at the level of the bond row's window made; then it ends.
      def reconnect(peers, name:, row:, bonds:)
        lambda do |_line|
          level = bonds.fetch(row.name).level
          session = peers.start(name, mode: :reconnect, identity: row.identity)
          session.await(:ready, seconds: STEP_SECONDS)
          at_level(session.await(:encrypted, seconds: STEP_SECONDS), level)
          read(session, level)
        end
      end

      # The refusal rows' checkpoints (docs/design-bluetooth.md, "On QEMU against Bumble",
      # stage 4), after the last of points, a window's outcome that types nothing: there a
      # peer with no window open pairs and hears Pairing Not Supported (no_window), and the
      # legacy row's peer connects; then three windows refuse their pairing (refused):
      # legacy's, without Secure Connections; copied's, whose peer has bonded's address and
      # an empty key store, after which bonded's own peer still encrypts with its kept key;
      # and repeat's, under display with a passkey off by one. repeat's peer stays connected
      # and pairs again at once in a new window, which must open in the pairing wait: its
      # first pairing hears Repeated Attempts, and once the window says `waiting` it pairs
      # (window). Each is a Refusal; the last checkpoint, repeat's bond, types nothing.
      def refusals(points, peers:, nowindow:, legacy:, copied:, repeat:, bonded:, bonds:)
        last = points.last
        raise Error, 'the refusals follow a window outcome that types nothing' if last.key?(:type) || !last.key?(:verify)

        entered = lambda do |line|
          last.fetch(:verify).call(line)
          no_window(peers, nowindow)
          connect(peers, legacy.row, flags: legacy.flags)
        end
        kept = reconnect(peers, name: "#{bonded.name}-kept", row: bonded, bonds: bonds)
        [*points[0...-1],
         last.merge(verify: entered, verify_seconds: last.fetch(:verify_seconds) + RECONNECT_SECONDS,
                    type: typed(legacy.row)).freeze,
         *refused(peers, legacy, type: typed(copied.row), after: lambda { |_line|
           peers.fetch(legacy.row.name).finish(seconds: WINDOW_SECONDS)
           connect(peers, copied.row, flags: copied.flags)
         }),
         *refused(peers, copied, type: typed(repeat.row), after: lambda { |line|
           peers.fetch(copied.row.name).finish(seconds: WINDOW_SECONDS)
           kept.call(line)
           connect(peers, repeat.row, flags: repeat.flags)
         }),
         *refused(peers, repeat, type: typed(repeat.row), after: ->(_line) {}),
         repeated(peers, repeat.row),
         *window(peers, repeat.row, bonds: bonds, following: nil)].freeze
      end

      # The no-window row: nowindow's peer connects and pairs while no window is open, and
      # must hear Pairing Not Supported; then it ends.
      def no_window(peers, refusal)
        session = connect(peers, refusal.row, flags: refusal.flags)
        session.say(:pair)
        answered(session, refusal.answer)
        session.finish(seconds: WINDOW_SECONDS)
      end

      # A window whose pairing refusal's peer must lose: at `waiting` the peer pairs, under
      # display with the passkey shown off by one, and the window's outcome must be
      # `failed` for the peer with the refusal's reason, the peer's `refused` its answer.
      # Then after runs with the line and the point types type.
      def refused(peers, refusal, type:, after:)
        row = refusal.row
        session = -> { peers.fetch(row.name) }
        waiting = lambda do |line|
          raise Error, "the window said #{line.b.inspect}, not waiting" unless WAITING.match?(line.b)

          session.call.say(:pair)
        end
        failed = lambda do |line|
          failure(line, refusal)
          answered(session.call, refusal.answer)
          after.call(line)
        end
        [{ name: "#{row.name}-refused-waiting", pattern: WAITING_STEP, seconds: WINDOW_SECONDS, verify: waiting },
         *(if row.window == 'display'
             [{ name: "#{row.name}-refused-passkey", pattern: PASSKEY_STEP, seconds: WINDOW_SECONDS,
                verify: ->(line) { session.call.say([:passkey, wrong(passkey(line, address: row.identity.address))]) } }]
           end),
         { name: "#{row.name}-failed", pattern: OUTCOME_STEP, seconds: STEP_SECONDS,
           verify_seconds: OUTCOME_SECONDS + RECONNECT_SECONDS, verify: failed, type: type }].map(&:freeze)
      end

      # The first line of a window opened at once after row's failed one: the pairing wait
      # it imposed, `wait N`, and not `waiting`, so a pairing then hears Repeated Attempts.
      def repeated(peers, row)
        { name: "#{row.name}-wait", pattern: WAIT_STEP, seconds: WINDOW_SECONDS, verify_seconds: STEP_SECONDS,
          verify: lambda { |line|
            match = WAIT.match(line.b)
            raise Error, "the window opened with #{line.b.inspect}, not in the pairing wait" unless match
            raise Error, "the window waits #{match[1]} s, not the third failure's wait" if match[1].to_i < WAIT_FLOOR

            session = peers.fetch(row.name)
            session.say(:pair)
            answered(session, 'REPEATED_ATTEMPTS')
          } }.freeze
      end

      # A `failed` line, which must name refusal's peer and its reason; Error with the line
      # escaped otherwise.
      def failure(line, refusal)
        match = FAILED.match(line.b)
        raise Error, "the window ended with #{line.b.inspect}, not a failure" unless match

        address = refusal.row.identity.address
        raise Error, "the window failed #{match[1]}, not the peer #{address}" unless match[1] == address
        raise Error, "the window failed #{match[2]}, not #{refusal.reason}" unless match[2] == refusal.reason
      end

      def answered(session, answer)
        event = session.await(:refused, seconds: STEP_SECONDS)
        raise Error, "the peer #{session.name} heard #{event.word}, not #{answer}" unless event.word == answer
      end

      # A passkey of six digits other than digits.
      def wrong(digits) = format('%06d', (digits.to_i + 1) % 1_000_000)

      # The forget row and the copier row (docs/design-bluetooth.md, "On QEMU against
      # Bumble"), after the cell's last window, whose outcome point is outcome: once its verify has
      # run, row's peer reconnects as `forgotten` with its kept key and holds its link, and
      # the point types forget_line. The answer, the bonds left, must list kept's bond and not
      # row's; the held link must end, erXos having ended it; then a stranger with row's
      # identity reads nothing, its key no longer erXos's, and the copier, kept's address with
      # an empty key store, reads nothing either and is refused Service Changed's configuration
      # (pair_peer.py). Answers the outcome point with the hold and the forget's point, which
      # types nothing.
      def forget(outcome, peers:, row:, kept:, copier:, bonds:)
        held = -> { peers.fetch('forgotten') }
        hold = lambda do |line|
          outcome.fetch(:verify).call(line)
          session = peers.start('forgotten', mode: :reconnect, identity: row.identity)
          session.await(:ready, seconds: STEP_SECONDS)
          at_level(session.await(:encrypted, seconds: STEP_SECONDS), row.level)
          session.say(:read)
          at_level(session.await(:read, seconds: WINDOW_SECONDS), row.level)
        end
        forgot = lambda do |line|
          left(line, forgotten: bonds.fetch(row.name), kept: bonds.fetch(kept.name))
          begin
            held.call.await(:disconnected, seconds: WINDOW_SECONDS)
          rescue Error => e
            raise Error, "the held link did not end after the forget: #{e.message}"
          end
          held.call.finish(seconds: WINDOW_SECONDS)
          { 'stranger' => [:stranger, row.identity], 'copier' => [:copier, copier] }.each do |name, (mode, identity)|
            session = peers.start(name, mode: mode, identity: identity)
            session.await(:ready, seconds: STEP_SECONDS)
            read(session, 'none')
          end
        end
        [outcome.merge(verify: hold, verify_seconds: outcome.fetch(:verify_seconds) + HOLD_SECONDS,
                       type: forget_line(row)).freeze,
         { name: 'forgot', pattern: FORGOT_STEP, seconds: WINDOW_SECONDS, verify_seconds: FORGET_SECONDS,
           verify: forgot }.freeze]
      end

      # The line root's shell runs for the forget: the bond whose address is row's peer's,
      # from the bonds file, forgotten through ctl, then `forgot` and the bonds left, as
      # words on one line.
      def forget_line(row)
        "b=`{grep #{row.identity.address} #{BONDS}}; echo forget $b(1) > #{CTL}; echo forgot `{cat #{BONDS}}\r"
      end

      # The forget line's answer must list kept's bond and not forgotten's.
      def left(line, forgotten:, kept:)
        match = FORGOT.match(line.b)
        raise Error, "the forget answered #{line.b.inspect}, not the bonds left" unless match

        words = match[1].split
        raise Error, "the bonds file still lists the forgotten bond #{forgotten.id}" if words.include?(forgotten.id)
        raise Error, "the bonds file no longer lists the bond #{kept.id}, which nothing forgot" unless words.include?(kept.id)
      end

      # The Bond a `bonded` line names, which must be row's peer's at row's level; Error with
      # the line escaped otherwise.
      def bond_of(line, row:)
        match = BONDED.match(line.b)
        raise Error, "the window ended with #{line.b.inspect}, not a bond" unless match

        bond = Bond.new(id: match[1], address: match[2], type: match[3], level: match[4])
        identity = row.identity
        raise Error, "the window bonded #{bond.address} #{bond.type}, not the peer #{identity.address} " \
                     "#{identity.address_type}" unless [bond.address, bond.type] == [identity.address, identity.address_type]
        raise Error, "the window bonded at #{bond.level}, not #{row.level}" unless bond.level == row.level

        bond
      end

      # The passkey a `passkey` line shows, for the peer at address.
      def passkey(line, address:)
        match = PASSKEY.match(line.b)
        raise Error, "the window showed #{line.b.inspect}, not a passkey" unless match
        raise Error, "the window showed a passkey for #{match[2]}, not the peer #{address}" unless match[2] == address

        match[1]
      end

      def typed(row) = "btpair #{row.window}\r"

      # Starts row's peer and waits for its `ready`; answers its Session.
      def connect(peers, row, flags: [])
        peers.start(row.name, mode: row.mode, identity: row.identity, flags: flags).tap do |session|
          session.await(:ready, seconds: STEP_SECONDS)
        end
      end

      # One window's checkpoints. At `waiting` the peer pairs; under display the passkey
      # line's digits go to the peer; at the `bonded` line the bond is checked and kept,
      # the peer's pairing and reads checked (settle), and the next row's peer connected,
      # after which the point types the next row's window.
      def window(peers, row, bonds:, following:)
        session = -> { peers.fetch(row.name) }
        waiting = lambda do |line|
          raise Error, "the window said #{line.b.inspect}, not waiting" unless WAITING.match?(line.b)

          session.call.say(:pair)
        end
        outcome = lambda do |line|
          bonds.keep(row.name, bond_of(line, row: row))
          settle(session.call, row.level)
          connect(peers, following) if following
        end
        [{ name: "#{row.name}-waiting", pattern: WAITING_STEP, seconds: WINDOW_SECONDS, verify: waiting },
         *(if row.window == 'display'
             [{ name: "#{row.name}-passkey", pattern: PASSKEY_STEP, seconds: WINDOW_SECONDS,
                verify: ->(line) { session.call.say([:passkey, passkey(line, address: row.identity.address)]) } }]
           end),
         { name: "#{row.name}-bonded", pattern: OUTCOME_STEP, seconds: STEP_SECONDS, verify_seconds: OUTCOME_SECONDS,
           verify: outcome, **(following ? { type: typed(following) } : {}) }].map(&:freeze)
      end

      # A pairing peer's end: its pairing at level, then, the bond kept, its reads at level
      # and its exit.
      def settle(session, level)
        at_level(session.await(:paired, seconds: STEP_SECONDS), level)
        read(session, level)
      end

      def read(session, level)
        session.say(:read)
        at_level(session.await(:read, seconds: WINDOW_SECONDS), level)
        session.finish(seconds: WINDOW_SECONDS)
      end

      def at_level(event, level)
        raise Error, "the peer #{event.kind} at #{event.word}, not #{level}" unless event.word == level
      end
    end
  end
end
