# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require 'fileutils'
require_relative '../fixtures/erlang_build'
require_relative '../fixtures/fat_volumes'
require_relative '../../tools/lib/erx/fsimg'

# Runs test/erlang/erx_media_recovery_tests.erl, the EUnit cases of the media domain's
# rungs of docs/design-recovery.md over the block window stand-in's faults, against
# erx_media compiled from source on stock's emulator (ERX_ERL and ERX_ERLC, which make
# check supplies), over the FAT16 and FAT32 volumes fsimg makes (FatVolumes), and
# seeds the fault each rung's test exists for. Its own suite, apart from
# erx_media_volume_test.rb's, because its deadline case waits out the volume's window
# deadline, which every seeded run of that suite would wait again.
class ErxMediaRecoveryTest < Minitest::Test
  ROOT = File.expand_path('../..', __dir__)
  APPLICATIONS = %w[erx erx_fat erx_media].freeze
  MODULES = %w[erx_media_recovery_tests].freeze
  # The volume suite's fixtures, its helper, and the window stand-in with its fault plan.
  HELPERS = %w[erx_media_volume_tests erx_fat_alloc_tests erx_fault_plan erx_ram_window].freeze
  TESTS = (MODULES + HELPERS).map { |name| "test/erlang/#{name}.erl" }.freeze
  MEDIUM = 'erlang/apps/erx_media/src/erx_media_medium.erl'
  DRIVE = 'erlang/apps/erx_media/src/erx_media_drive.erl'
  WINDOW = 'test/erlang/erx_ram_window.erl'

  Fault = Data.define(:name, :path, :from, :to, :caught_by)

  # Each fault replaces one passage of a module; the case named in caught_by must fail.
  FAULTS = [
    Fault.new(name: "the volume's window call with no deadline of its own", path: MEDIUM,
              from: 'gen_server:call(Proxy, Request, ?WINDOW_TIMEOUT)', to: 'gen_server:call(Proxy, Request, infinity)',
              caught_by: 'dropped_request'),
    Fault.new(name: 'the volumes kept across the end of an unclean window', path: DRIVE,
              from: "    stop(Sup),\n    Held\#{table := Table", to: "    _ = Sup,\n    Held\#{table := Table",
              caught_by: 'unclean_break'),
    Fault.new(name: "an unclean window's end handing back its volatile part", path: WINDOW,
              from: '#{medium := Medium, durable := Durable} = S,', to: '#{medium := Medium, written := Durable} = S,',
              caught_by: 'unclean_break')
  ].freeze

  def self.images
    @images ||= Dir.mktmpdir('erx-media-recovery-images').tap do |directory|
      FatVolumes.write(directory, root: ROOT)
      Minitest.after_run { FileUtils.rm_rf(directory) }
    end
  end

  def test_the_cases_pass
    output, status = eunit({})
    assert status.success?, output
  end

  FAULTS.each_with_index do |fault, index|
    define_method(:"test_seeded_fault_#{index}_is_caught") do
      original = File.read(File.join(ROOT, fault.path))
      assert_equal 1, original.scan(fault.from).size, "#{fault.name}: passage not found once"
      output, status = eunit({ fault.path => original.sub(fault.from) { fault.to } })
      refute status.success?, "#{fault.name}: the tests passed\n#{output}"
      assert_match(/#{Regexp.escape(fault.caught_by)}\.\.\.(?:(?!erx_media_\w+_tests: ).)*?\*(?:failed|timed out)\*/m,
                   output, fault.name)
    end
  end

  private

  # Compiles the applications with the replaced module texts, and the suite, and runs it.
  def eunit(replaced)
    Dir.mktmpdir('erx-media-recovery-test') do |work|
      ErlangBuild.compile(work, applications: APPLICATIONS, tests: TESTS, replaced: replaced)
      ErlangBuild.capture_eunit({ 'ERX_FAT_IMAGES' => self.class.images, 'ERX_FSIMG' => Erx::Fsimg.locate(root: ROOT) },
                                'gtimeout', '-k', '10', '300', ENV.fetch('ERX_ERL'), '-noshell', '-pa', work, '-eval',
                                ErlangBuild.eunit_eval("[#{MODULES.join(', ')}]"),
                                chdir: work, stdin_data: '')
    end
  end
end
