# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

module Erx
  module ChokepointRules
    PACK_CORE = 'kernel/core/pack.c'

    declare_group(
      rules: [
        # erx_release_bind and erx_boot_manifest_read read without checking again, so
        # what they are given must be what a check accepted. An accepted archive or
        # manifest sits in a struct its caller holds, as reader_opaque bytes whose layout
        # only the boot image validator and its header know, so a caller has no member to
        # write; the build-fails test (test/host/pack_accepted_test.rb) shows a view
        # cannot stand in for one. The one name left is those bytes', and nothing else
        # names it. As with the mapping core's bytes, a deliberate cast of the whole
        # struct is review's to catch.
        Chokepoints::Forbidden.new(
          name: 'pack-accepted-opaque',
          rule: "only #{PACK_CORE} and include/erx/pack.h name the reader_opaque bytes of an accepted archive or manifest",
          design: "#{KERNEL}#chokepoint-checks",
          scope: Chokepoints::Scope.new(own: true, extra: []),
          pattern: /\breader_opaque\b/,
          sites: [Chokepoints::Site.new(glob: PACK_CORE), Chokepoints::Site.new(glob: 'include/erx/pack.h')],
          seed: { 'liberx/release.c' => "bzero(pack->reader_opaque, 8);\n",
                  'tools/fuzz/boot_manifest_fuzz.c' => "memcpy(accepted.reader_opaque, &view, sizeof(view));\n" }
        )
      ]
    )
  end
end
