# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require_relative '../../tools/lib/erx/posix_bench'

# erXos's posix guest (docs/design-bench.md, "How erXos runs the program"): the image's
# manifest edit and machine, the line root's session types, and the forms and profiles
# the guest boots in. The boot itself is the bench session's.
class PosixBenchTest < Minitest::Test
  ROOT = File.expand_path('../..', __dir__)
  MIB = 1 << 20

  def setup
    @platform = Erx::Platform.development(ROOT)
    @source = @platform.manifest_source(ROOT)
  end

  def value(text, record, field) = Erx::Manifest::Edit.value(text, record: record, field: field)

  # Root's session's /tmp cap is 64 MiB, and the memory that backs it grows by twice that at
  # each level that admits it; the QEMU machine gains that RAM. Root's session alone
  # takes it: its template reads its own copies of the session limits, and the session
  # limits every other template reads are unchanged.
  def test_manifest_raises_the_session_tmp_cap_and_the_memory_behind_it
    edited = Erx::PosixBench.manifest(@source)
    assert_equal 'root_session', Erx::Manifest::Edit.referenced(edited, record: 'session system', field: 'limits').name
    assert_equal 'root_session', Erx::Manifest::Edit.referenced(edited, record: 'limits root_session', field: 'runtime_limits').name
    assert_equal 64 * MIB, value(edited, 'runtime_limits root_session', 'tmp')
    assert_equal value(@source, 'runtime_limits session', 'tmp'), value(edited, 'runtime_limits session', 'tmp')
    assert_equal value(@source, 'limits session', 'memory'), value(edited, 'limits session', 'memory')
    [['limits root_session', 'limits session', 'memory'], ['principal system', 'principal system', 'memory'],
     %w[machine machine root_memory]].each do |record, original, field|
      assert_equal value(@source, original, field) + (128 * MIB), value(edited, record, field), "#{record} #{field}"
    end
    # The system principal's ceiling, the system domain's runtime limits, admits that cap.
    assert_equal 64 * MIB, value(edited, 'runtime_limits system', 'tmp')
    assert_equal @platform.memory_mib + 128, Erx::PosixBench.machine(@platform).memory_mib
  end

  # A board's RAM is its hardware's: the typed set built for the Raspberry Pi 4 boots on
  # the platform's own RAM, which ends where the firmware's framebuffer window starts, so
  # the session's larger /tmp comes out of the room that RAM has, and the manifest's check
  # that no framebuffer window meets RAM holds.
  def test_a_board_machine_keeps_the_platform_ram
    board = Erx::Platform.load(root: ROOT, name: 'raspi4b')
    machine = Erx::PosixBench.machine(board)
    assert_equal board.memory_mib, machine.memory_mib
    devices = board.record.fetch('units').flat_map { |unit| unit.fetch('devices') }
    framebuffer = devices.find { |device| device.fetch('role') == 'framebuffer' }
    refute_nil framebuffer, 'the raspi4b record has a framebuffer window'
    assert_operator board.record.fetch('ram_first') + (machine.memory_mib * MIB), :<=, framebuffer.fetch('base')
  end

  # The command names the program, its benchmark and the boot's CPU count, and ends in
  # the carriage return a terminal's Enter sends; the session's shell types it.
  def test_session_shell_types_the_program_with_the_boot_cpu_count
    assert_equal "erx_peer_bench posix 4\r", Erx::PosixBench.command(4)
    points = Erx::PosixBench.checkpoints([{ name: 'release-shell' }], cpus: 1, accel: 'hvf')
    shell = points.find { |point| point[:name] == 'root-shell' }
    assert_equal "erx_peer_bench posix 1\r", shell.fetch(:type)
    assert_equal %w[release-shell root-shell bench-timing bench-done], points.map { |point| point[:name] }
    assert_match points.last.fetch(:pattern), "erx: bench: done\r\n"
  end

  # The done line is due within the run's deadline under the boot's accelerator and the
  # margin, so a TCG boot is given the longer deadline its program was built with.
  def test_the_done_line_is_due_within_the_accelerators_deadline
    %w[hvf tcg].each do |accel|
      done = Erx::PosixBench.checkpoints([{ name: 'release-shell' }], cpus: 4, accel: accel).last
      assert_equal Erx::PeerBench.run_deadline(accel) + Erx::NativeBench::DEADLINE_MARGIN_SECONDS, done.fetch(:seconds)
    end
  end

  # A line the program writes through root's session reaches the serial log ending
  # "\r\r\n"; the reader takes it without either carriage return, as the boot showed.
  def test_reader_drops_every_carriage_return_before_a_newline
    serial = "erx_peer_bench posix 1\r\r\nBENCH {}\r\r\nCLOCK {}\r\nWINDOW {}\n"
    assert_equal ['BENCH {}', 'CLOCK {}', 'WINDOW {}'], Erx::NativeBench.guest_lines(serial)
  end

  def test_flags_build_the_erxos_branch_with_the_peer_flags_and_a_seed
    flags = Erx::PosixBench.flags(accel: 'tcg', seeded: ['-DERX_PEER_SEED_NO_PROBE'])
    assert_equal '-DERX_PEER_ERXOS', flags.first
    assert_equal '-DERX_PEER_SEED_NO_PROBE', flags.last
    assert_equal Erx::PeerBench.flags(accel: 'tcg'), flags[1...-1]
  end

  def test_guest_boots_one_cpu_and_the_boot_count_at_the_landing_profiles_only
    guest = Erx::PosixBench::Guest.new(root: ROOT, runner: nil)
    assert_equal %w[erxos posix], [guest.system, guest.boot]
    assert_equal [1, 4], guest.forms(Erx::BenchSuite::BOOTS.fetch('posix').cpus)
    assert_equal [1], guest.forms(1)
    assert_nil guest.refusal('landing')
    assert_match(/landing profiles only/, guest.refusal('full'))
  end

  # Runs the block with PosixBench's functions named in replacements replaced, restoring them after.
  def replacing(**replacements)
    originals = replacements.to_h { |name, _| [name, Erx::PosixBench.method(name)] }
    replacements.each { |name, replacement| Erx::PosixBench.define_singleton_method(name, &replacement) }
    yield
  ensure
    originals.each { |name, original| Erx::PosixBench.define_singleton_method(name, original) }
  end

  # The posix guest boots with every benchmark boot's words, the kernel's trace rings off,
  # after the accelerator's own line, or with the caller's (bench --kernel-words) in their
  # place, and its record keeps the line.
  def test_guest_boots_with_the_rings_off_unless_asked_and_its_record_keeps_the_line
    benchmark = Erx::BenchSuite.benchmark('posix')
    tcg = Erx::ProductionImage::Run::COMMAND_LINES.fetch('tcg')
    Dir.mktmpdir('erx-posix-bench-') do |directory|
      serial = File.join(directory, 'serial.log').tap { |path| File.write(path, '') }
      built = { flags: [], compiler: 'clang', program_sha256: '0' * 64, machine: Struct.new(:memory_mib).new(512) }
      [[[], 'hvf', 'erx.trace=0'], [[], 'tcg', "#{tcg} erx.trace=0"], [['erx.trace=1'], 'hvf', 'erx.trace=1']].each do |words, accel, line|
        lines = []
        boot = lambda do |command_line:, **|
          lines << command_line
          { 'serial_log' => serial, 'image_sha256' => '1' * 64, 'qemu_version' => 'QEMU 0', 'reused_from' => nil }
        end
        guest = Erx::PosixBench::Guest.new(root: ROOT, runner: nil, kernel_words: words)
        booted = replacing(build: ->(**) { built }, boot: boot) { guest.call(benchmark, cells: [], cpus: 1, accel: accel) }
        assert_equal [line], lines
        assert_equal line, booted.environment.fetch('command_line')
      end
    end
  end
end
