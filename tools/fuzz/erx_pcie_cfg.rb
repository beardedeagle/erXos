# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true
# erx-gate: fuzz seeded deadline=600

require 'open3'
require 'optparse'
require 'tmpdir'
require_relative '../lib/erx/generated'
require_relative '../../test/fixtures/erlang_build'

# The fuzz target of erx_pcie_cfg, the PCIe configuration-space parser and BAR sizing,
# and of the walk's bound on the structures a capability places in a BAR
# (test/erlang/erx_pcie_cfg_fuzz.erl), compiled with the erx_pcie application and the
# cases whose snapshot writers, fixtures, model and walk driver it draws on, and run
# alone on stock's emulator (ERX_ERL and ERX_ERLC, the oracle's). It runs the modules
# as they are, then each seeded copy, which must fail with its marker: one without the
# bound on the MSI-X table's BAR indicator, whose lookup past the six BARs crashes; one
# without the bound on the table's end; one that lets an MSI-X capability's structure
# run past the snapshot; one whose sizing takes a mask with holes; one whose walk takes
# a BAR of 4 GiB or more as placeable; and one whose walk drops the structures' bound,
# and one its overlap rule. Each shows the generated inputs reach that bound and the
# target sees past it.
module ErxPcieCfgFuzz
  ROOT = File.expand_path('../..', __dir__)
  # The generated header named here is in build/gen.
  Erx::Generated.ensure(root: ROOT)
  CFG = 'erlang/apps/erx_pcie/src/erx_pcie_cfg.erl'
  WALK = 'erlang/apps/erx_pcie/src/erx_pcie_walk.erl'
  TESTS = %w[erx_pcie_cfg_tests erx_pcie_model erx_pcie_walk_tests erx_pcie_cfg_fuzz]
          .map { |name| "test/erlang/#{name}.erl" }.freeze
  Seed = Data.define(:fault, :module_path, :anchor, :replacement, :marker) do
    def initialize(module_path: CFG, **fields) = super
  end
  SEEDS = [
    Seed.new(fault: "the MSI-X table's BAR indicator left unbounded",
             anchor: 'check(Indicator < ?ERX_PCIE_NORMAL_BARS',
             replacement: 'check(Indicator >= 0',
             marker: 'crash'),
    Seed.new(fault: "the MSI-X table's end left unbounded",
             anchor: 'Entries * ?ERX_PCIE_MSIX_ENTRY_SIZE =< 1 bsl 32,',
             replacement: 'Entries * ?ERX_PCIE_MSIX_ENTRY_SIZE =< 1 bsl 64,',
             marker: 'out_of_bounds'),
    Seed.new(fault: "an MSI-X capability's structure left unbounded",
             anchor: 'fits(At, ?ERX_PCIE_MSIX_PBA + 4, msix),',
             replacement: 'ok,',
             marker: 'out_of_bounds'),
    Seed.new(fault: 'a sizing mask with holes taken',
             anchor: 'case contiguous(Bits, Lowest, Width) of',
             replacement: 'case true of',
             marker: 'out_of_bounds'),
    Seed.new(fault: 'a BAR of 4 GiB or more taken as placeable',
             module_path: WALK,
             anchor: 'Log2 > ?ERX_PCIE_BAR_SIZE_LOG2_MAX end',
             replacement: 'Log2 > 63 end',
             marker: 'out_of_bounds'),
    Seed.new(fault: "the structures' bound removed from the walk",
             module_path: WALK,
             anchor: 'not inside(Offset + Length, Bar, Sized)]',
             replacement: 'not inside(0, Bar, Sized)]',
             marker: 'out_of_bounds'),
    Seed.new(fault: "the structures' overlap rule removed from the walk",
             module_path: WALK,
             anchor: 'I < J, BarA =:= BarB,',
             replacement: 'I < J, BarA =:= BarB + 6,',
             marker: 'out_of_bounds')
  ].freeze
  DEADLINE_SECONDS = '300'

  module_function

  def run(seed:)
    output, status = fuzz({}, seed: seed)
    abort(output) unless status.success? && output.match?(/^fuzz: \d+ rounds ok, \d+ accepted, \d+ walked, \d+ sized$/)
    SEEDS.each do |planted|
      source = File.binread(File.join(ROOT, planted.module_path))
      raise "seed anchor for #{planted.fault} is not unique" unless source.scan(planted.anchor).size == 1

      output, status = fuzz({ planted.module_path => source.sub(planted.anchor) { planted.replacement } }, seed: seed)
      abort("#{planted.fault} passed:\n#{output}") if status.success? || !output.include?(planted.marker)
    end
    puts 'erx_pcie_cfg and the walk keep every bound under fuzzing, and each seeded fault fails'
  end

  # In a directory of its own, which also takes the crash dump of a failed round;
  # replaced maps a module's root-relative path to the seeded text compiled in its place.
  def fuzz(replaced, seed:)
    Dir.mktmpdir('erx-pcie-cfg-fuzz') do |work|
      ErlangBuild.compile(work, applications: %w[erx_pcie], tests: TESTS, replaced: replaced)
      Open3.capture2e('gtimeout', '-k', '10', DEADLINE_SECONDS, ENV.fetch('ERX_ERL'), '-noshell', '-pa', work,
                      '-run', 'erx_pcie_cfg_fuzz', 'run', seed.to_s, '-s', 'init', 'stop',
                      chdir: work, stdin_data: '')
    end
  end
end

if $PROGRAM_NAME == __FILE__
  options = { seed: 1 }
  OptionParser.new { |flags| flags.on('--seed N', Integer) { |value| options[:seed] = value } }.parse!
  ErxPcieCfgFuzz.run(seed: options.fetch(:seed))
end
