# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'fileutils'
require 'minitest/autorun'
require 'tmpdir'
require_relative '../../tools/lib/erx/abi'
require_relative '../../tools/lib/erx/generated'
require_relative '../../tools/lib/erx/manifest'
require_relative '../../tools/lib/erx/pack_tools'
require_relative '../../tools/lib/erx/pack_wire'
require_relative '../../tools/lib/erx/platform'
require_relative '../../tools/lib/erx/runner'
require_relative '../fixtures/manifest_context'

# The root's startup verifies its archive and its manifest once each and hands the
# accepted views on (docs/design-fiasco.md, "The boot"): one hash of the index,
# one hash of the manifest's run, one manifest reader open, and none at all in the
# release's bind or the boot page's read of the manifest. The driver,
# test/fixtures/root_start_count_driver.c, runs the startup's steps over an archive
# PackWire wrote and counts each step's hashing and opens through stand-ins the
# readers are built against. Seeded faults that bring a second verification back
# must fail it.
class RootStartCountTest < Minitest::Test
  ROOT = File.expand_path('../..', __dir__)
  # The readers whose hashing and opens are counted: built with the two calls renamed.
  COUNTED = %w[kernel/core/pack.c liberx/release.c liberx/backend/core/boot_manifest.c].freeze
  # Built as they are: the real hash and reader the stand-ins forward to, and the driver.
  PLAIN = %w[build/gen/liberx/generated/abi_reader.c liberx/image_plan.c kernel/crypto/blake3/blake3.c
             kernel/crypto/blake3/blake3_portable.c test/fixtures/root_start_count_driver.c].freeze
  RENAMES = %w[-Derx_blake3_update=count_blake3_update -Derx_manifest_open=count_manifest_open].freeze

  def setup
    Erx::Generated.ensure(root: ROOT)
    @directory = Dir.mktmpdir('erx-root-start-count-')
    @runner = Erx::Runner.new(owner_root: @directory, log_dir: File.join(@directory, 'logs'))
    @codec = Erx::ABI::Codec.new(Erx::ABI::Generator.plan(root: ROOT).schema)
    @archive = write_archive
  end

  def teardown = FileUtils.remove_entry(@directory)

  def test_each_check_runs_once_and_the_views_are_handed_on
    (run, index), steps = counts(build_driver('driver'))
    assert_operator run, :>, 0
    assert_operator index, :>, 0, 'the archive is opened with its index hashed'
    assert_equal stated(run, index), steps
  end

  # Each seed brings back one verification the handed-on views made unnecessary.
  SEEDS = {
    'manifest_checked_twice' => ['kernel/core/pack.c', "\t\t    erx_manifest_slot(manifest)))\n",
                                 "\t\t    erx_manifest_slot(manifest)) && erx_pack_file_check(view, index, hasher, error))\n"],
    'bind_reopens_the_archive' => ['liberx/release.c', "\trelease_view = *erx_pack_accepted_view(pack);\n",
                                   "\trelease_view = *erx_pack_accepted_view(pack);\n\t{\n\t\tstatic erx_pack_scratch_t again;\n" \
                                   "\t\terx_blake3_ctx_t hasher;\n\t\terx_pack_error_t error;\n\n" \
                                   "\t\terx_pack_accepted_t reopened;\n\n\t\t(void)erx_pack_open(release_view.bytes, release_view.length, &again, &hasher, &reopened, &error);\n\t}\n"]
  }.freeze

  def test_seeded_second_verifications_fail
    SEEDS.each do |name, (path, from, to)|
      (run, index), steps = counts(build_driver("seed_#{name}", replace: { path => [from, to] }))
      refute_equal stated(run, index), steps, "seed #{name} passed"
    end
  end

  # A start whose boot record names another archive is refused at the index's hash, before
  # a byte of any file (the manifest's included) is hashed or read and before the release
  # is bound: the index is hashed once, as one open hashes it, and nothing else.
  def test_an_archive_the_record_does_not_name_is_refused_before_its_files
    assert_equal refused_misnamed, misnamed(build_driver('misnamed'))
  end

  # The root's start, given the archive's own index hash, adds one hash of the last file's
  # run to the hosted start's figures and nothing else.
  def test_a_named_start_adds_only_the_last_file
    (run, index), steps, last = counts(build_driver('driver'), mode: 'named')
    hosted = stated(run, index)
    assert_operator last, :>, 0
    assert_equal hosted.merge('start' => hosted.fetch('start').merge(index: index + last)), steps
  end

  # The seed: the record's check after the release is bound, so an archive the record does
  # not name has its manifest read and is bound before it is refused.
  NAMED_AFTER_BIND = ['liberx/release.c',
                      "\tif (!erx_release_accept(bytes, length, index_hash, scratch, hasher, pack, manifest,\n" \
                      "\t    reason) || erx_release_bind(pack, reason) != 0) {\n",
                      "\tif (!erx_release_accept(bytes, length, NULL, scratch, hasher, pack, manifest,\n" \
                      "\t    reason) || erx_release_bind(pack, reason) != 0 || (index_hash != NULL &&\n" \
                      "\t    !erx_release_accept(bytes, length, index_hash, scratch, hasher, pack, manifest,\n" \
                      "\t    reason))) {\n"].freeze

  def test_seeded_record_check_after_the_bind_fails
    path, from, to = NAMED_AFTER_BIND
    refute_equal refused_misnamed, misnamed(build_driver('seed_named_after_bind', replace: { path => [from, to] }))
  end

  # A refusal leaves what it fills zero, so no caller holds a half-accepted archive or
  # manifest: erx_pack_manifest with no archive and over a changed manifest, and a start
  # given another archive's index hash.
  def test_a_refusal_leaves_what_it_fills_zero
    record = @runner.run([build_driver('driver'), @archive, 'refusals'], name: 'refusals-run', deadline: 60)
    assert_equal ['missing refused 1 zero 1', 'misnamed refused 1 zero 1', 'changed refused 1 zero 1'],
                 File.readlines(record.fetch('log'), chomp: true).drop(1)
  end

  NONE = { index: 0, manifest: 0, opens: 0 }.freeze

  # The stated figures (docs/design-fiasco.md, "What accepting the archive costs"): in the
  # start, the index once, as much as one open hashes, the manifest's run once and one reader
  # open; nothing in the boot page's read of the manifest.
  def stated(run, index)
    { 'start' => NONE.merge(index: index, manifest: run, opens: 1), 'boot' => NONE }
  end

  private

  def compiler = ENV.fetch('ERX_CLANG', 'clang')

  def write_archive
    tools = Erx::PackTools.build(root: ROOT, owner_root: @directory, directory: File.join(@directory, 'tools'),
                                 runner: @runner, compiler: compiler)
    file = @codec.member('entry_kind', 'file')
    flagged = @codec.member('entry_flags', 'system')
    rows = [['system/manifest', manifest_bytes, file], ['system/root', 'root'.b, @codec.member('entry_kind', 'image')],
            ['system/x', 'x'.b, file]].map do |path, bytes, kind|
      snapshot = File.join(@directory, "snapshot-#{path.tr('/', '-')}")
      File.binwrite(snapshot, bytes)
      { 'path' => path, 'kind' => kind, 'flags' => flagged, 'size' => bytes.bytesize, 'snapshot' => snapshot }
    end
    archive = File.join(@directory, 'release.pack')
    writer = Erx::PackWire.new(codec: @codec, hasher: Erx::PackHasher.new(helper: tools.fetch('hasher'), runner: @runner))
    File.open(archive, 'wb+') do |output|
      writer.write(rows: rows, root_entry: 1, build_kind: 'development', output: output, budget: 1 << 20)
    end
    archive
  end

  # QEMU virt's development manifest, as the packer admits it.
  def manifest_bytes
    platform = Erx::Platform.load(root: ROOT, name: 'qemu-virt')
    arguments = ManifestContextFixture.arguments(@codec).merge(platform: platform.record, build_kind: 'development',
                                                                device_kinds: ManifestContextFixture.device_kinds)
    Erx::Manifest.admit(source: platform.manifest_source(ROOT), codec: @codec,
                        context: Erx::Manifest::Context.new(**arguments),
                        planner: ManifestContextFixture.accepting_planner).bytes
  end

  # replace: { path => [from, to] }, a source edited once before it is built.
  def build_driver(name, replace: {})
    directory = File.join(@directory, name)
    FileUtils.mkdir_p(directory)
    objects = (COUNTED.map { |source| [source, RENAMES] } + PLAIN.map { |source| [source, []] }).map do |source, renames|
      object = File.join(directory, "#{File.basename(source, '.c')}.o")
      compile(source_for(source, replace, directory), renames, object, original: source)
      object
    end
    output = File.join(directory, 'driver')
    @runner.run([compiler, *objects, '-o', output], name: "#{name}-link", deadline: 60)
    output
  end

  def source_for(source, replace, directory)
    path = File.join(ROOT, source)
    from, to = replace[source]
    return path if from.nil?

    text = File.read(path)
    assert_equal 1, text.scan(from).size, "#{source}: the seed's text is not there once"
    seeded = File.join(directory, File.basename(source))
    File.write(seeded, text.sub(from, to))
    seeded
  end

  def compile(source, renames, object, original:)
    @runner.run([compiler, '-std=c17', '-Wall', '-Wextra', '-Werror', '-pedantic', '-O1', '-g', *renames,
                 *Erx::Generated.include_flags(root: ROOT), '-I', File.join(ROOT, 'include'),
                 '-I', File.join(ROOT, 'kernel/crypto'), '-I', ROOT, '-I', File.join(ROOT, File.dirname(original)),
                 '-c', source, '-o', object], name: "compile-#{File.basename(object)}", deadline: 120)
  end

  # What a start given another archive's index hash prints: its refusal, with the index
  # hashed as much as one open hashes it, no manifest byte hashed, no reader open and
  # the release not bound.
  def refused_misnamed
    (_run, index), = counts(build_driver('driver'))
    ['refused start archive is not the one the record names', "start index #{index} manifest 0 opens 0 bound 0"]
  end

  # The lines after the probe's of a start given an index hash the archive does not have.
  def misnamed(driver)
    record = @runner.run([driver, @archive, 'misnamed'], name: "#{File.basename(File.dirname(driver))}-run",
                                                          deadline: 60)
    File.readlines(record.fetch('log'), chomp: true).drop(1)
  end

  # The run's length and one open's index bytes, each step's counts and, in `named` mode, the
  # last file's run; a refused step fails the test.
  def counts(driver, mode: nil)
    record = @runner.run([driver, @archive, *mode], name: "#{File.basename(File.dirname(driver))}-#{mode}run",
                                                   deadline: 60)
    lines = File.readlines(record.fetch('log'), chomp: true)
    refute(lines.any? { |line| line.start_with?('refused') }, lines.join("\n"))
    _run, run, _index, index_bytes = lines.first.split
    last, rest = lines.drop(1).partition { |line| line.start_with?('last ') }
    steps = rest.to_h do |line|
      name, _index, index, _manifest, manifest, _opens, opens = line.split
      [name, { index: Integer(index), manifest: Integer(manifest), opens: Integer(opens) }]
    end
    [[Integer(run), Integer(index_bytes)], steps, *last.map { |line| Integer(line.split.last) }]
  end
end
