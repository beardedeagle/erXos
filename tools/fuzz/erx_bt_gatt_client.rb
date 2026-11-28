# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true
# erx-gate: fuzz seeded deadline=300

require 'open3'
require 'optparse'
require 'tmpdir'
require_relative '../lib/erx/generated'
require_relative '../lib/erx/fuzz_warm'

# The fuzz target of the `ble` facet's client, erx_gatt:event/2 and answer/2
# (test/erlang/erx_bt_gatt_client_fuzz.erl), compiled from source with erx_bt_pair, whose
# is_bond_id/1 judges a connected event's bond, and run alone on stock's emulator
# (ERX_ERL and ERX_ERLC, the oracle's), so it needs no hosted build. It runs the sources
# as they are, then, for each seeded fault, a copy of erx_gatt with the fault in place,
# which must fail with the verdict the fault breaks.
module ErxBtGattClientFuzz
  ROOT = File.expand_path('../..', __dir__)
  CLIENT = 'erlang/apps/erx_bt_client/src/erx_gatt.erl'
  SOURCES = ['erlang/apps/erx_bt_client/src/erx_bt_pair.erl', 'test/erlang/erx_bt_gatt_client_fuzz.erl'].freeze
  DEADLINE_SECONDS = '60'

  # A seeded fault: erx_gatt's anchor replaced, and the error term the run must fail with,
  # matched with its opening brace so one verdict is not read inside another.
  Fault = Data.define(:fault, :anchor, :replacement, :verdict)

  FAULTS = [
    Fault.new(fault: "an event taken from any domain's envelope, not only the facet owner's",
              anchor: 'event(Origin, {erx_origin, Origin, Event}) ->',
              replacement: 'event(_Origin, {erx_origin, _, Event}) ->',
              verdict: '{event_misjudged,'),
    Fault.new(fault: "a connected event's bond taken unread",
              anchor: '(Bond =:= none orelse erx_bt_pair:is_bond_id(Bond))',
              replacement: 'true',
              verdict: '{event_misjudged,'),
    Fault.new(fault: "a characteristic's maximum unbounded in an attach's answer",
              anchor: 'is_integer(Max) andalso Max >= 0 andalso Max =< 512',
              replacement: 'is_integer(Max)',
              verdict: '{answer_misjudged,'),
    Fault.new(fault: "an attach's table judged by one characteristic, not all",
              anchor: 'case lists:all(fun is_characteristic/1, maps:to_list(Table)) of',
              replacement: 'case lists:any(fun is_characteristic/1, maps:to_list(Table)) orelse Table =:= #{} of',
              verdict: '{answer_misjudged,')
  ].freeze

  module_function

  def run(seed:)
    Erx::Generated.ensure(root: ROOT)
    client = File.binread(File.join(ROOT, CLIENT))
    output, status = fuzz(client, seed: seed)
    abort(output) unless status.success? && output.match?(/^fuzz: \d+ rounds ok, /)
    FAULTS.each { |fault| run_fault(fault, client, seed: seed) }
    puts output[/^fuzz: .*$/]
    puts "erx_gatt reads every event and facet answer without a raise or an atom, and " \
         "#{FAULTS.size} seeded faults each fail their verdict"
  end

  def run_fault(fault, client, seed:)
    raise "seed anchor for #{fault.fault} is not unique" unless client.scan(fault.anchor).size == 1

    output, status = fuzz(client.sub(fault.anchor) { fault.replacement }, seed: seed)
    abort("#{fault.fault}: the fuzz run passed:\n#{output}") if status.success? || !output.include?(fault.verdict)
  end

  # In a directory of its own, which also takes the crash dump of a failed round.
  def fuzz(client_text, seed:)
    Dir.mktmpdir('erx-bt-gatt-client-fuzz') do |work|
      client_path = File.join(work, File.basename(CLIENT))
      File.binwrite(client_path, client_text)
      include = Erx::Generated.path('erlang/apps/erx/include', root: ROOT)
      Erx::FuzzWarm.compile(work: work, sources: [client_path, *SOURCES.map { |path| File.join(ROOT, path) }],
                            include: include)

      Open3.capture2e('gtimeout', '-k', '10', DEADLINE_SECONDS, ENV.fetch('ERX_ERL'), '-noshell', '-pa', work,
                      '-run', 'erx_bt_gatt_client_fuzz', 'run', seed.to_s, '-s', 'init', 'stop',
                      chdir: work, stdin_data: '')
    end
  end
end

if $PROGRAM_NAME == __FILE__
  seed = 1
  OptionParser.new { |flags| flags.on('--seed N', Integer) { |value| seed = value } }.parse!
  ErxBtGattClientFuzz.run(seed: seed)
end
