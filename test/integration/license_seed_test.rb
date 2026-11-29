# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'fileutils'
require 'json'
require 'minitest/autorun'
require_relative '../../tools/lib/erx/abi'
require_relative '../../tools/lib/erx/license_expression'
require_relative '../../tools/lib/erx/platform'
require_relative '../../tools/lib/erx/production_image'
require_relative '../../tools/lib/erx/release'
require_relative '../../tools/lib/erx/runner'

# The license allowlist check of docs/design.md ("Licenses and notices") over QEMU's
# published medium (MediumKind.published), and its seed. The published medium packs:
# its whole closure passes the check, the boot image's link closure among it, which
# the development kernel's link audit holds to the release's rule that every source
# the kernel, bootstrap and sigma0 compile or link is permissive (docs/design-fiasco.md,
# "The release's Fiasco build"), and its NOTICES carries the notices of those three
# Fiasco parts. The seed is a file recorded under GPL-2.0, one test program of a QEMU
# test medium (MediumKind.test) whose header declares GPL-2.0-only: the pack refuses
# the medium, naming the file and its license. A published medium carries no test
# code, so the seed goes to the test medium. The release kernel's own gate is
# `tools/erx build release-kernel`, not this test.
#
# The seed's file is written into the build tree, never checked in, so no file in the
# tree is recorded under GPL-2.0. Each test packs a whole medium, rebuilding
# build/fiasco and replacing build/production-image/qemu-virt, so `make check` excuses
# this file (STANDALONE_INTEGRATION_TESTS in tools/erx), `make check-license-seed`
# runs it, and no QEMU gate runs beside it. Needs ERX_CLANG, ERX_LLD and the Doom
# example fetched (`tools/erx fetch --example doom`); a missing one is a failure, not
# a skip.
class LicenseSeedTest < Minitest::Test
  ROOT = File.expand_path('../..', __dir__)
  SEED_DIRECTORY = File.join(ROOT, 'build/license-seed')
  # The Fiasco parts the boot image's three executables come from: the kernel,
  # bootstrap and sigma0, which is l4re-core's.
  BOOT_PARTS = %w[kernel bootstrap l4re-core].freeze

  def setup
    @runner = Erx::Runner.new(owner_root: ROOT, log_dir: File.join(ROOT, 'build/logs'))
    @compiler = ENV.fetch('ERX_CLANG')
    @linker = ENV.fetch('ERX_LLD')
    @platform = Erx::Platform.development(ROOT)
    @codec = Erx::ABI::Codec.new(Erx::ABI::Generator.plan(root: ROOT).schema)
  end

  # A pack that returns has judged every file of the closure. NOTICES then shows what
  # was judged for Fiasco's files: each stanza that lists one carries a permissive
  # license, and each Fiasco part with a file there, the boot image's three among
  # them, has its package declaration as a document.
  def test_the_published_qemu_medium_passes_with_fiascos_notices
    built, _medium = pack(Erx::ProductionImage::MediumKind.published)
    notices = Erx::Release.file_bytes(archive: built.archive, path: Erx::ProductionImage::NOTICES_PATH.b, codec: @codec)
    stanzas = fiasco_stanzas(notices)
    refused = stanzas.reject { |stanza| Erx::LicenseExpression.permissive?(stanza.license) }
    assert_empty refused.map { |stanza| "#{stanza.files.join(', ')} (#{stanza.license})" }
    documents = notices.scan(/^Document: (.*)$/n).flat_map { |(names)| names.split(', ') }
    parts = stanzas.flat_map(&:parts).uniq
    BOOT_PARTS.each { |part| assert_includes parts, part.b }
    parts.each { |part| assert_includes documents, "fiasco/#{part}/LICENSE.spdx".b }
  end

  def test_a_qemu_medium_with_a_file_recorded_under_gpl_added_is_refused
    error = assert_raises(Erx::Error) { pack(Erx::ProductionImage::MediumKind.test(test_programs: seed)) }
    assert_match(/gpl-seed \(GPL-2\.0-only\): license expression has no permitted grant/, error.message)
  end

  def teardown
    FileUtils.rm_rf(SEED_DIRECTORY)
  end

  private

  # One stanza of NOTICES: the files that share a header comment and their license.
  # parts are the Fiasco parts (fiasco/PART/, as imported or as staged under
  # build/fiasco/inputs) the files lie in.
  Stanza = Data.define(:files, :license) do
    def parts = files.filter_map { |path| path[%r{\A(?:build/fiasco/inputs/)?fiasco/([^/]+)/}n, 1] }.uniq
  end
  STANZA = /^Files:\n((?:  .*\n)+)License: (.*)\n/n

  # The stanzas of notices, bytes since third-party notices need not be UTF-8, that
  # list a file of Fiasco's.
  def fiasco_stanzas(notices)
    notices.scan(STANZA).map { |files, license| Stanza.new(files: files.lines.map(&:strip), license:) }
           .reject { |stanza| stanza.parts.empty? }
  end

  # QEMU's medium of kind, packed as `tools/erx pack` packs it: Fiasco's build, with
  # its link audit, and then the image and its medium.
  def pack(kind)
    Erx::ProductionImage.pack_platform(root: ROOT, runner: @runner, compiler: @compiler, linker: @linker,
                                       platform: @platform, medium: kind)
  end

  # The seed: one file whose header declares GPL-2.0-only, and the receipt that
  # attributes it to itself, as the domain release's bin/gpl-seed.
  def seed
    FileUtils.mkdir_p(SEED_DIRECTORY)
    program = File.join(SEED_DIRECTORY, 'gpl-seed')
    File.write(program, "/* SPDX-License-Identifier: GPL-2.0-only */\nint seed;\n")
    reference = Erx::ProductionImage.reference(program, root: ROOT)
    receipt = File.join(SEED_DIRECTORY, 'gpl-seed.receipt.json')
    File.write(receipt, JSON.generate('version' => 1, 'kind' => 'compiled', 'artifact' => reference,
                                      'sources' => [reference]) + "\n")
    entry = Erx::ProductionImage.program_entry('gpl-seed', { program: program, receipt: receipt }, codec: @codec)
    Erx::ProductionImage::Added.new(entries: [entry].freeze, inputs: [program, receipt].freeze, imports: {}.freeze)
  end
end
