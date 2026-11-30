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
        ),
        # An accepted manifest comes from one of two calls. erx_manifest_accept accepts one on
        # the generated reader's check alone, with no archive's file hash behind it, and
        # erx_pack_manifest accepts the manifest of whatever archive it is given; a root that
        # called either itself could read a manifest no boot record names. So a root's manifest
        # comes only through erx_release_open, which checks the record's index hash first; the
        # manifest's test drivers and fuzz target call them directly. As with the opaque bytes,
        # a name built by token pasting is review's to catch.
        Chokepoints::Forbidden.new(
          name: 'pack-manifest-sources',
          rule: 'only erx_release_open, which checks the archive a boot record names first, takes a ' \
                'manifest from an archive (erx_pack_manifest), and only the tests accept one outside an ' \
                'archive (erx_manifest_accept)',
          design: "#{KERNEL}#chokepoint-checks",
          scope: Chokepoints::Scope.new(own: true, extra: []),
          pattern: /\berx_(?:manifest_accept|pack_manifest)\b/,
          sites: [Chokepoints::Site.new(glob: 'include/erx/pack.h'),
                  Chokepoints::Site.new(glob: PACK_CORE, permits: /\Aerx_pack_manifest\z/),
                  Chokepoints::Site.new(glob: 'liberx/release.c', permits: /\Aerx_pack_manifest\z/),
                  Chokepoints::Site.new(glob: 'test/fixtures/root_start_count_driver.c', permits: /\Aerx_pack_manifest\z/),
                  Chokepoints::Site.new(glob: 'test/fixtures/boot_manifest_driver.c', permits: /\Aerx_manifest_accept\z/),
                  Chokepoints::Site.new(glob: 'tools/fuzz/boot_manifest_fuzz.c', permits: /\Aerx_manifest_accept\z/)],
          seed: { 'liberx/backend/hosted/start.c' =>
                    "\t(void)erx_manifest_accept(bytes, length, &release_manifest, &error);\n",
                  'liberx/backend/fiasco/root_open.c' =>
                    "\t(void)erx_pack_manifest(accepted, &root_hasher, manifest, &error);\n" }
        )
      ]
    )
  end
end
