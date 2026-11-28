# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require 'open3'
require 'tmpdir'
require_relative '../fixtures/erlang_build'

# Runs test/erlang/erx_usb_places_prop.erl, the places row of docs/design-usb.md's host
# tests: the USB domain's places, erx_usb_places_sup, its input numbers' streams read
# through a real erx_fs grant of its input tree, against a model over attach, detach,
# crash, halted pipe and restart sequences, and test/erlang/erx_usb_drives_prop.erl, its
# drive grants and occupy_drive/2 against a model, on stock's emulator (ERX_ERL and ERX_ERLC,
# which make check supplies), against the sources as they are and against each seeded
# fault, where the named case must fail.
class ErxUsbPlacesTest < Minitest::Test
  APPLICATIONS = %w[erx erx_blk erx_usb].freeze
  # The stand-ins replace the erx modules the grant calls.
  TESTS = %w[
    test/erlang/erx_usb_places_prop.erl
    test/erlang/erx_usb_drives_prop.erl
    test/erlang/stand_in/erx_dist.erl
    test/erlang/stand_in/erx_connections.erl
  ].freeze
  DEADLINE_SECONDS = '300'
  STREAM = 'erlang/apps/erx_usb/src/erx_usb_input_stream.erl'
  PROPERTY = 'places_hold_under_random_sequences_test_'
  DRIVE = 'erlang/apps/erx_blk/src/erx_blk_drive.erl'
  DRIVES = 'drives_hold_under_random_sequences_test_'

  Seed = Data.define(:fault, :module_path, :anchor, :replacement, :catching_case)

  SEEDS = [
    Seed.new(fault: 'an occupant that crashes frees its number without release',
             module_path: STREAM,
             anchor: "handle_info({'DOWN', Monitor, process, _, _}, #stream{occupant = {_, Monitor}} = S) ->\n" \
                     "    {noreply, ended(S)};\n",
             replacement: "handle_info({'DOWN', Monitor, process, _, normal}, #stream{occupant = {_, Monitor}} = S) ->\n" \
                          "    {noreply, ended(S)};\n" \
                          "handle_info({'DOWN', Monitor, process, _, _}, #stream{occupant = {_, Monitor}} = S) ->\n" \
                          "    {noreply, serve(S#stream{occupant = none, pending = none})};\n",
             catching_case: PROPERTY),
    Seed.new(fault: 'a write taken past one read\'s worth',
             module_path: STREAM,
             anchor: "offer(From, Bytes, #stream{buffer = Buffer} = S)\n" \
                     "  when byte_size(Buffer) + byte_size(Bytes) =< ?ERX_P9_IO_MAX ->\n",
             replacement: "offer(From, Bytes, #stream{buffer = Buffer} = S) when is_binary(Bytes) ->\n",
             catching_case: PROPERTY),
    Seed.new(fault: "a start that counts an ended occupant whose 'DOWN' is not yet taken",
             module_path: STREAM,
             anchor: '    S = take_ended(S0),',
             replacement: '    S = S0,',
             catching_case: 'a_start_ahead_of_the_end_still_finds_release_test'),
    Seed.new(fault: 'a read that ends inside a record',
             module_path: STREAM,
             anchor: '            Size = min(Count - Count rem erx_input_codec:size(), byte_size(Buffer)),',
             replacement: '            Size = min(Count, byte_size(Buffer)),',
             catching_case: 'reads_take_whole_records_test'),
    Seed.new(fault: 'a drive given twice',
             module_path: DRIVE,
             anchor: "step({occupy, From, {_Pid, Monitor}}, State) ->\n    {State, [{answer, From, taken}, {forget, Monitor}]};",
             replacement: "step({occupy, From, Occupant}, State) ->\n    {State\#{occupant := Occupant}, [{answer, From, ok}]};",
             catching_case: DRIVES),
    Seed.new(fault: "a drive its occupant's end never frees",
             module_path: DRIVE,
             anchor: "step({ended, Monitor}, State = \#{occupant := {_Pid, Monitor}}) ->\n    {State\#{occupant := none}, []};",
             replacement: "step({ended, Monitor}, State = \#{occupant := {_Pid, Monitor}}) ->\n    {State, []};",
             catching_case: DRIVES),
    Seed.new(fault: "a drive not freed at its medium's end",
             module_path: DRIVE,
             anchor: '#{monitor := Monitor} -> free(State#{medium := none});',
             replacement: '#{monitor := Monitor} -> {State#{medium := none}, []};',
             catching_case: DRIVES)
  ].freeze

  def test_the_cases_pass
    output, status = run_cases({})
    assert status.success?, output
  end

  def test_each_seeded_fault_fails_its_case
    SEEDS.each do |seed|
      source = File.binread(File.join(ErlangBuild::ROOT, seed.module_path))
      assert_equal 1, source.scan(seed.anchor).size, "seed anchor for #{seed.fault} is not unique"
      output, status = run_cases({ seed.module_path => source.sub(seed.anchor) { seed.replacement } })
      refute status.success?, "#{seed.fault}: the cases passed"
      assert_match(/#{Regexp.escape(seed.catching_case)}[^\n]*\*failed\*/, output, seed.fault)
    end
  end

  private

  # The cases run with the logger off, so the crashes the seeds cause keep each case's
  # verdict on its line.
  def run_cases(replaced)
    Dir.mktmpdir('erx-usb-places-test') do |work|
      ErlangBuild.compile(work, applications: APPLICATIONS, tests: TESTS, replaced: replaced)
      ErlangBuild.capture_eunit('gtimeout', '-k', '10', DEADLINE_SECONDS, ENV.fetch('ERX_ERL'), '-noshell',
                                '-kernel', 'logger_level', 'none', '-pa', work,
                                '-eval', ErlangBuild.eunit_eval('[erx_usb_places_prop, erx_usb_drives_prop]'),
                                chdir: work, stdin_data: '')
    end
  end
end
