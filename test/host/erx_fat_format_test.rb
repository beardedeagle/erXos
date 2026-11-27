# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require 'open3'
require 'tmpdir'
require_relative '../fixtures/erlang_build'

# newfs_msdos's pure core (docs/design-newfs-msdos.md): test/erlang/erx_fat_format_tests.erl
# runs on stock's emulator (ERX_ERL and ERX_ERLC, which make check supplies) against
# erx_fat_format and the FAT server's modules as they are, and against each seeded fault
# below, where the named case must fail.
class ErxFatFormatTest < Minitest::Test
  ROOT = File.expand_path('../..', __dir__)
  FORMAT = 'erlang/apps/erx_fat/src/erx_fat_format.erl'
  ALLOC = 'erlang/apps/erx_fat/src/erx_fat_alloc.erl'
  APPLICATIONS = %w[erx erx_files erx_fat erx_media].freeze
  TESTS = %w[test/erlang/erx_fat_format_tests.erl].freeze

  Fault = Data.define(:name, :file, :from, :to, :caught_by)

  # Each fault replaces one passage of file; the case named in caught_by must fail.
  FAULTS = [
    Fault.new(name: 'the alignment loop run once', file: FORMAT,
              from: '{{base, _}, Misaligned} when Misaligned =/= 0 ->', to: '{{base, _}, Misaligned} when Misaligned < 0 ->',
              caught_by: 'an_8_mib_fat16_volume_takes_two_passes_and_prints_its_own_count_test'),
    Fault.new(name: 'the size table taking 6,000 sectors as large', file: FORMAT,
              from: 'cluster_sectors(#{}, Size) when Size =< 6000 -> 1;',
              to: 'cluster_sectors(#{}, Size) when Size < 6000 -> 1;',
              caught_by: 'the_cluster_size_table_switches_after_6000_sectors_test'),
    Fault.new(name: "the second pass's metadata sum counting the FATs once", file: FORMAT,
              from: 'Grown + FatSectors * Fats + (FatSectors - 1) * Fats};',
              to: 'Grown + FatSectors * Fats};',
              caught_by: 'freebsds_short_count_decides_its_refusal_test'),
    Fault.new(name: "the FAT's estimate without the FATs' own sectors", file: FORMAT,
              from: 'div (PerCluster * ?SECTOR * 2 + Type div 4 * Fats),', to: 'div (PerCluster * ?SECTOR * 2),',
              caught_by: 'a_40_mib_fat32_volume_has_freebsds_fat_size_test'),
    Fault.new(name: 'sector 8 written unsigned', file: FORMAT,
              from: 'N =:= ?FSINFO + 1; N =:= ?BACKUP + ?FSINFO + 1 -> signed;', to: 'N =:= ?FSINFO + 1 -> signed;',
              caught_by: 'the_fat32_boot_record_and_its_copy_are_signed_test'),
    Fault.new(name: "FreeBSD's reserved minimum of 7", file: FORMAT,
              from: '-define(RESERVED_MIN_32, (?BACKUP + 3)).', to: '-define(RESERVED_MIN_32, (?BACKUP + 1)).',
              caught_by: 'fat32_needs_nine_reserved_sectors_test'),
    Fault.new(name: 'the cluster limit taken as 128 sectors', file: FORMAT,
              from: '-define(CLUSTER_SECTORS_MAX, (32768 div ?SECTOR)).',
              to: '-define(CLUSTER_SECTORS_MAX, (65536 div ?SECTOR)).',
              caught_by: 'clusters_over_32_kib_are_refused_test'),
    Fault.new(name: 'the second and the tenths of microseconds added, not ORed', file: FORMAT,
              from: '(Sec bsl 8 bor (Micro div 10))', to: '(Sec bsl 8 + Micro div 10)',
              caught_by: 'the_volume_id_is_freebsds_formula_test'),
    Fault.new(name: 'the size search answering one sector too many', file: FORMAT,
              from: "{value, Smallest} -> Smallest;", to: "{value, Smallest} -> Smallest + 1;",
              caught_by: 'fat12s_refusal_names_the_fat16_form_that_works_test'),
    Fault.new(name: "the written set without the probe's sectors", file: FORMAT,
              from: 'lists:usort([N || N <- Probe, N >= Extent])', to: 'lists:usort([N || N <- Probe, N < 0])',
              caught_by: 'the_written_set_adds_the_probes_sectors_past_the_extent_test'),
    Fault.new(name: 'FAT32 sizes in the 16-bit total field', file: FORMAT,
              from: '{Total16, Total32} = case Total =< 16#ffff of', to: '{Total16, Total32} = case Total =< 16#ffffffff of',
              caught_by: 'random_layouts_are_admitted_and_check_clean_test_'),
    Fault.new(name: "a FAT's entry 0 without the media byte", file: ALLOC,
              from: '<<((?EOC_16 band bnot 16#ff) bor Media):16/little, ?EOC_16:16/little>>;',
              to: '<<?EOC_16:16/little, ?EOC_16:16/little>>;',
              caught_by: 'random_layouts_are_admitted_and_check_clean_test_'),
    Fault.new(name: "a FAT16 FAT's entry 1 without its clean bit", file: ALLOC,
              from: 'bor Media):16/little, ?EOC_16:16/little>>;', to: 'bor Media):16/little, 16#7fff:16/little>>;',
              caught_by: 'each_fat16_fat_begins_with_its_reserved_entries_test'),
    Fault.new(name: "a FAT32 FAT's entry 1 without its clean bit", file: ALLOC,
              from: '?EOC_32:32/little, ?EOC_32:32/little>>.',
              to: '16#07ffffff:32/little, ?EOC_32:32/little>>.',
              caught_by: 'random_layouts_are_admitted_and_check_clean_test_')
  ].freeze

  def test_the_cases_pass
    output, status = eunit({})
    assert status.success?, output
    assert_match(/All \d+ tests passed/, output)
  end

  FAULTS.each_with_index do |fault, index|
    define_method(:"test_seeded_fault_#{index}_is_caught") do
      original = File.read(File.join(ROOT, fault.file))
      assert_equal 1, original.scan(fault.from).size, "#{fault.name}: passage not found once"
      output, status = eunit({ fault.file => original.sub(fault.from) { fault.to } })
      refute status.success?, "#{fault.name}: the tests passed\n#{output}"
      assert_match(/#{Regexp.escape(fault.caught_by)}.*?\*(?:failed|timed out)\*/m, output, fault.name)
    end
  end

  private

  # Compiles the applications with the replaced sources, and the suite, and runs it.
  def eunit(replaced)
    Dir.mktmpdir('erx-fat-format-test') do |work|
      ErlangBuild.compile(work, applications: APPLICATIONS, tests: TESTS, replaced: replaced)
      Open3.capture2e('gtimeout', '-k', '10', '400', ENV.fetch('ERX_ERL'), '-noshell', '-pa', work, '-eval',
                      'halt(case eunit:test(erx_fat_format_tests, [verbose]) of ok -> 0; _ -> 1 end)',
                      chdir: work, stdin_data: '')
    end
  end
end
