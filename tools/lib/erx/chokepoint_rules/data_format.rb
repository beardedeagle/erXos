# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

module Erx
  module ChokepointRules
    # The data partition's mount step, the one reader of the recovery option, and
    # the module that defines it (docs/design-storage.md, "The recovery option").
    DATA_FORMAT_SITES = %w[erlang/apps/erx_storage/src/erx_storage_data.erl erlang/apps/erx/src/erx_dist.erl].freeze

    declare_group(
      rules: [
        # The call in every form ErlangText.calls refuses, so no other mount step,
        # the vault's above all, can format a partition under erx.data=format.
        Chokepoints::ErlangForbidden.new(
          name: 'data-format-reader',
          rule: 'only erx_storage_data calls erx_dist:data_format/0, the recovery option of the data partition',
          design: 'docs/design-storage.md#the-first-boot', strings: :blanked,
          pattern: ErlangText.calls(module_name: 'erx_dist', functions: %w[data_format]),
          sites: DATA_FORMAT_SITES,
          seed: { 'erlang/apps/erx_storage/src/erx_storage_login_keys.erl' => "f() -> erx_dist:data_format().\n" }
        )
      ]
    )
  end
end
