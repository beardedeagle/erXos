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
              test/erlang/erx_blk_drive_facet_tests.erl].freeze
  MODULES = TESTS.map { |test| File.basename(test, '.erl') }.freeze
  PROXY = 'erlang/apps/erx_blk/src/erx_blk_drive_proxy.erl'

  Fault = Data.define(:name, :path, :from, :to, :caught_by)

  FAULTS = [
    Fault.new(name: "the proxy's info answer passing the window's max_sectors unclamped", path: PROXY,
              from: 'min(Max, request_sectors(MaxRequest))', to: 'max(Max, request_sectors(MaxRequest))',
              caught_by: 'the_proxy_s_info_names_no_more_sectors_than_max_request_admits_test'),
    Fault.new(name: "the proxy's clamp leaving no room for a call's envelope", path: PROXY,
              from: 'MaxRequest div 2 div', to: '(MaxRequest - 512) div',
              caught_by: 'the_proxy_s_info_names_no_more_sectors_than_max_request_admits_test')
  ].freeze

  def test_transport_choice_and_window_cases_pass_under_eunit
    output, status = eunit({})
    assert status.success?, output
    assert_match(/All \d+ tests passed/, output)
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
      ErlangBuild.compile(work, applications: APPLICATIONS, tests: TESTS, replaced: replaced)
      Open3.capture2e('gtimeout', '-k', '10', '60', ENV.fetch('ERX_ERL'), '-noshell', '-pa', work, '-eval',
                      "halt(case eunit:test([#{MODULES.join(', ')}], [verbose]) of ok -> 0; _ -> 1 end)",
                      chdir: work, stdin_data: '')
    end
  end
end
