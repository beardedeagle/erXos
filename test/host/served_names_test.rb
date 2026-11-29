# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require_relative '../../tools/lib/erx/checks'
require_relative '../../tools/lib/erx/served_names'

# The served_by names against the system manifests (Erx::ServedNames).
class ServedNamesTest < Minitest::Test
  ROOT = File.expand_path('../..', __dir__)

  def manifests
    Dir.glob(Erx::ServedNames::MANIFESTS, base: ROOT).sort.to_h { |path| [path, File.binread(File.join(ROOT, path))] }
  end

  # The tree's marks each name a domain one manifest configures.
  def test_the_trees_marks_name_configured_domains
    served = Erx::ServedNames.served(root: ROOT)
    assert_includes served, 'bt'
    assert_empty Erx::ServedNames.violations(served: served, manifests: manifests)
  end

  # Seeded fault: a mark whose domain no manifest configures, as a typo makes it.
  def test_a_mark_no_manifest_configures_is_refused
    renamed = manifests.transform_values { |text| text.gsub(/^domain bt$/, 'domain bx') }
    violations = Erx::ServedNames.violations(served: %w[bt], manifests: renamed)
    assert_equal ["served-names: abi/inspection.txt: served_by bt names no domain a manifest of " \
                  'config/manifest/*.txt configures'], violations.map(&:to_s)
  end

  # The source check reads the listed manifests: a listing without the one board
  # manifest that configures bt is refused, and one with it passes.
  def test_the_source_check_reads_the_listed_manifests
    checks = Erx::Checks.new(root: ROOT, runner: nil)
    listed = [Erx::ServedNames::SCHEMA, *manifests.keys]
    checks.send(:check_served_names, listed)
    error = assert_raises(Erx::Error) do
      checks.send(:check_served_names, listed - ['config/manifest/raspi4b-development.txt'])
    end
    assert_match 'served_by bt names no domain', error.message
  end
end
