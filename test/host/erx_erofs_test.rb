# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require 'open3'
require 'fileutils'
require 'tmpdir'
require_relative '../../tools/lib/erx/generated'
require_relative '../../tools/lib/erx/app_package'
require_relative '../fixtures/erlang_build'

# Runs test/erlang/erx_erofs_tests.erl, the EUnit cases of the EROFS reader and its
# funnel, and of its open files, erx_erofs_file, against erx_erofs, erx_erofs_file and
# erx_verity compiled from source with warnings as errors
# on stock's emulator (ERX_ERL and ERX_ERLC, which make check supplies), over the fixture
# images tools/erofs_fixtures.rb wrote with fsimg, and of the funnel's hash check over
# trees the packer's writer, Erx::AppPackage#verity_tree, makes (write_verity_cases). erx_bytes
# is the host stand-in (test/erlang/host_bytes). The fuzz target,
# tools/fuzz/erx_erofs.rb, seeds the reader's faults.
class ErxErofsTest < Minitest::Test
  ROOT = File.expand_path('../..', __dir__)
  # The generated sources and headers named here are in build/gen.
  Erx::Generated.ensure(root: ROOT)
  SOURCES = %w[otp/erts/preloaded/src/erx_verity.erl otp/erts/preloaded/src/erx_verity_tree.erl
               otp/erts/preloaded/src/erx_erofs.erl test/erlang/host_bytes/erx_bytes.erl
               otp/erts/preloaded/src/erx_erofs_file.erl otp/erts/preloaded/src/erx_file_remote.erl
               build/gen/otp/erts/preloaded/src/erx_9p_grammar.erl test/erlang/erx_erofs_tests.erl
               erlang/apps/erx_media/src/erx_media_blocks.erl erlang/apps/erx_media/src/erx_media_table.erl].map { |path| File.join(ROOT, path) }.freeze
  INCLUDES = %w[build/gen/erlang/apps/erx/include otp/lib/kernel/include].flat_map { |dir| ['-I', File.join(ROOT, dir)] }.freeze
  FIXTURES = File.join(ROOT, 'test/fixtures/erofs')
  VERITY = File.join(ROOT, 'otp/erts/preloaded/src/erx_verity.erl')

  # Seeded faults of the funnel's cache and runs (docs/design-storage.md, "Reading EROFS
  # images"): each a change to erx_verity.erl and the case that must fail on it.
  VerityFault = Data.define(:name, :from, :to, :caught_by)
  VERITY_FAULTS = [
    VerityFault.new(name: 'a block kept before its check',
                    from: "        {ok, Known} ?= check(Tree, Held, lists:reverse(Read, [])),\n        remember(Name, Tree, Read),\n",
                    to: "        remember(Name, Tree, Read),\n        {ok, Known} ?= check(Tree, Held, lists:reverse(Read, [])),\n",
                    caught_by: 'verity_cache_keeps_no_failed_block_test'),
    VerityFault.new(name: 'a read that leaves out the run of a tree level',
                    from: '[{Level, From, To} | wanted(Tree, Held, Level + 1, From div ?HASHES, To div ?HASHES)]',
                    to: '[{Level, From, To} | tl(wanted(Tree, Held, Level + 1, From div ?HASHES, To div ?HASHES))]',
                    caught_by: 'funnel_refuses_what_it_cannot_serve_test'),
    VerityFault.new(name: 'a cache past its bound',
                    from: 'when map_size(Current) >= ?GENERATION ->',
                    to: 'when map_size(Current) >= 2 * ?GENERATION ->',
                    caught_by: 'verity_cache_is_bounded_test'),
    VerityFault.new(name: 'a kept block that keeps its answer alive',
                    from: 'binary:copy(Block)',
                    to: 'Block',
                    caught_by: 'verity_cache_is_bounded_test')
  ].freeze

  def test_reader_cases_pass_under_eunit
    output, status = eunit
    assert status.success?, output
  end

  # One test per seeded fault, named by its place in VERITY_FAULTS.
  VERITY_FAULTS.each_with_index do |fault, index|
    define_method(:"test_verity_fault_#{index}_is_caught") do
      text = File.read(VERITY)
      assert_equal 1, text.scan(fault.from).size, "#{fault.name}: the text to seed not found once"
      output, status = eunit(text.sub(fault.from) { fault.to })
      refute status.success?, "#{fault.name}: the tests passed\n#{output}"
      assert_match(/#{Regexp.escape(fault.caught_by)}\.\.\.\*failed\*/, output, fault.name)
    end
  end

  private

  # The EUnit run, over erx_verity.erl's text Verity when given (a seeded fault's).
  def eunit(verity = nil)
    Dir.mktmpdir('erx-erofs-test') do |work|
      sources = verity ? SOURCES.map { it == VERITY ? seeded(work, verity) : it } : SOURCES
      output, status = Open3.capture2e(ENV.fetch('ERX_ERLC'), '-Werror', *INCLUDES, '-o', work, *sources,
                                       stdin_data: '')
      return [output, status] unless status.success?

      write_verity_cases(work)
      ErlangBuild.capture_eunit({ 'ERX_EROFS_FIXTURES' => FIXTURES, 'ERX_VERITY_CASES' => work }, 'gtimeout', '-k', '10', '120', ENV.fetch('ERX_ERL'),
                                '-noshell', '-pa', work,
                                '-eval', ErlangBuild.eunit_eval('erx_erofs_tests'),
                                chdir: work, stdin_data: '')
    end
  end

  # The seeded erx_verity.erl, written in its own directory below work.
  def seeded(work, text)
    dir = File.join(work, 'seeded')
    FileUtils.mkdir_p(dir)
    File.join(dir, 'erx_verity.erl').tap { File.write(it, text) }
  end

  # One case of the hash check: the image's salt and bytes, what lies before the image (as
  # a package's header does) and between it and its tree, and whether NAME.img holds the
  # image or only the tree.
  VerityCase = Data.define(:salt, :image, :before, :gap, :stores_image) do
    def initialize(salt:, image:, before: ''.b, gap: ''.b, stores_image: true) = super
  end

  # The hash check's cases, each written as NAME.img, and their layouts in verity.terms as
  # {NAME, Layout}. "levels" puts a block of 0xFF between image and tree; "offset", a
  # package's shape, a block of 0xEE before the image; "deep", 16700 blocks under a tree
  # of three levels, stores only its tree: the EUnit case's window makes each image block
  # from its number, as numbered_blocks does.
  def verity_cases
    { 'levels' => VerityCase.new(salt: "\x05".b * 7, image: numbered_blocks(200), gap: "\xff".b * 4096),
      'offset' => VerityCase.new(salt: "\x0b".b * 3, image: numbered_blocks(130), before: "\xee".b * 4096),
      'one' => VerityCase.new(salt: "\x09".b, image: "\x07".b * 4096),
      'erofs' => VerityCase.new(salt: "\x01".b * 32, image: File.binread(File.join(FIXTURES, 'compact.img'))),
      'deep' => VerityCase.new(salt: "\x03".b * 5, image: numbered_blocks(16_700), stores_image: false) }
  end

  def write_verity_cases(work)
    terms = verity_cases.map do |name, verity_case|
      verity_case => { salt:, image:, before:, gap:, stores_image: }
      tree = Erx::AppPackage.verity_tree(image, salt: salt)
      File.binwrite(File.join(work, "#{name}.img"), stores_image ? before + image + gap + tree.bytes : tree.bytes)
      layout = { image_offset: before.bytesize, image_length: image.bytesize,
                 tree_offset: before.bytesize + image.bytesize + gap.bytesize,
                 tree_length: tree.bytes.bytesize, salt: salt, root_hash: tree.root_hash }
      "{\"#{name}\", #{erlang_map(layout)}}.\n"
    end
    File.write(File.join(work, 'verity.terms'), terms.join)
  end

  # count blocks, block I its number as a 32-bit big-endian word, 1024 times.
  def numbered_blocks(count) = (0...count).map { [it].pack('N') * 1024 }.join.b

  def erlang_map(fields)
    pairs = fields.map { |key, value| "#{key} => #{value.is_a?(String) ? "<<#{value.bytes.join(',')}>>" : value}" }
    "\#{#{pairs.join(', ')}}"
  end
end
