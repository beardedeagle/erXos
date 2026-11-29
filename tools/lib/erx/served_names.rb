# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'set'
require_relative 'abi'
require_relative 'manifest_frontend'

module Erx
  # The check that every `served_by NAME` mark of the inspection schema names a
  # domain some system manifest configures (docs/design-live.md, "A path a
  # configured domain serves"). A served path exists only on a machine whose boot
  # manifest has `domain NAME`, so a mark whose name no manifest in the tree
  # configures is a path no machine ever shows: a typo the runtime cannot report,
  # since there it reads only as absent. Every board need not configure the
  # domain; one manifest that does is enough.
  module ServedNames
    SCHEMA = 'abi/inspection.txt'
    MANIFESTS = 'config/manifest/*.txt'

    # A served_by name that no manifest configures.
    Violation = Data.define(:name) do
      def to_s = "served-names: #{SCHEMA}: served_by #{name} names no domain a manifest of #{MANIFESTS} configures"
    end

    module_function

    # Whether a listed file is a system manifest the check reads.
    def manifest?(path) = File.fnmatch?(MANIFESTS, path, File::FNM_PATHNAME)

    # The violations of SERVED, the schema's served_by names, against MANIFESTS,
    # each manifest's text by its path.
    def violations(served:, manifests:)
      configured = manifests.flat_map { |path, text| Manifest::Frontend.records(text, path: path) }
                            .select { |record| record.kind == 'domain' }
                            .to_set(&:name)
      served.uniq.sort.reject { |name| configured.include?(name) }.map { |name| Violation.new(name: name) }
    end

    # The served_by names of the inspection schema of the ABI tree at ROOT.
    def served(root:)
      ABI::Model.validate(ABI::Sources.read(root: root)).inspection.paths.filter_map(&:served_by)
    end
  end
end
