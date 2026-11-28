# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'digest'
require 'minitest/autorun'
require 'open3'
require 'pathname'
require 'rbconfig'
require 'tmpdir'
require_relative '../../tools/lib/erx/oracle_qemu'
require_relative '../../tools/lib/erx/medium_boot'
require_relative '../../tools/lib/erx/production_image'
require_relative '../../tools/lib/erx/net_device'
require_relative '../fixtures/manifest_context'

# The production image's host-side rules. Its boot is the QEMU gate's production_image suite.
class ProductionImageTest < Minitest::Test
  ROOT = File.expand_path('../..', __dir__)
  PLATFORM = Erx::Platform.development(ROOT)
  DEVELOPMENT = Erx::ProductionImage::Machine.development(PLATFORM)
  KIND = Erx::ProductionImage::MediumKind
  TEST_ROOT = Erx::TrustStore::TestRoot.new(path: 'build/fixture.pem', source: 'tools/lib/erx/quotes_fixture.rb')
  TEST_PROGRAM = Erx::ProductionImage::Added.new(entries: [{ 'path' => 'bin/probe' }].freeze, inputs: [].freeze, imports: {}.freeze)
  CLOCK = Erx::ImageApps::Package.new(path: '/p/clock.app', name: 'clock', memory: 1 << 22, sha256: "\xab".b * 32, license: 'MIT')

  TREE = <<~DTS
    /dts-v1/;

    / {
    \tmemory@40000000 {
    \t\treg = <0x00 0x40000000 0x00 0x10000000>;
    \t\tdevice_type = "memory";
    \t};

    \tpl011@9000000 {
    \t\tclock-names = "uartclk", "apb_pclk";
    \t\tclocks = <0x8000 0x8000>;
    \t\tcompatible = "arm,pl011", "arm,primecell";
    \t\treg = <0x00 0x9000000 0x00 0x1000>;
    \t\tinterrupts = <0x00 0x01 0x04>;
    \t};

    \tvirtio_mmio@a003e00 {
    \t\tcompatible = "virtio,mmio";
    \t\treg = <0x00 0xa003e00 0x00 0x200>;
    \t\tinterrupts = <0x00 0x2f 0x01>;
    \t};

    \tapb-pclk {
    \t\tphandle = <0x8000>;
    \t\tclock-frequency = <0x16e3600>;
    \t\tcompatible = "fixed-clock";
    \t};
    };
  DTS

  UART_WINDOW = { base: 0x9000000, size: 0x1000, line: 33 }.freeze
  BLOCK_WINDOW = { base: 0xa003e00, size: 0x200, line: 79 }.freeze

  # A record of one device on QEMU virt's RAM; a PL011 has virt's 24 MHz clock unless the
  # window says otherwise.
  def platform(path:, compatible: 'arm,pl011', **window)
    clock = compatible == 'arm,pl011' ? { 'clock' => 24_000_000 } : {}
    device = { 'selector' => 'dt', 'path' => path, 'compatible' => compatible, **clock, **window.transform_keys(&:to_s) }
    { 'ram_first' => 0x4000_0000, 'units' => [{ 'devices' => [device] }] }
  end

  # The root's sources and the tree files they include directly by a path
  # from the tree's top: the pack attributes each one, and refuses one inside
  # an imported tree its table does not register. A header reached only
  # through another header is not read here; the pack still refuses it.
  def test_every_import_the_root_links_is_registered
    sources = Erx::NativeRoot::SYSTEM.reject { |source| source.start_with?('build/') }
    included = sources.flat_map do |source|
      File.read(File.join(ROOT, source)).scan(/^\s*#\s*include\s+"([^"]+)"/).flatten
          .select { |path| File.file?(File.join(ROOT, path)) }
    end
    trees = [*sources, *included].filter_map do |path|
      Pathname(path).ascend.map(&:to_s).find { |directory| File.file?(File.join(ROOT, directory, 'ORIGIN.md')) }
    end
    assert_empty trees.uniq - Erx::ProductionImage::IMPORTS.keys
  end

  # The default runtimes read the machine's platform, so a machine of another type is refused
  # with a stated reason before they do.
  def test_an_image_is_built_for_a_machine
    fiasco = Object.new
    error = assert_raises(Erx::Error) do
      Erx::ProductionImage.new(root: ROOT, runner: nil, compiler: '', linker: '', machine: PLATFORM, fiasco: fiasco)
    end
    assert_match(/ProductionImage::Machine/, error.message)
  end

  # The runtimes are linked for the builder's board, so a medium or test image for a machine
  # of another board is refused before anything is built.
  def test_an_image_builder_stays_on_its_board
    other = Erx::Platform.new(name: 'other-board', record: PLATFORM.record.merge('name' => 'other-board'))
    machine = DEVELOPMENT.with(platform: other)
    image = Erx::ProductionImage.new(root: ROOT, runner: nil, compiler: '', linker: '', machine: DEVELOPMENT, fiasco: Object.new,
                                     runtime: nil, jit_runtime: nil)
    error = assert_raises(Erx::Error) { image.build_medium(directory: '/nonexistent', machine: machine, manifest_source: '') }
    assert_equal 'a qemu-virt image builder cannot build for other-board', error.message
    assert_raises(Erx::Error) do
      image.build_test_image(directory: '/nonexistent', added: nil, machine: machine, manifest_source: '')
    end
  end

  # A medium is of one kind, which its builder states: development, published or test. A
  # test medium adds test code, a root or a program at least, and no other kind adds any;
  # its constructors alone make one, so a positional new cannot slip test code past the
  # source checks (Checks::TEST_ROOTS_ENTRY, Checks::TEST_PROGRAMS_ENTRY).
  def test_a_medium_is_of_one_kind_its_builder_states
    test = KIND.test(test_roots: [TEST_ROOT])
    assert_equal %i[development published test], [KIND.development, KIND.published, test].map(&:name)
    assert_equal [false, true, false], [KIND.development, KIND.published, test].map(&:published?)
    assert_equal [false, false, true], [KIND.development, KIND.published, test].map(&:test_code?)
    assert_equal [TEST_PROGRAM, []], KIND.test(test_programs: TEST_PROGRAM).then { [it.test_programs, it.test_roots] }
    {
      -> { KIND.test } => 'a test medium adds test code',
      -> { KIND.test(test_programs: []) } => 'test programs are an Added of entries',
      -> { KIND.development.with(test_roots: [TEST_ROOT]) } => 'only a test medium adds test code',
      -> { KIND.published.with(test_programs: TEST_PROGRAM) } => 'only a test medium adds test code',
      -> { KIND.development.with(name: :builder) } => 'a medium is development, published or test, not :builder'
    }.each do |make, message|
      assert_equal message, assert_raises(Erx::Error) { make.call }.message
    end
    assert_raises(NoMethodError) { KIND.new(:test, [TEST_ROOT], TEST_PROGRAM) }
    assert_raises(NoMethodError) { KIND[:test, [TEST_ROOT], TEST_PROGRAM] }
  end

  # What each kind carries, as build_medium hands it to the one build (MediumProbe): a
  # development medium its builder's apps alone; a test medium those and its test code,
  # marked as test code; a published medium its own apps (published_apps) and the Doom
  # example, each on Machine.development, as pack_platform packs it. A card carries its own
  # apps whatever its kind, and Doom only when published.
  def test_each_medium_kind_carries_what_its_rule_gives
    pi = Erx::Platform.load(root: ROOT, name: 'raspi4b')
    builders = Erx::ImageApps.plan([CLOCK], enable: [])
    none = Erx::ImageApps.none
    test = KIND.test(test_roots: [TEST_ROOT], test_programs: TEST_PROGRAM)
    plain = { doom: false, test_code: false, test_roots: [], added: [] }
    {
      [PLATFORM, KIND.development, builders] => { apps: builders, **plain },
      [PLATFORM, test, builders] => { apps: builders, doom: false, test_code: true, test_roots: [TEST_ROOT], added: ['bin/probe'] },
      [PLATFORM, KIND.published, none] => { apps: :own, **plain, doom: true },
      [pi, KIND.development, none] => { apps: :own, **plain },
      [pi, KIND.published, none] => { apps: :own, **plain, doom: true }
    }.each do |(platform, kind, apps), carried|
      machine = Erx::ProductionImage::Machine.development(platform)
      image = MediumProbe.new(root: ROOT, runner: nil, compiler: '', linker: '', machine: machine, fiasco: Object.new,
                              runtime: nil, jit_runtime: nil)
      assert_equal carried, image.carried(kind: kind, apps: apps), "#{platform.name}'s #{kind.name} medium"
    end
  end

  # An image builder that stops at the one build and returns what build_medium handed it,
  # its own apps (published_apps) named :own.
  class MediumProbe < Erx::ProductionImage
    OWN = Erx::ImageApps.plan([], enable: [], local: false)

    def published_apps = OWN

    def carried(kind:, apps:)
      catch(:assembled) { build_medium(directory: '/nonexistent', kind: kind, manifest_source: '', apps: apps) }
    end

    private

    def domain_boots(_manifest_source, given: []) = given

    def assemble(apps:, doom:, test_code:, test_roots:, added:, **)
      throw :assembled, { apps: apps.equal?(OWN) ? :own : apps, doom: doom, test_code: test_code, test_roots: test_roots,
                          added: added.entries.map { it.fetch('path') } }
    end
  end

  # What a medium's kind does not carry is refused before anything is built, by
  # build_medium and by `tools/erx pack` (pack_platform, which packs every medium on the
  # record's own machine, so its refusal is the apps one): a published medium on another
  # machine than Machine.development, or with an app, signer or --local of its builder's; a
  # card, which is the website's whatever its kind, with either, or with test code. The
  # card's manifest keeps the board's apps row, as QEMU's medium's does.
  def test_a_medium_refuses_what_its_kind_does_not_carry
    pi = Erx::Platform.load(root: ROOT, name: 'raspi4b')
    assert_match(/^apps\n  memory [0-9]+\n  max 1\n  services display net\n/, pi.manifest_source(ROOT))
    local = Erx::ImageApps.plan([], enable: [], local: true)
    builders = Erx::ImageApps.plan([CLOCK], enable: [])
    card = 'the raspi4b card is the one the website offers: it carries the kiosk alone and takes no app, signer or --local'
    {
      [KIND.published, Erx::ProductionImage::Machine.site(PLATFORM), Erx::ImageApps.none] =>
        "the published qemu-virt medium is packed for its board's machine (ProductionImage::Machine.development)",
      [KIND.published, DEVELOPMENT, local] =>
        'the published qemu-virt medium is the one the website offers: it carries the kiosk alone and takes no app, signer or --local',
      [KIND.development, Erx::ProductionImage::Machine.development(pi), local] => card,
      [KIND.development, Erx::ProductionImage::Machine.development(pi), builders] => card,
      [KIND.published, Erx::ProductionImage::Machine.development(pi), builders] => card,
      [KIND.test(test_programs: TEST_PROGRAM), Erx::ProductionImage::Machine.development(pi), Erx::ImageApps.none] =>
        'the raspi4b card is the one the website offers: it carries no test code'
    }.each do |(kind, machine, apps), message|
      error = assert_raises(Erx::Error) do
        medium_builder(machine.platform).build_medium(directory: '/nonexistent', kind: kind, machine: machine, manifest_source: '',
                                                      apps: apps)
      end
      assert_equal message, error.message
    end
    [[PLATFORM, local], [pi, builders]].each do |platform, apps|
      error = assert_raises(Erx::Error) do
        Erx::ProductionImage.pack_platform(root: ROOT, runner: nil, compiler: '', linker: '', platform: platform,
                                           medium: KIND.published, apps: apps)
      end
      assert_match(/is the one the website offers: it carries the kiosk alone/, error.message)
    end
    Erx::ProductionImage.check_medium(KIND.development, machine: DEVELOPMENT, apps: builders)
    Erx::ProductionImage.check_medium(KIND.published, machine: DEVELOPMENT, apps: Erx::ImageApps.none)
  end

  # An image builder for platform's development machine that refuses before it builds.
  def medium_builder(platform)
    Erx::ProductionImage.new(root: ROOT, runner: nil, compiler: '', linker: '',
                             machine: Erx::ProductionImage::Machine.development(platform), fiasco: Object.new,
                             runtime: nil, jit_runtime: nil)
  end

  # A published medium trusts no package key, whatever a build hands its manifest check:
  # a manifest admitted with a signer row or the builder's development key is refused (the
  # seeded faults), one admitted with neither passes.
  def test_a_published_medium_whose_manifest_trusts_a_key_is_refused
    pi = Erx::Platform.load(root: ROOT, name: 'raspi4b')
    Erx::ProductionImage.check_published_trust(pi, { 'signers' => [], 'development_key' => false, 'packages' => ['dashboard'] })
    { [['deployer'], false] => 'signer deployer', [[], true] => 'the development package key',
      [%w[a b], true] => 'signer a and signer b and the development package key' }.each do |(signers, development), named|
      error = assert_raises(Erx::Error) do
        Erx::ProductionImage.check_published_trust(pi, { 'signers' => signers, 'development_key' => development })
      end
      assert_equal "the published raspi4b medium trusts no package key, but its manifest trusts #{named}", error.message
    end
  end

  # A published medium's build whose assembled image's manifest trusts a key: build_medium
  # itself refuses it before it writes the medium, for the card, which carries its own apps
  # whatever its kind, and for QEMU's published medium. The image builder stands in for
  # the steps around the check (PublishedTrustProbe), so the test fails if build_medium
  # stops calling check_published_trust or packing its own apps.
  def test_a_published_medium_build_refuses_a_manifest_that_trusts_a_key
    { 'raspi4b' => KIND.development, 'qemu-virt' => KIND.published }.each do |name, kind|
      platform = Erx::Platform.load(root: ROOT, name: name)
      image = PublishedTrustProbe.new(root: ROOT, runner: nil, compiler: '', linker: '',
                                 machine: Erx::ProductionImage::Machine.development(platform), fiasco: Object.new,
                                 runtime: nil, jit_runtime: nil)
      error = assert_raises(Erx::Error) { image.build_medium(directory: '/nonexistent', kind: kind) }
      assert_equal "the published #{name} medium trusts no package key, but its manifest trusts signer deployer", error.message
      assert_equal [:published_apps, :assemble_published], image.calls, name
    end
  end

  # A published medium's image builder whose own packages are none, which notes that it
  # was asked for them, and whose assembled image's manifest trusts a signer row, and
  # which writes no medium.
  class PublishedTrustProbe < Erx::ProductionImage
    Assembled = Data.define(:report)

    def calls = (@calls ||= [])

    PUBLISHED = Erx::ImageApps.plan([], enable: [], local: false)

    def published_apps
      calls << :published_apps
      PUBLISHED
    end

    private

    def domain_boots(_manifest_source, given: []) = given

    def assemble(apps:, **)
      calls << :assemble_published if apps.equal?(PUBLISHED)
      Assembled.new(report: { 'manifest' => { 'signers' => ['deployer'], 'development_key' => false } })
    end
  end

  # The card's own packages: the kiosk, examples/dashboard, packed as the kiosk suite packs
  # it, and enabled, with no signer row and no --local, so the card trusts the package by
  # its row's hash and trusts no key. Two builders, each with a development package key of
  # their own (two homes), pack the same bytes, sealed by the published package key, so
  # two builders' cards of one commit are the same.
  def test_a_card_carries_the_kiosk_enabled_alike_from_any_builder_and_trusts_no_key
    pi = Erx::Platform.load(root: ROOT, name: 'raspi4b')
    runner = Erx::Runner.new(owner_root: ROOT, log_dir: File.join(ROOT, 'build/logs'))
    image = Erx::ProductionImage.new(root: ROOT, runner: runner, compiler: ENV.fetch('ERX_CLANG'), linker: ENV.fetch('ERX_LLD'),
                                     machine: Erx::ProductionImage::Machine.development(pi), fiasco: Object.new,
                                     runtime: nil, jit_runtime: nil)
    builds = 2.times.map do
      apps = Dir.mktmpdir('erx-card-apps-home-') { |home| with_home(home) { image.published_apps } }
      [apps, File.binread(apps.packages.first.path)]
    end
    apps, bytes = builds.first
    assert_equal ['dashboard'], apps.packages.map(&:name)
    assert_equal 'BSD-2-Clause', apps.packages.first.license
    refute apps.local
    rows = apps.rows
    assert_match(/^package dashboard\n(?:  .*\n)*  enable YES\n/, rows)
    refute_match(/^signer /, rows)
    assert_equal Digest::SHA256.hexdigest(bytes), Digest::SHA256.hexdigest(builds.last.last),
                 "two builders' cards carry different kiosk packages"
    assert_equal rows, builds.last.first.rows
  end

  # Runs the block with HOME set to home, the development package key's (Erx::PackageKey).
  def with_home(home)
    saved = ENV.fetch('HOME')
    ENV['HOME'] = home
    yield
  ensure
    ENV['HOME'] = saved
  end

  # An image's packages lie in its medium's system partition, so an image built without a
  # medium refuses them before anything is built, rather than dropping them; --local alone
  # passes the check (here to the missing directory).
  def test_an_image_without_a_medium_takes_no_packages
    image = Erx::ProductionImage.new(root: ROOT, runner: nil, compiler: '', linker: '',
                                     machine: Erx::ProductionImage::Machine.development(PLATFORM), fiasco: Object.new,
                                     runtime: nil, jit_runtime: nil)
    clock = Erx::ImageApps::Package.new(path: '/p/clock.app', name: 'clock', memory: 1 << 22, sha256: "\xab".b * 32,
                                        license: 'MIT')
    error = assert_raises(Erx::Error) do
      image.build(directory: '/nonexistent', manifest_source: '', apps: Erx::ImageApps.plan([clock], enable: []))
    end
    assert_equal "an image takes packages only into its medium's system partition: pack them with --medium", error.message
    error = assert_raises(Erx::Error) do
      image.build(directory: '/nonexistent', manifest_source: '', apps: Erx::ImageApps.plan([], enable: [], local: true))
    end
    refute_match(/packages/, error.message)
  end

  # libbeam.a holds littlefs's objects (lfs.o and lfs_util.o, in the emulator's OS_OBJS), so
  # its attribution names littlefs's license beside OTP's and, attributed whole, takes
  # littlefs's status, stopgap, in both flavours; compiler-rt's builtins carry LLVM's
  # license, L4Re's user libraries carry the MIT text and Fiasco's status, release, and
  # nothing linked is GPL; every notice named is a tree file.
  def test_emulator_archive_carries_the_littlefs_notice
    fiasco = Struct.new(:boot_core_archive) do
      def user_library(name) = "/fiasco/#{name}"
      def user_library_notices(name) = Erx::Fiasco.new(root: ROOT).user_library_notices(name)
    end.new('/fiasco/boot_cores.a')
    erts = Erx::NativeRuntime::Built.new(otp_archives: ['/otp/erl_main.o', '/otp/libbeam.a'], libc: '/musl/libc.a', headers: '/sysroot/include-0',
                                         builtins: '/crt/libclang_rt.builtins.a', otp: '/otp', openssl: '/openssl',
                                         system_table: '/otp/driver_tab.o',
                                         crypto: Erx::NativeRuntime::Crypto.new(table: '/otp/driver_tab_crypto.o',
                                                                                nifs: ['/otp/asn1rt_nif.a', '/otp/crypto.a'],
                                                                                libcrypto: '/openssl/lib/libcrypto.a'))
    image = Erx::ProductionImage.new(root: ROOT, runner: nil, compiler: '', linker: '', machine: DEVELOPMENT, fiasco: fiasco,
                                     runtime: nil)
    archives = image.send(:archives, erts).to_h { |archive| [File.basename(archive.path), archive] }
    crypto = image.send(:crypto_archives, erts, erts).to_h { |archive| [File.basename(archive.path), archive] }
    assert_equal ['Apache-2.0', ['openssl/LICENSE.txt']], crypto.fetch('libcrypto.a').then { |a| [a.license, a.notices] }
    assert_equal ['Apache-2.0', ['otp/LICENSE.txt']], crypto.fetch('crypto.a').then { |a| [a.license, a.notices] }
    assert_equal 'Apache-2.0 AND BSD-3-Clause', archives.fetch('libbeam.a').license
    assert_equal %w[otp/LICENSE.txt littlefs/LICENSE.md], archives.fetch('libbeam.a').notices
    assert_equal %w[stopgap permanent], [archives.fetch('libbeam.a').status, archives.fetch('erl_main.o').status]
    assert_equal 'stopgap', image.send(:otp_archives, ['/otp/libbeam.a'], flavour: 'jit').first.status
    assert_equal %w[otp/LICENSE.txt], archives.fetch('erl_main.o').notices
    assert_equal %w[otp/LICENSE.txt], archives.fetch('driver_tab.o').notices
    assert_equal %w[otp/LICENSE.txt], crypto.fetch('driver_tab_crypto.o').notices
    builtins = archives.fetch('libclang_rt.builtins.a')
    assert_equal ['Apache-2.0 WITH LLVM-exception', 'permanent'], [builtins.license, builtins.status]
    assert_equal 'compiler-rt/LICENSE.TXT', builtins.notices.first[%r{compiler-rt/LICENSE\.TXT\z}]
    Erx::Fiasco::USER_LIBRARIES.each_key { |name| assert_includes archives.fetch(name).notices, 'otp/LICENSES/MIT.txt', name }
    Erx::Fiasco::USER_LIBRARIES.each_key { |name| assert_equal 'release', archives.fetch(name).status, name }
    refute archives.values.any? { |archive| archive.license.include?('GPL') }, 'no archive the image links is GPL'
    makefile = File.read(File.join(ROOT, 'otp/erts/emulator/Makefile.in'))
    assert_match %r{^LFS_DIR = \$\(ERX_TREE\)/littlefs$}, makefile
    archives.values.flat_map(&:notices).each { |notice| assert File.file?(File.join(ROOT, notice)), notice }
  end

  # The dedication in each ChaCha20 file's header is the only license statement it holds, and
  # attribution keeps that header as the file's notice. erXos's changes add BSD-2-Clause, whose
  # text is erXos's own LICENSE. No source file stands in as a notice document.
  def test_chacha20_files_carry_their_own_dedication
    directory = 'kernel/crypto/chacha20'
    changes = Erx::Origin.new(root: File.join(ROOT, directory)).inventory.fetch('changes')
    profile = Erx::ImportNotices.parse(File.binread(File.join(ROOT, Erx::ImportNotices::PROFILE)))
    license = { 'path' => 'LICENSE', 'sha256' => Digest::SHA256.file(File.join(ROOT, 'LICENSE')).hexdigest }
    %w[chacha.c chacha.h].each do |name|
      source = File.join(directory, name)
      bytes = File.binread(File.join(ROOT, source))
      digest = Digest::SHA256.hexdigest(bytes)
      change = changes.fetch(name)
      assert_equal bytes[/SPDX-License-Identifier: (.*)$/, 1], change.fetch('license')
      assert_equal digest, change.fetch('sha256')
      assert_match(/D\. J\. Bernstein\nPublic domain\./, bytes[/\A.*?^#/m])
      grants = Erx::LicenseExpression.select(change.fetch('license'), allow_restricted: false).fetch('grants')
      assert_equal [license], Erx::ImportNotices.select(profile, source: source, grants: grants)
    end
  end

  def test_a_device_the_tree_holds_has_no_problem
    assert_empty Erx::ProductionImage.device_path_problems(platform(path: '/pl011@9000000', **UART_WINDOW), TREE)
    assert_empty Erx::ProductionImage.device_path_problems(platform(path: '/virtio_mmio@a003e00', compatible: 'virtio,mmio', **BLOCK_WINDOW), TREE)
  end

  def test_a_path_the_tree_lacks_is_named
    problems = Erx::ProductionImage.device_path_problems(platform(path: '/pl011@9040000', **UART_WINDOW), TREE)
    assert_equal ['/pl011@9040000: not in the device tree'], problems
  end

  def test_a_node_of_another_kind_is_named
    problems = Erx::ProductionImage.device_path_problems(platform(path: '/virtio_mmio@a003e00', **BLOCK_WINDOW), TREE)
    assert_match(/compatible .* does not name arm,pl011/, problems.fetch(0))
  end

  # The line counts the interrupt's type: 33 is shared line 1, 17 would be private line 1.
  def test_a_window_the_tree_does_not_give_is_named
    [UART_WINDOW.merge(base: 0x9000400), UART_WINDOW.merge(size: 0x200), UART_WINDOW.merge(line: 1),
     UART_WINDOW.merge(line: 17)].each do |window|
      problems = Erx::ProductionImage.device_path_problems(platform(path: '/pl011@9000000', **window), TREE)
      assert_match(/base, size or line .* differ/, problems.fetch(0), window.inspect)
    end
  end

  def test_a_node_without_a_readable_window_is_named
    tree = TREE.sub("\t\tinterrupts = <0x00 0x01 0x04>;\n", "\t\tinterrupts = <0x02 0x01 0x04>;\n")
    problems = Erx::ProductionImage.device_path_problems(platform(path: '/pl011@9000000', **UART_WINDOW), tree)
    assert_match(/unreadable reg or interrupts/, problems.fetch(0))
  end

  # erx_pl011 divides the baud rate from the record's clock, so a clock other than the
  # fixed-clock the node's first clocks entry names, or none, is named.
  def test_a_pl011_clock_the_tree_does_not_give_is_named
    [{ clock: 48_000_000 }, { clock: nil }].each do |clock|
      problems = Erx::ProductionImage.device_path_problems(platform(path: '/pl011@9000000', **UART_WINDOW, **clock), TREE)
      assert_equal ["/pl011@9000000: clock #{clock.fetch(:clock).inspect} differs from the tree's 24000000"], problems
    end
  end

  def test_a_pl011_whose_clock_is_no_fixed_clock_is_named
    [TREE.sub("\t\tclocks = <0x8000 0x8000>;\n", ''), TREE.sub('"fixed-clock"', '"other-clock"'),
     TREE.sub("\t\tphandle = <0x8000>;\n", "\t\tphandle = <0x8001>;\n")].each do |tree|
      refute_equal TREE, tree
      problems = Erx::ProductionImage.device_path_problems(platform(path: '/pl011@9000000', **UART_WINDOW), tree)
      assert_equal ["/pl011@9000000: clock 24000000 differs from the tree's unreadable fixed-clock"], problems
    end
  end

  def test_a_row_without_its_window_is_named
    problems = Erx::ProductionImage.device_path_problems(platform(path: '/pl011@9000000'), TREE)
    assert_match(/base, size or line .* differ/, problems.fetch(0))
  end

  # A row's base is its node's first reg address, not its path's unit address: QEMU names
  # the PCIe host bridge pcie@10000000, its 32-bit memory window, while its reg, the
  # ECAM, is at 0x4010000000. So the checked-in record is held to QEMU's own tree, dumped
  # as the production suite dumps it, without booting anything.
  def test_the_record_agrees_with_qemus_own_tree
    Dir.mktmpdir('erx-virt-tree-') do |directory|
      tree = File.join(directory, 'virt.dtb')
      argv = DEVELOPMENT.device_tree_argv('qemu-system-aarch64', tree: tree)
      log, status = Open3.capture2e('gtimeout', '-k', '10', '30', *argv, stdin_data: '')
      assert status.success?, log
      dts, status = Open3.capture2e('dtc', '-q', '-I', 'dtb', '-O', 'dts', tree)
      assert status.success?, dts
      assert_empty Erx::ProductionImage.device_path_problems(PLATFORM.record, dts)
    end
  end

  # A node with no interrupts property raises no interrupt, so its row's line is 0.
  def test_a_node_without_interrupts_has_line_zero
    tree = TREE.sub("\t\tinterrupts = <0x00 0x01 0x04>;\n", '')
    refute_equal TREE, tree
    assert_empty Erx::ProductionImage.device_path_problems(platform(path: '/pl011@9000000', **UART_WINDOW.merge(line: 0)), tree)
    problems = Erx::ProductionImage.device_path_problems(platform(path: '/pl011@9000000', **UART_WINDOW), tree)
    assert_match(/base, size or line .* differ/, problems.fetch(0))
  end

  # An interrupt the reader does not decode is not line 0: the row is refused.
  def test_an_undecoded_interrupt_is_not_line_zero
    ["\t\tinterrupts;\n", "\t\tinterrupts-extended = <0x8001 0x00 0x01 0x04>;\n"].each do |property|
      tree = TREE.sub("\t\tinterrupts = <0x00 0x01 0x04>;\n", property)
      refute_equal TREE, tree
      problems = Erx::ProductionImage.device_path_problems(platform(path: '/pl011@9000000', **UART_WINDOW.merge(line: 0)), tree)
      assert_match(/unreadable reg or interrupts/, problems.fetch(0), property)
    end
  end

  # The production path must not reach the structural recipe under test/fixtures, directly
  # or through a library it loads.
  def test_the_production_path_loads_no_test_fixture
    script = "require #{File.join(ROOT, 'tools/lib/erx/production_image').inspect}; puts $LOADED_FEATURES"
    output, status = Open3.capture2e(RbConfig.ruby, '-e', script)
    assert status.success?, output
    assert_includes output, 'production_image.rb'
    assert_empty output.lines.grep(%r{/test/fixtures/})
  end

  # The pet proof's -eval writes through erlang:display, so its lines are debug log records
  # of the root's space (Run::EVAL_RECORD), which the transcript reads apart from a command
  # shell prompt before them; kernel_sup's children, the domain's code server among them, are
  # named in full. A list without the code server fails, and past_the_deadline is not seen.
  def test_the_pet_proofs_transcripts_read_the_evals_lines_as_records_of_the_root
    list = '[erx_code_agent,kernel_safe_sup,kernel_refc,kernel_config,logger_sup,user,erl_signal_server,global_group,' \
           'net_sup,global_name_server,rex,inet_db,erx_syslog_sup,erx_watchdog,on_load,file_server_2,standard_error,code_server]'
    survival = Erx::ProductionImage::Run.survival_checkpoints(seconds: 60, machine: DEVELOPMENT)
               .select { |point| %w[kernel-children past-the-deadlines].include?(point.fetch(:name)) }
    stopped = Erx::ProductionImage::Run.pet_stopped_checkpoints(window: 60, machine: DEVELOPMENT)
              .select { |point| point.fetch(:name) == 'pet-stopped' }
    Dir.mktmpdir('erx-pet-proof-') do |directory|
      serial = File.join(directory, 'serial.log')
      seen = lambda do |points, bytes|
        File.binwrite(serial, bytes)
        Erx::Transcript.new(checkpoints: points).consume(serial, elapsed: 0.1)
      end
      past = "#19 65.597163 debug space 0: past_the_deadlines\r\n"
      assert seen.call(survival, "% #15 0.562101 debug space 0: #{list}\r\n#{past}")
      assert seen.call(survival, "#15 0.596436 debug space 0: #{list}\r\n% #{past}")
      assert_raises(Erx::Error) { seen.call(survival, "#15 0.596436 debug space 0: #{list.sub('erx_code_agent,', '')}\r\n#{past}") }
      refute seen.call(survival, "#15 0.596436 debug space 0: #{list}\r\n#{past.sub('deadlines', 'deadline')}")
      assert seen.call(stopped, "% #7 0.912345 debug space 0: pet_stopped\r\n")
      refute seen.call(stopped, "pet_stopped\r\n")
    end
  end

  def test_the_refusal_transcript_ends_at_the_roots_diagnostic
    point = Erx::ProductionImage::Run.refusal_checkpoints(machine: refusal_machine).last
    assert_match point.fetch(:pattern), 'erx: root task refused the boot: manifest: root_memory is more than this machine gives the root'
  end

  # The seeded boot: the console's node is renamed, stdout-path names it through an alias
  # with options, and the refusal it expects names both paths.
  def test_the_seeded_tree_renames_the_console_and_names_it_through_an_alias
    dts = "/dts-v1/;\n\n/ {\n\tmodel = \"virt\";\n\n\tpl011@9000000 {\n\t\treg = <0x00 0x9000000 0x00 0x1000>;\n\t};\n\n" \
          "\taliases {\n\t\tserial0 = \"/pl011@9000000\";\n\t};\n\n\tchosen {\n\t\tstdout-path = \"/pl011@9000000\";\n\t};\n};\n"
    seeded = Erx::ProductionImage.seed_stdout_path(dts, node: '/pl011@9000000', renamed: '/uart@9000000', alias_name: 'serial0')
    refute_includes seeded, 'pl011@9000000'
    assert_includes seeded, "\tuart@9000000 {\n"
    assert_includes seeded, "\t\tstdout-path = \"serial0:115200n8\";\n"
    assert seeded.end_with?("/ {\n\taliases {\n\t\tserial0 = \"/uart@9000000\";\n\t};\n};\n")
    assert_raises(Erx::Error) { Erx::ProductionImage.seed_stdout_path("/ {\n};\n", node: '/a', renamed: '/b', alias_name: 'c') }
    point = Erx::ProductionImage::Run.stdout_path_refusal_checkpoints(machine: DEVELOPMENT).last
    line = "erx: root task refused the boot: manifest: the console /pl011@9000000 is not the node /chosen/stdout-path names, /uart@9000000\r\n"
    assert_match point.fetch(:pattern), line
    refute_match point.fetch(:pattern), line.sub('/uart@9000000', '(none)')
  end

  # The non-coherent boot's tree (docs/design-device-tree.md, "The live tree on QEMU"):
  # the named node and the root lose their marks, another node and a child keep theirs,
  # and a node without the mark refuses the seed rather than boot a stock tree as the
  # seeded one.
  def test_the_noncoherent_seed_and_the_checks_it_is_booted_with
    dts = "/ {\n\tdma-coherent;\n\tvirtio_mmio@a002c00 {\n\t\tdma-coherent;\n\t\treg = <0x00 0xa002c00 0x00 0x200>;\n\t};\n\n" \
          "\tvirtio_mmio@a002e00 {\n\t\tchild {\n\t\t\tdma-coherent;\n\t\t};\n\t\tdma-coherent;\n" \
          "\t\treg = <0x00 0xa002e00 0x00 0x200>;\n\t};\n};\n"
    seeded = Erx::ProductionImage.seed_noncoherent(dts, node: '/virtio_mmio@a002e00')
    assert_equal dts.sub("\t\t};\n\t\tdma-coherent;\n", "\t\t};\n").sub("/ {\n\tdma-coherent;\n", "/ {\n"), seeded
    assert_raises(Erx::Error) { Erx::ProductionImage.seed_noncoherent(seeded, node: '/virtio_mmio@a002e00') }
    assert_raises(Erx::Error) { Erx::ProductionImage.seed_noncoherent(dts, node: '/virtio_mmio@a003e00') }
    node = Erx::NetDevice.nic_node(PLATFORM)
    assert_equal '/virtio_mmio@a002e00', node
    line = "erx: device tree: #{node}: coherent 0 range 0x0 0x0 0xffffffffffffffff mac absent\r\n"
    assert_match Erx::NetDevice.tree_checkpoint(node, coherent: false).fetch(:pattern), line
    refute_match Erx::NetDevice.tree_checkpoint(node, coherent: true).fetch(:pattern), line
  end

  FakeBuilt = Struct.new(:build_id, :index_hash, :flags, :test_code, :report, keyword_init: true)

  # An image's identity and the manifest report's count of the rows the root writes at boot.
  def fake_built(boot_pin_rows: 0, flags: 1, test_code: false)
    FakeBuilt.new(build_id: 'aa', index_hash: 'bb', flags: flags, test_code: test_code,
                  report: { 'manifest' => { 'boot_pin_rows' => boot_pin_rows } })
  end

  def checkpoints(built, **options)
    Erx::ProductionImage::Run.checkpoints(built, root: ROOT, watchdog: '1,30,600', cpus: 4,
                                          **{ manifest_source: PLATFORM.manifest_source(ROOT),
                                              memory_mib: DEVELOPMENT.memory_mib }.merge(options))
  end

  def checkpoint_verifier(name, built: fake_built, **options)
    checkpoints(built, **options).find { |point| point.fetch(:name) == name }.fetch(:verify)
  end

  # The boot checks that the root set the rows the packer counted, the manifest report's
  # boot_pin_rows, which the root takes as the packer does (boot_manifest_test.rb): a
  # mismatch, a refusal or another count fails it. A manifest with none, as QEMU virt's and
  # a Pi 4 manifest without UART0 are, names no such line, the Pi 4's whatever its record says.
  def test_a_pi4_boot_checks_the_root_set_its_on_board_pins
    pi = Erx::Platform.load(root: ROOT, name: 'raspi4b').manifest_source(ROOT)
    verify = checkpoint_verifier('root-pins', built: fake_built(boot_pin_rows: 4), manifest_source: pi)
    verify.call("erx: root task: on-board pins set: 4 rows\r\n")
    ['set: 5 rows', 'mismatch: written, but the function-select words read back otherwise',
     "not set: the rows or the controller's page are refused; nothing is written"].each do |outcome|
      assert_raises(Erx::Error) { verify.call("erx: root task: on-board pins #{outcome}\r\n") }
    end
    [PLATFORM.manifest_source(ROOT), pi].each do |source|
      assert_nil checkpoints(fake_built, manifest_source: source).find { |point| point.fetch(:name) == 'root-pins' }
    end
  end

  # A production boot is of an image that carries no test code, and the kernel must report
  # the archive's own identity and flags, so a test image's mark would show.
  def test_a_production_boot_is_of_an_image_without_test_code
    verify = checkpoint_verifier('image-identity')
    verify.call("erx: boot image build aa index bb flags 0x1 archive 0x40200000+0x1000 bootargs 0\r\n")
    assert_raises(Erx::Error) { verify.call("erx: boot image build aa index bb flags 0x5 archive 0x40200000+0x1000 bootargs 0\r\n") }
    assert_raises(Erx::Error) { verify.call("erx: boot image build ab index bb flags 0x1 archive 0x40200000+0x1000 bootargs 0\r\n") }
    test_image = fake_built(flags: 5, test_code: true)
    error = assert_raises(Erx::Error) { checkpoint_verifier('image-identity', built: test_image) }
    assert_match(/refuses a test image/, error.message)
  end

  # The boot ends at the command shell's banner. The person at the console types erl
  # before the driver starts and the sum at the Erlang shell's banner; at rest, erl is
  # typed at the command shell's banner and the busy loop at the Erlang shell's.
  def test_the_console_boots_reach_the_erlang_shell_through_the_command_shell
    run = Erx::ProductionImage::Run
    rc = "rc: the command shell; erl starts the Erlang shell\r\n"
    eshell = "Eshell V16.0 (type help(). for help)\r\n"
    shells = ->(points) { points.drop_while { |point| point.fetch(:name) != 'release-shell' }.first(2) }
    assert_match run::RELEASE_SHELL.fetch(:pattern), rc
    refute_match run::RELEASE_SHELL.fetch(:pattern), "rc: the command shell; exit ends it\r\n"

    console = run.console_checkpoints(machine: DEVELOPMENT)
    assert_equal "erl\r", console.find { |point| point.fetch(:name) == 'development-warning' }.fetch(:type)
    release, shell = shells.call(console)
    assert_equal [%w[release-shell shell], nil, "1+1.\r"], [[release, shell].map { |point| point.fetch(:name) }, release[:type], shell[:type]]
    assert_match release.fetch(:pattern), rc
    assert_match shell.fetch(:pattern), eshell
    menu, left = %w[ctrl-g-menu menu-left].map { |name| console.find { |point| point.fetch(:name) == name } }
    assert_equal [run::ESC, "1+2\x7f3.\r"], [menu, left].map { |point| point.fetch(:type) }
    assert_match menu.fetch(:pattern), "erx_console: Ctrl-G menu\r\n"
    assert_match left.fetch(:pattern), "Esc returns. \e\\\e[0m\r\n"
    # A log line is written whole between whatever else is written, so one can land after
    # the menu's last line, which has no newline, and before the close (docs/design-live.md,
    # "Log lines and program output"); the close then starts a line of its own.
    assert_match left.fetch(:pattern), "\e\\\e[0m\r\n"
    refute_match left.fetch(:pattern), "Esc returns. #6 0.689895 debug space 1: erx_virtio_net: the network device is not driven\r\n"

    release, erlang = shells.call(run.idle_checkpoints(cpus: 1, root: ROOT, machine: DEVELOPMENT))
    assert_equal ["erl\r", run::BUSY_EXPRESSION], [release, erlang].map { |point| point.fetch(:type) }
    # The group's report is a debug log record of the root's space, which the console writes
    # whole between its other writes, so it can land inside the banner.
    report = "#7 1.000000 debug space 0: erx: root task: group: parked 2 of 2\r\n"
    assert_match release.fetch(:pattern), "#{report}#{rc}"
    assert_match release.fetch(:pattern), "rc: the command #{report}shell; erl starts the Erlang shell\r\n"
    assert_match erlang.fetch(:pattern), "1> #{eshell}"
  end

  # erx:i()'s processes listing is an ordinary listing, which has no continuation: it is its
  # first page, marked [partial] when the page's 1,000 entries or inspect_reply_max cut it
  # (docs/design-live.md, "The inspect service" and "Bounds"). A production boot's processes pass
  # inspect_reply_max, so the header may end in [partial]; an empty listing and a listing
  # that failed whole still fail.
  def test_the_processes_listing_is_its_first_page_whole_or_cut
    point = Erx::ProductionImage::Run.console_checkpoints(machine: DEVELOPMENT).find { |row| row.fetch(:name) == 'inspect-processes' }
    assert_match point.fetch(:pattern), "/processes  130 entries\r\n"
    assert_match point.fetch(:pattern), "/processes  423 entries [partial]\r\n"
    refute_match point.fetch(:pattern), "/processes  0 entries\r\n"
    refute_match point.fetch(:pattern), "/processes  [error]\r\n"
    refute_match point.fetch(:pattern), "/processes  [unsupported]\r\n"
  end

  # A log line can land in the middle of the long output (docs/design-live.md, "Log lines
  # and program output"), such as a kernel record after the output's first 4096 bytes. The
  # output still counts when each log line among it is whole; a lost byte still fails.
  def test_the_long_output_counts_with_log_lines_among_it
    long = Erx::ProductionImage::Run::CONSOLE_LONG_BYTES
    point = Erx::ProductionImage::Run.console_checkpoints(machine: DEVELOPMENT).find { |row| row.fetch(:name) == 'long-output' }
    kernel = "#22 15.032306 debug space 7: erx: erts: 1 schedulers and 1 dirty CPU schedulers hold executor slots\r\n"
    domain = "12.175759 warning domain 4 principal 2 system: erx_starter: rc.conf cannot be read (failure 2): eio\r\n"
    Dir.mktmpdir('erx-long-output-') do |directory|
      serial = File.join(directory, 'serial.log')
      seen = lambda do |bytes|
        File.binwrite(serial, bytes)
        Erx::Transcript.new(checkpoints: [point]).consume(serial, elapsed: 0.1)
      end
      assert seen.call("#{'x' * 4096}#{kernel}#{'x' * (long - 4096)}\r\n")
      assert seen.call("#{'x' * 100}#{domain}#{'x' * 100}#{kernel}#{'x' * (long - 200)}\r\n")
      refute seen.call("#{'x' * 4096}#{kernel}#{'x' * (long - 4097)}\r\n")
    end
  end

  # The tracer's case reads the workload's pid as the shell and the trace print it, <D.N.S>
  # with the system domain's id, local pids included (docs/design-runtime.md, "Connections
  # in ERTS"). These are lines of a real transcript; the trace line comes after the line
  # editor's redraw. A pid of stock OTP's form, or of another domain, is refused.
  def test_the_tracer_case_reads_the_workload_pid_with_the_system_domain_id
    run = Erx::ProductionImage::Run
    trace_in = "    0.389727374 erts in pid=<4.158.0> domain=4 mfa=prim_eval:receive/2 [runtime]\r\n"
    redraw = "(system@erxos)3> #{"\b" * 17}\e[J"
    verify = run.trace_checkpoints(machine: DEVELOPMENT).find { |point| point.fetch(:name) == 'trace-workload-in' }.fetch(:verify)
    verify.call(redraw + trace_in)
    ['<0.158.0>', '<5.158.0>'].each do |pid|
      assert_raises(Erx::Error) { verify.call(redraw + trace_in.sub('<4.158.0>', pid)) }
    end

    serial = ["{kernel_trace,true,true,0,true,1}\r\n", "{workload,<4.158.0>}\r\n",
              "    0.389318458 backend wake result=ok slot=5 cpu=unknown thread=11 space=1 [liberx trace]\r\n",
              "    0.389327750 backend park deadline=18446744073709551615 slot=5 cpu=unknown thread=11 space=1 [liberx trace]\r\n",
              trace_in,
              "    0.419028416 backend wake result=ok slot=5 cpu=unknown thread=8 space=1 [liberx trace]\r\n"].join
    assert_equal [], run.trace_problems(serial)
    ['<0.158.0>', '<5.158.0>'].each do |pid|
      assert_includes run.trace_problems(serial.gsub('<4.158.0>', pid)), 'the shell printed no {workload, Pid}'
    end
    ['{kernel_trace,true,false,0,true,1}', '{kernel_trace,true,true,3,true,1}', '{kernel_trace,true,true,0,false,1}', '{kernel_trace,true,true,0,true,0}'].each do |summary|
      refute_empty run.trace_problems(serial.sub('{kernel_trace,true,true,0,true,1}', summary)), summary
    end
    verify = run.trace_checkpoints(machine: DEVELOPMENT).find { |point| point.fetch(:name) == 'kernel-trace' }.fetch(:verify)
    verify.call("3> {kernel_trace,true,true,0,true,1}\r\n")
    assert_raises(Erx::Error) { verify.call("3> KR=lists:append([...]),{kernel_trace,true,true,0,true,1}.\r\n") }
  end

  # The kernel records boot types erl at the command shell, each collector in turn at the
  # Erlang shell, and the summary last. No selector takes the echo of its own typed line,
  # nor the shell's redraw of it, both lines of a real transcript, and the summary's line
  # must carry the statuses of design-fiasco.md's table exactly: each mutant line, one status off, is
  # refused.
  def test_the_kernel_records_boot_reads_each_collector_and_holds_the_summary_to_the_table
    run = Erx::ProductionImage::Run
    points = run.kernel_record_checkpoints(cpus: 4, machine: DEVELOPMENT)
    typed = points.filter_map { |point| point[:type] }.drop_while { |line| line != "erl\r" }
    calls = %w[machine cpus group budget threads].map { |call| run.kernel_record_line_typed(call) }
    assert_equal %(io:format("~w~n",[erx_kernel_records:group(erx_kernel_records:system_domain())]).\r), calls[2]
    assert_equal ["erl\r", *calls, run::KERNEL_RECORD_SUMMARY], typed
    selectors = points.select { |point| point.fetch(:name).start_with?('kernel-record-') }
    assert_equal %w[machine cpus group budget threads summary], selectors.map { |point| point.fetch(:name).delete_prefix('kernel-record-') }
    selectors.zip(typed.drop(1)).each_with_index do |(point, line), at|
      echo = "#{at + 1}> #{line.chomp("\r")}\r\n"
      refute_match point.fetch(:pattern), echo, point.fetch(:name)
      refute_match point.fetch(:pattern), "\e[A\e[J#{echo}", point.fetch(:name)
      refute_match point.fetch(:pattern), "ok\r\n", point.fetch(:name)
    end
    machine = '#{id => 0,path => [],kind => machine,schema => 1,attrs => #{cpus_online => {kernel,{ok,4}}},children => [cpus]}'
    assert_match selectors.first.fetch(:pattern), "#{machine}\r\n"
    assert_match selectors[1].fetch(:pattern), "{ok,[#{machine.sub('kind => machine', 'kind => cpu')}]}\r\n"

    verify = points.last.fetch(:verify)
    group = '[{parked,{kernel,{ok,4}}},{ready,{kernel,{ok,0}}}]'
    machine_summary = '[{boot_value,{kernel,{ok,normal}}},{build,{kernel,{ok,<<48,49,50,51,52,53,54,55,56,57,97,98,99,100,101,102>>}}},' \
                      '{cpus_online,{kernel,{ok,4}}},{memory_free,{{stopgap,liberx_pool},{partial,8192}}},' \
                      '{memory_total,{{stopgap,liberx_pool},{partial,65536}}},{uptime,{kernel,{ok,1234}}}]'
    good = "{object_info,#{machine_summary},{ok,4,[]},#{group}," \
           "[{used,{{stopgap,liberx_pool},{partial,812}}}],{ok,9,[]}}\r\n"
    verify.call(good)
    verify.call("3> #{good}")
    { 'cpus_online unsupported' => good.sub('{cpus_online,{kernel,{ok,4}}},', ''),
      'build unsupported' => good.sub('{build,{kernel,{ok,<<48,49,50,51,52,53,54,55,56,57,97,98,99,100,101,102>>}}},', ''),
      'a build not in hex' => good.sub('48,49,50,51,52,53,54,55,56,57,97,98,99,100,101,102', '48,49,50,51,52,53,54,55,56,57,65,66,67,68,69,70'),
      'boot_value unsupported' => good.sub('{boot_value,{kernel,{ok,normal}}},', ''),
      'boot_value a number' => good.sub('{ok,normal}', '{ok,2}'),
      'uptime unsupported' => good.sub(',{uptime,{kernel,{ok,1234}}}', ''),
      'memory reported as the kernel' => good.sub('{memory_total,{{stopgap,liberx_pool},{partial,65536}}}',
                                                  '{memory_total,{kernel,{ok,65536}}}'),
      'free memory of zero' => good.sub('{partial,8192}', '{partial,0}'),
      'another CPU count' => good.sub('{cpus_online,{kernel,{ok,4}}}', '{cpus_online,{kernel,{ok,1}}}'),
      'another machine attribute reported' => good.sub('{cpus_online,', '{development,{kernel,{ok,true}}},{cpus_online,'),
      'a CPU listing cut short' => good.sub('{ok,4,[]}', '{partial,4,[]}'),
      'a CPU listing of another length' => good.sub('{ok,4,[]}', '{ok,3,[]}'),
      'a CPU attribute reported' => good.sub('{ok,4,[]}', '{ok,4,[{idle_time,{kernel,{ok,7}}}]}'),
      'used reported as the kernel' => good.sub('{{stopgap,liberx_pool},{partial,812}}', '{kernel,{ok,812}}'),
      'used under another stopgap' => good.sub('liberx_pool', 'liberx_umtx'),
      'used of zero' => good.sub('{partial,812}', '{partial,0}'),
      'used unsupported' => good.sub('[{used,{{stopgap,liberx_pool},{partial,812}}}]', '[]'),
      'a cpuset no set configured' => good.sub('[{parked,', '[{cpuset,{kernel,{ok,15}}},{parked,'),
      'a group attribute missing' => good.sub(',{ready,{kernel,{ok,0}}}', ''),
      'no threads listed' => good.sub('{ok,9,[]}', '{ok,0,[]}'),
      'a thread listing cut short' => good.sub('{ok,9,[]}', '{partial,9,[]}'),
      'a thread state reported' => good.sub('{ok,9,[]}', '{ok,9,[{state,{kernel,{ok,running}}}]}'),
      'bytes after the summary' => good.sub("}\r\n", "}x\r\n") }.each do |what, line|
      refute_equal good, line, what
      assert_raises(Erx::Error, what) { verify.call(line) }
    end
  end

  # A test image's kernel says so right after the development warning; a production boot's
  # transcript has no such line.
  def test_a_test_image_transcript_carries_its_mark_after_the_development_warning
    names = ->(points) { points.map { |point| point.fetch(:name) } }
    production = Erx::Qemu.boot_transcript(memory_mib: 512)
    test_image = Erx::Qemu.boot_transcript(memory_mib: 512, test_image: true)
    refute_includes names.call(production), Erx::Qemu::TEST_IMAGE_BANNER.fetch(:name)
    assert_equal names.call(production).index('development-warning') + 1,
                 names.call(test_image).index(Erx::Qemu::TEST_IMAGE_BANNER.fetch(:name))
    assert_match Erx::Qemu::TEST_IMAGE_BANNER.fetch(:pattern), "test image: carries test code\r\n"
  end

  # The production entry point takes no additions: only the test entry point adds test
  # code, and the source check holds its callers (Checks::TEST_IMAGE_BUILDERS).
  def test_the_production_build_takes_no_additions
    production = Erx::ProductionImage.instance_method(:build).parameters
    refute_includes production.map(&:last), :added
    assert_equal [%i[keyreq directory], %i[keyreq added], %i[key machine], %i[key domains], %i[key manifest_source]],
                 Erx::ProductionImage.instance_method(:build_test_image).parameters
  end

  # A test-only application (ErlangApps::TEST_ONLY) boots only from a test script, which
  # domain_boot makes only when asked, never from the release scripts table, and only
  # an image with the test-code mark carries a test script; no release lists one.
  def test_only_a_test_image_boots_a_test_only_application
    applications = [*Erx::ReleaseFiles::DOMAIN_BASE, *Erx::ErlangApps::TEST_ONLY]
    error = assert_raises(Erx::Error) { Erx::ReleaseFiles.domain_boot('echo', applications: applications) }
    assert_match(/test-only application: .*\berx_echo_test\b/, error.message)
    script = Erx::ReleaseFiles.domain_boot('echo', applications: applications, test: true)
    assert_equal applications.sort, script.applications.sort
    error = assert_raises(Erx::Error) { Erx::ProductionImage.check_test_scripts([script], test_code: false) }
    assert_match(/only a test image carries a test domain boot script: echo/, error.message)
    Erx::ProductionImage.check_test_scripts([script], test_code: true)
    Erx::ProductionImage.check_test_scripts([Erx::ProductionImage.domain_boot('session')], test_code: false)
    assert_empty Erx::ReleaseFiles::APPLICATIONS & Erx::ErlangApps::TEST_ONLY
    refute(Erx::ReleaseFiles::RELEASE_SCRIPTS.keys.any? { |name| Erx::ProductionImage.domain_boot(name).test })
  end

  # A test root (a test medium's, ProductionImage::MediumKind.test) makes the image a
  # test image, and the one build refuses one for an image without the test-code mark, so
  # no production image trusts a test root.
  def test_only_a_test_image_adds_a_trust_root
    root = Erx::TrustStore::TestRoot.new(path: 'build/fixture.pem', source: 'tools/lib/erx/quotes_fixture.rb')
    error = assert_raises(Erx::Error) { Erx::ProductionImage.check_test_roots([root], test_code: false) }
    assert_match(%r{only a test image adds a trust root: build/fixture\.pem}, error.message)
    Erx::ProductionImage.check_test_roots([root], test_code: true)
    Erx::ProductionImage.check_test_roots([], test_code: false)
  end

  # A release name the release scripts table does not hold is refused, not booted as the
  # base, so a misspelt `release @artifact.NAME` fails the build.
  def test_a_release_the_table_does_not_hold_is_refused
    error = assert_raises(Erx::ProductionImage::UnknownRelease) { Erx::ProductionImage.domain_boot('sesion') }
    assert_match(/no domain boot script is named "sesion"/, error.message)
    assert_equal Erx::ReleaseFiles::DOMAIN_BASE, Erx::ProductionImage.domain_boot('erts').applications
  end

  # A test image's own scripts stand in for the table's: a manifest row may name a script
  # only the harness gives, and the table's scripts fill in every other name.
  def test_a_test_image_carries_its_own_scripts_in_place_of_the_tables
    image = Erx::ProductionImage.new(root: ROOT, runner: nil, compiler: '', linker: '', machine: DEVELOPMENT, fiasco: Object.new,
                                     runtime: nil, jit_runtime: nil)
    row = "domain e\n  principal @principal.system\n  limits @limits.native\n  kind service\n  flags none\n" \
          "  runtime @artifact.emu\n  release @artifact.echo\n  restarts 0\n  restart_period_s 1\n"
    source = Erx::ProductionImage.without_sessions(PLATFORM.manifest_source(ROOT)) + row
    assert_raises(Erx::ProductionImage::UnknownRelease) { image.send(:domain_boots, source) }
    echo = Erx::ReleaseFiles.domain_boot('echo', applications: [*Erx::ReleaseFiles::DOMAIN_BASE, 'erx_echo_test'], test: true)
    assert_equal [echo, *%w[app display media network pcie storage usb web].map { |name| Erx::ProductionImage.domain_boot(name) }],
                 image.send(:domain_boots, source, given: [echo])
    assert_raises(Erx::Error) { image.send(:domain_boots, source, given: [echo, echo]) }
  end

  # Every release that holds a display's grant starts the client side of the display
  # (docs/design-display.md, "The pixel area"; property 18), so a program's first open
  # of /dev/draw gets a window, where without the allocator its window's buffer comes
  # from it gets ENODEV. The manifest check reads what each script starts from the
  # artifacts an archive of the image's scripts names. The development manifest grants
  # the display to root's template, which boots the session script, and through its apps
  # row's services to the app template, also when the display's name is spelt in hex;
  # its own scripts are admitted, and a session script without erx_memdraw and erx_win is
  # refused, as are an app script without erx_win and a configured domain granted the
  # display whose script is the base alone, its one small pixel area within the
  # display's budget so that only the client clause refuses it.
  def test_a_release_holding_a_displays_grant_starts_the_client_side
    codec = Erx::ABI::Codec.new(Erx::ABI::Model.validate(Erx::ABI::Sources.read(root: ROOT)))
    admit = lambda do |source, given = []|
      boots = Erx::ProductionImage.domain_boots(source, codec: codec, given: given)
      arguments = ManifestContextFixture.archive_arguments(codec, boots: boots.map(&:name))
      paths = arguments.fetch(:catalog).map { |row| row.fetch('path') }
      artifacts = Erx::ProductionImage.artifacts(paths, images: ManifestContextFixture.images, boots: boots)
      context = Erx::Manifest::Context.new(**arguments, platform: Erx::ProductionImage::Machine.development(PLATFORM).record,
                                           artifacts: artifacts)
      Erx::Manifest.admit(source: source, codec: codec, context: context, planner: ManifestContextFixture.accepting_planner)
    end
    refused = lambda do |source, given, field, message|
      error = assert_raises(Erx::Manifest::Invalid) { admit.call(source, given) }
      assert_equal field, error.field, error.message
      assert_match message, error.message
    end
    source = PLATFORM.manifest_source(ROOT)
    admit.call(source)
    without = ->(name, applications) { Erx::ReleaseFiles.domain_boot(name, applications: Erx::ReleaseFiles::RELEASE_SCRIPTS.fetch(name) - applications) }
    refused.call(source, [without.call('session', %w[erx_memdraw erx_win])], 'facet.grantee',
                 /whose release session does not start erx_memdraw, erx_win/)
    refused.call(source, [without.call('app', %w[erx_win])], 'apps.services', /whose release app does not start erx_win/)
    hex = source.sub("service display\n", "service display\n  name hex:646973706c6179\n")
    refute_equal source, hex
    admit.call(hex)
    refused.call(hex, [without.call('app', %w[erx_win])], 'apps.services', /whose release app does not start erx_win/)
    granted = "facet display_d\n  name \"display\"\n  grantee @domain.d\n  service @service.display\n  operations none\n" \
              "  max_request 131072\n  in_flight 16\n  reductions 100000\n  period_ns 1000000000\n  max_heap_size 262144\n" \
              "  parameter pixels 4096\n" \
              "domain d\n  principal @principal.system\n  limits @limits.native\n  kind service\n  flags none\n" \
              "  runtime @artifact.emu\n  release @artifact.erts\n  restarts 0\n  restart_period_s 1\n"
    refused.call(source + granted, [], 'facet.grantee', /whose release erts does not start erx_memdraw, erx_win/)
  end

  # The production image carries the domain releases its manifest's domain rows and
  # session templates name. The development manifest configures the storage, network,
  # web, display, PCIe, USB and media domains, has a session template and an apps row, so
  # it carries the app, display, media, network, pcie, session, storage, usb and web releases, and all but the session's
  # without the template; a manifest with domain rows names each release once, and a reference of
  # another form names nothing, for the manifest check to refuse.
  def test_the_production_image_carries_the_releases_its_domain_rows_name
    codec = Erx::ABI::Codec.new(Erx::ABI::Model.validate(Erx::ABI::Sources.read(root: ROOT)))
    source = PLATFORM.manifest_source(ROOT)
    assert_equal %w[app display media network pcie session storage usb web], Erx::Manifest.release_names(source: source, codec: codec)
    source = Erx::ProductionImage.without_sessions(source)
    assert_equal %w[app display media network pcie storage usb web], Erx::Manifest.release_names(source: source, codec: codec)
    rows = %w[zeta beta zeta].each_with_index.map do |release, index|
      "domain d#{index}\n  principal @principal.system\n  limits @limits.native\n  kind service\n  flags none\n" \
        "  runtime @artifact.emu\n  release @artifact.#{release}\n  restarts 0\n  restart_period_s 1\n"
    end
    quoted = "domain q\n  principal @principal.system\n  limits @limits.native\n  kind service\n  flags none\n" \
             "  runtime @artifact.emu\n  release \"other\"\n  restarts 0\n  restart_period_s 1\n"
    assert_equal %w[app beta display media network pcie storage usb web zeta], Erx::Manifest.release_names(source: source + rows.join + quoted, codec: codec)
  end

  # The widget toolkit's program ships with the toolkit (docs/design-packaging.md, "Where
  # the toolkit's programs live"): a domain release that holds erx_ui, as the client
  # script does, lists bin/erx-lvgl, and links its liblvgl.a under LVGL's license with
  # its font data stated; a release without erx_ui, the session script's alone, builds
  # nothing of it.
  def test_a_release_that_holds_the_toolkit_carries_erx_lvgl
    codec = Erx::ABI::Codec.new(Erx::ABI::Model.validate(Erx::ABI::Sources.read(root: ROOT)))
    lvgl = { program: 'build/erx-lvgl/erx-lvgl', receipt: 'build/erx-lvgl/receipt.json', inputs: ['display/lvgl/erx_lvgl.c'],
             archive: 'build/lvgl/target/liblvgl.a' }
    session = Erx::ProductionImage.domain_boot('session')
    release = Erx::ReleaseFiles.domain([session, Erx::ProductionImage.domain_boot('client')])
    parts = Erx::ProductionImage.toolkit_parts(release, codec: codec) { lvgl }
    assert_equal [{ 'path' => 'domains/erxos/bin/erx-lvgl', 'kind' => codec.member('entry_kind', 'file'), 'flags' => 0,
                    'id' => 'program-erx-lvgl', 'artifact' => lvgl.fetch(:program), 'receipt' => lvgl.fetch(:receipt) }],
                 parts.entries
    assert_equal lvgl.fetch(:inputs), parts.inputs
    library = parts.archives.fetch(0)
    assert_equal [lvgl.fetch(:archive), 'MIT AND OFL-1.1', true], [library.path, library.license, library.font_data]
    assert_includes library.notices, 'display/fonts/inter/LICENSE.txt'

    parts = Erx::ProductionImage.toolkit_parts(Erx::ReleaseFiles.domain([session]), codec: codec) { flunk 'erx-lvgl was built' }
    assert_equal [[], []], [parts.entries, parts.archives]
  end

  def base_boot(name = 'base') = Erx::ReleaseFiles.domain_boot(name, applications: Erx::ReleaseFiles::DOMAIN_BASE)

  # A domain row's runtime names the domain runtime image and its release a boot script
  # of the domain release, as the run of the release's entries with the applications the
  # script starts, beside the root and the release medium's EROFS image.
  def test_the_artifacts_name_the_root_the_domain_runtime_and_each_boot_script
    paths = ['boot/kernel', 'domains/erxos/bin/base.boot', 'domains/erxos/bin/session.boot', 'domains/erxos/lib/x',
             'runtimes/emu', 'system/manifest', 'system/root']
    images = { 'release' => { 'kind' => 'erofs_image' } }
    run = { 'kind' => 'release', 'entry' => 1, 'files' => 3 }
    session = Erx::ProductionImage.domain_boot('session')
    assert_equal({ 'root' => { 'kind' => 'executable', 'entry' => 6 }, 'release' => { 'kind' => 'erofs_image' },
                   'base' => run.merge('started' => Erx::ReleaseFiles::DOMAIN_BASE),
                   'session' => run.merge('started' => session.started),
                   'emu' => { 'kind' => 'executable', 'entry' => 4 } },
                 Erx::ProductionImage.artifacts(paths, images: images, boots: [base_boot, session]))
    assert_equal({ 'root' => { 'kind' => 'executable', 'entry' => 1 } },
                 Erx::ProductionImage.artifacts(['system/manifest', 'system/root'], images: {}, boots: []))
  end

  # The BeamAsm image is an executable artifact of its own, which a domain row's runtime
  # names as jit.
  def test_the_artifacts_name_the_beamasm_image
    paths = ['domains/erxos/bin/base.boot', 'runtimes/emu', 'runtimes/jit', 'system/root']
    assert_equal({ 'kind' => 'executable', 'entry' => 2 },
                 Erx::ProductionImage.artifacts(paths, images: {}, boots: [base_boot]).fetch('jit'))
  end

  def test_a_boot_script_named_as_another_artifact_is_refused
    %w[root emu release].each do |name|
      paths = ["domains/erxos/bin/#{name}.boot", 'runtimes/emu', 'system/root']
      error = assert_raises(Erx::Error) do
        Erx::ProductionImage.artifacts(paths, images: { 'release' => { 'kind' => 'erofs_image' } }, boots: [base_boot(name)])
      end
      assert_includes error.message, name
    end
  end

  # A larger machine grows root_memory and system_baseline by the same amount and /tmp's
  # cap by its own, and leaves every other field alone, so the manifest check proves the
  # same properties. The machine's edit prints the manifest again (Manifest::Edit), so
  # it is compared line by line with the sessionless manifest as printed.
  def test_a_larger_machine_grows_the_root_the_system_baseline_and_tmp_alone
    plain = PLATFORM.manifest_source(ROOT)
    frontend = Erx::Manifest::Frontend
    source = frontend.render(frontend.read(Erx::ProductionImage.without_sessions(plain)))
    refute_equal plain, source, 'the development manifest has a session template'
    refute_match(/^session /, source)
    machine = DEVELOPMENT.with(memory_mib: 2048, system_growth_mib: 1024, tmp_growth_mib: 64, root_mib: 64)
    grown = machine.manifest(plain)
    { 'root_memory' => 1024, 'system_baseline' => 1024, 'tmp' => 64 }.each do |field, growth|
      assert_equal manifest_number(source, field) + (growth << 20), manifest_number(grown, field)
    end
    changed = source.lines.zip(grown.lines).reject { |old, new| old == new }.map { |old, _| old[/\A *[a-z_]+/].strip }
    assert_equal %w[root_memory system_baseline tmp], changed.sort
    assert_equal source, DEVELOPMENT.manifest(plain)
    assert_equal PLATFORM.record, DEVELOPMENT.record, 'the development machine is the record'
    assert_equal(PLATFORM.record.merge('ram_bytes' => 2048 << 20, 'fiasco_reserve' => 124 << 20),
                 machine.record)
    wider = DEVELOPMENT.with(memory_mib: 2048, system_growth_mib: 0, tmp_growth_mib: 64, root_mib: 64)
    assert_raises(Erx::Error) { wider.manifest(source) }
  end

  # A manifest without exactly one line of a grown field is refused, never left ungrown.
  def test_a_manifest_without_one_line_of_a_grown_field_is_refused
    machine = DEVELOPMENT.with(memory_mib: 1024, system_growth_mib: 256, tmp_growth_mib: 0, root_mib: 64)
    ["  root_memory 1\n  system_baseline 1\n", "  system_baseline 1\n  tmp 1\n", "  root_memory 1\n  tmp 1\n",
     "  root_memory 1\n  root_memory 2\n  system_baseline 1\n  tmp 1\n"].each do |source|
      assert_raises(Erx::Error) { machine.manifest(source) }
    end
  end

  # The oracle's machine keeps the /tmp cap OTP's suite groups fill (stdlib's charge
  # about 97 MiB), whatever the development manifest's own cap.
  def test_the_oracle_machine_gives_tmp_its_160_mib
    source = PLATFORM.manifest_source(ROOT)
    assert_equal 160 << 20, manifest_number(Erx::OracleQemu.machine(PLATFORM).manifest(source), 'tmp')
  end

  # Each machine names the root's place. The development machine's lies inside its own
  # RAM, below the device tree QEMU puts at half of that RAM; the oracle's lies high
  # enough for its large archive. A place with no room for the root is refused, and the
  # link takes only a page-aligned address in RAM.
  def test_each_machine_names_a_root_place_its_ram_holds
    development = DEVELOPMENT
    room = Erx::ProductionImage::ROOT_ROOM_MIB
    assert_equal 0x4400_0000, development.root_address
    assert_operator development.root_mib + room, :<=, development.memory_mib / 2
    assert_equal 0x4c00_0000, Erx::OracleQemu.machine(PLATFORM).root_address
    [development.memory_mib - room + 1, -1].each do |root_mib|
      assert_raises(Erx::Error) { development.with(root_mib: root_mib).root_address }
    end
    assert_equal ['--defsym=erx_fiasco_image_start=0x44000000'], Erx::NativeRoot.place_flags(0x4400_0000, ram_first: PLATFORM.ram_first)
    [0x4400_0001, 0x3fff_f000, '0x44000000'].each do |place|
      assert_raises(Erx::Error) { Erx::NativeRoot.place_flags(place, ram_first: PLATFORM.ram_first) }
    end
  end

  # The refusal boot reaches the root only if QEMU's device tree lies clear of the root's
  # place: bootstrap refuses a tree on it with place_overlap before the root runs. QEMU
  # virt puts the tree at half of RAM, at most 128 MiB into it, or right behind the single
  # file where that lies higher (docs/design-platforms.md, "Boot"), so the tree
  # must stay clear for a file short of the root, one that ends on the root's place, as
  # the production image's does, and one that runs past the root's room. The root's
  # room ends 72 MiB into RAM, so a machine of 144 MiB is the smallest refusal machine.
  def test_the_refusal_machine_keeps_the_device_tree_off_the_root
    refusal = refusal_machine
    room_end = refusal.root_mib + Erx::ProductionImage::ROOT_ROOM_MIB
    [refusal.root_mib - 8, refusal.root_mib + 1, room_end + 1].each do |file_end_mib|
      tree_mib = [refusal.tree_floor_mib, file_end_mib].max
      assert tree_mib + 1 <= refusal.root_mib || tree_mib >= room_end,
             "on #{refusal.memory_mib} MiB a single file ending #{file_end_mib} MiB into RAM has its device " \
             "tree at #{tree_mib} MiB, on the root's place (#{refusal.root_mib} to #{room_end} MiB)"
    end
    assert_equal 144, DEVELOPMENT.refusal(root_memory: 144 << 20).memory_mib
    assert_raises(Erx::Error) { DEVELOPMENT.refusal(root_memory: 143 << 20) }
    assert_equal [56, 128, 128], [112, 256, 512].map { |mib| DEVELOPMENT.with(memory_mib: mib).tree_floor_mib }
  end

  # The root's place does not bound the single file, since bootstrap moves an archive
  # the root lands on; RAM does, and on raspi4b the device tree its loader puts 126 MiB
  # past the file's start. A file that ends exactly at the bound is accepted.
  def test_a_single_file_is_bounded_by_ram_and_the_loaders_tree_not_the_root
    load = PLATFORM.ram_first + (2 << 20)
    assert_operator DEVELOPMENT.check_single_file(DEVELOPMENT.root_address - load + (1 << 20), load_address: load), :>, 0
    room = (DEVELOPMENT.memory_mib << 20) - (2 << 20)
    assert_equal room, DEVELOPMENT.check_single_file(room, load_address: load)
    assert_match(/the end of RAM/, assert_raises(Erx::Error) { DEVELOPMENT.check_single_file(room + 4096, load_address: load) }.message)
    pi = Erx::ProductionImage::Machine.development(Erx::Platform.load(root: ROOT, name: 'raspi4b'))
    assert_equal 126 << 20, pi.check_single_file(126 << 20, load_address: 0x20_0000)
    error = assert_raises(Erx::Error) { pi.check_single_file((126 << 20) + 4096, load_address: 0x20_0000) }
    assert_match(/126\.00 MiB.*device tree at 0x8000000/, error.message)
  end

  # A load address below RAM (an ELF entry of 0) would leave the file a room the size of
  # everything below the end of RAM, so it is refused rather than measured against.
  def test_a_load_address_outside_ram_is_refused
    error = assert_raises(Erx::Error) { DEVELOPMENT.check_single_file(1, load_address: 0) }
    assert_match(/load address 0 is not in RAM/, error.message)
  end

  # The first stage's load address is the entry of a 64-bit little-endian executable ELF
  # file; a short header, another class or a file that is not an executable is refused.
  def test_the_first_stage_address_is_an_executables_entry
    header = ("\x7fELF\x02\x01\x01".b.ljust(16, "\0") + [2, 183, 1, 0x4020_0000].pack('S<S<L<Q<')).ljust(64, "\0")
    assert_equal 0x4020_0000, Erx::Fiasco.elf_entry(header)
    assert_raises(Erx::Error) { Erx::Fiasco.elf_entry(header[0, 63]) }
    assert_raises(Erx::Error) { Erx::Fiasco.elf_entry(header.sub("\x02\x01".b, "\x01\x01".b)) }
    assert_raises(Erx::Error) { Erx::Fiasco.elf_entry(header[0, 16] + [3].pack('S<') + header[18..]) }
  end

  # The website boots the site image on the machine terminal.js gives its guest, so the
  # image build packs it on that machine; it is smaller than the development machine.
  def test_the_site_machine_is_the_websites
    site = Erx::ProductionImage::Machine.site(PLATFORM)
    assert_equal [256, 16, DEVELOPMENT.root_mib], [site.memory_mib, site.fiasco_reserve_mib, site.root_mib]
    assert_operator site.memory_mib, :<, DEVELOPMENT.memory_mib
  end

  # Only the website's machine states a boot timeout of its own; every other keeps its
  # manifest's, so its image's manifest is the source unchanged.
  def test_only_the_site_machine_states_its_boot_timeout
    source = PLATFORM.site_manifest_source(ROOT)
    stated = Erx::ProductionImage::Machine.site(PLATFORM).with_boot_timeout(source)
    assert_equal 600, Erx::Manifest::Edit.value(stated, record: 'machine', field: 'boot_timeout_s')
    assert_nil DEVELOPMENT.boot_timeout_s
    assert_same source, DEVELOPMENT.with_boot_timeout(source)
  end

  # The room line prints the room root_memory leaves the archive.
  def test_the_room_line_prints_root_memorys_room
    report = { 'archive_room' => { 'archive_bytes' => 50 << 20, 'archive_max_bytes' => 280 << 20,
                                   'root_memory' => 186 << 20, 'kept_bytes' => 8 << 20 },
               'manifest' => { 'promised_memory' => 178 << 20 } }
    assert_match(/archive 50\.00 MiB, room for 280\.00 MiB beside root_memory 186\.00 MiB/,
                 Erx::Manifest::RootStartup.room_line(report))
  end

  # The refusal boot means something only on a machine that cannot give root_memory:
  # one no larger than root_memory, of which Fiasco and the archive take a part first.
  # The record's own machine, which the board's manifest boots on, leaves room for both
  # below RAM less fiasco_reserve.
  def test_the_refusal_machine_cannot_hold_root_memory_and_the_default_can
    root_memory = manifest_number(PLATFORM.manifest_source(ROOT), 'root_memory')
    assert_operator refusal_machine.memory_mib << 20, :<=, root_memory
    assert_operator root_memory, :<, (DEVELOPMENT.memory_mib - DEVELOPMENT.fiasco_reserve_mib) << 20
  end

  # The refusal boot proves root_memory_fits, which the root reaches only once it holds the
  # contiguous pool: one run, aligned to its own size, of up to CONTIGUOUS_POOL_MAX_BYTES.
  # The run is sought above the root's room and below the device tree, behind which
  # bootstrap moves an archive the root lands on (docs/design-platforms.md, "Boot").
  # Fiasco's kernel memory (Platform.fiasco_reserve) takes the top of the
  # highest free region, the top of RAM (fiasco/kernel/src/kern/arm/kmem_alloc-arm.cpp,
  # Kmem_alloc::Kmem_alloc), so the run must end below it too. A machine without such a
  # run refuses the boot at the pool, and the root_memory refusal never shows.
  def test_the_refusal_machine_leaves_the_largest_contiguous_pool_its_run
    pool = Erx::Manifest::RootStartup::CONTIGUOUS_POOL_MAX_BYTES
    refusal = refusal_machine
    memory_mib = refusal.memory_mib
    kmem_start = PLATFORM.ram_first + (memory_mib << 20) - Erx::Platform.fiasco_reserve(memory_mib << 20)
    tree = PLATFORM.ram_first + (refusal.tree_floor_mib << 20)
    past_root = refusal.root_address + (Erx::ProductionImage::ROOT_ROOM_MIB << 20)
    run_start = (past_root + pool - 1) / pool * pool
    assert_operator run_start + pool, :<=, [kmem_start, tree].min,
                    "#{memory_mib} MiB leaves no #{pool >> 20} MiB run for the contiguous pool " \
                    "between the root's room, the device tree and Fiasco's kernel memory"
  end

  # The words of the system domain's packed arguments in source: its system_args's, then
  # its declaration (docs/design-system.md, "The declaration"), -erx_serves, a name and an
  # interface number for each service the system domain serves, and --.
  def system_words(source)
    source[/^\s*system_args "(.*)"$/, 1].split.size + 2 + (2 * source.scan(/^service \S+\n  server system$/).size)
  end

  # A root that drops system_args, or an erx.arg word, says fewer arguments than the page should hold.
  def test_the_erts_line_must_count_the_manifests_arguments_and_the_command_lines
    system_args = system_words(PLATFORM.manifest_source(ROOT))
    refute_equal 0, system_args
    # The system domain holds the host link's unit and the RTC unit, the storage domain the
    # block unit and the network domain the net unit, so the root adds two device records to
    # the system's: the host link's physical one and the PL031's given one.
    always = Erx::ProductionImage::Run.arguments_always(ROOT) + Erx::ProductionImage::Run::DEVICE_RECORD_WORDS +
             Erx::ProductionImage::Run::GIVEN_RECORD_WORDS
    checkpoint_verifier('erts-start').call("#3 0.500000 debug space 0: erx: erts: erl_start runs, #{always + system_args} arguments\n")
    checkpoint_verifier('erts-start', extra_arguments: 1).call("#3 0.500000 debug space 0: erx: erts: erl_start runs, #{always + system_args + 1} arguments\n")
    assert_raises(Erx::Error) { checkpoint_verifier('erts-start').call("#3 0.500000 debug space 0: erx: erts: erl_start runs, #{always} arguments\n") }
    # Without erx.hostlink=1 the host link's UART gives no record, so the boot has one fewer.
    plain = always - Erx::ProductionImage::Run::DEVICE_RECORD_WORDS + system_args
    checkpoint_verifier('erts-start', hostlink: Erx::QemuPlan::NO_HOSTLINK).call("#3 0.500000 debug space 0: erx: erts: erl_start runs, #{plain} arguments\n")
    assert_raises(Erx::Error) { checkpoint_verifier('erts-start', hostlink: Erx::QemuPlan::NO_HOSTLINK).call("#3 0.500000 debug space 0: erx: erts: erl_start runs, #{always + system_args} arguments\n") }
  end

  # The root gives a record to each device of a held unit that is a row of erx/device_kinds.h,
  # whatever the unit is called and however many such devices it has: the development
  # manifest's display unit, given to the system domain, gives one record per device of its
  # placement that is of a kind, and its gpu is one.
  def test_the_erts_line_counts_a_record_per_device_of_a_kind_in_a_held_unit
    source = PLATFORM.manifest_source(ROOT).sub(/^(unit display\n  placement "display"\n  holder )@domain\.display$/, '\1system')
    refute_equal PLATFORM.manifest_source(ROOT), source
    system_args = system_words(source)
    display = PLATFORM.record.fetch('units').find { |unit| unit.fetch('key') == 'display' }.fetch('devices')
    kinds = Erx::DeviceKinds.given(ROOT).map { |kind| [kind.role, kind.compatible] }
    given = display.count { |device| kinds.include?(device.values_at('role', 'compatible')) }
    refute_equal 0, given
    # The display's records come beside the host link's and the RTC's (the test above).
    words = Erx::ProductionImage::Run.arguments_always(ROOT) + Erx::ProductionImage::Run::DEVICE_RECORD_WORDS +
            ((given + 1) * Erx::ProductionImage::Run::GIVEN_RECORD_WORDS) + system_args
    checkpoint_verifier('erts-start', manifest_source: source).call("#3 0.500000 debug space 0: erx: erts: erl_start runs, #{words} arguments\n")
    assert_raises(Erx::Error) do
      checkpoint_verifier('erts-start', manifest_source: source)
        .call("#3 0.500000 debug space 0: erx: erts: erl_start runs, #{words - Erx::ProductionImage::Run::GIVEN_RECORD_WORDS} arguments\n")
    end
  end

  # The line grant's UART gets a physical record as the host link's does
  # (boot_manifest.c, device_kind): a manifest granting the line on line_a counts one more
  # physical record, and line_b, a UART of a held unit that no grant names, none.
  def test_the_erts_line_counts_the_line_grants_uart_record
    units = ManifestContextFixture.line_platform(PLATFORM.record).fetch('units')
    source = ManifestContextFixture.domain_source(PLATFORM.manifest_source(ROOT))
    uart = ManifestContextFixture::LINE_UARTS.fetch('line_a').first
    grant = ManifestContextFixture.line_grant('line', '@domain.alpha', uart, floor: 1)
    plain, granted = [[], [grant]].map { |grants| Erx::Manifest::Frontend.read(ManifestContextFixture.with_line(source, *grants)) }
    words = ->(manifest, hostlink) { Erx::ProductionImage::Run.held_record_words(ROOT, manifest, units, hostlink: hostlink) }
    device = Erx::ProductionImage::Run::DEVICE_RECORD_WORDS
    assert_equal words.call(plain, true) + device, words.call(granted, true)
    assert_equal words.call(plain, false) + device, words.call(granted, false)
    assert_equal words.call(plain, false) + device, words.call(plain, true), 'the host link adds its own record'
  end

  # The count reads boot_info.c's ALLOCATOR_WORDS: a misread string would leave every
  # production boot's count off, so the words read must be ERTS allocator flags, each with a
  # number, and a string this reader cannot take whole fails it rather than counting short.
  def test_the_allocator_words_are_read_whole_from_boot_info
    words = Erx::ProductionImage::Run.allocator_words(ROOT)
    refute_empty words
    words.each_slice(2) do |flag, value|
      assert_match(/\A-M[A-Za-z]+\z/, flag)
      assert_match(/\A\d+\z/, value.to_s)
    end
    # Another escape, a trailing \0 (an empty word to C), an octal escape C reads as one
    # character, and a declaration only quoted in a comment.
    refused = ['"-MMmcs\\0" "2\\n"', '"-MMmcs\\0" "2\\0"', '"-MMmcs\\012"']
    Dir.mktmpdir('erx-boot-info-') do |root|
      path = File.join(root, Erx::ProductionImage::Run::BOOT_INFO)
      FileUtils.mkdir_p(File.dirname(path))
      (refused.map { |literals| "static const char ALLOCATOR_WORDS[] = #{literals};\n" } +
       [%(/* static const char ALLOCATOR_WORDS[] = "-MMmcs\\0" "2"; */\n)]).each do |source|
        File.write(path, source)
        assert_raises(Erx::Error, source) { Erx::ProductionImage::Run.allocator_words(root) }
      end
    end
  end

  # The count reads erx/device_kinds.h's erx_device_kinds table, the root's own, and the
  # manifest check its erx_uart_kinds: every row is read, each names a role of the manifest's
  # mf_device_role, and a row this reader cannot take whole or a name longer than a record
  # holds fails it rather than going unread, so a row added there that the count missed would
  # not leave every production boot's argument count a record short.
  def test_the_device_kinds_are_read_whole_from_the_roots_tables
    source = File.read(File.join(ROOT, Erx::DeviceKinds::SOURCE))
    roles = File.read(File.join(ROOT, 'abi/manifest.txt'))[/^enum mf_device_role u32\n((?:  value .*\n)+)/, 1].scan(/value (\w+)/).flatten
    { 'erx_device_kinds' => Erx::DeviceKinds.given(ROOT), 'erx_uart_kinds' => Erx::DeviceKinds.uarts(ROOT) }.each do |table, kinds|
      assert_equal source[/#{table}\[\] = \{\n(.*?)^\};/m, 1].lines.grep(/\A\s*\{/).size, kinds.size, table
      kinds.each { |kind| assert_includes roles, kind.role }
    end
    Dir.mktmpdir('erx-device-kinds-') do |root|
      path = File.join(root, Erx::DeviceKinds::SOURCE)
      FileUtils.mkdir_p(File.dirname(path))
      FileUtils.cp(File.join(ROOT, Erx::DeviceKinds::BOOT_WORDS), File.join(root, Erx::DeviceKinds::BOOT_WORDS))
      # A row short of a field, one whose clocked column is no C boolean, a name longer than a
      # record holds, a UART row among the kinds a give drives, an empty table and none.
      ['{ ERX_MF_DEVICE_ROLE_GPU, "virtio,mmio", "gpu", false },',
       '{ ERX_MF_DEVICE_ROLE_GPU, "virtio,mmio", "gpu", "virtio_mmio" },',
       '{ ERX_MF_DEVICE_ROLE_GPU, "virtio,mmio", "gpu", "virtio_mmio", 1 },',
       '{ ERX_MF_DEVICE_ROLE_GPU, "virtio,mmio", "gpu", "virtio_mmio_sixteen", false },',
       '{ ERX_MF_DEVICE_ROLE_UART, "arm,pl011", "console", "pl011", true },', nil]
        .map { |row| "static const erx_device_kind_t erx_device_kinds[] = {\n#{row && "\t#{row}\n"}};\n" }
        .push("no table\n").each do |text|
          File.write(path, text)
          assert_raises(Erx::Error, text) { Erx::DeviceKinds.given(root) }
        end
      # A UART table holding a row of another role, or one kind twice, which the C lookups would
      # not match or would match only once.
      uart = '{ ERX_MF_DEVICE_ROLE_UART, "arm,pl011", "console", "pl011", true },'
      ['{ ERX_MF_DEVICE_ROLE_BLOCK, "arm,pl011", "console", "pl011", true },', "#{uart}\n\t#{uart}"].each do |rows|
        File.write(path, "static const erx_device_kind_t erx_uart_kinds[] = {\n\t#{uart}\n};\n")
        refute_empty Erx::DeviceKinds.uarts(root)
        File.write(path, "static const erx_device_kind_t erx_uart_kinds[] = {\n\t#{rows}\n};\n")
        assert_raises(Erx::Error, rows) { Erx::DeviceKinds.uarts(root) }
      end
    end
  end

  # A scheduler short of a CPU, or started as a worker, leaves the count wrong or the line unsaid.
  def test_the_executors_line_must_count_a_scheduler_per_cpu
    verify = checkpoint_verifier('erts-executors')
    verify.call("#3 0.500000 debug space 0: erx: erts: 4 schedulers and 4 dirty CPU schedulers hold executor slots\n")
    assert_raises(Erx::Error) { verify.call("#3 0.500000 debug space 0: erx: erts: 1 schedulers and 4 dirty CPU schedulers hold executor slots\n") }
    assert_raises(Erx::Error) { verify.call("#3 0.500000 debug space 0: erx: erts: 4 schedulers and 1 dirty CPU schedulers hold executor slots\n") }
  end

  # The narrow manifest puts every share on two CPUs at most, so a machine of four runs two schedulers:
  # a count taken from the online CPUs alone says four and fails.
  def test_the_narrow_image_counts_schedulers_from_the_share_and_the_online_cpus
    narrow = Erx::ProductionImage::Run.narrow_manifest(ROOT, platform: PLATFORM)
    assert_match(/^share system\n(?:  .*\n)*?  cpuset 3$/, narrow)
    assert_match(/^share users\n(?:  .*\n)*?  cpuset 3$/, narrow)
    assert_match(/^share system\n  quota_ns 20000000$/, narrow)
    far = Erx::Manifest::Frontend.read(Erx::Manifest::Edit.set(narrow, { ['share system', 'cpuset'] => 12 }))
    assert_raises(Erx::Error) { Erx::ProductionImage::Run.narrow_share(far.records.fetch('share').find { |share| share.name == 'system' }) }
    verify = checkpoint_verifier("erts-executors", manifest_source: narrow)
    verify.call("#3 0.500000 debug space 0: erx: erts: 2 schedulers and 2 dirty CPU schedulers hold executor slots\n")
    assert_raises(Erx::Error) { verify.call("#3 0.500000 debug space 0: erx: erts: 4 schedulers and 4 dirty CPU schedulers hold executor slots\n") }
  end

  # A stopped pet ends the machine about the pet deadline later: at once or much later is a fault.
  def test_a_stopped_pet_must_end_the_machine_about_the_pet_deadline_later
    run = Erx::ProductionImage::Run.allocate
    proof = Erx::ProductionImage::Run::PET_PROOF.fetch("hvf")
    at = ->(stopped, fired) { [{ 'name' => 'pet-stopped', 'elapsed_seconds' => stopped }, { 'name' => 'watchdog-fired', 'elapsed_seconds' => fired }] }
    assert_nil run.send(:judge_missed_pet_time, at.call(100.0, 105.5), proof)
    assert_raises(Erx::Error) { run.send(:judge_missed_pet_time, at.call(100.0, 101.0), proof) }
    assert_raises(Erx::Error) { run.send(:judge_missed_pet_time, at.call(100.0, 160.0), proof) }
  end

  def test_the_watchdog_line_must_carry_what_the_command_line_says
    verify = checkpoint_verifier('root-watchdog')
    verify.call("erx: root task: watchdog 1,30,600\n")
    assert_raises(Erx::Error) { verify.call("erx: root task: watchdog 10,60,60\n") }
  end

  def test_a_command_line_reaches_qemu_only_when_asked
    plan = { platform: PLATFORM, accel: 'tcg', image: '/image', serial: '/serial', hostlink: Erx::QemuPlan::NO_HOSTLINK }
    refute_includes Erx::QemuPlan.argv(**plan), '-append'
    assert_equal %w[-append erx.det=1], Erx::QemuPlan.argv(**plan, command_line: 'erx.det=1').last(2)
  end

  def test_the_manifest_line_must_carry_the_sources_numbers
    verify = checkpoint_verifier('root-manifest')
    source = PLATFORM.manifest_source(ROOT)
    memory, baseline = manifest_number(source, 'root_memory'), manifest_number(source, 'system_baseline')
    units = source.scan(/^unit /).size
    verify.call("erx: root task: manifest root_memory #{memory} baseline #{baseline} units #{units} pool pages 12 image 4096\n")
    assert_raises(Erx::Error) { verify.call("erx: root task: manifest root_memory 1 baseline #{baseline} units #{units} pool pages 12 image 4096\n") }
    assert_raises(Erx::Error) { verify.call("erx: root task: manifest root_memory #{memory} baseline 1 units #{units} pool pages 12 image 4096\n") }
    assert_raises(Erx::Error) { verify.call("erx: root task: manifest root_memory #{memory} baseline #{baseline} units #{units + 1} pool pages 12 image 4096\n") }
    assert_raises(Erx::Error) { verify.call("erx: root task: manifest root_memory #{memory} baseline #{baseline} units #{units} pool pages 12\n") }
  end

  # A boot of the development image at 256 MiB (the Apple M3 Max host, HVF, 1 guest CPU,
  # QEMU 11.1.3): its archive, and the pool pages and root image its root reported. It
  # kept 4,321,280 bytes besides the archive and the page index, 2,224,128 besides its
  # 2 MiB contiguous pool too, for the 1.25 MiB of devices' memory its manifest declares,
  # and 1,589,248 besides the 620 KiB bootstrap held for its kernel and sigma0.
  LOGGED_ARCHIVE = 0x2dfb000
  LOGGED_POOL_PAGES = 46_858
  LOGGED_IMAGE = 0x4dc000
  LOGGED_DMA_MEMORY = 1_310_720
  LOGGED_LOADED = 0x82000 + 0x19000
  # The machine that boot ran on: 256 MiB, of which Fiasco kept 16 MiB.
  LOGGED_MACHINE = DEVELOPMENT.with(memory_mib: 256)

  def kept_verifier(machine)
    Dir.mktmpdir('erx-kept-') do |directory|
      archive = File.join(directory, 'image.pack')
      File.open(archive, 'wb') { |file| file.truncate(LOGGED_ARCHIVE) }
      built = FakeArchiveBuilt.new(build_id: 'aa', index_hash: 'bb', flags: 1, test_code: false, archive: archive,
                                   report: { 'manifest' => { 'dma_memory' => LOGGED_DMA_MEMORY, 'boot_pin_rows' => 0 },
                                             'archive_room' => { 'loaded_bytes' => LOGGED_LOADED } })
      points = Erx::ProductionImage::Run.checkpoints(built, root: ROOT, watchdog: '1,30,600', cpus: 1,
                                                     manifest_source: PLATFORM.manifest_source(ROOT),
                                                     memory_mib: machine.memory_mib)
      assert_raises(Erx::Error) { Erx::ProductionImage::Run.kept_checkpoints(points.reject { |each| each.fetch(:name) == 'root-manifest' }, built: built, machine: machine) }
      Erx::ProductionImage::Run.kept_checkpoints(points, built: built, machine: machine)
                               .find { |each| each.fetch(:name) == 'root-manifest' }.fetch(:verify)
    end
  end
  FakeArchiveBuilt = Struct.new(:build_id, :index_hash, :flags, :test_code, :archive, :report, keyword_init: true)

  # The production image suite holds each boot to what the packer counts it keeps. The
  # seeded fault is a record whose root_withheld is a page less than that boot kept.
  def test_the_suite_refuses_a_boot_that_keeps_more_than_the_packer_counts
    source = PLATFORM.manifest_source(ROOT)
    line = "erx: root task: manifest root_memory #{manifest_number(source, 'root_memory')} baseline " \
           "#{manifest_number(source, 'system_baseline')} units #{source.scan(/^unit /).size} " \
           "pool pages #{LOGGED_POOL_PAGES} image #{LOGGED_IMAGE}\r\n"
    kept_verifier(LOGGED_MACHINE).call(line)
    short = Erx::Platform.new(name: PLATFORM.name, record: PLATFORM.record.merge('root_withheld' => 1_589_248 - 4096))
    error = assert_raises(Erx::Error) { kept_verifier(LOGGED_MACHINE.with(platform: short)).call(line) }
    assert_match(/the boot kept 6418432 bytes besides the archive, 4096 more than .*root_withheld 1585152 is too small/, error.message)
    refute_kind_of Erx::Manifest::Invalid, error
    assert_raises(Erx::Error) { kept_verifier(DEVELOPMENT).call(line.sub("pool pages #{LOGGED_POOL_PAGES}", 'pool pages 99999999')) }
  end

  # A build/production-image that links out of the tree is refused before
  # anything is removed, so the harness never deletes what the link names.
  def test_an_image_directory_through_a_link_is_refused_before_removal
    Dir.mktmpdir('erx-image-clear-') do |scratch|
      tree = File.join(scratch, 'tree')
      outside = File.join(scratch, 'outside')
      FileUtils.mkdir_p([File.join(tree, 'build'), File.join(outside, 'boot')])
      File.write(File.join(outside, 'boot', 'keep'), 'not the tree')
      File.symlink(outside, File.join(tree, 'build/production-image'))
      run = Erx::ProductionImage::Run.new(root: tree, runner: Object.new, platform: PLATFORM)
      assert_raises(Erx::Error) { run.send(:image, nil) }
      assert File.file?(File.join(outside, 'boot', 'keep'))
      assert_raises(Erx::Error) do
        Erx::ProductionImage.clear_directory(root: tree, path: File.join(tree, 'build/production-image/interactive'))
      end
      assert_raises(Erx::Error) { Erx::ProductionImage.clear_directory(root: tree, path: tree) }
      assert File.directory?(File.join(tree, 'build'))
    end
  end

  # TCG runs only the smoke: asked for the whole matrix, the run refuses before it builds.
  def test_the_whole_matrix_refuses_tcg
    run = Erx::ProductionImage::Run.allocate.tap { |instance| instance.instance_variable_set(:@root, ROOT) }
    error = assert_raises(Erx::Error) { run.call(accels: %w[hvf tcg]) }
    assert_match(/TCG runs only the smoke/, error.message)
    assert_raises(Erx::Error) { run.call(accels: %w[kvm]) }
  end

  private

  def manifest_number(text, field) = Integer(text[/^  #{field} ([0-9]+)$/, 1], 10)

  def refusal_machine = DEVELOPMENT.refusal(root_memory: manifest_number(PLATFORM.manifest_source(ROOT), 'root_memory'))
end
