# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'zlib'

require_relative 'bench_record'
require_relative 'error'
require_relative 'json_input'

module Erx
  # What one measurement from erx_otp_bench:run/3 must say before it is believed, whether
  # stock OTP printed it or the guest did: the workload, sizes and emulator flavour that
  # were asked for, one scheduler, and one positive finite time per sample. The numbers in
  # a refusal are never echoed; a guest's text is untrusted and the reason is shown on a
  # terminal.
  module BenchMeasurement
    MD5_HEX = /\A[0-9a-f]{32}\z/

    module_function

    # Raises Erx::Error naming the first field that is wrong.
    def validate(value, workload:, iterations:, samples:, flavour:)
      measured(value.is_a?(Hash), 'is not a JSON object')
      asked = { 'workload' => workload, 'iterations' => iterations, 'samples' => samples,
                'emu_flavor' => flavour, 'schedulers' => 1 }
      asked.each { |field, want| measured(value[field].eql?(want), "field #{field} is not the requested #{want}") }
      measured(positive_integer?(value['operations']), 'field operations is not a positive integer')
      measured(value['beam_md5'].is_a?(String) && MD5_HEX.match?(value['beam_md5']),
               'field beam_md5 is not a lowercase MD5 digest')
      times = value['ns_per_operation']
      measured(times.is_a?(Array) && times.size == samples, 'field ns_per_operation is not one number per sample')
      measured(times.all? { |time| time.is_a?(Numeric) && time.finite? && time.positive? },
               'field ns_per_operation holds a time that is not positive and finite')
    end

    def measured(valid, reason)
      raise Error, "benchmark measurement #{reason}" unless valid
    end

    def positive_integer?(value) = value.is_a?(Integer) && value.positive?

    # The BENCH line a guest prints for one cell (docs/design-bench.md, "A benchmark"):
    # BENCH, a space, and one JSON object of at most 64 KiB in printable ASCII, in clock
    # ticks. Every field has a type and a bound, every unknown field is refused, and a
    # refusal names the field, never the line's text. The cell's benchmark and operation
    # names, and so its file name, are the declared ones the line is checked against.
    # A histogram needs no length bound of its own: its buckets are disjoint, each holds a
    # sample, and together they hold the cell's samples, at most what the profile asked.
    LINE_BYTES = 64 << 10
    TICK = (0..((1 << 64) - 1))
    COUNT = (0..1_000_000_000)
    FREQUENCY_HZ = (1..10_000_000_000)
    LARGEST = 16
    RAW = 1000
    PHASES = 16
    # What a guest may report; the host alone decides timed_out, rejected and not_run.
    # NOT_RUN is a cell's reason when its boot ended and printed no line for it.
    NOT_RUN = 'the guest printed no line for it'
    GUEST_STATUSES = %w[measured partial unsupported failed].freeze
    # The clocks a guest's lines read; a POSIX guest's monotonic clock ticks in nanoseconds.
    GUEST_CLOCKS = %w[counter virtual monotonic].freeze
    MONOTONIC_HZ = 1_000_000_000
    REQUIRED = %w[benchmark operation conditions frequency_hz status samples counts].freeze
    # The tick statistics: every profile's line but a sustained one's carries the first two.
    TICKED = %w[histogram largest].freeze
    TICK_STATISTICS = (TICKED + %w[min max uncertainty total raw phases excess]).freeze
    # The optional fields, and the profile each belongs to (nil: any profile).
    OPTIONAL = { 'reason' => nil, 'min' => nil, 'max' => nil, 'uncertainty' => nil, 'total' => 'fast',
                 'raw' => 'expensive',
                 'phases' => 'periodic', 'excess' => 'periodic' }.freeze
    CONDITIONS = %w[load placement parameters clock batch].freeze
    COUNTS = %w[lost early missed].freeze
    # The CLOCK line: one per boot, the guest's calibration (docs/design-bench.md, "A
    # benchmark", "The one clock"), which becomes the record's clock group.
    CLOCK_FIELDS = %w[clock frequency_hz increment read_cost wait_rounding cycles_per_tick pairs].freeze
    # The CLOCK line's optional field: the words a harness started the guest with, which a
    # guest started with none does not write (docs/design-bench.md, "The program rows on
    # the board"). It is the run's, not the clock's, so the clock group never carries it.
    ARGUMENTS = 'arguments'
    MAX_ARGUMENTS = 8
    # Cycles per counter tick, the CPU's frequency over the counter's, is at most this.
    MAX_CYCLES_PER_TICK = 1000
    PAIR_FIELDS = %w[cpus before after].freeze
    PAIRS = 64
    CPU = (0..255)
    OFFSET = (-(1 << 63)..((1 << 63) - 1))
    # A sustained cell's WINDOW line (docs/design-bench.md, "A sustained cell"): one
    # thread's window, the whole line at most WINDOW_LINE_BYTES.
    WINDOW_LINE_BYTES = 160
    WINDOW_PLACE = %w[window thread].freeze
    WINDOW_COUNTS = BenchRecord::WINDOW_COUNTS
    THREADS = (1..8)
    WINDOW_MS = (1..60_000)
    # Every BENCH, CLOCK and WINDOW line ends with its checksum (docs/design-bench.md, "A
    # benchmark"): a space and eight lowercase hexadecimal digits, the CRC-32 of the line's
    # bytes before that space as zlib computes it. A line's bounds are of the line without it.
    CHECKSUM_BYTES = 9
    # The most a line and its MORE lines join to: a line, its kind and its checksum.
    JOINED_BYTES = LINE_BYTES + CHECKSUM_BYTES

    # The cell one BENCH line reports for one of asked's benchmarks, which the line's
    # benchmark field names. Raises Erx::Error naming the first field that is wrong; the
    # line's text is never quoted. A sustained cell's windows are its WINDOW lines, the
    # lines between the boot's previous BENCH line and this one.
    def cell(text, asked, windows: []) = refusing('BENCH') { bench_cell(unsealed(text, 'BENCH'), asked, windows: windows) }

    # One thread's window from a WINDOW line: its window and thread, and its passes,
    # longest gap, lost turns and the ticks they took. Raises Erx::Error naming the first
    # wrong field; the line's text is never quoted.
    def window(text) = refusing('WINDOW') { window_sample(unsealed(text, 'WINDOW')) }

    # A sustained cell's windows from its WINDOW lines: exactly one for each of windows
    # windows and threads threads, window by window and thread by thread, in the order
    # written. By window, each thread's counts. Raises Erx::Error naming the first line that
    # is missing, misplaced or one too many.
    def windows(lines, windows:, threads:)
      places = (0...windows).to_a.product((0...threads).to_a)
      refusing('WINDOW') { need(lines.size <= places.size, 'past the last window and thread is one too many') }
      samples = lines.map { |text| window(text) }
      refusing('WINDOW') do
        places.each_with_index do |(window, thread), index|
          need(samples[index], "for window #{window}, thread #{thread} is missing")
          need(samples[index].values_at(*WINDOW_PLACE) == [window, thread], "for window #{window}, thread #{thread} is misplaced")
        end
      end
      BenchRecord.frozen(samples.map { |sample| sample.slice(*WINDOW_COUNTS) }.each_slice(threads).to_a)
    end

    # The first [window, thread] in which a thread made no pass, or nil.
    def idle(windows)
      windows.each_with_index do |threads, window|
        thread = threads.index { |kept| kept.fetch('iterations').zero? }
        return [window, thread] if thread
      end
      nil
    end

    # The clock group one CLOCK line reports, frozen through. Each pair of CPUs, lower
    # first, a cell was stamped across has its offset interval before the cells and after
    # them, each [lowest, highest] in ticks of the second CPU's counter less the first's,
    # or null where the stamps contradicted each other. cycles_per_tick is a number, or
    # unknown where the CPU's cycle counter could not be read. Raises Erx::Error naming
    # the first wrong field.
    def clock(text) = refusing('CLOCK') { clock_group(unsealed(text, 'CLOCK')) }

    # The checksum of a line's bytes: eight lowercase hexadecimal digits of their CRC-32.
    def checksum(line) = format('%08x', Zlib.crc32(line.b))

    # A line as a guest writes it, ending with its checksum: what the host tests and the
    # fuzz seeds make their lines through, as the guests' formatters do.
    def sealed(line) = "#{line} #{checksum(line)}"

    # The line without its checksum, the one check of a line's checksum, made on every line
    # (each joined from its MORE pieces) before any field of it is read. A line whose
    # checksum is missing or does not match its bytes is refused whole: a line damaged on
    # its way, on a serial line or by a console that splits or merges lines, costs its cell
    # and never reaches the validator as a number.
    def unsealed(text, kind)
      line, space, sum = text.is_a?(String) ? text.b.rpartition(' ') : []
      raise Error, "#{kind} line: the line's checksum does not match" unless space == ' ' && sum == checksum(line)

      line
    end

    # One benchmark a boot runs (docs/design-bench.md, "The gates"): the declared
    # benchmark (a BenchSuite::Benchmark), its landing cells in that boot, and the
    # BenchRecord::Profile each of its operations ran at.
    Wanted = Data.define(:benchmark, :cells, :profiles)

    # What a boot asked of its guest: the benchmarks it runs (Wanted), in the order their
    # cells are recorded, the clock the environment reads, and the CPU pairs, lower
    # first, that its two-CPU cells span. One CLOCK line serves every benchmark. arguments
    # are the words the boot's line gave the run, from the one function that makes the
    # line, or nil for a guest started with none.
    Asked = Data.define(:benchmarks, :clock, :pairs, :arguments) do
      def initialize(benchmarks:, clock:, pairs:, arguments: nil) = super

      # The benchmark a line names, or nil.
      def find(name) = benchmarks.find { |wanted| wanted.benchmark.name == name }

      # Every asked cell as [wanted, declared], in order.
      def cells = benchmarks.flat_map { |wanted| wanted.cells.map { |declared| [wanted, declared] } }
    end

    # A boot's clock group and cells from the guest lines it printed, each a BENCH or a
    # CLOCK line (docs/design-bench.md, "A benchmark"), held to what the boot asked. A
    # BENCH line reports one cell of the asked benchmark it names, once, on its clock; a
    # handshake's in batch
    # 1. The CLOCK line reads asked's clock and calibrates exactly its pairs. Without
    # exactly one such CLOCK line the boot has no calibration and its cells are rejected,
    # and so is a cell whose frequency is not the CLOCK line's. A failed cell stays failed
    # in both only when its failure does not depend on the clock (a lost wake, a wrong
    # status), and keeps only its status, reason and counts. A calibrated handshake carries
    # the clock's read cost and increment. An asked cell no accepted line reported is
    # not_run, timed_out when the boot timed_out before the guest reported it, or rejected
    # when a BENCH line was refused; one reported more than once is rejected, whatever its
    # lines said. A not_run cell's reason is not_run, which a board's reader gives when
    # the boot's end was not seen (BoardLog). The cells come in asked's order, and each
    # refused line's reason is returned in refused, never its text.
    def boot(lines, asked, timed_out: false, not_run: NOT_RUN)
      whole, broken = joined(lines)
      clocks, others = whole.partition { |text| line_of?(text, 'CLOCK') }
      refusal = arguments_refusal(clocks, asked, timed_out: timed_out, not_run: not_run)
      return refusal if refusal

      benches, trailing = with_windows(others)
      answers = benches.map { |text, windows| judged { asked_cell(cell(text, asked, windows: windows), asked) } } + broken
      answers << 'WINDOW lines are followed by no BENCH line' unless trailing.empty?
      accepted, refused = answers.partition { |answer| answer.is_a?(Array) }
      reported = accepted.group_by(&:first).transform_values { |pairs| pairs.map(&:last) }
      calibration = clocks.size == 1 ? judged { calibrated(clocks.first, asked) } : 'the boot has not exactly one CLOCK line'
      group = calibration unless calibration.is_a?(String)
      cells = asked.cells.map do |entry|
        case reported.fetch(entry, [])
        in [found] then verdict(found, group, entry.first)
        in [] unless refused.empty?
          unreported(entry, asked, status: 'rejected', reason: 'a line of the boot was refused')
        in [] if timed_out then unreported(entry, asked, status: 'timed_out', reason: 'the boot timed out before its line')
        in [] then unreported(entry, asked, status: 'not_run', reason: not_run)
        else unreported(entry, asked, status: 'rejected', reason: 'the guest reported it more than once')
        end
      end
      { clock: group, cells: cells, refused: refused + [calibration].grep(String) }
    end

    # Every cell asked asks, rejected for reason, with no samples: a boot whose lines the
    # host refuses whole, as a board's reader refuses an entry that booted twice.
    def rejected(asked, reason:, status: 'rejected')
      asked.cells.map { |entry| unreported(entry, asked, status: status, reason: reason) }
    end

    # A boot that asked its run's arguments is judged whole or not at all: unless exactly
    # one accepted CLOCK line reports exactly those arguments, every asked cell is
    # rejected, or timed_out when no line reported them and the boot timed out first.
    # That is a refusal of the run, not a missing calibration, which would keep another
    # run's clock-independent failures and gaps in this one's record. nil when the boot
    # asked no arguments or its run reported them. A boot whose end was not seen (a reader's
    # not_run reason other than NOT_RUN) and that reported nothing is not judged: its cells
    # are not_run with that reason.
    def arguments_refusal(clocks, asked, timed_out:, not_run:)
      return if asked.arguments.nil?

      reported = clocks.map { |text| judged { clock(text) } }.grep(Hash).filter_map { |group| group[ARGUMENTS] }
      return if reported == [asked.arguments]

      reason = reported.empty? ? 'the run did not report its arguments' : 'the run reported arguments other than its line'
      status = reported.empty? && timed_out ? 'timed_out' : 'rejected'
      status, reason = 'not_run', not_run if reported.empty? && !timed_out && not_run != NOT_RUN
      { clock: nil, cells: rejected(asked, reason: reason, status: status), refused: [reason] }
    end

    def line_of?(text, kind) = text.is_a?(String) && text.b.start_with?("#{kind} ")

    # The lines with each line's pieces joined back, and a refusal for each line whose
    # pieces were refused. A guest whose console splits a long line writes it as its
    # first piece and then MORE lines, each MORE, a space and the next piece
    # (docs/design-bench.md, "A benchmark"). A MORE line that continues no line or carries
    # no byte, or pieces that join to more than LINE_BYTES and a checksum, are refused with
    # the line they continue; nothing longer is ever built. A line with no MORE lines
    # passes as it came, whatever it is, for the line's own reader to judge.
    def joined(lines)
      answers = lines.slice_before { |text| !line_of?(text, 'MORE') }.map do |head, *more|
        more.empty? && !line_of?(head, 'MORE') ? [head] : judged { join(head, more) }
      end
      answers.partition { |answer| answer.is_a?(Array) }.then { |whole, refused| [whole.flatten(1), refused] }
    end

    # A line and its MORE lines as one line, or Erx::Error naming why they are refused.
    def join(head, more)
      raise Error, 'a MORE line continues no line' if line_of?(head, 'MORE') || !head.is_a?(String)

      pieces = more.map { |text| text.b.delete_prefix('MORE ') }
      raise Error, 'a MORE line carries no bytes' if pieces.any?(&:empty?)
      raise Error, "a line and its MORE lines are longer than #{LINE_BYTES} bytes and a checksum" if
        head.bytesize + pieces.sum(&:bytesize) > JOINED_BYTES

      [head.b + pieces.join]
    end

    # Each line but a WINDOW line, with the WINDOW lines between it and the line before
    # it, and the WINDOW lines no other line follows.
    def with_windows(lines)
      chunks = lines.slice_after { |text| !line_of?(text, 'WINDOW') }.to_a
      trailing = chunks.last&.all? { |text| line_of?(text, 'WINDOW') } ? chunks.pop : []
      [chunks.map { |chunk| [chunk.last, chunk[0...-1]] }, trailing]
    end

    # The block's answer, or the reason it was refused.
    def judged
      yield
    rescue Error => e
      e.message
    end

    # The asked cell a line's cell reports, and the cell: [[wanted, declared], cell].
    def asked_cell(cell, asked)
      conditions = cell.conditions
      entry = asked.cells.find do |wanted, declared|
        [wanted.benchmark.name, declared.operation, declared.load, declared.placement, declared.parameters] ==
          [cell.benchmark, cell.operation, conditions.load, conditions.placement, conditions.parameters]
      end
      refusing('BENCH') do
        need(entry, 'reports a cell the boot did not ask for')
        wanted, declared = entry
        need(conditions.clock == asked.clock, 'reads a clock that is not the one the boot reads')
        need(!handshake?(cell, wanted) || conditions.batch == 1, 'times a handshake in batches, not in batch 1')
        need(declared.cpus == 1 || cell.status == 'unsupported' || !asked.pairs.empty?,
             'times across two CPUs the boot did not calibrate')
      end
      [entry, cell]
    end

    # The clock group of the boot's CLOCK line, on the clock asked and over its pairs.
    def calibrated(text, asked)
      group = clock(text)
      refusing('CLOCK') do
        need(group.fetch('clock') == asked.clock, 'field clock is not the clock the boot reads')
        need(group.fetch('pairs').map { |pair| pair.fetch('cpus') }.sort == asked.pairs.sort,
             'field pairs does not calibrate the pairs the boot asked for')
        need(group[ARGUMENTS] == asked.arguments, 'field arguments is not what the boot gave its run')
      end
      BenchRecord.frozen(group.except(ARGUMENTS))
    end

    # An asked cell, [wanted, declared], no single accepted line reported, with no samples.
    def unreported((wanted, declared), asked, status:, reason:)
      BenchRecord::Cell.new(benchmark: wanted.benchmark.name, operation: declared.operation,
                            conditions: BenchRecord::Conditions.new(load: declared.load, placement: declared.placement,
                                                                    parameters: declared.parameters, clock: asked.clock,
                                                                    batch: 1),
                            profile: wanted.profiles.fetch(declared.operation), status: status, reason: reason,
                            counts: COUNTS.to_h { |name| [name, 0] }, detail: {})
    end

    def handshake?(cell, wanted) = wanted.benchmark.operations.fetch(cell.operation).handshake

    def verdict(cell, group, wanted)
      unjudged = if group.nil? then 'no valid CLOCK line in the boot'
                 elsif cell.detail['frequency_hz'] != group.fetch('frequency_hz')
                   'frequency differs from the CLOCK line'
                 end
      return quantized(cell, group, wanted) if unjudged.nil?
      return stripped(cell, status: 'failed', reason: cell.reason) if clock_free_failure?(cell)

      stripped(cell, status: 'rejected', reason: unjudged)
    end

    # A handshake's cell is timed one operation per sample, however short (docs/design-bench.md,
    # "The one clock"), so it carries the clock's read cost and increment beside its samples.
    def quantized(cell, group, wanted)
      return cell unless handshake?(cell, wanted)

      BenchRecord::Cell.new(**cell.to_h, detail: cell.detail.merge(group.slice('read_cost', 'increment')))
    end

    # A failure the clock did not judge: a lost wake, or a wrong result the counts do not
    # show. An early return is judged by the clock, so a cell failed only by early returns
    # fails nothing without one.
    def clock_free_failure?(cell)
      cell.status == 'failed' && (cell.counts.fetch('lost').positive? || cell.counts.fetch('early').zero?)
    end

    # The cell with no tick statistics, which a boot without a calibration cannot vouch for.
    def stripped(cell, status:, reason:) = BenchRecord::Cell.new(**cell.to_h, status: status, reason: reason, detail: {})

    # A line's refusals, from its own checks and from the record part it builds, each
    # say once which kind of line was refused.
    def refusing(kind)
      yield
    rescue BenchRecord::Invalid => e
      raise Error, "#{kind} line #{e.reason}"
    end

    def bench_cell(text, asked, windows:)
      fields = decode(text, kind: 'BENCH', required: REQUIRED, known: REQUIRED + TICKED + OPTIONAL.keys,
                      max_bytes: LINE_BYTES)
      wanted = asked.find(fields['benchmark'])
      need(wanted, 'field benchmark is not a benchmark the boot runs')
      operation = wanted.profiles.keys.find { |name| name == fields['operation'] }
      need(operation, 'field operation is not one the benchmark declares')
      profile = wanted.profiles.fetch(operation)
      swept = profile.name == 'periodic' && wanted.benchmark.operations.fetch(operation).sweep
      samples = fields['samples']
      need(count?(samples) && samples <= profile.samples, 'field samples is not a count the profile allows')
      status = fields['status']
      need(GUEST_STATUSES.include?(status), 'field status is not one a guest reports')
      need(frequency?(fields['frequency_hz']), 'field frequency_hz is not a frequency')
      if profile.name == 'sustained'
        return sustained_cell(fields, benchmark: wanted.benchmark.name, operation: operation, profile: profile, lines: windows)
      end

      need(windows.empty?, 'follows WINDOW lines but is not a sustained cell')
      need((TICKED - fields.keys).empty?, 'lacks a required field')
      # The cell itself holds a measured cell to every sample, the reason to its
      # character set and the extremes to their buckets, whether read from a line or a file.
      BenchRecord::Cell.new(benchmark: wanted.benchmark.name, operation: operation,
                            conditions: conditions(fields['conditions']), profile: profile, status: status,
                            reason: fields['reason'], counts: counts(fields['counts']),
                            detail: detail(fields, profile: profile.name, samples: samples, swept: swept))
    end

    # A sustained cell (docs/design-bench.md, "A sustained cell"): its samples are its
    # windows, each thread's counts from the WINDOW lines before it, and it carries no tick
    # statistic. A measured cell in which a thread made no pass in a window is failed.
    def sustained_cell(fields, benchmark:, operation:, profile:, lines:)
      need((fields.keys & TICK_STATISTICS).empty?, 'holds a tick statistic, which a sustained cell has none of')
      conditions = conditions(fields['conditions'])
      threads, window_ms = conditions.parameters.values_at('threads', 'window-ms')
      need(threads.is_a?(Integer) && THREADS.cover?(threads), 'field conditions.parameters.threads is not a thread count')
      need(window_ms.is_a?(Integer) && WINDOW_MS.cover?(window_ms),
           'field conditions.parameters.window-ms is not a window length')
      kept = windows(lines, windows: fields['samples'], threads: threads)
      status, reason = fields.values_at('status', 'reason')
      idle = idle(kept) if status == 'measured'
      status, reason = 'failed', "thread #{idle.last} made no pass in window #{idle.first}" if idle
      BenchRecord::Cell.new(benchmark: benchmark, operation: operation, conditions: conditions, profile: profile,
                            status: status, reason: reason, counts: counts(fields['counts']),
                            detail: { 'frequency_hz' => fields['frequency_hz'], 'windows' => kept })
    end

    def window_sample(text)
      need(text.is_a?(String) && text.bytesize <= WINDOW_LINE_BYTES, "is longer than #{WINDOW_LINE_BYTES} bytes")
      fields = decode(text, kind: 'WINDOW', required: WINDOW_PLACE + WINDOW_COUNTS, known: WINDOW_PLACE + WINDOW_COUNTS,
                            max_bytes: WINDOW_LINE_BYTES)
      need(WINDOW_PLACE.all? { |name| count?(fields[name]) }, 'field window or thread is not a count')
      need(WINDOW_COUNTS.all? { |name| tick?(fields[name]) }, 'field iterations, longest, lost or waited is not a 64-bit count')
      fields
    end

    def clock_group(text)
      fields = decode(text, kind: 'CLOCK', required: CLOCK_FIELDS, known: [*CLOCK_FIELDS, ARGUMENTS], max_bytes: LINE_BYTES)
      need(!fields.key?(ARGUMENTS) || (fields[ARGUMENTS].is_a?(Array) && fields[ARGUMENTS].size <= MAX_ARGUMENTS &&
                                       fields[ARGUMENTS].all? { |word| word.is_a?(String) && !word.empty? }),
           "field arguments is not at most #{MAX_ARGUMENTS} words")
      need(GUEST_CLOCKS.include?(fields['clock']), 'field clock is not a guest clock')
      need(frequency?(fields['frequency_hz']), 'field frequency_hz is not a frequency')
      need(fields['clock'] != 'monotonic' || fields['frequency_hz'] == MONOTONIC_HZ,
           'field frequency_hz is not nanoseconds on the monotonic clock')
      need(tick?(fields['increment']) && fields['increment'].positive?, 'field increment is not a positive tick count')
      %w[read_cost wait_rounding].each { |name| need(tick?(fields[name]), "field #{name} is not a tick count") }
      cycles = fields['cycles_per_tick']
      need(cycles == 'unknown' || (cycles.is_a?(Numeric) && cycles.finite? && cycles.positive? &&
                                   cycles <= MAX_CYCLES_PER_TICK),
           'field cycles_per_tick is not a positive number or unknown')
      pairs(fields['pairs'])
      BenchRecord.frozen(fields)
    end

    # The JSON object of a kind's line: printable ASCII, bounded, no key twice, every
    # required key and no unknown one, frozen.
    def decode(text, kind:, required:, known:, max_bytes:)
      prefix = "#{kind} "
      need(text.is_a?(String) && text.b.start_with?(prefix), "does not begin with #{kind} and a space")
      body = text.b.delete_prefix(prefix)
      need(body.bytesize <= max_bytes, "is longer than #{max_bytes} bytes")
      need(body.each_byte.all? { |byte| byte.between?(0x20, 0x7e) }, 'holds a byte that is not printable ASCII')
      # No field's character set needs an escape, and a decoded \u escape could be invalid
      # UTF-8; json also reads /* */ comments. Refusing both keeps the bytes the values.
      need(!body.match?(%r{[\\/]}), 'holds a backslash or a slash')
      fields = parsed(body, kind: kind)
      need(fields.is_a?(Hash), 'is not a JSON object')
      need((required - fields.keys).empty?, 'lacks a required field')
      need((fields.keys - known).empty?, 'holds an unknown field')
      fields
    end

    # JsonInput's refusals name the line's kind, never its text.
    def parsed(body, kind:)
      JsonInput.parse(body, max_bytes: LINE_BYTES, max_nesting: 4, label: 'it')
    rescue Error => e
      need(false, "is not one JSON object nested at most four deep (#{e.message})")
    end

    def conditions(value)
      need(value.is_a?(Hash) && value.keys.sort == CONDITIONS.sort, 'field conditions does not hold its members')
      parameters = value['parameters']
      need(parameters.is_a?(Hash) && parameters.size <= 8 &&
           parameters.all? { |name, given| BenchRecord::NAME.match?(name) && parameter?(given) },
           'field conditions.parameters is not names of counts or names')
      need(GUEST_CLOCKS.include?(value['clock']), 'field conditions.clock is not a guest clock')
      need(value['batch'].is_a?(Integer) && count?(value['batch']), 'field conditions.batch is not a count')
      need(%w[load placement].all? { |name| value[name].is_a?(String) && BenchRecord::NAME.match?(value[name]) },
           'field conditions.load or conditions.placement is not a plain name')
      BenchRecord::Conditions.new(**value.transform_keys(&:to_sym))
    end

    # An integer in range: JSON's 5.0 is a Float, which Range#cover? would let through.
    def tick?(value) = value.is_a?(Integer) && TICK.cover?(value)
    def count?(value) = value.is_a?(Integer) && COUNT.cover?(value)

    def frequency?(value) = value.is_a?(Integer) && FREQUENCY_HZ.cover?(value)

    def pairs(value)
      need(value.is_a?(Array) && value.size <= PAIRS &&
           value.all? { |pair| pair.is_a?(Hash) && pair.keys.sort == PAIR_FIELDS.sort },
           'field pairs is not at most 64 objects of cpus, before and after')
      need(value.all? { |pair| cpu_pair?(pair['cpus']) }, 'field pairs holds cpus that are not two CPUs, lower first')
      need(value.map { |pair| pair['cpus'] }.uniq.size == value.size, 'field pairs names one pair twice')
      need(value.all? { |pair| [pair['before'], pair['after']].all? { |interval| interval?(interval) } },
           'field pairs holds an interval that is neither null nor a lowest and highest offset')
    end

    def cpu_pair?(value) = ends?(value, CPU) && value.first < value.last
    def interval?(value) = value.nil? || (ends?(value, OFFSET) && value.first <= value.last)
    def ends?(value, range) = value.is_a?(Array) && value.size == 2 && value.all? { |end_| end_.is_a?(Integer) && range.cover?(end_) }

    def parameter?(value) = tick?(value) ||
                            (value.is_a?(String) && BenchRecord::NAME.match?(value))

    def counts(value)
      need(value.is_a?(Hash) && value.keys.sort == COUNTS.sort && value.values.all? { |count| count?(count) },
           'field counts is not lost, early and missed counts')
      value
    end

    # The operation file's detail: the histogram, the extremes, the largest samples and
    # whatever the profile adds, each checked against the others. Only a swept periodic
    # cell carries phases and excess.
    def detail(fields, profile:, samples:, swept:)
      wrong = OPTIONAL.find { |name, owner| fields.key?(name) && owner && owner != profile }
      need(wrong.nil?, 'holds a field of another profile')
      histogram = histogram(fields['histogram'], 'histogram')
      need(histogram.sum { |_, _, count| count } == samples, 'field histogram does not hold every sample')
      range = BenchRecord.extremes(fields)
      largest(fields['largest'], range: range, samples: samples)
      need(profile != 'expensive' || fields.key?('raw'), 'field raw is absent from an expensive cell')
      raw(fields['raw'], range: range, samples: samples) if fields.key?('raw')
      if swept
        phases(fields, samples: samples)
      else
        need(!fields.key?('phases') && !fields.key?('excess'), 'holds phases or excess of an operation with no sweep')
      end
      need(!fields.key?('uncertainty') || tick?(fields['uncertainty']), 'field uncertainty is not a tick count')
      need(!fields.key?('total') || tick?(fields['total']), 'field total is not a tick count')
      # A one-way cell's samples are corrected by its pair's offset; a raw total is not.
      need(!(fields.key?('total') && fields.key?('uncertainty')), 'holds a total beside an uncertainty')
      fields.slice('frequency_hz', 'histogram', 'min', 'max', 'largest', 'raw', 'phases', 'excess', 'uncertainty', 'total')
    end

    def histogram(value, name)
      need(BenchRecord.histogram?(value) && value.all? { |bucket| bucket.all?(TICK) },
           "field #{name} is not ascending [low, last, count] buckets of ticks")
      value
    end

    # The largest samples, [sequence, value] with value not increasing, the first the
    # maximum: sixteen, or every sample where there are fewer.
    def largest(value, range:, samples:)
      need(value.is_a?(Array) && value.size == [LARGEST, samples].min &&
           value.all? { |entry| entry.is_a?(Array) && entry.size == 2 && entry.all?(Integer) },
           'field largest is not the sixteen largest [sequence, value] pairs, or every sample')
      need(value.all? { |sequence, sample| (0...samples).cover?(sequence) && range.cover?(sample) } &&
           value.each_cons(2).all? { |(_, high), (_, low)| high >= low } &&
           (value.empty? || value.first.last == range.last),
           'field largest is not samples in descending order from the maximum')
      need(value.map(&:first).uniq.size == value.size, 'field largest names one sample twice')
    end

    def raw(value, range:, samples:)
      need(value.is_a?(Array) && value.size == samples && samples <= RAW && value.all?(Integer) &&
           value.all? { |sample| range.cover?(sample) }, 'field raw is not every sample, at most a thousand')
    end

    # A periodic cell's sixteen sweep phases, [minimum lateness, returns] each, and the
    # histogram of every return's excess above its phase's minimum.
    def phases(fields, samples:)
      phases = fields['phases']
      need(phases.is_a?(Array) && phases.size == PHASES &&
           phases.all? { |entry| entry.is_a?(Array) && entry.size == 2 && entry.all?(Integer) } &&
           phases.all? { |minimum, returns| tick?(minimum) && count?(returns) } &&
           phases.sum(&:last) == samples, 'field phases is not sixteen [minimum, returns] phases of every sample')
      excess = histogram(fields['excess'], 'excess')
      need(excess.sum { |_, _, count| count } == samples, 'field excess does not hold every sample')
    end

    def need(valid, reason) = valid || raise(BenchRecord::Invalid, reason)

    private_class_method :measured, :judged, :verdict, :clock_free_failure?, :stripped, :refusing, :bench_cell,
                         :clock_group, :decode, :line_of?, :with_windows, :sustained_cell, :window_sample, :asked_cell, :calibrated, :arguments_refusal, :unreported, :handshake?, :quantized,
                         :parsed, :conditions, :tick?, :count?, :frequency?, :pairs, :cpu_pair?, :interval?, :ends?,
                         :parameter?, :counts, :detail, :histogram, :largest, :raw, :phases, :need
  end
end
