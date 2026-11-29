# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require 'open3'
require 'tmpdir'
require_relative '../fixtures/erlang_build'
require_relative '../../tools/lib/erx/fsimg'

# newfs_msdos (docs/design-newfs-msdos.md, "Host tests"): test/erlang/erx_cmd_newfs_msdos_tests.erl
# runs on stock's emulator (ERX_ERL and ERX_ERLC, which make check supplies) against the
# command and the readers as they are, and against each seeded fault below, where the
# named case must fail. The images its format-then-mount cases write, empty and filled
# by the FAT server, then get the second opinions of "Second opinions": fsimg's verify,
# and macOS's fsck_msdos -n where the host has it.
class ErxCmdNewfsMsdosTest < Minitest::Test
  ROOT = File.expand_path('../..', __dir__)
  COMMAND = 'erlang/apps/erx_shell/src/erx_cmd_newfs_msdos.erl'
  FORMAT = 'erlang/apps/erx_fat/src/erx_fat_format.erl'
  RUNNER = 'erlang/apps/erx_shell/src/erx_shell_runner.erl'
  APPLICATIONS = %w[erx erx_files erx_fat erx_media erx_shell].freeze
  TESTS = %w[erx_cmd_newfs_msdos_tests erx_fault_plan erx_ram_window erx_media_volume_write_tests erx_media_volume_tests erx_fat_alloc_tests]
          .map { |name| "test/erlang/#{name}.erl" }.freeze
  IMAGES = %w[fat16-empty fat16-filled fat32-empty fat32-filled].freeze
  FSCK_MSDOS = '/sbin/fsck_msdos'

  Fault = Data.define(:name, :file, :from, :to, :caught_by)

  # Each fault replaces one passage of file; the case named in caught_by must fail.
  FAULTS = [
    Fault.new(name: 'plan/2 without the readers', file: COMMAND,
              from: 'case verdict(Plan, Options, FileSectors) of', to: 'case ok of',
              caught_by: 'the_readers_refuse_these_plans_before_any_open...'),
    Fault.new(name: "the verdict handed -s as the file's size", file: COMMAND,
              from: '{Outcome, _Fat} = erx_media_volume:reading(Reads, FileSectors),',
              to: '{Outcome, _Fat} = erx_media_volume:reading(Reads, maps:get(size, Options, FileSectors)),',
              caught_by: 's_up_to_the_file_is_accepted_test'),
    Fault.new(name: "the written set without the probe's sectors", file: COMMAND,
              from: 'erx_fat_format:written(Layout, erx_media_probe:sectors())', to: 'erx_fat_format:written(Layout, [])',
              caught_by: 'stale_signatures_do_not_outlive_the_format_test'),
    Fault.new(name: '-k 2 accepted and ignored', file: COMMAND,
              from: 'option({$k, Arg}, C) -> set(backup_sector, unsigned(Arg, 1, 16#ffff, "backup sector"), C);',
              to: 'option({$k, _Arg}, C) -> C;',
              caught_by: 'option_errors_are_refused_by_name_before_any_open_test'),
    Fault.new(name: 'the size taken from the stat before the open alone', file: COMMAND,
              from: '{ok, Bytes} when Bytes div ?SECTOR =:= Sectors -> ok;', to: '{ok, _Bytes} -> ok;',
              caught_by: 'a_size_changed_at_the_open_writes_nothing_test'),
    Fault.new(name: 'sector 0 written in sector order', file: COMMAND,
              from: 'without_zero(0, Count) -> {1, Count - 1};', to: 'without_zero(0, Count) -> {0, Count};',
              caught_by: 'the_written_set_goes_in_runs_and_sector_0_last_test'),
    Fault.new(name: 'runs of 256 sectors', file: COMMAND,
              from: '-define(RUN_SECTORS, (?ERX_P9_IO_MAX div ?SECTOR)).', to: '-define(RUN_SECTORS, 256).',
              caught_by: 'the_written_set_goes_in_runs_and_sector_0_last_test'),
    Fault.new(name: 'a failed write taken as written', file: COMMAND,
              from: 'wrote({error, Reason}, File) ->', to: "wrote({error, _}, _) -> ok;\nwrote(Reason, File) ->",
              caught_by: 'a_failed_write_is_reported_and_the_file_closed_test'),
    Fault.new(name: '-N opening the file for writing', file: COMMAND,
              from: 'true -> report(Plan, File, Ctx);', to: 'true -> format(Plan, Path, File, Create, Sectors, Ctx, Io);',
              caught_by: 'n_prints_the_layout_and_opens_nothing_test'),
    Fault.new(name: "-C keeping the file's old bytes", file: COMMAND,
              from: "    case file:position(Fd, 0) of\n        {ok, 0} ->\n            case file:truncate(Fd) of",
              to: "    case file:position(Fd, 0) of\n        {ok, 0} ->\n            case ok of",
              caught_by: 'c_creates_the_file_at_its_size_test'),
    Fault.new(name: 'the shell running a command whose applications the release lacks', file: RUNNER,
              from: 'case {Absent, [Need || Need <- Needs, not is_map_key(Need, Facets)]} of',
              to: 'case {[], [Need || Need <- Needs, not is_map_key(Need, Facets)]} of',
              caught_by: 'the_shell_refuses_it_where_the_release_lacks_the_readers_test')
  ].freeze

  def test_the_cases_pass_and_the_images_get_second_opinions
    Dir.mktmpdir('erx-newfs-msdos-images') do |images|
      output, status = eunit({}, images: images)
      assert status.success?, output
      assert_match(/All \d+ tests passed/, output)
      IMAGES.each { |name| second_opinions(File.join(images, "#{name}.img")) }
    end
  end

  # FSInfo written without its lead signature: the readers' verdict does not judge
  # FSInfo and the FAT server takes its hints as unknown, so the volume mounts, and the
  # second opinions must catch it. Neither fsimg nor macOS's fsck_msdos reads the sector
  # after FSInfo, so an unsigned sector 2 is caught by erx_fat_format's signature test
  # and, at the milestone gate, by FreeBSD's fsck_msdosfs.
  def test_an_unsigned_fsinfo_fails_the_second_opinions
    Dir.mktmpdir('erx-newfs-msdos-images') do |images|
      original = File.read(File.join(ROOT, FORMAT))
      from = '#{lead_sig => ?ERX_FAT_FSINFO_LEAD_SIGNATURE,'
      assert_equal 1, original.scan(from).size
      eunit({ FORMAT => original.sub(from) { '#{lead_sig => 0,' } }, images: images)
      image = File.join(images, 'fat32-empty.img')
      assert File.exist?(image), 'the fault left no FAT32 image'
      refute second_opinions_pass?(image), 'fsimg and fsck_msdos accept FAT32 with an unsigned FSInfo'
    end
  end

  FAULTS.each_with_index do |fault, index|
    define_method(:"test_seeded_fault_#{index}_is_caught") do
      original = File.read(File.join(ROOT, fault.file))
      assert_equal 1, original.scan(fault.from).size, "#{fault.name}: passage not found once"
      Dir.mktmpdir('erx-newfs-msdos-images') do |images|
        output, status = eunit({ fault.file => original.sub(fault.from) { fault.to } }, images: images)
        refute status.success?, "#{fault.name}: the tests passed\n#{output}"
        assert_match(/#{Regexp.escape(fault.caught_by)}[^\n]*\*(?:failed|timed out)\*/, output, fault.name)
      end
    end
  end

  private

  def second_opinions(image)
    fsimg, status = fsimg_verify(image)
    assert status.success?, "fsimg verify #{File.basename(image)}: #{fsimg}"
    return unless File.executable?(FSCK_MSDOS)

    fsck, status = fsck_msdos(image)
    assert status.success?, "fsck_msdos -n #{File.basename(image)}: #{fsck}"
  end

  def second_opinions_pass?(image)
    fsimg_verify(image).last.success? && (!File.executable?(FSCK_MSDOS) || fsck_msdos(image).last.success?)
  end

  def fsimg_verify(image) =
    Open3.capture2e('gtimeout', '-k', '10', '120', Erx::Fsimg.locate(root: ROOT), 'W', '-f', image, stdin_data: '')

  def fsck_msdos(image) = Open3.capture2e('gtimeout', '-k', '10', '120', FSCK_MSDOS, '-n', image, stdin_data: '')

  # Compiles the applications with the replaced sources, and the suite, and runs it.
  def eunit(replaced, images:)
    Dir.mktmpdir('erx-newfs-msdos-test') do |work|
      ErlangBuild.compile(work, applications: APPLICATIONS, tests: TESTS, replaced: replaced)
      Open3.capture2e({ 'ERX_NEWFS_OUT' => images, 'ERX_FSIMG' => Erx::Fsimg.locate(root: ROOT) },
                      'gtimeout', '-k', '10', '600', ENV.fetch('ERX_ERL'), '-noshell', '-pa', work, '-eval',
                      'halt(case eunit:test(erx_cmd_newfs_msdos_tests, [verbose]) of ok -> 0; _ -> 1 end)',
                      chdir: work, stdin_data: '')
    end
  end
end
