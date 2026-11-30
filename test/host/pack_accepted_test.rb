# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require 'open3'
require 'tmpdir'
require_relative '../../tools/lib/erx/generated'

# erx_release_bind and erx_boot_manifest_read read what a check accepted without
# checking it again, so they take erx_pack_accepted_t and erx_manifest_accepted_t,
# which only the readers fill (include/erx/pack.h): a view built by hand does not
# build in their place, and an accepted one has no member to write it through. The
# reader_opaque bytes are the chokepoint rule pack-accepted-opaque's.
class PackAcceptedTest < Minitest::Test
  ROOT = File.expand_path('../..', __dir__)
  PRELUDE = <<~C
    #include <stdbool.h>
    #include "erx/pack.h"
    #include "erx/release.h"
    #include "liberx/backend/core/boot_manifest.h"

    int
    attempt(const uint8_t *bytes, size_t length, erx_pack_scratch_t *scratch, erx_blake3_ctx_t *hasher)
    {
    	erx_pack_error_t error;
    	erx_abi_error_t reader_error;
    	erx_boot_manifest_t manifest;
    	const char *reason;

    	(void)bytes; (void)length; (void)scratch; (void)hasher; (void)error; (void)reader_error;
    	(void)manifest; (void)reason;
  C
  ATTEMPTS = {
    'a hand-built archive view' => "\terx_pack_view_t view = { .bytes = bytes, .length = length };\n\n" \
                                   "\treturn (erx_release_bind(&view, &reason));\n",
    'a hand-built manifest view' => "\terx_manifest_view_t view = { .bytes = bytes, .length = length };\n\n" \
                                    "\treturn (erx_boot_manifest_read(&view, false, &manifest, &reason));\n",
    'an accepted archive written as a view' => "\terx_pack_accepted_t pack = { .view = { .bytes = bytes } };\n\n" \
                                               "\treturn (erx_release_bind(&pack, &reason));\n",
    'an accepted manifest written as a view' => "\terx_manifest_accepted_t accepted = { .view = { .bytes = bytes } };\n\n" \
                                                "\treturn (erx_boot_manifest_read(&accepted, false, &manifest, &reason));\n"
  }.freeze
  # What the readers hand out builds, so each refusal above is the type's.
  ACCEPTED = "\terx_pack_accepted_t pack;\n\terx_manifest_accepted_t accepted;\n\n" \
             "\tif (!erx_pack_open(bytes, length, scratch, hasher, &pack, &error) ||\n" \
             "\t    !erx_manifest_accept(bytes, length, &accepted, &reader_error) ||\n" \
             "\t    !erx_boot_manifest_read(&accepted, false, &manifest, &reason))\n\t\treturn (1);\n" \
             "\treturn (erx_release_bind(&pack, &reason));\n"

  def setup = Erx::Generated.ensure(root: ROOT)

  def test_what_the_readers_accepted_builds
    output, built = compile(ACCEPTED)
    assert built, output
  end

  def test_unchecked_bytes_do_not_build_in_place_of_accepted_ones
    ATTEMPTS.each do |name, body|
      output, built = compile(body)
      refute built, "#{name} builds"
      assert_match(/error:/, output, name)
    end
  end

  private

  def compile(body)
    Dir.mktmpdir('erx-pack-accepted-') do |directory|
      source = File.join(directory, 'attempt.c')
      File.write(source, "#{PRELUDE}#{body}}\n")
      output, status = Open3.capture2e(ENV.fetch('ERX_CLANG', 'clang'), '-std=c17', '-Wall', '-Wextra', '-Werror',
                                       '-pedantic', *Erx::Generated.include_flags(root: ROOT),
                                       '-I', File.join(ROOT, 'include'), '-I', ROOT, '-fsyntax-only', source,
                                       stdin_data: '')
      [output, status.success?]
    end
  end
end
