# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require 'open3'
require 'tmpdir'
require_relative '../fixtures/erlang_build'

# Runs test/erlang/erx_blk_tests.erl, the EUnit cases of the block driver's choice of
# transport by the block record's peripheral, and test/erlang/erx_blk_window_tests.erl,
# those of a window's tie to the device process it reached first, against erx_blk,
# erx_blk_window and erx_device_record compiled from source on stock's emulator (ERX_ERL
# and ERX_ERLC, which make check supplies). The cases reach the pure erx_blk:choose/1 and
# a window over a stand-in device process, so they need no hosted build. With them run
# test/erlang/erx_blk_drive_tests.erl, the drive grant's pure core over every short sequence
# and its process, test/erlang/erx_blk_usb_tests.erl, a USB medium's transport and
# whole-medium window over a stand-in BOT function, and
# test/erlang/erx_blk_drive_facet_tests.erl, a drive's facet and window proxy. Each seeded
# fault is planted in its module's source and must fail the case that guards it.
class ErxBlkTest < Minitest::Test
  ROOT = File.expand_path('../..', __dir__)
  # The applications the cases exercise, compiled whole (ErlangBuild), and the cases.
  APPLICATIONS = %w[erx erx_blk erx_usb].freeze
  TESTS = %w[test/erlang/erx_blk_tests.erl test/erlang/erx_blk_window_tests.erl
              test/erlang/erx_blk_drive_tests.erl test/erlang/erx_blk_usb_tests.erl
              test/erlang/erx_blk_drive_facet_tests.erl test/erlang/erx_blk_service_tests.erl
              test/erlang/erx_blk_table_tests.erl].freeze
  MODULES = TESTS.map { |test| File.basename(test, '.erl') }.freeze
  PROXY = 'erlang/apps/erx_blk/src/erx_blk_drive_proxy.erl'
  SERVICE = 'erlang/apps/erx_blk/src/erx_blk_service.erl'
  TABLE = 'erlang/apps/erx_blk/src/erx_blk_table.erl'
  # erx_log's NIF does not load on stock's emulator, and the partition process logs; its
  # stand-in keeps nothing.
  LOG = 'erlang/apps/erx/src/erx_log.erl'
  LOG_STAND_IN = File.read(File.join(ROOT, 'test/fixtures/erx_log_standin.erl')).freeze
  WINDOW = 'erlang/apps/erx_blk/src/erx_blk_window.erl'

  Fault = Data.define(:name, :path, :from, :to, :caught_by)

  FAULTS = [
    Fault.new(name: "the proxy's info answer passing the window's max_sectors unclamped", path: PROXY,
              from: 'min(Max, request_sectors(MaxRequest))', to: 'max(Max, request_sectors(MaxRequest))',
              caught_by: 'the_proxy_s_info_names_no_more_sectors_than_max_request_admits_test'),
    Fault.new(name: "the proxy's clamp leaving no room for a call's envelope", path: PROXY,
              from: 'MaxRequest div 2 div', to: '(MaxRequest - 512) div',
              caught_by: 'the_proxy_s_info_names_no_more_sectors_than_max_request_admits_test'),
    # The first boot's fresh sector (docs/design-storage.md, "Verification and testing",
    # "The fresh sector" and "The partition process").
    Fault.new(name: 'the fresh sector compared by its text before the zeros only', path: TABLE,
              from: 'fresh_sector(Fresh) =:= Sector]',
              to: 'binary:longest_common_prefix([fresh_line(Fresh), Sector]) =:= byte_size(fresh_line(Fresh))]',
              caught_by: 'a_sector_differing_in_its_last_byte_names_none_test'),
    Fault.new(name: 'a clear written from the flags read at the start, not its current state', path: SERVICE,
              from: 'Left = Flags -- [Role],', to: 'Left = [vault, data] -- [Role],',
              caught_by: 'clears_answer_after_the_read_back_and_keep_the_other_flag'),
    Fault.new(name: 'a clear that drops the flag before its read-back', path: SERVICE,
              from: "            {reply, {error, Reason}, State}\n    end;\nhandle_call({window",
              to: "            {reply, {error, Reason}, {served, Windows, {Flags -- [Role], Fresh -- [Role]}}}\n    end;\nhandle_call({window",
              caught_by: 'a_clear_whose_read_back_differs_leaves_the_window_fresh'),
    Fault.new(name: "a partition's block 0 compared with the stamp by its first sector only", path: TABLE,
              from: 'maps:get(Role, Blocks, none) =:= Stamp].',
              to: 'binary:part(maps:get(Role, Blocks, Stamp), 0, 512) =:= binary:part(Stamp, 0, 512)].',
              caught_by: 'a_flag_over_a_partition_whose_block_0_is_not_the_stamp_names_no_format'),
    Fault.new(name: 'a block 0 that did not read taken for the stamp', path: TABLE,
              from: 'maps:get(Role, Blocks, none) =:= Stamp].', to: 'maps:get(Role, Blocks, Stamp) =:= Stamp].',
              caught_by: 'a_flag_over_an_unreadable_block_0_names_no_format'),
    Fault.new(name: "a window's fresh answered from admission, not from its block 0 as it is", path: SERVICE,
              from: '{reply, erx_blk_table:fresh(Asked, read_blocks(Asked)) =/= [], State};',
              to: '{reply, Asked =/= [], State};',
              caught_by: 'a_window_whose_block_0_a_format_replaced_is_no_longer_fresh'),
    Fault.new(name: 'a clear that takes its role from anything but the calling window', path: SERVICE,
              from: 'Role := Pid <- Windows, Pid =:= Caller]', to: 'Role := Pid <- Windows, Pid =:= Caller orelse Role =:= data]',
              caught_by: 'a_clear_from_a_process_that_is_not_the_window_is_refused'),
    Fault.new(name: 'a clear answered before its flush', path: SERVICE,
              from: 'ok ?= catch_exit(fun erx_blk:flush/0),', to: 'ok ?= ok,',
              caught_by: 'clears_answer_after_the_read_back_and_keep_the_other_flag'),
    Fault.new(name: "a clear that takes any read-back for the sector's", path: SERVICE,
              from: '{ok, Sector} ?= catch_exit(fun() -> erx_blk:read(Place, 1) end),',
              to: '{ok, _} ?= catch_exit(fun() -> erx_blk:read(Place, 1) end),',
              caught_by: 'a_clear_whose_read_back_differs_leaves_the_window_fresh'),
    Fault.new(name: "a record window write that may reach the fresh sector's erase unit", path: TABLE,
              from: '{ok, First}} when First < ?ERX_MEDIUM_RECORD_START + ?ERX_MEDIUM_ERASE_SECTORS ->',
              to: '{ok, First}} when First < ?ERX_MEDIUM_RECORD_START + ?ERX_MEDIUM_ERASE_SECTORS, false ->',
              caught_by: 'no_window_writes_the_fresh_sector'),
    Fault.new(name: "the record window's ban applied to a window of every role", path: TABLE,
              from: '{{record, _Start, _Sectors}, {ok, First}}', to: '{{_Role, _Start, _Sectors}, {ok, First}}',
              caught_by: 'no_window_writes_the_fresh_sector'),
    Fault.new(name: 'a failed read of the fresh sector answered as a refused medium', path: SERVICE,
              from: 'Flags = read_flags(),', to: '{ok, Flags} ?= {error, fresh},',
              caught_by: 'a_failed_read_of_the_fresh_sector_names_every_window_and_none_fresh'),
    # The table's rewrite (docs/design-storage.md, "The first boot", "The table's
    # derivation" and "The partition process").
    Fault.new(name: 'the rewrite after admission instead of before: the table admitted as first read', path: SERVICE,
              from: '{ok, Records, Fresh} ?= grown(Capacity, Read, FoundFresh),',
              to: '{ok, _, Fresh} ?= grown(Capacity, Read, FoundFresh), Records = Read,',
              caught_by: 'every_cut_rewrite_is_mended_and_admitted_at_the_grown_end'),
    Fault.new(name: 'a rewrite on the data flag alone, without the stamp', path: SERVICE,
              from: '{ok, Records, Fresh} ?= grown(Capacity, Read, FoundFresh),',
              to: '{ok, Records, Fresh} ?= grown(Capacity, Read, Flags),',
              caught_by: 'a_data_flag_over_a_partition_that_is_not_fresh_grows_nothing'),
    Fault.new(name: 'a rewrite admitted without its flush', path: SERVICE,
              from: 'written(catch_exit(fun erx_blk:flush/0));', to: 'ok;',
              caught_by: 'a_fresh_data_partition_grows_before_admission'),
    Fault.new(name: 'the records meant to be written admitted in place of those read back', path: SERVICE,
              from: '{ok, Records} ?= read_records(erx_blk_table:records(), []),',
              to: 'Records = [proplists:get_value(P, Writes, B) || {{_, P}, B} <- lists:zip(erx_blk_table:records(), Read)],',
              caught_by: 'a_rewrite_the_medium_lost_is_refused_not_admitted'),
    Fault.new(name: 'a refused rewrite that keeps the data partition fresh', path: SERVICE,
              from: 'settled({ok, {ok, _DataSectors, []}}, DataSectors, Fresh) ->',
              to: 'settled({_, {ok, _DataSectors, _}}, DataSectors, Fresh) ->',
              caught_by: 'a_refused_rewrite_serves_the_table_as_found_and_formats_nothing'),
    Fault.new(name: 'a rewrite whose flush failed taken as settled', path: SERVICE,
              from: 'settled({ok, {ok, _DataSectors, []}}, DataSectors, Fresh) ->',
              to: 'settled({_, {ok, _DataSectors, []}}, DataSectors, Fresh) ->',
              caught_by: 'a_rewrite_whose_flush_fails_formats_nothing'),
    Fault.new(name: 'a rewrite the device lost whole taken as settled', path: SERVICE,
              from: 'settled({ok, {ok, _DataSectors, []}}, DataSectors, Fresh) ->',
              to: 'settled({ok, {ok, _DataSectors, _}}, DataSectors, Fresh) ->',
              caught_by: 'a_rewrite_the_medium_lost_whole_leaves_the_partition_not_fresh'),
    Fault.new(name: 'a grown end without the 2^32 cap', path: TABLE,
              from: 'min(Capacity - Capacity rem ?ERX_MEDIUM_ERASE_SECTORS, (1 bsl 32) - ?ERX_MEDIUM_ERASE_SECTORS)',
              to: 'Capacity - Capacity rem ?ERX_MEDIUM_ERASE_SECTORS',
              caught_by: 'a_data_partition_past_the_cap_is_refused_test'),
    Fault.new(name: 'a grown end not rounded down to 1 MiB', path: TABLE,
              from: 'min(Capacity - Capacity rem ?ERX_MEDIUM_ERASE_SECTORS,', to: 'min(Capacity,',
              caught_by: 'a_data_partition_past_the_grown_end_is_refused_test'),
    Fault.new(name: 'an admission that lets the extended entry reach anywhere', path: TABLE,
              from: 'Entry =/= Want]', to: 'Entry =/= Want, {Name, Index} =/= {mbr, 4}]',
              caught_by: 'an_extended_or_link_entry_past_the_data_partition_is_refused_test'),
    Fault.new(name: "a rewrite that loses the master boot record's bytes before its entries", path: TABLE,
              from: 'base(mbr, Mbr) -> Mbr;', to: 'base(mbr, _Mbr) -> <<0:4096>>;',
              caught_by: 'grow_writes_only_the_length_records_test'),
    Fault.new(name: 'a rewrite of records whose entries do not follow the length', path: TABLE,
              from: 'lists:member(Name, length_records()), ',
              to: 'lists:member(Name, length_records() ++ [system_a_ebr, system_b_ebr]), ',
              caught_by: 'grow_writes_only_the_length_records_test'),
    Fault.new(name: "a window's answer counted before the breaks queued ahead of it", path: WINDOW,
              from: 'case broken() andalso (Unflushed orelse After) of',
              to: 'case broken() andalso After of',
              caught_by: 'an_unclean_window_ends_at_a_break_before_its_flush_s_answer_test'),
    Fault.new(name: "a window's queued breaks judged by its fact before the answer alone", path: WINDOW,
              from: 'case broken() andalso (Unflushed orelse After) of',
              to: 'case broken() andalso Unflushed of',
              caught_by: 'an_answer_and_a_later_break_queued_together_end_the_window_test')
  ].freeze

  def test_transport_choice_and_window_cases_pass_under_eunit
    output, status = eunit({})
    assert status.success?, output
  end

  FAULTS.each_with_index do |fault, index|
    define_method(:"test_seeded_fault_#{index}_is_caught") do
      original = File.read(File.join(ROOT, fault.path))
      assert_equal 1, original.scan(fault.from).size, "#{fault.name}: passage not found once"
      output, status = eunit({ fault.path => original.sub(fault.from) { fault.to } })
      refute status.success?, "#{fault.name}: the tests passed\n#{output}"
      assert_match(/#{Regexp.escape(fault.caught_by)}\.\.\.(?:(?!erx_blk_\w+_tests: ).)*?\*failed\*/m,
                   output, fault.name)
    end
  end

  private

  # Compiles the applications with the replaced module texts, and the cases, and runs them.
  def eunit(replaced)
    Dir.mktmpdir('erx-blk-test') do |work|
      ErlangBuild.compile(work, applications: APPLICATIONS, tests: TESTS, replaced: { LOG => LOG_STAND_IN }.merge(replaced))
      ErlangBuild.capture_eunit('gtimeout', '-k', '10', '60', ENV.fetch('ERX_ERL'), '-noshell', '-pa', work, '-eval',
                                ErlangBuild.eunit_eval("[#{MODULES.join(', ')}]"),
                                chdir: work, stdin_data: '')
    end
  end
end
