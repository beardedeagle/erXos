# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require_relative '../../tools/lib/erx/platform'
require_relative '../../tools/lib/erx/production_image'
require_relative '../../tools/lib/erx/qemu'

# The platform record as every tool that builds or boots an image takes it (Erx::Platform):
# its RAM numbers, the refusal of a record that lacks one, and what is derived from them.
class PlatformTest < Minitest::Test
  ROOT = File.expand_path('../..', __dir__)
  VIRT = Erx::Platform.development(ROOT)
  # A tree with QEMU virt's memory node, as dtc prints it.
  MEMORY_TREE = <<~DTS
    /dts-v1/;

    / {
    \tmemory@40000000 {
    \t\treg = <0x00 0x40000000 0x00 0x10000000>;
    \t\tdevice_type = "memory";
    \t};
    };
  DTS

  def record(**changes) = VIRT.record.merge(changes.transform_keys(&:to_s))

  def test_the_development_record_states_virts_ram
    assert_equal 'qemu-virt', VIRT.name
    assert_equal 0x4000_0000, VIRT.ram_first
    assert_equal [768, 48 << 20], [VIRT.memory_mib, VIRT.record.fetch('fiasco_reserve')]
    assert_equal 'config/manifest/qemu-virt-development.txt', VIRT.manifest_path
    assert File.file?(File.join(ROOT, VIRT.manifest_path))
    assert_equal %w[web display usb pcie media], VIRT.record.fetch('site_leaves_out')
  end

  # Each board's development manifest is the common part followed by the board's own; the
  # board's part is no manifest alone, and the reader takes the two together (it refuses
  # a record written in both, so no board repeats a common record).
  def test_a_boards_manifest_is_the_common_part_then_its_own
    common = File.binread(File.join(ROOT, Erx::Platform::COMMON_MANIFEST_PATH))
    %w[qemu-virt raspi4b].each do |board|
      platform = Erx::Platform.load(root: ROOT, name: board)
      part = File.binread(File.join(ROOT, platform.manifest_path))
      assert_equal common + part, platform.manifest_source(ROOT), board
      assert_raises(Erx::Error, board) { Erx::Manifest::Frontend.read(part) }
      assert_equal board, Erx::Manifest::Frontend.read(platform.manifest_source(ROOT)).machine.properties.fetch('platform').first.value
    end
  end

  # The site manifest is the development manifest without its apps row and with the
  # domains site_leaves_out names taken out, in order, and keep keeps one of them in; it
  # keeps nothing the site does not leave out.
  def test_the_site_manifest_is_made_from_the_development_manifest
    assert_match(/^apps$/, VIRT.manifest_source(ROOT))
    development = Erx::Manifest::Edit.without_apps(VIRT.manifest_source(ROOT))
    without = ->(source, domain) { Erx::Manifest::Edit.without_domain(source, domain, units: VIRT.record.fetch('units')) }
    assert_equal %w[web display usb pcie media].reduce(development, &without), VIRT.site_manifest_source(ROOT)
    assert_equal %w[web usb pcie media].reduce(development, &without), VIRT.site_manifest_source(ROOT, keep: %w[display])
    assert_raises(Erx::Error) { VIRT.site_manifest_source(ROOT, keep: %w[storage]) }
    site = VIRT.site_manifest_source(ROOT)
    ['domain storage', 'domain network', 'unit block', 'unit net', 'facet data', 'facet net'].each do |header|
      assert_match(/^#{header}$/, site, 'the site keeps every record of the domains it does not leave out')
    end
  end

  # Only a board the website boots has a site manifest; another board's is refused by
  # name, never replaced with its development manifest; a site_leaves_out that is not a
  # list of domain names is refused when the record is loaded.
# A bench set's arm_freq is the sustained level of the CPU clock the firmware's arm clock
# sets (docs/design-frequency.md, "CPU clocks and levels"): 1500 MHz on the Pi 4, and the
# lower level on a record whose sustained level is the lower one, so the clock is never
# taken from the highest level; virt has none.
def test_a_bench_clock_is_the_arm_clock_s_sustained_level
  pi = Erx::Platform.load(root: ROOT, name: 'raspi4b')
  assert_equal 1_500_000_000, pi.arm_clock_hz
  lower = pi.record.merge('cpu_clocks' => pi.record.fetch('cpu_clocks').map { |clock| clock.merge('sustained' => 600) })
  assert_equal 600_000_000, Erx::Platform.new(name: 'raspi4b', record: lower).arm_clock_hz
  assert_nil VIRT.arm_clock_hz
end

  def test_a_board_without_a_site_manifest_is_refused_on_use
    without = Erx::Platform.new(name: 'qemu-virt', record: VIRT.record.reject { |key, _value| key == 'site_leaves_out' })
    error = assert_raises(Erx::Error) { without.site_manifest_source(ROOT) }
    assert_equal "the qemu-virt board's record config/platforms/qemu-virt.json has no site_leaves_out, " \
                 'so no website image or medium boot', error.message
    [nil, 'web', ['Web'], [1], [], %w[web web]].each do |leaves_out|
      assert_raises(Erx::Error, leaves_out.inspect) { Erx::Platform.new(name: 'qemu-virt', record: record(site_leaves_out: leaves_out)) }
    end
  end

  def test_a_record_without_a_ram_number_is_refused_by_name
    %w[ram_first ram_bytes fiasco_reserve].each do |field|
      without = VIRT.record.reject { |key, _value| key == field }
      error = assert_raises(Erx::Error) { Erx::Platform.new(name: 'qemu-virt', record: without) }
      assert_equal "config/platforms/qemu-virt.json: no #{field}", error.message
    end
  end

  # Fiasco keeps 6% of RAM, at most 3328 MiB, rounded up to its 2 MiB superpage: on
  # virt's 768 MiB 46.08 MiB rounds up to 48, on the smallest Pi 4's 948 MiB 56.88 to 58,
  # on 2 GiB 122.88 to 124, and past about 55 GiB the cap holds.
  def test_fiasco_keeps_six_per_cent_of_ram_on_superpages
    { 112 => 8, 256 => 16, 512 => 32, 640 => 40, 704 => 44, 768 => 48, 896 => 54, 948 => 58, 2048 => 124, 65_536 => 3328 }.each do |ram_mib, reserve_mib|
      assert_equal reserve_mib << 20, Erx::Platform.fiasco_reserve(ram_mib << 20), "#{ram_mib} MiB"
    end
  end

  # A record whose fiasco_reserve is not Fiasco's rule on its RAM is refused, by name.
  def test_a_reserve_other_than_fiascos_rule_is_refused
    [46, 50].each do |mib|
      error = assert_raises(Erx::Error) { Erx::Platform.new(name: 'qemu-virt', record: record(fiasco_reserve: mib << 20)) }
      assert_equal "config/platforms/qemu-virt.json: fiasco_reserve must be Fiasco's kernel memory on ram_bytes, 48 MiB",
                   error.message
    end
  end

  def test_a_ram_number_that_is_not_whole_mib_is_refused
    [{ ram_first: 0x4000_1000 }, { ram_first: -(1 << 20) }, { ram_first: '1073741824' }, { ram_bytes: 0 },
     { fiasco_reserve: 4096 }].each do |change|
      assert_raises(Erx::Error, change.inspect) { Erx::Platform.new(name: 'qemu-virt', record: record(**change)) }
    end
  end

  # root_withheld is in bytes, not MiB: QEMU virt's is 1.875 MiB. A record without one, or
  # with one that is not a positive number of bytes, is refused.
  def test_root_withheld_is_a_positive_number_of_bytes
    assert_equal 1_966_080, VIRT.root_withheld
    without = VIRT.record.reject { |key, _value| key == 'root_withheld' }
    assert_equal 'config/platforms/qemu-virt.json: no root_withheld',
                 assert_raises(Erx::Error) { Erx::Platform.new(name: 'qemu-virt', record: without) }.message
    [0, -4096, '1966080', 1.875].each do |withheld|
      assert_raises(Erx::Error, withheld.inspect) { Erx::Platform.new(name: 'qemu-virt', record: record(root_withheld: withheld)) }
    end
  end

  def test_a_record_of_another_name_or_without_units_is_refused
    assert_raises(Erx::Error) { Erx::Platform.new(name: 'qemu-virt', record: record(name: 'raspi4b')) }
    assert_raises(Erx::Error) { Erx::Platform.new(name: 'qemu-virt', record: record(units: {})) }
    assert_raises(Erx::Error) { Erx::Platform.load(root: ROOT, name: '../platforms/qemu-virt') }
    Dir.mktmpdir { |root| assert_match(/no platform record/, assert_raises(Erx::Error) { Erx::Platform.load(root: root, name: 'qemu-virt') }.message) }
  end

  # The root's place counts from the record's ram_first: a board with RAM at 0, as the
  # Raspberry Pi 4's, places the development root 64 MiB from 0.
  def test_the_roots_place_counts_from_the_records_ram
    assert_equal 0x4000_0000 + (64 << 20), Erx::ProductionImage::Machine.development(VIRT).root_address
    low = Erx::Platform.new(name: 'qemu-virt', record: record(ram_first: 0))
    assert_equal 64 << 20, Erx::ProductionImage::Machine.development(low).root_address
    assert_equal Erx::NativeRoot.development_place(low), Erx::ProductionImage::Machine.development(low).root_address
  end

  def test_a_machine_is_on_a_platform
    assert_raises(Erx::Error) { Erx::ProductionImage::Machine.development(VIRT).with(platform: VIRT.record) }
  end

  def test_qemu_takes_the_machine_line_from_the_platform
    assert_equal 'virt-11.1,gic-version=3', Erx::QemuPlan.machine_line(VIRT, accel: 'hvf', deterministic: false)
    assert_equal 'virt-11.1,gic-version=3,msi=gicv2m,dtb-randomness=off',
                 Erx::QemuPlan.machine_line(VIRT, accel: 'tcg', deterministic: true)
    other = Data.define(:name).new(name: 'qemu-virt')
    assert_raises(Erx::Error) { Erx::QemuPlan.machine_line(other, accel: 'tcg', deterministic: false) }
  end

  def test_a_board_qemu_has_no_machine_for_is_refused
    board = Erx::Platform.new(name: 'no-such-board', record: record(name: 'no-such-board'))
    assert_match(/no machine for platform no-such-board/,
                 assert_raises(Erx::Error) { Erx::QemuPlan.machine_line(board, accel: 'tcg', deterministic: false) }.message)
  end

  # The seeded fault the device tree check exists for: a record whose RAM base is not the
  # tree's is refused, as is a tree with no memory node to hold it to.
  def test_a_ram_base_the_tree_does_not_give_is_named
    assert_empty Erx::ProductionImage.device_path_problems(record(units: []), MEMORY_TREE)
    assert_equal ["ram_first 0 differs from the tree's RAM base 0x40000000"],
                 Erx::ProductionImage.device_path_problems(record(ram_first: 0, units: []), MEMORY_TREE)
    assert_equal ['the device tree has no memory node with a readable reg'],
                 Erx::ProductionImage.device_path_problems(record(units: []), MEMORY_TREE.sub('memory@40000000', 'ram@40000000'))
  end
end
