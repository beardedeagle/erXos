# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'io/console'
require 'io/wait'
require 'socket'
require_relative 'bench_measurement'
require_relative 'board_log'
require_relative 'board_walk'
require_relative 'error'
require_relative 'line_escape'

module Erx
  # The board's console for a walk (docs/design-bench.md, "The walk"): a serial device,
  # opened once, held exclusively and set to 115,200 baud, or a TCP port that serves the
  # console (tcp:HOST:PORT, as a Glasgow's UART applet does), connected to once and read
  # directly. Every byte either gives is appended to the log as it is read, and each line,
  # at most a BENCH line's 64 KiB and its end, is handed to the walk as a BoardWalk event.
  # A line longer than that is cut there and never handed on; it and the rest of it, to
  # its newline, are handed on only as bytes, so the walk still holds them to the boot's
  # byte limit. At most one line's bytes are held between reads. A run types on the
  # console only its own text: reboot when ssh could not ask for it, a typed entry's steps,
  # and L4Re's run the kernel debugger's reboot (type), each in pieces of at most
  # TYPE_PIECE bytes, TYPE_PAUSE_SECONDS apart, since the board's mini UART holds eight
  # bytes and its line has no flow control (docs/design-bench.md, "The program rows on the
  # board", "Pacing"). Prompts end no line, so they never reach the walk.
  #
  # Every byte is the board's and untrusted: the console only classifies lines (with
  # BoardLog.classify, or the run's own classifier) and counts them; it shows none.
  class BoardConsole
    BAUD = 115_200
    CHUNK = 4096
    CONNECT_SECONDS = 10
    TYPE_PIECE = 8
    TYPE_PAUSE_SECONDS = 0.02
    # HOST is a name, an IPv4 address, or an IPv6 address in brackets; either alternative
    # sets the one group host.
    TCP_ENDPOINT = /\Atcp:(?:\[(?<host>[^\[\]]+)\]|(?<host>[^\[\]:]+)):(?<port>[0-9]{1,5})\z/

    # The console named by console, a device path or tcp:HOST:PORT, its bytes appended to
    # a new file at log; line sets a device's line on its open IO (set_line, or a test's
    # stand-in); clock gives the monotonic seconds the events carry. A console that cannot
    # be opened or reached, or a device another run holds, is refused before anything is
    # served.
    def self.open(console, log:, clock:, line: method(:set_line), classify: BoardLog.method(:classify))
      io = console.start_with?('tcp:') ? connect(console) : device(console, line: line)
      begin
        new(io, log: File.open(log, File::WRONLY | File::CREAT | File::EXCL | File::BINARY, 0o644), clock: clock,
                classify: classify)
      rescue StandardError
        io.close
        raise
      end
    end

    # The socket connected to endpoint, tcp:HOST:PORT, with an IPv6 HOST in brackets.
    def self.connect(endpoint)
      found = TCP_ENDPOINT.match(endpoint)
      port = found && Integer(found[:port], 10)
      raise Error, "bench: the console #{LineEscape.escape(endpoint)} is not tcp:HOST:PORT, with an IPv6 HOST in brackets and PORT 1 to 65535" unless port&.between?(1, 65_535)

      begin
        Socket.tcp(found[:host], port, resolv_timeout: CONNECT_SECONDS, connect_timeout: CONNECT_SECONDS).tap(&:binmode)
              .tap { |socket| socket.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY, 1) }
      rescue SystemCallError, SocketError, IO::TimeoutError => e
        raise Error, "bench: the console #{LineEscape.escape(endpoint)} cannot be reached: #{e.class.name.split('::').last}"
      end
    end

    # The serial device at path, open, held exclusively, and its line set by line.
    def self.device(path, line:)
      io = begin
        File.open(path, File::RDWR | File::NOCTTY | File::NONBLOCK | File::BINARY)
      rescue SystemCallError => e
        raise Error, "bench: the console #{LineEscape.escape(path)} cannot be opened: #{e.class.name.split('::').last}"
      end
      begin
        raise Error, "bench: another run holds the console #{LineEscape.escape(path)}" unless io.flock(File::LOCK_EX | File::LOCK_NB)

        line.call(io)
        io
      rescue StandardError
        io.close
        raise
      end
    end
    private_class_method :connect, :device

    # 115,200 baud, raw, no echo, on the device open as io: stty acts on its standard input,
    # so the setting is made on the descriptor the run keeps open. What arrived while the
    # line was still cooked, and may have been translated, is flushed unread.
    def self.set_line(io)
      pid = Process.spawn('stty', BAUD.to_s, 'raw', '-echo', 'clocal', 'cread', in: io, out: File::NULL, err: File::NULL)
      Process.wait(pid)
      raise Error, "bench: stty could not set the console's line (exit status #{$?.exitstatus.inspect})" unless $?.success?

      io.iflush
    end

    # The wait of a read: the IOs of ios ready within seconds, or nil.
    SELECT = ->(ios, seconds) { IO.select(ios, nil, nil, seconds)&.first }

    # classify turns a line into what the walk keeps of it (BoardLog.classify, or L4Re's
    # run's L4ReBoard.classify), or nil for a line it does not keep; pause sleeps between
    # the pieces type writes; wait is a read's wait (SELECT), which a test drives with its
    # clock.
    def initialize(io, log:, clock:, line_bytes: BenchMeasurement::LINE_BYTES, classify: BoardLog.method(:classify),
                   pause: Kernel.method(:sleep), wait: SELECT)
      @wait = wait
      @io = io
      @pause = pause
      @classify = classify
      @log = log
      @clock = clock
      @line_bytes = line_bytes
      @partial = +''.b
      @cutting = false
      @offset = 0
    end

    # The events of the console's next read, waiting no later than until (the clock's
    # seconds): its whole lines and cut bytes, [Quiet] when nothing came by then, or
    # [Stop] when the console closed. wake, an outstanding ssh's output pipe, is waited on
    # too, in the same read as the console: what it gives is dropped, and at its end it is
    # closed, which tells the run ssh has exited however busy or quiet the console is.
    def read(until_at, wake: nil)
      seconds = until_at - @clock.call
      ready = seconds.positive? ? @wait.call([@io, (wake unless wake&.closed?)].compact, seconds) : nil
      return [BoardWalk::Quiet.new(at: @clock.call)] unless ready
      woken(wake) if ready.include?(wake)
      return [] unless ready.include?(@io)

      chunk = @io.read_nonblock(CHUNK, exception: false)
      return [] if chunk == :wait_readable
      return [BoardWalk::Stop.new(ending: 'console_closed', at: @clock.call)] if chunk.nil?

      @log.write(chunk)
      @log.flush
      events(chunk, at: @clock.call)
    rescue Errno::EIO, Errno::ENXIO, Errno::ECONNRESET, IOError
      [BoardWalk::Stop.new(ending: 'console_closed', at: @clock.call)]
    end

    # Writes bytes, a short line, to the board in pieces of at most TYPE_PIECE bytes,
    # TYPE_PAUSE_SECONDS apart, stopping at the first piece that cannot be written whole;
    # whether every piece was.
    def type(bytes)
      bytes.b.scan(/.{1,#{TYPE_PIECE}}/mn).each_with_index.all? do |piece, index|
        @pause.call(TYPE_PAUSE_SECONDS) if index.positive?
        @io.write_nonblock(piece, exception: false) == piece.bytesize
      end
    rescue SystemCallError, IOError
      false
    end

    def close
      @log.close unless @log.closed?
      @io.close unless @io.closed?
    end

    private

    # Drops what wake gives, closing it at its end; no events.
    def woken(wake)
      wake.close if wake.read_nonblock(CHUNK, exception: false).nil?
      []
    rescue SystemCallError, IOError
      wake.close
      []
    end

    # chunk's pieces, each ending at a newline but perhaps the last, as events.
    def events(chunk, at:)
      chunk.split(/(?<=\n)/n).filter_map { |piece| piece(piece, at: at) }
    end

    def piece(piece, at:)
      @offset += piece.bytesize
      whole = piece.end_with?("\n")
      return cut(piece.bytesize, whole: whole, at: at) if @cutting

      @partial << piece
      return line(at) if whole
      return nil if @partial.bytesize <= @line_bytes

      cut(@partial.bytesize, whole: false, at: at)
    end

    def line(at)
      raw = @partial
      @partial = +''.b
      text = raw.delete_suffix("\n")
      return BoardWalk::Bytes.new(bytes: raw.bytesize, at: at) if text.bytesize > @line_bytes

      BoardWalk::Line.new(kept: @classify.call(text.sub(/\r+\z/n, ''), @offset), bytes: raw.bytesize, at: at)
    end

    # Bytes of a line past its limit: the walk counts them, and the line's rest, to its
    # newline, is cut too.
    def cut(bytes, whole:, at:)
      @partial = +''.b
      @cutting = !whole
      BoardWalk::Bytes.new(bytes: bytes, at: at)
    end
  end
end
