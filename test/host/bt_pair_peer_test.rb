# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require_relative '../../tools/lib/erx/bt_pair_peer'

# The harness's side of the pairing peer (tools/lib/erx/bt_pair_peer.rb): the events'
# grammar and its bounded reader, which take another program's bytes, and the console
# steps of the display and nodisplay rows driven over real pipes against a stand-in peer,
# a Ruby script speaking pair_peer.py's protocol, with a fake console's lines.
class BtPairPeerTest < Minitest::Test
  Peer = Erx::BtPairPeer
  DISPLAY = Peer::Identity.new(address: 'F0:F1:F2:F3:F4:01', address_type: 'random', keystore: '/cell/k1.json')
  NODISPLAY = Peer::Identity.new(address: 'F0:F1:F2:F3:F4:02', address_type: 'random', keystore: '/cell/k2.json')
  ID = '0123456789abcdef0123456789abcdef'
  SHELL = { name: 'release-shell', pattern: /\A# /n, seconds: 60 }.freeze

  # The stand-in peer: argv is its mode, then what it does: `good` follows the protocol,
  # `forgotten` a reconnection whose link erXos ends after its reads,
  # `garbage` says a line outside the grammar after `ready`, `silent` says nothing, `fail`
  # fails its pairing, `dropped` reports its link's end where its pairing was due,
  # `orphan` starts a child that would outlive it unless its group is ended.
  STAND_IN = <<~'RUBY'
    control = IO.new(3, 'r')
    events = IO.new(4, 'w')
    events.sync = true
    mode, behaviour = ARGV
    strangers = %w[stranger copier]
    level = if strangers.include?(mode) then 'none'
            elsif mode == 'none' || behaviour == 'forgotten' then 'unauthenticated'
            else 'authenticated'
            end
    case behaviour
    when 'silent' then sleep
    when 'orphan'
      spawn('sleep', '600', in: File::NULL)
      sleep
    end
    events.write("ready\n")
    if behaviour == 'garbage'
      events.write("ready \e]0;owned\a\n")
      sleep
    end
    if mode == 'reconnect'
      events.write("encrypted #{level}\n")
    elsif !strangers.include?(mode)
      exit 2 unless control.gets == "pair\n"
    end
    if mode == 'keyboard'
      exit 2 unless control.gets.match?(/\Apasskey [0-9]{6}\n\z/)
    end
    if behaviour == 'fail'
      events.write("failed the radio answered PASSKEY_ENTRY_FAILED\n")
      exit 1
    end
    if behaviour == 'dropped'
      events.write("disconnected 19\n")
      exit 1
    end
    events.write("paired #{level}\n") unless mode == 'reconnect' || strangers.include?(mode)
    exit 2 unless control.gets == "read\n"
    events.write("read #{level}\n")
    events.write("disconnected 22\n") if behaviour == 'forgotten'
    exit 2 unless control.gets == "end\n"
    events.write("passed\n")
  RUBY

  def setup
    @directory = Dir.mktmpdir('bt-pair-peer')
    @script = File.join(@directory, 'stand_in.rb')
    File.write(@script, STAND_IN)
  end

  def teardown
    FileUtils.remove_entry(@directory)
  end

  def test_every_event_parses_to_its_kind_and_word
    { "ready\n" => [:ready, nil], "subscribed\n" => [:subscribed, nil], "passed\n" => [:passed, nil],
      "paired authenticated\n" => [:paired, 'authenticated'], "encrypted unauthenticated\n" => [:encrypted, 'unauthenticated'],
      "disconnected 19\n" => [:disconnected, '19'], "refused REPEATED_ATTEMPTS\n" => [:refused, 'REPEATED_ATTEMPTS'],
      "failed no Security Request within 30 s\n" => [:failed, 'no Security Request within 30 s'] }
      .each do |line, (kind, word)|
        assert_equal Peer::Event.new(kind: kind, word: word), Peer::Protocol.parse(line)
      end
  end

  def test_a_line_outside_the_grammar_is_refused_escaped
    ["ready", "ready \n", "ready\r\n", "Ready\n", "paired\n", "paired bonded\n", "paired authenticated x\n",
     "disconnected 1234\n", "disconnected -1\n", "failed \n", "failed #{'x' * 121}\n", " ready\n",
     "paired  authenticated\n", "passed\e[2J\n",
     "failed \xff\n".b, "\n", "#{'r' * Peer::LINE_MAX}\n"].each do |line|
      error = assert_raises(Erx::Error) { Peer::Protocol.parse(line) }
      assert_includes error.message, line.b.inspect, line.inspect
      refute_match(/[\x00-\x1f\x7f-\xff]/n, error.message.b)
    end
  end

  # Fuzz-style: random lines and valid lines with one octet changed, inserted or dropped
  # either parse or raise Erx::Error, nothing else, and an error never carries a raw
  # control octet.
  def test_malformed_lines_only_ever_raise_the_one_error
    random = Random.new(4246)
    valid = ["ready\n", "paired authenticated\n", "disconnected 8\n", "failed a reason\n"]
    lines = Array.new(2000) do |index|
      if index.even?
        random.bytes(random.rand(0..(Peer::LINE_MAX + 4)))
      else
        line = valid.sample(random: random).b.dup
        at = random.rand(0...line.bytesize)
        case random.rand(3)
        when 0 then line.setbyte(at, random.rand(256))
        when 1 then line.insert(at, random.bytes(1))
        else line.slice!(at)
        end
        line
      end
    end
    lines.each do |line|
      Peer::Protocol.parse(line)
    rescue Erx::Error => e
      refute_match(/[\x00-\x1f\x7f-\xff]/n, e.message.b)
    end
  end

  def test_control_lines_are_the_three_words_alone
    assert_equal "pair\n", Peer::Protocol.control(:pair)
    assert_equal "end\n", Peer::Protocol.control(:end)
    assert_equal "read\n", Peer::Protocol.control(:read)
    assert_equal "passkey 004246\n", Peer::Protocol.control([:passkey, '004246'])
    [[:passkey, '4246'], [:passkey, "123456\n"], :reset, 'pair'].each do |word|
      assert_raises(Erx::Error) { Peer::Protocol.control(word) }
    end
  end

  # Lines come whole however the pipe splits them; LINE_MAX octets with no newline, an end
  # inside a line and a silent pipe past its deadline are refused.
  def test_the_reader_bounds_every_line_and_every_wait
    random = Random.new(4247)
    stream = "ready\npaired authenticated\n#{'f' * (Peer::LINE_MAX - 1)}\n"
    IO.pipe do |input, output|
      writer = Thread.new do
        rest = stream.dup
        until rest.empty?
          output.write(rest.slice!(0, random.rand(1..9)))
          sleep(0.001)
        end
        output.close
      end
      reader = Peer::Reader.new(input)
      assert_equal ["ready\n", "paired authenticated\n", "#{'f' * (Peer::LINE_MAX - 1)}\n", nil],
                   Array.new(4) { reader.line(deadline: deadline(5)) }
      writer.join
    end
    refused("#{'x' * Peer::LINE_MAX}\n", /without a newline/)
    refused('ready', /inside a line/)
    IO.pipe do |input, _output|
      error = assert_raises(Erx::Error) { Peer::Reader.new(input).line(deadline: deadline(0.2)) }
      assert_match(/before its deadline/, error.message)
    end
  end

  def test_an_identity_states_a_static_random_address_and_its_type
    assert_raises(Erx::Error) { Peer::Identity.new(address: '30:F1:F2:F3:F4:01', address_type: 'random', keystore: 'k') }
    assert_raises(Erx::Error) { Peer::Identity.new(address: 'f0:f1:f2:f3:f4:01', address_type: 'random', keystore: 'k') }
    assert_raises(Erx::Error) { Peer::Identity.new(address: 'F0:F1:F2:F3:F4:01', address_type: 'public', keystore: '/k') }
    assert_raises(Erx::Error) { Peer::Identity.new(address: 'F0:F1:F2:F3:F4:01', address_type: 'random', keystore: 'k') }
  end

  # The display and nodisplay rows at a fake console: each peer is started at its turn,
  # hears `pair` at `waiting` and the passkey the console shows, and both bonds are kept
  # with the levels the rows want; then the reconnection, with the display peer's
  # identity, encrypts at its bond's level.
  def test_the_pairing_rows_drive_both_peers_from_the_console
    bonds = Peer::Cells::Bonds.new
    serve('good') do |peers|
      points = Peer::Cells.pairing([SHELL], peers: peers, rows: rows, bonds: bonds)
      typed = console(points, ["# \n", "waiting\n", "passkey 004246 #{DISPLAY.address}\n",
                               "bonded #{ID} #{DISPLAY.address} random authenticated\n",
                               "waiting\n", "bonded #{ID.reverse} #{NODISPLAY.address} random unauthenticated\n"])
      assert_equal ["btpair display\r", "btpair nodisplay\r"], typed
      Peer::Cells.reconnect(peers, name: 'reconnect', row: rows.first, bonds: bonds).call("# \n")
    end
    assert_equal(%w[authenticated unauthenticated], %w[display nodisplay].map { |name| bonds.fetch(name).level })
    assert_equal ID, bonds.fetch('display').id
    assert_includes File.read(File.join(@directory, 'display.protocol')), '> passkey 004246'
  end

  def test_a_window_s_wrong_outcome_or_passkey_fails_its_row
    serve('good') do |peers|
      points = Peer::Cells.pairing([SHELL], peers: peers, rows: rows, bonds: Peer::Cells::Bonds.new)
      error = assert_raises(Erx::Error) do
        console(points, ["# \n", "waiting\n", "passkey 004246 #{NODISPLAY.address}\n"])
      end
      assert_match(/not the peer #{DISPLAY.address}/, error.message)
    end
    { "failed #{DISPLAY.address} timeout\n" => /not a bond/,
      "bonded #{ID} #{NODISPLAY.address} random authenticated\n" => /not the peer #{DISPLAY.address} random/ }
      .each do |outcome, message|
        serve('good') do |peers|
          points = Peer::Cells.pairing([SHELL], peers: peers, rows: rows, bonds: Peer::Cells::Bonds.new)
          error = assert_raises(Erx::Error) do
            console(points, ["# \n", "waiting\n", "passkey 004246 #{DISPLAY.address}\n", outcome])
          end
          assert_match message, error.message
        end
      end
    # A window that fails before its passkey fails the passkey's step at once.
    serve('good') do |peers|
      points = Peer::Cells.pairing([SHELL], peers: peers, rows: rows, bonds: Peer::Cells::Bonds.new)
      error = assert_raises(Erx::Error) { console(points, ["# \n", "waiting\n", "closed timeout\n"]) }
      assert_match(/not a passkey/, error.message)
    end
  end

  def test_a_peer_s_failure_garbage_or_silence_fails_with_its_words
    { 'fail' => /failed: the radio answered PASSKEY_ENTRY_FAILED/, 'garbage' => /which is no event/,
      'silent' => /before its deadline/, 'dropped' => /link ended, HCI reason 19, where paired was due/ }.each do |behaviour, message|
      serve(behaviour) do |peers|
        session = peers.start('display', mode: :keyboard, identity: DISPLAY)
        error = assert_raises(Erx::Error) do
          session.await(:ready, seconds: 0.5)
          session.say(:pair)
          session.say([:passkey, '000000'])
          session.await(:paired, seconds: 5)
        end
        assert_match message, error.message
      end
    end
  end

  # A read at no level is a stranger's alone: no pairing or encryption says `none`.
  def test_a_read_at_no_level_parses_and_no_pairing_or_encryption_takes_it
    assert_equal Peer::Event.new(kind: :read, word: 'none'), Peer::Protocol.parse("read none\n")
    %w[paired encrypted].each do |kind|
      assert_raises(Erx::Error) { Peer::Protocol.parse("#{kind} none\n") }
    end
  end

  # The forget row: at the nodisplay window's outcome its peer reconnects and holds its
  # link while the shell forgets its bond; the shell's line lists the bonds left, the
  # held link ends, and the stranger with its address and the copier with the display
  # peer's then read nothing.
  def test_the_forget_row_ends_the_held_link_then_strangers_read_nothing
    bonds = kept_bonds
    serve({ 'forgotten' => 'forgotten' }) do |peers|
      points = forget_points(peers, bonds)
      typed = console(points, ["bonded\n", "forgot #{ID} #{DISPLAY.address} random authenticated\n"])
      assert_equal [Peer::Cells.forget_line(rows.last)], typed
    end
    protocols = %w[forgotten stranger copier].to_h { |name| [name, File.read(File.join(@directory, "#{name}.protocol"))] }
    assert_includes protocols.fetch('forgotten'), '< "disconnected 22"'
    assert_includes protocols.fetch('stranger'), '< "read none"'
    assert_includes protocols.fetch('copier'), '< "read none"'
  end

  # The bonds the shell lists after the forget must hold the display bond and not the
  # forgotten one.
  def test_the_forget_row_fails_on_a_kept_bond_or_a_lost_one
    { "forgot #{ID} #{DISPLAY.address} random authenticated #{ID.reverse} #{NODISPLAY.address} random " \
      "unauthenticated\n" => /still lists the forgotten bond/,
      "forgot\n" => /no longer lists the bond #{ID}/ }.each do |line, message|
      serve({ 'forgotten' => 'forgotten' }) do |peers|
        error = assert_raises(Erx::Error) { console(forget_points(peers, kept_bonds), ["bonded\n", line]) }
        assert_match message, error.message
      end
    end
  end

  # The forget line types the forget of the bond whose address is the row's, then lists
  # the bonds left on one line, within the console's typing bound.
  def test_the_forget_line_names_the_row_s_address
    line = Peer::Cells.forget_line(rows.last)
    assert_includes line, "grep #{NODISPLAY.address} /svc/bluetooth/bonds"
    assert_includes line, '> /svc/bluetooth/ctl'
    assert line.end_with?("\r")
    assert_operator line.bytesize, :<, 255
  end

  # Closing the cell ends the peer's whole process group, a child it started included.
  def test_the_cell_s_end_ends_every_peer_s_process_group
    pid = nil
    serve('orphan') do |peers|
      peers.start('display', mode: :keyboard, identity: DISPLAY)
      pid = peers.fetch('display').instance_variable_get(:@pid)
      sleep(0.3)
    end
    assert Erx::ProcessGroup.gone?(pid)
  end

  # The refusal rows from the nodisplay row's outcome on: the no-window peer and the three
  # refused windows, the kept key's reconnection, then the repeat row's window in the
  # pairing wait and its bond. A window opened during the wait says `wait N` first, which
  # a `waiting` step passes over.
  def test_the_refusal_rows_refuse_three_windows_then_pair_in_the_wait
    bonds = Peer::Cells::Bonds.new
    bonds.keep('display', Peer::Cells::Bond.new(id: ID, address: DISPLAY.address, type: 'random', level: 'authenticated'))
    serve_refusing do |peers|
      typed = console(refusal_points(peers, bonds),
                      [OUTCOME, "waiting\n", "failed #{LEGACY.address} secure_connections_required\n",
                       "wait 2\n", "waiting\n", "failed #{DISPLAY.address} already_bonded\n",
                       "waiting\n", "passkey 004246 #{REPEAT.address}\n", "failed #{REPEAT.address} confirm\n",
                       "wait 8\n", "waiting\n", "passkey 123456 #{REPEAT.address}\n",
                       "bonded #{ID.reverse} #{REPEAT.address} random authenticated\n"])
      assert_equal ["btpair nodisplay\r", "btpair nodisplay\r", "btpair display\r", "btpair display\r"], typed
    end
    assert_equal 'authenticated', bonds.fetch('repeat').level
    protocol = File.read(File.join(@directory, 'repeat.protocol'))
    assert_includes protocol, '> passkey 004247'
    assert_includes protocol, '< "refused REPEATED_ATTEMPTS"'
    assert_includes File.read(File.join(@directory, 'nowindow.protocol')), '< "refused PAIRING_NOT_SUPPORTED"'
    assert_includes File.read(File.join(@directory, 'display-kept.protocol')), '< "encrypted authenticated"'
  end

  # A window opened at once after a failure with no pairing wait (`waiting` where `wait N`
  # was due), a failure with another reason and a peer that pairs where its refusal was due
  # each fail their row.
  def test_a_refusal_row_fails_without_its_wait_reason_or_refusal
    head = [OUTCOME, "waiting\n", "failed #{LEGACY.address} secure_connections_required\n",
            "waiting\n", "failed #{DISPLAY.address} already_bonded\n",
            "waiting\n", "passkey 004246 #{REPEAT.address}\n", "failed #{REPEAT.address} confirm\n"]
    { [*head, "waiting\n"] => [/not in the pairing wait/, {}],
      [*head, "wait 2\n"] => [/not the third failure's wait/, {}],
      [OUTCOME, "waiting\n", "failed #{LEGACY.address} key_size\n"] => [/key_size, not secure_connections_required/, {}],
      [OUTCOME] => [/said paired unauthenticated where refused was due/, { 'nowindow' => %w[paired] }] }
      .each do |lines, (message, answers)|
        bonds = Peer::Cells::Bonds.new
        bonds.keep('display', Peer::Cells::Bond.new(id: ID, address: DISPLAY.address, type: 'random', level: 'authenticated'))
        serve_refusing(answers) do |peers|
          error = assert_raises(Erx::Error) { console(refusal_points(peers, bonds), lines) }
          assert_match message, error.message
        end
      end
  end

  private

  def rows = [Peer::Cells::Row.new(name: 'display', mode: :keyboard, identity: DISPLAY, window: 'display', level: 'authenticated'),
              Peer::Cells::Row.new(name: 'nodisplay', mode: :none, identity: NODISPLAY, window: 'nodisplay',
                                   level: 'unauthenticated')]

  OUTCOME = "bonded #{ID} #{NODISPLAY.address} random unauthenticated\n".freeze
  LEGACY = Peer::Identity.new(address: 'F0:F1:F2:F3:F4:04', address_type: 'random', keystore: '/cell/k4.json')
  REPEAT = Peer::Identity.new(address: 'F0:F1:F2:F3:F4:05', address_type: 'random', keystore: '/cell/k5.json')
  NOWINDOW = Peer::Identity.new(address: 'F0:F1:F2:F3:F4:03', address_type: 'random', keystore: '/cell/k3.json')
  COPIED = Peer::Identity.new(address: DISPLAY.address, address_type: 'random', keystore: '/cell/k6.json')

  def refusal_points(peers, bonds)
    refusal = lambda do |name, identity, mode, window, reason, answer|
      Peer::Cells::Refusal.new(row: Peer::Cells::Row.new(name: name, mode: mode, identity: identity, window: window,
                                                          level: 'authenticated'),
                               flags: [], reason: reason, answer: answer)
    end
    outcome = { name: 'nodisplay-bonded', pattern: /\Abonded /n, seconds: 60, verify: ->(_line) {}, verify_seconds: 1 }
    Peer::Cells.refusals([outcome], peers: peers, bonded: rows.first, bonds: bonds,
                                    nowindow: refusal.call('nowindow', NOWINDOW, :none, nil, nil, 'PAIRING_NOT_SUPPORTED'),
                                    legacy: refusal.call('legacy', LEGACY, :none, 'nodisplay', 'secure_connections_required',
                                                         'AUTHENTICATION_REQUIREMENTS'),
                                    copied: refusal.call('copied', COPIED, :none, 'nodisplay', 'already_bonded',
                                                         'UNSPECIFIED_REASON'),
                                    repeat: refusal.call('repeat', REPEAT, :keyboard, 'display', 'confirm',
                                                         'CONFIRM_VALUE_FAILED'))
  end

  # The refusal rows' stand-in: after `ready` it answers each `pair` with the next of its
  # answers, a Pairing Failed reason's name or `paired`, reading the passkey line first
  # when a keyboard's pairing reaches it; a reconnection says `encrypted` at once.
  REFUSING_STAND_IN = <<~'RUBY'
    control = IO.new(3, 'r')
    events = IO.new(4, 'w')
    events.sync = true
    mode, *answers = ARGV
    level = mode == 'none' ? 'unauthenticated' : 'authenticated'
    events.write("ready\n")
    events.write("encrypted #{level}\n") if mode == 'reconnect'
    while (line = control.gets)
      case line
      when "pair\n"
        answer = answers.shift
        control.gets if mode == 'keyboard' && %w[paired CONFIRM_VALUE_FAILED].include?(answer)
        events.write(answer == 'paired' ? "paired #{level}\n" : "refused #{answer}\n")
      when "read\n" then events.write("read #{level}\n")
      when "end\n"
        events.write("passed\n")
        exit 0
      end
    end
  RUBY
  ANSWERS = { 'nowindow' => %w[PAIRING_NOT_SUPPORTED], 'legacy' => %w[AUTHENTICATION_REQUIREMENTS],
              'copied' => %w[UNSPECIFIED_REASON], 'repeat' => %w[CONFIRM_VALUE_FAILED REPEATED_ATTEMPTS paired] }.freeze

  def serve_refusing(answers = {}, &block)
    script = File.join(@directory, 'refusing.rb')
    File.write(script, REFUSING_STAND_IN)
    spawner = lambda do |name, mode:, identity:, subscribe:, flags:|
      _ = [identity, subscribe, flags]
      Peer::Session.spawn([RbConfig.ruby, script, mode.to_s, *ANSWERS.merge(answers).fetch(name, [])],
                          directory: @directory, stem: name)
    end
    Peer::Peers.serve(spawner, &block)
  end

  def kept_bonds
    Peer::Cells::Bonds.new.tap do |bonds|
      bonds.keep('display', Peer::Cells::Bond.new(id: ID, address: DISPLAY.address, type: 'random', level: 'authenticated'))
      bonds.keep('nodisplay', Peer::Cells::Bond.new(id: ID.reverse, address: NODISPLAY.address, type: 'random',
                                                    level: 'unauthenticated'))
    end
  end

  def forget_points(peers, bonds)
    outcome = { name: 'nodisplay-bonded', pattern: /\Abonded/n, seconds: 1, verify_seconds: 1, verify: ->(_line) {} }
    copier = Peer::Identity.new(address: DISPLAY.address, address_type: 'random', keystore: '/cell/copier.json')
    Peer::Cells.forget(outcome, peers: peers, row: rows.last, kept: rows.first, copier: copier, bonds: bonds)
  end

  def deadline(seconds) = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds

  def refused(stream, message)
    IO.pipe do |input, output|
      output.write(stream)
      output.close
      error = assert_raises(Erx::Error) { Peer::Reader.new(input).line(deadline: deadline(5)) }
      assert_match message, error.message
    end
  end

  # behaviour is every peer's, or a Hash of some peers' by name, the rest `good`.
  def serve(behaviour, &block)
    spawner = lambda do |name, mode:, identity:, subscribe:, flags:|
      _ = [identity, subscribe, flags]
      own = behaviour.is_a?(Hash) ? behaviour.fetch(name, 'good') : behaviour
      Peer::Session.spawn([RbConfig.ruby, @script, mode.to_s, own], directory: @directory, stem: name)
    end
    Peer::Peers.serve(spawner, &block)
  end

  # Feeds lines to the checkpoints in order as Qemu's matcher does: a line that matches
  # the current point runs its verify and moves on. Returns what the points typed.
  def console(points, lines)
    index = 0
    typed = []
    lines.each do |line|
      point = points.fetch(index)
      next unless point.fetch(:pattern).match?(line)

      point[:verify]&.call(line)
      typed << point[:type] if point[:type]
      index += 1
    end
    assert_equal points.size, index, 'every checkpoint was reached'
    typed
  end
end
