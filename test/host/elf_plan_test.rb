# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true
# erx-gate: sanitizers

require 'minitest/autorun'
require 'tmpdir'
require_relative '../fixtures/elf_fixture'
require_relative '../../tools/lib/erx/runner'
require_relative '../../tools/lib/erx/json_input'
require_relative '../fixtures/generated_tree'

class ElfPlanTest < Minitest::Test
  def setup
    @directory = Dir.mktmpdir('erx-elf-plan-')
    @root = File.expand_path('../..', __dir__)
    @runner = Erx::Runner.new(owner_root: @directory, log_dir: File.join(@directory, 'logs'))
    @planner = File.join(@directory, 'elf-plan')
    sanitizers = ENV.fetch('ERX_SANITIZERS', '').split(',').reject(&:empty?)
    raise Erx::Error, 'unsupported ELF-test sanitizer' unless (sanitizers - %w[address undefined]).empty?
    flags = sanitizers.empty? ? [] : ["-fsanitize=#{sanitizers.join(',')}", '-fno-omit-frame-pointer']
    @runner.run(['clang', '-std=c17', '-Wall', '-Wextra', '-Werror', '-pedantic', '-O1', '-g',
                 *flags, *Erx::Generated.include_flags(root: @root), '-I', File.join(@root, 'include'),
                 File.join(@root, 'liberx/elf_plan.c'),
                 Erx::Generated.path('liberx/generated/abi_reader.c', root: @root),
                 File.join(@root, 'tools/host/input.c'),
                 File.join(@root, 'tools/host/elf_plan.c'), '-o', @planner],
                name: 'compile-elf', deadline: 60)
  end

  def teardown
    FileUtils.remove_entry(@directory) if passed? && File.directory?(@directory)
  end

  def plan(bytes, budget: 16 * 1024 * 1024)
    path = File.join(@directory, 'input.elf')
    File.binwrite(path, bytes)
    record = @runner.run([@planner, path, budget.to_s], name: 'plan-elf', deadline: 30)
    [record.fetch('exit_status'), File.read(record.fetch('log'))]
  rescue Erx::CommandError => error
    [error.result.fetch('exit_status'), File.read(error.result.fetch('log'))]
  end

  def reject(bytes, reason, **options)
    status, output = plan(bytes, **options)
    assert_equal 1, status, output
    assert_match(/error #{Regexp.escape(reason)} /, output)
  end

  def test_named_pipe_is_refused_without_waiting_for_a_writer
    path = File.join(@directory, "input.pipe")
    @runner.run(["mkfifo", path], name: "make-pipe", deadline: 5)
    error = assert_raises(Erx::CommandError) do
      # A planner that waited for a writer would wait forever, so any deadline tells; this one
      # leaves room for the first run of a freshly built sanitized binary on a loaded host.
      @runner.run([@planner, path, "8192"], name: "plan-pipe", deadline: 10)
    end
    assert_equal "failed", error.result.fetch("state")
    assert_equal 1, error.result.fetch("exit_status")
  end

  def test_independent_static_image
    status, output = plan(ElfFixture.valid)
    assert_equal 0, status, output
    value = Erx::JsonInput.parse(output)
    assert_equal 0x10000, value.fetch('fixed_base')
    assert_equal 1024, value.fetch('entry')
    assert_equal 64, value.fetch('phdr_offset')
    assert_equal 8192, value.fetch('output_size')
  end

  def test_dynamic_alignment_preserves_leading_residue
    # A read-write page after the read-execute one, whose first bytes, all zeros, are a
    # dynamic section of one DT_NULL.
    writable = ElfFixture.program(type: 1, flags: 6, offset: 8192, address: 0x2000, file_size: 4096,
                                  alignment: 4096)
    dynamic = ElfFixture.program(type: 2, flags: 6, offset: 8192, address: 0x2000, file_size: 16, alignment: 8)
    bytes = ElfFixture.valid(dynamic: true, origin: 0x1000, source_offset: 4096, alignment: 65536,
                             extra: [writable, dynamic]) + ("\0".b * 4096)
    status, output = plan(bytes)
    assert_equal 0, status, output
    value = Erx::JsonInput.parse(output)
    assert_equal 0, value.fetch('virtual_origin')
    assert_equal 65536, value.fetch('base_alignment')
    assert_equal 4096, value.fetch('loads').first.fetch('mem_offset')
    assert_equal 12288, value.fetch('span')
  end

  def test_missing_duplicate_and_wrong_version_notes_are_refused
    bytes = ElfFixture.valid
    ElfFixture.integer(bytes, 64 + 56, 0, width: 4)
    reject(bytes, 'missing_abi_note')
    duplicate = ElfFixture.program(type: 4, offset: 512, address: 0x10200, file_size: 24)
    reject(ElfFixture.valid(extra: [duplicate]), 'duplicate_abi_note')
    bytes = ElfFixture.valid
    ElfFixture.integer(bytes, 532, 2, width: 4)
    reject(bytes, 'abi_version')
  end

  def test_truncated_note_and_overflowing_load_are_refused
    bytes = ElfFixture.valid
    ElfFixture.integer(bytes, 64 + 56 + 32, 23)
    reject(bytes, 'note_extent')
    bytes = ElfFixture.valid
    ElfFixture.integer(bytes, 64 + 40, 0xffffffffffffffff)
    reject(bytes, 'load_protection_or_size')
  end

  def test_interpreter_and_dynamic_dependencies_are_refused
    interpreter = ElfFixture.program(type: 3, offset: 2048, address: 0x10800, file_size: 16)
    reject(ElfFixture.valid(extra: [interpreter]), 'interpreter')
    reject(ElfFixture.pie(tags: [*ElfFixture.rela_tags, [1, 1]]), 'dynamic_tag')
  end

  def test_overlapping_metadata_work_is_bounded_by_source_bytes
    unknown = ElfFixture.program(type: 4, offset: 1024, address: 0x10400, file_size: 1200)
    reject(ElfFixture.valid(extra: [unknown] * 4), 'metadata_work')
  end

  def test_dynamic_file_and_virtual_views_must_agree
    bytes = ElfFixture.pie
    ElfFixture.integer(bytes, ElfFixture::PHOFF + 3 * ElfFixture::PHENT + 16, ElfFixture::DYNAMIC_OFFSET + 256)
    reject(bytes, 'dynamic_mapping')
  end

  def test_tls_template_sizes_and_alignment_are_checked
    tls = ElfFixture.program(type: 7, offset: 2304, address: 0x10900,
                             file_size: 32, memory_size: 16, alignment: 16)
    reject(ElfFixture.valid(extra: [tls]), 'tls_range')
  end

  def test_tls_template_alignment_is_checked
    tls = ElfFixture.program(type: 7, offset: 2304, address: 0x10900,
                             file_size: 16, memory_size: 32, alignment: 3)
    reject(ElfFixture.valid(extra: [tls]), 'tls_alignment')
  end

  def test_expanded_readonly_tail_respects_output_budget
    bytes = ElfFixture.valid
    ElfFixture.integer(bytes, 64 + 40, 8192)
    reject(bytes, 'output_budget', budget: 8192)
  end

  def test_unaligned_load_and_nonexecutable_entry_are_refused
    bytes = ElfFixture.valid
    ElfFixture.integer(bytes, 64 + 16, 0x10001)
    reject(bytes, 'load_alignment')
    bytes = ElfFixture.valid
    ElfFixture.integer(bytes, 24, 0x12000)
    reject(bytes, 'entry_not_executable')
  end

  # A static position-independent executable: the plan names its relocation table, whose
  # entries the fuzz target reads back as offsets and addends inside a writable segment.
  def test_position_independent_relocations_are_planned
    status, output = plan(ElfFixture.pie)
    assert_equal 0, status, output
    value = Erx::JsonInput.parse(output)
    assert_equal 0, value.fetch('flags')
    assert_equal 12288, value.fetch('span')
    assert_equal ElfFixture::RELA_OFFSET, value.fetch('relocation_offset')
    assert_equal 3, value.fetch('relocation_count')
  end

  def test_fixed_executable_keeps_its_plan_without_relocations
    status, output = plan(ElfFixture.valid)
    assert_equal 0, status, output
    value = Erx::JsonInput.parse(output)
    assert_equal 1, value.fetch('flags')
    assert_equal 0, value.fetch('relocation_count')
  end

  def test_relocation_tables_other_than_one_rela_table_are_refused
    rela = [[7, ElfFixture::RELA_OFFSET], [8, 72], [9, 24]]
    [17, 23, 36].each do |tag|
      reject(ElfFixture.pie(tags: [*rela, [tag, ElfFixture::RELA_OFFSET]]), 'dynamic_tag')
    end
    reject(ElfFixture.pie(tags: [*rela, [7, ElfFixture::RELA_OFFSET]]), 'relocation_table')
    reject(ElfFixture.pie(tags: [[7, ElfFixture::RELA_OFFSET], [8, 72]]), 'relocation_table')
    reject(ElfFixture.pie(tags: [[8, 72], [9, 24]]), 'relocation_table')
    reject(ElfFixture.pie(tags: [[7, ElfFixture::RELA_OFFSET], [8, 72], [9, 16]]), 'relocation_table')
    reject(ElfFixture.pie(tags: [[7, ElfFixture::RELA_OFFSET], [8, 70], [9, 24]]), 'relocation_table')
  end

  def test_symbol_and_other_relocation_types_are_refused
    reject(ElfFixture.pie(relocations: [ElfFixture.relocation(4352, 0, symbol: 1)]), 'relocation_symbol')
    reject(ElfFixture.pie(relocations: [ElfFixture.relocation(4352, 0, type: 257)]), 'relocation_type')
  end

  def test_relocation_targets_lie_aligned_inside_a_writable_segment
    reject(ElfFixture.pie(relocations: [ElfFixture.relocation(1024, 0)]), 'relocation_target')
    reject(ElfFixture.pie(relocations: [ElfFixture.relocation(4356, 0)]), 'relocation_target')
    reject(ElfFixture.pie(relocations: [ElfFixture.relocation(12288, 0)]), 'relocation_target')
    reject(ElfFixture.pie(relocations: [ElfFixture.relocation(0xfffffffffffffff8, 0)]), 'relocation_target')
  end

  def test_relocation_table_must_lie_in_file_bytes_without_overflow
    huge = 24 * (1 << 59)
    reject(ElfFixture.pie(tags: [[7, ElfFixture::RELA_OFFSET], [8, huge], [9, 24]]), 'relocation_extent')
    reject(ElfFixture.pie(tags: [[7, 0xfffffffffffffff0], [8, 24], [9, 24]]), 'relocation_extent')
    # The table's bytes must be file bytes: the read-write segment's zero page holds none.
    reject(ElfFixture.pie(tags: [[7, 8192], [8, 24], [9, 24]]), 'relocation_extent')
  end

  # A static position-independent executable is linked at 0, so its relocations' ELF
  # addresses are offsets within its span.
  def test_position_independent_origin_must_be_zero
    reject(ElfFixture.valid(dynamic: true, origin: 0x10000), 'pie_origin')
  end

  # A read-only or executable segment whose memory outruns its file bytes has no
  # correct mapping from the object: its zero tail would show file bytes.
  def test_position_independent_nonwritable_zero_tail_is_refused
    bytes = ElfFixture.pie
    ElfFixture.integer(bytes, 64 + 40, 8192)
    reject(bytes, 'load_zero_tail')
  end

  # The dynamic section's tags are a closed list: every listed one, the six of the
  # constructors and destructors among them, plans, and any tag outside it, here one of
  # the operating system's range, is refused (seed: a planner that refuses only the
  # relocation tags it names accepts it).
  def test_dynamic_tags_are_a_closed_list
    rela = ElfFixture.rela_tags
    status, output = plan(ElfFixture.pie(tags: [*rela, *ElfFixture::LISTED_TAGS.values]))
    assert_equal 0, status, output
    assert_equal 3, Erx::JsonInput.parse(output).fetch('relocation_count')
    reject(ElfFixture.pie(tags: [*rela, *ElfFixture::LISTED_TAGS.values, [0x6000000d, 0]]), 'dynamic_tag')
    reject(ElfFixture.pie(tags: [*rela, [30, 4]]), 'text_relocation')
  end

  # A fixed link has no dynamic section, so its PT_DYNAMIC header is empty, at address 0,
  # which the planner reads as no section (seeds: a planner that parses it refuses the file
  # for its missing terminator, one that checks it as metadata a load must cover refuses
  # it for its address). A fixed header holding bytes, a DT_RELA table or any other, is
  # refused.
  def test_fixed_empty_dynamic_header_is_no_dynamic_section
    status, output = plan(ElfFixture.valid(extra: [ElfFixture.empty_dynamic]))
    assert_equal 0, status, output
    assert_equal 1, Erx::JsonInput.parse(output).fetch('flags')
    reject(ElfFixture.valid(extra: [ElfFixture.empty_dynamic] * 2), 'duplicate_dynamic')
    debug = ElfFixture.program(type: 2, offset: 3072, address: 0x10c00, file_size: 32, alignment: 8)
    reject(ElfFixture.valid(extra: [debug]).tap { |bytes| ElfFixture.integer(bytes, 3072, 21) }, 'fixed_dynamic')
  end

  # musl's start finds a position-independent program's thread-local image through
  # PT_DYNAMIC, so the planner requires exactly one, not empty, wholly inside one writable
  # segment (seed: a planner without that requirement accepts the header-less file).
  def test_position_independent_file_needs_its_dynamic_header_in_the_writable_load
    reject(ElfFixture.pie(dynamic: :none), 'dynamic_missing')
    reject(ElfFixture.pie(dynamic: :empty), 'dynamic_missing')
    reject(ElfFixture.pie(dynamic: :readonly), 'dynamic_segment')
    # A section starting in the read-execute load and running on into the writable one.
    bytes = ElfFixture.pie
    [8, 16].each { |field| ElfFixture.integer(bytes, ElfFixture::PHOFF + 3 * ElfFixture::PHENT + field, 4080) }
    reject(bytes, 'dynamic_segment')
  end

  # A fixed loader applies no relocation, so a fixed file whose dynamic header names a
  # table is refused.
  def test_fixed_executable_with_relocations_is_refused
    bytes = ElfFixture.pie
    ElfFixture.integer(bytes, 16, 2, width: 2)
    reject(bytes, 'fixed_dynamic')
  end

  # The extent bootstrap holds for its kernel or sigma0, which the packer counts the
  # boot keeping: from the lowest load's page to the highest load's end, rounded up. A
  # kernel whose zero-filled tail grows by 2 MiB, as one does with a static array, is
  # counted 2 MiB larger, because the size is read from the file, not declared.
  def test_a_kernel_image_is_counted_at_its_extent
    extent = lambda do |tail|
      bytes = ElfFixture.valid(extra: [ElfFixture.program(type: 1, flags: 6, offset: 0, address: 0x12000,
                                                          file_size: 16, memory_size: tail)])
      path = File.join(@directory, 'kernel.elf')
      File.binwrite(path, bytes)
      record = @runner.run([@planner, '--kernel', path], name: 'plan-kernel', deadline: 30)
      Erx::JsonInput.parse(File.read(record.fetch('log'))).values_at('start', 'end')
    end
    assert_equal [0x10000, 0x13000], extent.call(0x10)
    assert_equal [0x10000, 0x213000], extent.call(0x200010)
  end
end
