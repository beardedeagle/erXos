# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true
# erx-gate: fuzz seeded deadline=300

require 'open3'
require 'optparse'
require 'tmpdir'
require_relative '../lib/erx/fuzz_warm'

# The fuzz target of the Raspberry Pi's CPU clock answer, erx_cpufreq_vc:answer/2
# (test/erlang/erx_cpufreq_vc_fuzz.erl), compiled from source and run alone on stock's
# emulator (ERX_ERL and ERX_ERLC, the oracle's), so it needs no hosted build. It runs
# the sources as they are, then a copy of erx_cpufreq_vc that matches an answer by its
# first 8 bytes, which must fail: a longer answer would then be read as a level.
module ErxCpufreqVcFuzz
  ROOT = File.expand_path('../..', __dir__)
  DRIVER = 'erlang/apps/erx_domain/src/erx_cpufreq_vc.erl'
  FUZZ = 'test/erlang/erx_cpufreq_vc_fuzz.erl'
  EXACT = 'Hz:32/little>>}) -> {ok,'
  PREFIX = 'Hz:32/little, _/binary>>}) -> {ok,'
  DEADLINE_SECONDS = '120'
  VERDICT = 'disagrees'

  module_function

  def run(seed:)
    driver = File.binread(File.join(ROOT, DRIVER))
    raise "no exact answer match in #{DRIVER}" unless driver.scan(EXACT).size == 1

    output, status = fuzz(driver, seed: seed)
    abort(output) unless status.success? && output.match?(/^fuzz: \d+ rounds ok, \d+ levels$/)
    output, status = fuzz(driver.sub(EXACT, PREFIX), seed: seed)
    abort("an answer longer than 8 bytes passed:\n#{output}") if status.success? || !output.include?(VERDICT)
    puts 'erx_cpufreq_vc reads a level only from an answer of exactly 8 bytes, and a longer one does not pass'
  end

  # In a directory of its own, which also takes the crash dump of a failed round.
  def fuzz(driver_text, seed:)
    Dir.mktmpdir('erx-cpufreq-vc-fuzz') do |work|
      driver_path = File.join(work, File.basename(DRIVER))
      File.binwrite(driver_path, driver_text)
      Erx::FuzzWarm.compile(work: work, sources: [driver_path, File.join(ROOT, FUZZ)])

      Open3.capture2e('gtimeout', '-k', '10', DEADLINE_SECONDS, ENV.fetch('ERX_ERL'), '-noshell', '-pa', work,
                      '-run', 'erx_cpufreq_vc_fuzz', 'run', seed.to_s, '-s', 'init', 'stop',
                      chdir: work, stdin_data: '')
    end
  end
end

if $PROGRAM_NAME == __FILE__
  seed = 1
  OptionParser.new { |flags| flags.on('--seed N', Integer) { |value| seed = value } }.parse!
  ErxCpufreqVcFuzz.run(seed: seed)
end
