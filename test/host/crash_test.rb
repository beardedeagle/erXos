# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true
# erx-gate: sanitizers

require 'minitest/autorun'
require 'tmpdir'
require_relative '../../tools/lib/erx/crash_frame'
require_relative '../../tools/fuzz/crash_frame'
require_relative '../../tools/lib/erx/runner'
require_relative '../fixtures/generated_tree'

# Judges the crash record and the crash frame on both sides: the C17 core's
# writer, checker and reader through test/fixtures/crash_driver.c, and the
# harness's reader in tools/lib/erx/crash_frame.rb, which is written apart from
# it. Every refusal is asked of both, and seeded mutations of written frames
# must get the same answer from both.
class CrashTest < Minitest::Test
  FRAME = Erx::CrashFrame
  CODEC = FRAME::CODEC
  BRIEF = FRAME::FORMS.fetch('brief')
  FULL = FRAME::FORMS.fetch('full')
  CAUSE = FRAME::CAUSE
  NORMAL = CODEC.member('boot_value', 'normal')
  TRIAL = CODEC.member('boot_value', 'trial')
  UNKNOWN = CODEC.member('boot_value', 'unknown')
  SLOT_A = CODEC.member('boot_slot', 'a')
  SLOT_B = CODEC.member('boot_slot', 'b')
  SLOT_NONE = CODEC.member('boot_slot', 'none')
  EXIT = CODEC.member('fault_kind', 'exit')
  MEMORY = CODEC.member('fault_kind', 'memory')
  CRC_OFFSET = FRAME::CRC_START - 4
  CAUSE_OFFSET = 24
  NCPUS_OFFSET = 68
  BRIEF_FIELDS = FRAME::SCHEMA.types.fetch('erx_crash_brief').fields.to_h { |field| [field.name, field.offset] }.freeze
  FLAGS_OFFSET = BRIEF_FIELDS.fetch('flags')
  FAULT_OFFSET = BRIEF_FIELDS.fetch('fault')
  TRACE_NONE = FRAME::TRACE_NONE
  STATE = FRAME::SCHEMA.types.fetch('stop_cpu_state').members.freeze
  DRIVER_SECONDS = 30

  ReadAnswer = Data.define(:status, :reason, :check, :length, :frame_start, :frame_end, :record)
  # art is what the writer prints between its opening newline and the header line.
  Written = Data.define(:length, :check, :record, :art, :frame)
  # The art fits a phone's web console.
  ART_LINES_MAX = 12
  ART_COLUMNS_MAX = 36
  # Each machine end's art, by the end that prints it, ends in its caption.
  ART_CAPTIONS = {
    fault: "The ship was destroyed:\n",
    watchdog: "  I cannae hold her together!\n"
  }.freeze
  # The empty lines the art may hold, each with no blanks.
  ART_EMPTY_LINES_MAX = 4

  def setup
    @root = File.expand_path('../..', __dir__)
    @directory = Dir.mktmpdir('erx-crash-')
    @runner = Erx::Runner.new(owner_root: @directory, log_dir: File.join(@directory, 'logs'))
    sanitizers = ENV.fetch('ERX_SANITIZERS', '').split(',').reject(&:empty?)
    raise Erx::Error, 'unsupported crash-test sanitizer' unless (sanitizers - %w[address undefined]).empty?

    @sanitizer_flags = sanitizers.empty? ? [] : ["-fsanitize=#{sanitizers.join(',')}", '-fno-omit-frame-pointer']
    @commands = 0
    @driver = build_driver(core_sources, name: 'crash')
  end

  def teardown
    FileUtils.remove_entry(@directory) if passed? && File.directory?(@directory)
  end

  # Full paths: the sanitizer gate looks for each core source's path in this file's text.
  def core_sources
    %w[kernel/core/crash.c kernel/core/crash_frame.c kernel/core/crash_read.c kernel/core/log.c kernel/core/trace_ring.c]
      .map { |file| File.join(@root, file) }
  end

  def compiler = ENV.fetch('ERX_CLANG', 'clang')

  def build_driver(sources, name:)
    output = File.join(@directory, name)
    @runner.run([compiler, '-std=c17', '-Wall', '-Wextra', '-Werror', '-pedantic', '-O1', '-g',
                 *@sanitizer_flags, *Erx::Generated.include_flags(root: @root),
                 '-I', File.join(@root, 'include'), *sources,
                 File.join(@root, 'test/fixtures/crash_driver.c'), '-o', output],
                name: "compile-#{name}", deadline: 60)
    output
  end

  def drive(commands, driver: @driver)
    @commands += 1
    input = File.join(@directory, "commands-#{@commands}")
    File.write(input, commands.join("\n") << "\n")
    log = File.join(@directory, "output-#{@commands}")
    pid = Process.spawn('gtimeout', '-k', '5', DRIVER_SECONDS.to_s, driver, input, out: log, err: "#{log}.err", in: File::NULL)
    _, status = Process.wait2(pid)
    assert status.success?, "driver failed: #{File.read("#{log}.err")}"
    File.readlines(log, chomp: true)
  end

  def hex(bytes) = bytes.empty? ? '-' : bytes.unpack1('H*')
  def unhex(text) = text == '-' ? ''.b : [text].pack('H*')

  # Everything the driver's write command takes, each with a usable default.
  # ends is :fault for a frame written as the machine goes down on a fault,
  # :watchdog for one the watchdog's end writes, :task for a task's fault the
  # machine survives. states are the stop's states of CPUs 0, 1, ..., or nil
  # for no entries. trace is the driver's TRACE word for the kernel's rings,
  # nil for none.
  def write(form: FULL, cause: CAUSE.fetch(:panic), cpu: 1, value: NORMAL, slot: SLOT_A, nframes: 3, frames: 1, regs: 1,
            kind: 0, message: 'boom', lines: 2, ends: :fault, ncpus: 0, states: nil, trace: nil)
    message_hex = message.nil? ? '-' : message.b.unpack1('H*')
    answer = drive(["write #{form} #{cause} #{cpu} #{value} #{slot} #{nframes} #{frames} #{regs} #{kind} " \
                    "#{message_hex.empty? ? '-' : message_hex} #{lines} #{ends} #{ncpus} #{states_word(states)} #{trace || '-'}"])
    _, length, check, record = answer.fetch(0).split
    printed = unhex(answer.fetch(1).split.fetch(1))
    assert printed.start_with?("\n"), 'the writer opens with a newline'
    header = printed.index("\n#{FRAME::BEGIN_MARKER} ") || flunk('the writer printed no header line')
    Written.new(length: length.to_i, check: check, record: unhex(record),
                art: printed.byteslice(1, header), frame: printed.byteslice(header + 1..))
  end

  def states_word(states) = states.nil? ? '-' : states.join(',')

  def read_c(log)
    fields = drive(["read #{hex(log.b)}"]).fetch(0).split
    ReadAnswer.new(status: fields[1].to_sym, reason: fields[2].to_sym, check: fields[3].to_sym, length: fields[4].to_i,
                   frame_start: fields[5].to_i, frame_end: fields[6].to_i, record: unhex(fields[7]))
  end

  def check_c(bytes) = drive(["check #{hex(bytes)}"]).fetch(0).split.fetch(1).to_sym

  # Both readers give one answer for this log; returns the Ruby reader's.
  def read_both(log)
    ruby = FRAME.read(log)
    assert_same_answer(read_c(log), ruby, log)
    ruby
  end

  def assert_same_answer(native, ruby, log)
    label = hex(log.b[0, 200])
    assert_equal native.status, ruby.status, label
    assert_equal native.reason, ruby.reason || :none, label
    assert_equal native.check, ruby.check || :not_run, label
    assert_equal native.length, ruby.length, label
    if ruby.status == :valid
      assert_equal :ok, FRAME.check(native.record), label
      assert_equal ruby.text, native.record.byteslice(FRAME::RECORD_SIZE..) || '', label
      assert_equal CODEC.decode_layout('erx_crash_brief', native.record, prefix: true).fetch('crc'), ruby.record.fetch('crc'), label
    else
      assert_equal ''.b, native.record, label
      kept = log.b.byteslice(native.frame_start, native.frame_end - native.frame_start).byteslice(0, FRAME::KEPT_BYTES_MAX)
      assert_equal kept, ruby.lines.join, label
    end
  end

  # A record with one change and its CRC made right again, so that the change
  # itself is what the check must see.
  def recrc(record)
    fixed = record.b.dup
    crc = FRAME.crc32c(fixed.byteslice(FRAME::CRC_START..))
    fixed[CRC_OFFSET, 4] = [crc].pack('L<')
    fixed
  end

  def patch(record, offset, bytes)
    changed = record.b.dup
    changed[offset, bytes.bytesize] = bytes.b
    recrc(changed)
  end

  def frame_of(record, **header) = Erx::CrashFrameFuzz.frame_of(record, **header)

  # The vectors of RFC 3720, B.4, and the catalogue's check value.
  def test_crc32c_matches_published_vectors
    vectors = { '123456789' => 0xe3069283, "\0".b * 32 => 0x8a9136aa, "\xff".b * 32 => 0x62a8ab43 }
    vectors.each do |bytes, expected|
      assert_equal expected, FRAME.crc32c(bytes)
      assert_equal "crc #{expected}", drive(["crc #{hex(bytes.b)}"]).fetch(0)
    end
  end

  def test_every_cause_in_both_forms_writes_a_valid_record_and_frame
    faults = { fault: MEMORY, halt: EXIT, watchdog: 0, panic: 0 }
    [BRIEF, FULL].product(faults.to_a).each do |form, (cause, kind)|
      written = write(form: form, cause: CAUSE.fetch(cause), kind: kind)
      assert_equal 'ok', written.check
      assert_equal :ok, FRAME.check(written.record)
      result = read_both(written.frame)
      assert_equal :valid, result.status
      assert_equal CAUSE.fetch(cause), result.record.fetch('cause')
      assert_equal form, result.record.fetch('form')
      assert_equal 'BUILDID8', result.record.fetch('build_id')
      assert_equal 0x1122334455667788, result.record.fetch('uptime_ns')
      assert_equal 5_000_000_000, result.record.fetch('since_pet_ns')
      assert_equal written.record, read_c(written.frame).record
    end
  end

  # Each art ahead of the header is for the person at the console. It is
  # short printable ASCII with at most four empty lines, no line of it can be
  # taken for a marker or names what a harness pattern looks for, and both
  # readers pass over it to the same record as from the frame alone.
  def test_each_art_ahead_of_the_frame_is_plain_short_and_passed_over
    ART_CAPTIONS.each_pair do |ends, caption|
      [BRIEF, FULL].each { |form| assert_plain_art(form: form, ends: ends, caption: caption) }
    end
  end

  def assert_plain_art(form:, ends:, caption:)
    written = write(form: form, ends: ends)
    lines = written.art.lines
    assert_operator lines.size, :>, 1, 'the writer prints its art'
    assert_operator lines.size, :<=, ART_LINES_MAX
    assert_equal caption, lines.reject { |line| line == "\n" }.last,
                 'the caption, the last line that is not empty, is printed'
    assert_operator lines.count("\n"), :<=, ART_EMPTY_LINES_MAX
    lines.each do |line|
      assert_match(/\A[\x20-\x7e]{0,#{ART_COLUMNS_MAX}}\n\z/n, line)
      refute line.start_with?('--'), "#{line.inspect} could begin a marker"
      refute line.include?('erx'), "#{line.inspect} could meet a harness pattern"
      refute line.include?('crash'), "#{line.inspect} could meet a harness pattern"
      refute line.end_with?(" \n"), "#{line.inspect} has trailing blanks"
    end
    result = read_both(written.art + written.frame)
    assert_equal :valid, result.status
    assert_equal written.record, read_c(written.art + written.frame).record
    assert_equal written.art, write(form: form, ends: ends).art, 'the art is the same every time'
  end

  # A fault ending the machine prints the flatline, the watchdog's end the
  # damaged ship, and a task's fault, which the machine survives, the frame
  # alone. All three write the same frame for the same record, and both
  # readers decode it after either art.
  def test_each_end_prints_its_own_art
    [BRIEF, FULL].each do |form|
      written = %i[fault watchdog task].to_h do |ends|
        [ends, write(form: form, cause: CAUSE.fetch(:fault), kind: MEMORY, ends: ends)]
      end
      ART_CAPTIONS.each_pair do |ends, caption|
        assert_equal caption, written.fetch(ends).art.lines.last, "the #{ends} end prints its own art"
      end
      refute_equal written.fetch(:fault).art, written.fetch(:watchdog).art
      assert_equal '', written.fetch(:task).art, "a task's fault prints no art"
      written.each_value do |end_written|
        assert_equal written.fetch(:fault).frame, end_written.frame
        printed = end_written.art + end_written.frame
        assert_equal :valid, read_both(printed).status
        assert_equal end_written.record, read_c(printed).record
      end
    end
  end

  # The driver's END word names one of the three ends; any other is refused.
  def test_the_driver_refuses_an_end_it_does_not_name
    %i[machine Fault].each do |word|
      refusal = assert_raises(Minitest::Assertion) { write(ends: word) }
      assert_includes refusal.message, 'END is fault, watchdog or task'
    end
  end

  def test_the_brief_form_is_128_bytes_and_carries_nothing_else
    written = write(form: BRIEF, cause: CAUSE.fetch(:fault), kind: MEMORY, message: 'passphrase', lines: 4)
    assert_equal FRAME::BRIEF_SIZE, written.length
    assert_equal 128, written.length
    refute_includes written.record, 'passphrase'
    refute_includes written.record, 'log'
    assert_equal 0, FRAME.read(written.frame).record.fetch('nframes')
    assert_equal '', FRAME.read(written.frame).text
  end

  def test_a_form_outside_the_enum_writes_the_brief_form
    written = write(form: 99, message: 'secret')
    assert_equal 'ok', written.check
    assert_equal FRAME::BRIEF_SIZE, written.length
  end

  def test_an_input_that_contradicts_itself_is_written_as_a_panic
    { 'unknown cause' => { cause: 77 },
      'zero cause' => { cause: 0 },
      'fault with no kind' => { cause: CAUSE.fetch(:fault), kind: 0 },
      'fault with an unknown kind' => { cause: CAUSE.fetch(:fault), kind: 99 },
      'halt without exit' => { cause: CAUSE.fetch(:halt), kind: MEMORY },
      'watchdog with a fault' => { cause: CAUSE.fetch(:watchdog), kind: MEMORY },
      'cpu at the limit' => { cause: CAUSE.fetch(:watchdog), cpu: FRAME::CPU_LIMIT } }.each do |name, input|
      written = write(**input)
      assert_equal 'ok', written.check, name
      assert_equal CAUSE.fetch(:panic), FRAME.read(written.frame).record.fetch('cause'), name
    end
    assert_equal 0, FRAME.read(write(cpu: FRAME::CPU_LIMIT).frame).record.fetch('cpu')
    assert_equal FRAME::CPU_LIMIT - 1, FRAME.read(write(cpu: FRAME::CPU_LIMIT - 1).frame).record.fetch('cpu')
  end

  def test_a_boot_pair_outside_the_machine_pages_is_written_as_unknown
    [[UNKNOWN, SLOT_A], [NORMAL, SLOT_NONE], [TRIAL, SLOT_NONE], [0, 0], [9, SLOT_A], [NORMAL, 9]].each do |value, slot|
      record = FRAME.read(write(value: value, slot: slot).frame).record
      assert_equal [UNKNOWN, SLOT_NONE], [record.fetch('boot_value'), record.fetch('boot_slot')]
    end
    [[UNKNOWN, SLOT_NONE], [NORMAL, SLOT_A], [NORMAL, SLOT_B], [TRIAL, SLOT_A], [TRIAL, SLOT_B]].each do |value, slot|
      record = FRAME.read(write(value: value, slot: slot).frame).record
      assert_equal [value, slot], [record.fetch('boot_value'), record.fetch('boot_slot')]
    end
  end

  def test_only_a_panic_keeps_frames_and_only_fault_and_panic_keep_registers
    panic = FRAME.read(write(nframes: 3).frame).record
    assert_equal 3, panic.fetch('nframes')
    assert_equal [0x1000, 0x1001, 0x1002, 0], panic.fetch('frames').first(4)
    assert_equal 64, FRAME.read(write(nframes: 100).frame).record.fetch('nframes')
    assert_equal 0x103f, FRAME.read(write(nframes: 100).frame).record.fetch('frames').last
    assert_equal 0, FRAME.read(write(frames: 0).frame).record.fetch('nframes')
    assert_equal 0x5a5a5a5a5a5a5a5a, panic.fetch('regs').fetch('pc')
    assert_equal 0, FRAME.read(write(regs: 0).frame).record.fetch('regs').fetch('pc')

    fault = FRAME.read(write(cause: CAUSE.fetch(:fault), kind: MEMORY).frame).record
    assert_equal 0, fault.fetch('nframes')
    assert_equal 0x5a5a5a5a5a5a5a5a, fault.fetch('regs').fetch('pc')
    halt = FRAME.read(write(cause: CAUSE.fetch(:halt), kind: EXIT).frame).record
    assert_equal 0, halt.fetch('regs').fetch('pc')
    watchdog = FRAME.read(write(cause: CAUSE.fetch(:watchdog)).frame).record
    assert_equal 0, watchdog.fetch('regs').fetch('pc')
    assert_equal 0, watchdog.fetch('fault').fetch('kind')
  end

  def test_the_message_is_escaped_and_comes_before_the_log
    written = write(message: "bad\e]0;owned\a\nline\xFF", lines: 2)
    text = FRAME.read(written.frame).text
    assert_equal 'ok', written.check
    assert_match(/\A[\x20-\x7e\n]*\z/n, text)
    first, *rest = text.split("\n")
    refute_includes first, "\e"
    assert_includes first, 'bad'
    assert_includes first, 'line'
    assert_equal 2, rest.size
    assert_includes rest.first, 'line 0'
    assert_includes rest.last, 'line 1'
  end

  # The stop's report prints the message through erx_crash_message_text
  # (fiasco/kernel/src/erx/erx_machine_stop.cpp): the record's own escaping,
  # cut only between whole escapes, never longer than the record's message.
  def test_the_reports_message_is_the_records_escaped_text
    message = "bad\e]0;owned\a\tline\xFF".b
    written = write(message: message, lines: -1)
    record_line = FRAME.read(written.frame).text.split("\n").fetch(0)
    assert_equal "message #{record_line.bytesize} #{record_line}", report_message(message, 4096)
    assert_equal 'bad\\x1B]0;owned\\x07\\x09line\\xFF', record_line
    assert_equal 'message 7 bad\\x1B', report_message(message, 7)
    assert_equal 'message 3 bad', report_message(message, 6)
    assert_equal 'message 0 ', report_message(''.b, 64)
  end

  def report_message(message, capacity) = drive(["message #{capacity} #{hex(message)}"]).fetch(0)

  def test_no_message_and_no_log_leave_no_text
    written = write(message: nil, lines: -1)
    assert_equal FRAME::RECORD_SIZE, written.length
    assert_equal '', FRAME.read(written.frame).text
  end

  def test_the_longest_record_keeps_the_newest_whole_lines_and_fits_the_frame
    written = write(message: 'x' * 3000, lines: 800)
    assert_equal 'ok', written.check
    assert_operator written.length, :<=, FRAME::CRASH_SIZE
    assert_operator written.length, :>, FRAME::CRASH_SIZE - 200
    result = read_both(written.frame)
    assert_equal :valid, result.status
    lines = result.text.split("\n")
    assert_includes lines.last, 'line 799'
    numbers = lines.drop(1).map { |line| line[/line (\d+) of/, 1].to_i }
    assert_equal (numbers.first..799).to_a, numbers
    assert_operator written.frame.lines.size, :<=, CODEC.constant('crash_frame_lines_max') + 2
    written.frame.lines[1...-3].each { |line| assert_equal FRAME::LINE_CHARS + 1, line.bytesize }
  end

  # Memory corruption is a common reason to panic: the walk of the log must end
  # however wrong its counters are, or the machine never does.
  def test_corrupted_log_counters_do_not_stop_the_record
      written = write(lines: -2, message: 'boom')
      assert_equal 'ok', written.check
      result = FRAME.read(written.frame)
      assert_equal :valid, result.status
      assert_equal "boom\n", result.text
  end

  def test_a_log_past_its_wrap_still_gives_its_newest_lines
    lines = FRAME.read(write(lines: 3000).frame).text.split("\n")
    assert_includes lines.last, 'line 2999'
    assert_operator lines.size, :>, 100
  end

  # The states a reader has registers for: the ABI file's registers attribute.
  WITH_REGISTERS = FRAME::WITH_REGISTERS
  REGISTER_WORDS = %w[pc sp fp return_address processor_state aux].freeze

  def entry_offset(index) = FRAME::CPUS_OFFSET + index * CODEC.layout_size('erx_crash_cpu')

  # What the driver hands over for CPU index in state, as the record must hold it.
  def expected_entry(index, state)
    settled = STATE.value?(state) ? state : STATE.fetch('unanswered')
    words = REGISTER_WORDS.each_with_index.to_h do |word, position|
      [word, WITH_REGISTERS.include?(settled) ? 0x1000 * (index + 1) + position + 1 : 0]
    end
    { 'cpu' => index, 'state' => settled, **words }
  end

  # Every state, and two outside the enum, over 1, 4 and 16 CPUs: both readers
  # accept the record and the entries read back as the writer settled them.
  def test_cpu_entries_round_trip_for_one_four_and_sixteen_cpus
    states = [*STATE.values, 0, 99]
    [1, 4, 16].each do |ncpus|
      cycle = states.cycle.first(ncpus)
      written = write(form: FULL, cause: CAUSE.fetch(:fault), kind: MEMORY, ncpus: ncpus, states: cycle)
      assert_equal 'ok', written.check, "#{ncpus} CPUs"
      record = read_both(written.frame).record
      assert_equal ncpus, record.fetch('ncpus')
      assert_equal cycle.each_with_index.map { |state, index| expected_entry(index, state) }, record.fetch('cpus')
      untouched = written.record.byteslice(entry_offset(ncpus), FRAME::RECORD_SIZE - entry_offset(ncpus))
      assert untouched.each_byte.all?(&:zero?), "nothing past CPU #{ncpus - 1}"
    end
  end

  def test_the_census_count_is_kept_past_the_entries_and_bounded
    many = write(ncpus: 20, states: Array.new(20, STATE.fetch('stopped')))
    record = read_both(many.frame).record
    assert_equal [20, FRAME::CPU_ENTRIES], [record.fetch('ncpus'), record.fetch('cpus').size]
    past = write(ncpus: FRAME::CPU_LIMIT + 1, states: [STATE.fetch('leader')])
    assert_equal FRAME::CPU_LIMIT, read_both(past.frame).record.fetch('ncpus')
    assert_equal 0, read_both(write(ncpus: 4, states: nil).frame).record.fetch('ncpus')
    assert_equal 0, read_both(write(ncpus: 0, states: [STATE.fetch('leader')]).frame).record.fetch('ncpus')
  end

  # The design's seeded fault for this side: entries copied into the brief form.
  def test_the_brief_form_carries_no_cpu_entry
    written = write(form: BRIEF, ncpus: 4, states: Array.new(4, STATE.fetch('waiting')))
    assert_equal ['ok', FRAME::BRIEF_SIZE], [written.check, written.length]
    assert_equal 0, read_both(written.frame).record.fetch('ncpus')
    refute read_both(written.frame).record.key?('cpus')
  end

  def test_a_census_count_past_the_limit_or_cut_entries_are_refused
    full, = clean_records
    oversized = patch(full, NCPUS_OFFSET, [FRAME::CPU_LIMIT + 1].pack('L<'))
    huge = patch(full, NCPUS_OFFSET, [0xffffffff].pack('L<'))
    cut = full.byteslice(0, entry_offset(2) + 10)
    { oversized => :ncpus, huge => :ncpus, cut => :short }.each do |record, expected|
      assert_equal expected, FRAME.check(record)
      assert_equal expected, check_c(record)
    end
    assert_equal :ncpus, read_both(frame_of(oversized)).check
    assert_equal %i[corrupt header], read_both(frame_of(cut, length: cut.bytesize)).then { |r| [r.status, r.reason] }
  end

  # The clean full record holds CPUs 0 stopped, 1 leader and 2 unanswered.
  def test_each_entry_rule_refuses_on_both_sides
    full, = clean_records
    {
      'a state outside the enum' => patch(full, entry_offset(1) + 4, [99].pack('L<')),
      'a state of zero' => patch(full, entry_offset(0) + 4, [0].pack('L<')),
      'registers where the state has none' => patch(full, entry_offset(2) + 8, "\1"),
      'an auxiliary word where the state has none' => patch(full, entry_offset(2) + 48, "\1"),
      'an entry past the census count' => patch(full, entry_offset(3) + 4, [STATE.fetch('leader')].pack('L<')),
      'a number past the count' => patch(full, entry_offset(3), "\1"),
      'a number that is not its index' => patch(full, entry_offset(1), [2].pack('L<')),
      'the last entry set' => patch(full, FRAME::TRACE_OFFSET - 1, "\1")
    }.each do |name, record|
      assert_equal :cpus, FRAME.check(record), "ruby: #{name}"
      assert_equal :cpus, check_c(record), "c: #{name}"
    end
    named = patch(full, entry_offset(0) + 48, "\1")
    assert_equal [:ok, :ok], [FRAME.check(named), check_c(named)], 'a stopped CPU may name a word'
  end

  # The design's seeded fault for the readers: one of them accepts a state
  # outside the enum. A copy of the Ruby reader without its state test must
  # disagree with the C reader on such a record.
  def test_a_reader_that_accepts_any_state_disagrees
    full, = clean_records
    stray = frame_of(patch(full, entry_offset(2) + 4, [99].pack('L<')))
    assert_equal :cpus, read_both(stray).check
    source = File.read(File.join(@root, 'tools/lib/erx/crash_frame.rb'))
    from = "entry.fetch('cpu') == index && STATES.key?(entry.fetch('state'))"
    assert_equal 1, source.scan(from).size, 'the mutant must edit exactly one place'
    mutant = File.join(@directory, 'crash_frame_mutant.rb')
    File.write(mutant, source.sub(from) { "entry.fetch('cpu') == index" }
                             .gsub(/require_relative '([a-z_]+)'/) { "require '#{File.join(@root, 'tools/lib/erx', Regexp.last_match(1))}'" })
    log = File.join(@directory, 'stray.log')
    File.binwrite(log, stray)
    script = 'print Erx::CrashFrame.read(File.binread(ARGV.fetch(0))).check'
    answer = IO.popen([RbConfig.ruby, '-r', mutant, '-e', script, log], in: File::NULL, &:read)
    assert $?.success?, 'the mutant must load'
    assert_equal 'ok', answer, 'the mutant accepts what the C reader refuses'
  end

  def test_the_report_names_each_cpu_and_its_registers
    states = [STATE.fetch('waiting'), STATE.fetch('unanswered')]
    report = FRAME.report(FRAME.read(write(ncpus: 2, states: states).frame))
    assert_includes report, 'cpu 0: waiting pc 0x1001 sp 0x1002 fp 0x1003 return_address 0x1004 ' \
                            'processor_state 0x1005 aux 0x1006'
    assert_includes report, 'cpu 1: unanswered'
    refute report.any? { |line| line.start_with?('cpus:') }
  end

  def test_a_buffer_full_of_stale_bytes_does_not_reach_the_record
    # The driver fills the buffer with 0xa5 and fails on a byte past the length.
    written = write(form: BRIEF)
    refute_includes written.record, "\xA5".b
  end

  def refusals(full, brief)
    {
      magic: patch(brief, 0, "\0" * 8),
      version: patch(brief, 8, [1].pack('L<')),
      length: patch(brief, 12, [121].pack('L<')),
      form: patch(brief, 20, [3].pack('L<')),
      crc: brief.dup.tap { |record| record.setbyte(100, record.getbyte(100) ^ 1) },
      cause: patch(brief, CAUSE_OFFSET, [5].pack('L<')),
      cpu: patch(brief, 28, [FRAME::CPU_LIMIT].pack('L<')),
      boot: patch(brief, 60, [SLOT_NONE].pack('L<')),
      ncpus: patch(brief, NCPUS_OFFSET, [1].pack('L<')),
      nframes: patch(brief, 64, [1].pack('L<')),
      flags: patch(brief, FLAGS_OFFSET, [TRACE_NONE << 1].pack('L<')),
      fault: patch(patch(brief, CAUSE_OFFSET, [CAUSE.fetch(:fault)].pack('L<')), FAULT_OFFSET, [99].pack('L<')),
      regs: patch(patch(full, CAUSE_OFFSET, [CAUSE.fetch(:watchdog)].pack('L<')).then { |record| zero_frames(record) },
                  FRAME::REGS_OFFSET, "\1"),
      frames: patch(full, FRAME::CPUS_OFFSET - 8, "\1"),
      cpus: patch(full, entry_offset(0) + 4, [99].pack('L<')),
      text: patch(full, FRAME::RECORD_SIZE, "\e")
    }
  end

  def zero_frames(record)
    patch(patch(record, 64, [0].pack('L<')), FRAME::FRAMES_OFFSET, "\0".b * (FRAME::CPUS_OFFSET - FRAME::FRAMES_OFFSET))
  end

  def clean_records
    brief = write(form: BRIEF, cause: CAUSE.fetch(:watchdog)).record
    full = write(form: FULL, cause: CAUSE.fetch(:panic), regs: 0, nframes: 0, lines: 1, ncpus: 3,
                 states: [STATE.fetch('stopped'), STATE.fetch('leader'), STATE.fetch('unanswered')]).record
    [full, brief]
  end

  def test_each_check_refuses_on_both_sides
    full, brief = clean_records
    assert_equal :ok, FRAME.check(full)
    assert_equal :ok, check_c(brief)
    refusals(full, brief).each do |name, record|
      assert_equal name, FRAME.check(record), "ruby #{name}"
      assert_equal name, check_c(record), "c #{name}"
    end
    assert_equal :short, check_c(brief.byteslice(0, FRAME::BRIEF_SIZE - 1))
    assert_equal :short, FRAME.check(brief.byteslice(0, FRAME::BRIEF_SIZE - 1))
    assert_equal :short, check_c(full.byteslice(0, full.bytesize - 1))
    assert_equal :short, FRAME.check(full.byteslice(0, full.bytesize - 1))
    assert_equal :length, check_c(patch(full, 12, [FRAME::RECORD_SIZE - 1].pack('L<')))
    assert_equal :length, check_c(patch(full, 12, [FRAME::CRASH_SIZE + 1].pack('L<')))
  end

  def test_an_all_zero_or_max_field_never_overruns_the_check
    %W[#{"\0".b * FRAME::BRIEF_SIZE} #{"\xFF".b * FRAME::BRIEF_SIZE} #{"\xFF".b * 16_384}].each do |bytes|
      assert_equal :magic, check_c(bytes)
      assert_equal :magic, FRAME.check(bytes)
    end
  end

  def test_the_frame_refusals_of_the_design
    full, brief = clean_records
    good = frame_of(brief)
    assert_equal :valid, read_both(good).status

    lines = good.lines
    cut = read_both(lines[0...-1].join)
    assert_equal %i[truncated cut], [cut.status, cut.reason]
    early = read_both((lines[0...-2] + [lines[-1]]).join)
    assert_equal %i[truncated early_end], [early.status, early.reason]
    assert_equal %i[truncated cut], read_both(good.byteslice(0, 40)).then { |r| [r.status, r.reason] }

    flipped = good.dup
    second_line = lines[0].bytesize + lines[1].bytesize + 10
    flipped.setbyte(second_line, flipped.getbyte(second_line) == 65 ? 66 : 65)
    assert_equal %i[corrupt record], read_both(flipped).then { |r| [r.status, r.reason] }
    assert_equal :crc, FRAME.read(flipped).check

    says_full = frame_of(brief, form_name: 'full', length: full.bytesize)
    assert_equal %i[corrupt line_length], read_both(says_full).then { |r| [r.status, r.reason] }
    brief_header = frame_of(full, form_name: 'brief', length: full.bytesize)
    assert_equal %i[corrupt header], read_both(brief_header).then { |r| [r.status, r.reason] }

    full_says_brief = frame_of(patch(full, 20, [BRIEF].pack('L<')))
    assert_equal :length, read_both(full_says_brief).check
    bad_pair = frame_of(patch(brief, 60, [SLOT_NONE].pack('L<')))
    assert_equal :boot, read_both(bad_pair).check
    counted = frame_of(patch(brief, NCPUS_OFFSET, [1].pack('L<')))
    assert_equal :ncpus, read_both(counted).check
  end

  def test_a_record_whose_length_differs_from_its_frames_is_refused
    full = write(form: FULL, lines: 1).record
    assert_equal :length, read_both(frame_of(full + 'a')).check
    assert_equal :short, read_both(frame_of(patch(full, 12, [full.bytesize + 1].pack('L<')))).check
  end

  def test_header_and_line_shapes
    _, brief = clean_records
    good = frame_of(brief)
    rest = good.lines.drop(1).join
    { "#{FRAME::BEGIN_MARKER}\n" => :header,
      "#{FRAME::BEGIN_MARKER} \n" => :header,
      "#{FRAME::BEGIN_MARKER} brief\n" => :header,
      "#{FRAME::BEGIN_MARKER} brief 0120\n" => :header,
      "#{FRAME::BEGIN_MARKER} brief 121\n" => :header,
      "#{FRAME::BEGIN_MARKER} brief 120 \n" => :header,
      "#{FRAME::BEGIN_MARKER}  brief 120\n" => :header,
      "#{FRAME::BEGIN_MARKER} full #{FRAME::RECORD_SIZE - 1}\n" => :header,
      "#{FRAME::BEGIN_MARKER} full 16385\n" => :header,
      "#{FRAME::BEGIN_MARKER} full 99999999999999999999\n" => :header,
      "#{FRAME::BEGIN_MARKER} huge 120\n" => :header }.each do |header, reason|
      answer = read_both(header + rest)
      assert_equal [:corrupt, reason], [answer.status, answer.reason], header
    end
    assert_equal :absent, read_both("#{FRAME::BEGIN_MARKER}ning brief 120\nrest\n").status
    assert_equal :absent, read_both('').status
    assert_equal :absent, read_both("just a log\nwith lines\n").status
    assert_equal :absent, read_both("no newline at all").status
    second = good.lines.insert(1, good.lines[0]).join
    assert_equal :second_header, read_both(second).reason
    second_end = (good.lines[0...-1] + [good.lines[0], good.lines[-1]]).join
    assert_equal :second_header, read_both(second_end).reason
    assert_equal :no_end, read_both((good.lines[0...-1] + ["text\n", good.lines[-1]]).join).reason
    assert_equal :valid, read_both("before\nmore\n#{good}after\n").status
    assert_equal :valid, read_both(good.gsub("\n", "\r\n")).status
    assert_equal :line_length, read_both(good.lines.then { |l| l[1] = "A#{l[1]}"; l }.join).reason
    assert_equal :base64, read_both(good.lines.then { |l| l[1] = "#{'!' * FRAME::LINE_CHARS}\n"; l }.join).reason
  end

  # The shortest full-form lengths whose last base64 group holds two bytes and one.
  LAST_TWO = FRAME::RECORD_SIZE + ((2 - FRAME::RECORD_SIZE) % 3)
  LAST_ONE = LAST_TWO + 2

  # A frame of a full-form length whose last line ends in group: LAST_TWO bytes
  # end in a group of two bytes and LAST_ONE in a group of one.
  def frame_with_last(length, group)
    count = (length - 1) / FRAME::LINE_BYTES
    filler = 'A' * (((length - 1) % FRAME::LINE_BYTES + 3) / 3 - 1) * 4
    ["#{FRAME::BEGIN_MARKER} full #{length}", *Array.new(count, 'A' * FRAME::LINE_CHARS), filler + group, FRAME::END_MARKER].join("\n") << "\n"
  end

  def test_base64_has_one_spelling
    { [LAST_TWO, 'AAQ='] => :record, [LAST_TWO, 'AAR='] => :base64, [LAST_ONE, 'AQ=='] => :record, [LAST_ONE, 'AR=='] => :base64,
      [LAST_TWO, 'AA=='] => :base64, [LAST_ONE, 'AAA='] => :base64, [LAST_TWO, 'A=A='] => :base64, [LAST_ONE, '=A=='] => :base64 }.each do |(length, group), reason|
      answer = read_both(frame_with_last(length, group))
      assert_equal [:corrupt, reason], [answer.status, answer.reason], "#{length} #{group}"
    end
    lines = frame_of(clean_records.last).lines
    padded_where_none = "#{lines[1].chomp[0...-1]}=\n"
    assert_equal :base64, read_both([lines[0], padded_where_none, *lines[2..]].join).reason
  end

  def test_the_two_readers_agree_on_mutated_frames
    full, brief = clean_records
    random = Random.new(36)
    seeds = [frame_of(full), frame_of(brief), "text\n#{frame_of(brief)}tail\n"]
    400.times do
      bytes = seeds.sample(random: random).b.dup
      random.rand(1..3).times do
        next if bytes.empty?

        case random.rand(5)
        when 0 then bytes.setbyte(random.rand(bytes.bytesize), random.rand(256))
        when 1 then bytes = bytes.byteslice(0, random.rand(bytes.bytesize))
        when 2 then bytes.setbyte(random.rand(bytes.bytesize), 10)
        when 3 then bytes.insert(random.rand(bytes.bytesize), %W[= \r \n #{FRAME::END_MARKER}\n].sample(random: random))
        else bytes.setbyte(bytes.index("\n", random.rand(bytes.bytesize)) || 0, 65)
        end
      end
      read_both(bytes)
    end
  end

  def test_frame_offsets_keep_the_failed_frames_lines
    _, brief = clean_records
    frame = frame_of(brief)
    log = "before\n#{frame[0...-5]}x\nafter\n"
    native = read_c(log)
    ruby = FRAME.read(log)
    assert_equal 'before'.size + 1, native.frame_start
    assert_equal log.byteslice(native.frame_start, native.frame_end - native.frame_start), ruby.lines.join
    assert_equal :no_end, ruby.reason
  end

  def test_the_report_escapes_everything_it_prints
    _, brief = clean_records
    poisoned = frame_of(brief).lines
    poisoned[1] = "\e]0;owned\a\u202e#{'A' * 40}\n"
    report = FRAME.report(FRAME.read(poisoned.join))
    report.each { |line| assert_match(/\A[\x20-\x7e]*\z/, line) }
    refute_empty report.grep(/\\u\{1b\}/)

    valid = FRAME.report(FRAME.read(write(message: "a\e[31m").frame))
    valid.each { |line| assert_match(/\A[\x20-\x7e]*\z/, line) }
    assert_equal 'crash frame: absent', FRAME.report(FRAME.read('')).first
  end

  def test_the_banner_hides_a_frame_before_it
    _, brief = clean_records
    frame = frame_of(brief)
    assert_equal :absent, FRAME.read(frame, after: 'banner').status
    assert_equal :absent, FRAME.read("#{frame}banner\n", after: 'banner').status
    assert_equal :valid, FRAME.read("banner\n#{frame}", after: 'banner').status
    assert_equal :valid, FRAME.read("#{frame.sub('brief', 'bad')}banner\n#{frame}", after: 'banner').status
  end

  def handed_on(form, bytes) = drive(["previous #{form} #{hex(bytes)}"]).fetch(0).split.fetch(1).to_i

  def test_only_a_record_of_the_builds_form_is_handed_on
    full, brief = clean_records
    assert_equal brief.bytesize, handed_on(BRIEF, brief)
    assert_equal full.bytesize, handed_on(FULL, full)
    assert_equal brief.bytesize, handed_on(BRIEF, brief + "\xEE".b * 4096)
    assert_equal 0, handed_on(BRIEF, full)
    assert_equal 0, handed_on(FULL, brief)
    assert_equal 0, handed_on(BRIEF, brief.dup.tap { |record| record.setbyte(100, record.getbyte(100) ^ 1) })
    assert_equal 0, handed_on(BRIEF, brief.byteslice(0, 119))
    assert_equal 0, handed_on(BRIEF, "\xEE".b * 4096)
    assert_equal 0, handed_on(BRIEF, "\0".b * 4096)
    assert_equal 0, handed_on(BRIEF, ''.b)
  end

  # The trace tail (docs/design-debugger.md, "The record's trace tail"). The
  # driver's ring of head H holds its newest DRIVER_FILL (40) records, each
  # naming its CPU and index; "x" is an exhausted ring, "hI" leaves index I half
  # written and "oI" gives index I the next CPU's number.
  RING_FILL = 40
  TRACE_TERMINAL = FRAME::SCHEMA.types.fetch('erx_trace_record').sequence.fetch(:terminal)
  # trace_ring.h's head of an exhausted ring: one past the last index whose even
  # count is below the sequence's terminal value.
  RING_EXHAUSTED = (TRACE_TERMINAL - 3) / 2 + 1
  TAIL_CASES = {
    'one written among eight' => ['100', *Array.new(7, '0')],
    'four written of eight, one younger than its share, one half written, one exhausted' =>
      %w[100 0 50h45 0 5 0 x 0],
    'three written, whose shares round down' => %w[0 60 70 80],
    'sixteen written among twenty' => [*Array.new(16) { |cpu| (200 + cpu).to_s }, '0', '0', '0', '0'],
    'seventeen written among twenty' => ['0', *Array.new(17) { |cpu| (300 + cpu).to_s }, '0', '0'],
    "a record carrying another CPU's number" => %w[100o97 100]
  }.freeze

  # [cpu, index] of each record the tail must hold for rings, in slot order.
  def expected_tail(rings)
    written = rings.each_with_index.reject { |word, _| word.start_with?('0') }.first(FRAME::CPU_ENTRIES)
    share = FRAME::TRACE_RECORDS / written.size
    written.flat_map do |word, cpu|
      head = word.start_with?('x') ? RING_EXHAUSTED : word.to_i
      dropped = word.scan(/[ho](\d+)/).flatten.map(&:to_i)
      ([head - share, 0].max...head).reject { |index| dropped.include?(index) }.map { |index| [cpu, index] }
    end
  end

  def tail_of(written) = read_both(written.frame).record.fetch('trace').map { |entry| [entry.fetch('cpu'), (entry.fetch('seq') - 2) / 2] }

  def test_the_trace_tail_takes_each_written_rings_share_oldest_first
    TAIL_CASES.each do |name, rings|
      written = write(trace: rings.join(','))
      assert_equal 'ok', written.check, name
      assert_equal expected_tail(rings), tail_of(written), name
    end
    four = expected_tail(TAIL_CASES.values.fetch(1))
    assert_equal({ 0 => 8, 2 => 7, 4 => 5, 6 => 8 }, four.map(&:first).tally, 'eight each for four written of eight')
  end

  def test_a_tail_record_keeps_every_field_of_its_ring
    entry = read_both(write(trace: '3').frame).record.fetch('trace').last
    assert_equal({ 'seq' => 6, 'time_ns' => 1_000_002, 'event' => 1, 'cpu' => 0, 'flags' => 0, 'thread' => 2, 'space' => 1,
                   'arg' => [2, 0, 7] }, entry)
    assert_includes FRAME.report(FRAME.read(write(trace: '3').frame)), 'trace cpu 0 index 2 time_ns 1000002 park'
  end

  # A boot whose kernel trace rings did not record (erx.trace=0, a release build's
  # default, or a stop before the boot decided) says so in either form, and the report
  # says "kernel trace rings did not record" where the tail would be, which an empty
  # tail does not (docs/design-debugger.md, "The record's trace tail"). The seeded
  # fault, the writer dropping the bit, fails here.
  def test_a_boot_whose_rings_did_not_record_says_so_in_either_form
    [FULL, BRIEF].each do |form|
      read = read_both(write(form: form, trace: 'none').frame)
      assert_equal TRACE_NONE, read.record.fetch('flags'), "form #{form}"
      assert_empty read.record.fetch('trace', [])
      assert_includes FRAME.report(read), 'kernel trace rings did not record'
    end
    [write(trace: nil), write(trace: '3')].each do |written|
      read = read_both(written.frame)
      assert_equal 0, read.record.fetch('flags')
      refute_includes FRAME.report(read), 'kernel trace rings did not record'
    end
  end

  # The bit and a tail never stand together: the writer handed rings in such a boot
  # writes no tail, and both checks refuse a record that carries both.
  def test_a_record_with_the_bit_carries_no_tail
    written = write(trace: 'none:100,100', lines: 0)
    assert_equal 'ok', written.check
    assert_equal [], tail_of(written)
    with_tail = write(trace: '100,100', lines: 0).record
    both = patch(with_tail, FLAGS_OFFSET, [TRACE_NONE].pack('L<'))
    assert_equal :trace, FRAME.check(both), 'ruby'
    assert_equal :trace, check_c(both), 'c'
  end

  def test_no_rings_rings_never_written_and_the_brief_form_carry_no_tail
    [write(trace: nil), write(trace: Array.new(8, '0').join(','))].each do |written|
      assert_equal [], tail_of(written)
    end
    brief = write(form: BRIEF, trace: '100,100')
    assert_equal FRAME::BRIEF_SIZE, brief.length
  end

  def test_each_tail_rule_refuses_on_both_sides
    full = write(trace: '100,100,100,100', lines: 0).record
    slot = ->(index) { FRAME::TRACE_OFFSET + index * FRAME::TRACE_SIZE }
    empty = "\0".b * FRAME::TRACE_SIZE
    {
      'a record after an empty slot' => patch(patch(full, slot.call(31), full.byteslice(slot.call(0), FRAME::TRACE_SIZE)),
                                              slot.call(30), empty),
      'an odd seq' => patch(full, slot.call(3), [7].pack('Q<')),
      'a zero seq in a record' => patch(full, slot.call(3), [0].pack('Q<')),
      'a CPU past the limit' => patch(full, slot.call(31) + 20, [FRAME::CPU_LIMIT].pack('S<')),
      "one CPU's records apart" => patch(full, slot.call(31) + 20, [0].pack('S<')),
      'records out of order' => patch(full, slot.call(2), [10].pack('Q<')),
      'CPUs out of order' => patch(full, slot.call(0) + 20, [3].pack('S<'))
    }.each do |name, record|
      assert_equal :trace, FRAME.check(record), "ruby: #{name}"
      assert_equal :trace, check_c(record), "c: #{name}"
    end
  end

  # The C and Ruby checks give the same answer on tails mutated at random.
  def test_the_checks_agree_on_mutated_tails
    full = write(trace: '100,0,100,7,100', lines: 0).record
    random = Random.new(7)
    records = Array.new(200) do
      record = full.dup
      random.rand(1..3).times do
        offset = FRAME::TRACE_OFFSET + random.rand(FRAME::TRACE_RECORDS * FRAME::TRACE_SIZE)
        record.setbyte(offset, [0, 1, 2, 0xff, random.rand(256)].sample(random: random))
      end
      recrc(record)
    end
    native = drive(records.map { |record| "check #{hex(record)}" }).map { |line| line.split.fetch(1).to_sym }
    assert_equal records.map { |record| FRAME.check(record) }, native
    assert_includes native, :trace
  end

  # What the driver writes for each tail case, and its check of a tail whose
  # last record names CPU 0 again, after CPU 3's.
  def trace_answers(driver)
    written = TAIL_CASES.values.map do |rings|
      drive(["write #{FULL} #{CAUSE.fetch(:panic)} 1 #{NORMAL} #{SLOT_A} 0 1 0 0 - 0 fault 0 - #{rings.join(',')}"],
            driver: driver).fetch(0)
    end
    apart = patch(write(trace: '100,100,100,100', lines: 0).record, FRAME::TRACE_OFFSET + 31 * FRAME::TRACE_SIZE + 20, [0].pack('S<'))
    none = drive(["write #{FULL} #{CAUSE.fetch(:panic)} 1 #{NORMAL} #{SLOT_A} 0 1 0 0 - 0 fault 0 - none:100,100"],
                 driver: driver)
    both = patch(write(trace: '100,100', lines: 0).record, FLAGS_OFFSET, [TRACE_NONE].pack('L<'))
    written + none + drive(["check #{hex(apart)}", "check #{hex(both)}"], driver: driver)
  end

  # One-line mutants of the core: each must change what these cases see.
  MUTANTS = {
    'crash.c' => [
      ['the CRC starts a field early', '#define ERX_CRASH_CRC_START	(ERX_CRASH_BRIEF_OFF_CRC + sizeof(uint32_t))',
       '#define ERX_CRASH_CRC_START	(ERX_CRASH_BRIEF_OFF_CRC + sizeof(uint16_t))'],
      ['the text check lets a control byte through', "byte != '\\n' && (byte < 0x20 || byte > 0x7e)",
       "byte != '\\n' && (byte < 0x1b || byte > 0x7e)"],
      ['the CPU limit is off by one', 'header.cpu >= ERX_CPU_LIMIT', 'header.cpu > ERX_CPU_LIMIT'],
      ['the writer leaves the buffer', '__builtin_memset(buffer, 0, ERX_CRASH_SIZE);', '(void)0;'],
      ['the check accepts a state outside the enum', 'erx_stop_cpu_state_name(entry.state) == NULL',
       'entry.state == 0'],
      ['the tail is written in a boot whose rings did not record', 'if (rings == NULL || input->trace_none)',
       'if (rings == NULL)'],
      ['the check lets a tail through with the bit', 'erx_crash_trace_fits(bytes, (header->flags & ERX_CRASH_TRACE_NONE) != 0)',
       'erx_crash_trace_fits(bytes, false)'],
      ['the tail is not written', "	erx_crash_write_trace(input, record);", "	(void)erx_crash_write_trace;"],
      ["the writer keeps a record of another CPU", 'seq != 2 * index + 2 || owner != cpu',
       'seq != 2 * index + 2 || (owner != cpu && cpu >= ERX_CPU_LIMIT)'],
      ['the share is taken over one ring too many', 'share = ERX_CRASH_TRACE_RECORDS / covered;',
       'share = ERX_CRASH_TRACE_RECORDS / (covered + 1);'],
      ['the share is taken over every ring', 'share = ERX_CRASH_TRACE_RECORDS / covered;',
       'share = ERX_CRASH_TRACE_RECORDS / input->ntrace;'],
      ['the share is rounded up past the tail', 'share = ERX_CRASH_TRACE_RECORDS / covered;',
       'share = (ERX_CRASH_TRACE_RECORDS + covered - 1) / covered;'],
      ['the check lets a CPU apart through', 'slot.cpu < last.cpu ||', ''],
      ['entries go into the brief form', '	erx_crash_settle(input, &record->header);',
       '	erx_crash_settle(input, &record->header);
	erx_crash_write_cpus(input, record);'],
      ['the message goes unescaped', 'escaped = erx_log_escape(input->message, input->message_length, dst,', "__builtin_memcpy(dst, input->message, input->message_length);
	escaped = (erx_log_escape_result_t){ .written = input->message_length };
	(void)erx_log_escape(input->message, 0, dst,"]
    ],
    'crash_read.c' => [
      ['a header length is unbounded', 'header->length <= ERX_CRASH_SIZE', 'header->length <= ERX_CRASH_SIZE + 1'],
      ['padding bits go unchecked', '(have < 2 && (group & 0xff00) != 0)', '(have < 1 && (group & 0xff00) != 0)']
    ]
  }.freeze

  def test_the_cases_catch_seeded_mutants
    probes = lambda do |driver|
      full, brief = [write_with(driver, form: FULL, lines: 0, regs: 0, nframes: 0), write_with(driver, form: BRIEF)]
      [check_answers(driver, full, brief), read_answers(driver, brief), trace_answers(driver)]
    end
    baseline = probes.call(@driver)
    MUTANTS.each_with_index do |(file, mutants), group|
      mutants.each_with_index do |(name, from, to), index|
        path = File.join(@root, 'kernel/core', file)
        source = File.read(path)
        assert_equal 1, source.scan(from).size, "mutant #{name} must edit exactly one place"
        mutated = File.join(@directory, "mutant-#{group}-#{index}.c")
        File.write(mutated, source.sub(from) { to })
        sources = core_sources.map { |core| core == path ? mutated : core }
        driver = build_driver(sources, name: "mutant-#{group}-#{index}")
        changed = begin
          probes.call(driver) != baseline
        rescue Minitest::Assertion
          true
        end
        assert changed, "mutant survived: #{name}"
      end
    end
  end

  def write_with(driver, form:, lines: 1, regs: 1, nframes: 1)
    states = states_word([STATE.fetch('leader'), STATE.fetch('offline')])
    answer = drive(["write #{form} #{CAUSE.fetch(:panic)} 1 #{NORMAL} #{SLOT_A} #{nframes} 1 #{regs} 0 #{hex("m\ek".b)} #{lines} fault " \
                    "2 #{states} -"],
                   driver: driver)
    unhex(answer.fetch(0).split.fetch(3))
  end

  # One bit flipped either side of the CRC's start, the CPU's limit, a control
  # byte in the text and a CPU's state outside the enum; and the Ruby side's
  # view of what the driver wrote.
  def check_answers(driver, full, brief)
    flip = ->(offset) { brief.dup.tap { |record| record.setbyte(offset, record.getbyte(offset) ^ 1) } }
    cases = [brief, full, patch(brief, 28, [FRAME::CPU_LIMIT].pack('L<')), patch(full, FRAME::RECORD_SIZE, "\e"),
             patch(full, entry_offset(1) + 4, [99].pack('L<')), *(CRC_OFFSET - 4...CRC_OFFSET + 8).map(&flip)]
    drive(cases.map { |bytes| "check #{hex(bytes)}" }, driver: driver) + [full, brief, FRAME.check(full), FRAME.check(brief)]
  end

  def read_answers(driver, brief)
    too_long = "#{FRAME::BEGIN_MARKER} full #{FRAME::CRASH_SIZE + 1}\n"
    drive([frame_of(brief), too_long, frame_with_last(LAST_ONE, 'AR==')].map { |log| "read #{hex(log.b)}" }, driver: driver)
  end
end
