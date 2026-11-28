# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'fileutils'
require 'minitest/autorun'
require 'tmpdir'
require_relative '../../tools/lib/erx/raspi4b_shell'

# The tree the tcg-4cpu cell boots and the cells its firmware stand-in writes
# (Raspi4bFirmwareFb). The program writes the model's screen at addresses fixed when it is
# compiled, so they must be the placeholders' addresses in the tree QEMU loads. Any edit
# made to the tree after the program is compiled, such as the command line every model boot
# carries in /chosen/bootargs, moves the cells, and the program then writes the screen over
# other bytes of the tree: bootstrap finds no tree it can read and prints nothing.
#
# The test drives the cell's own private path (Raspi4bShell#screen_boot) up to QEMU, since
# the order of the tree's edits along that path is what it checks.
class Raspi4bScreenTreeTest < Minitest::Test
  FB = Erx::Raspi4bFirmwareFb
  MODEL = <<~DTS
    /dts-v1/;
    / {
      #address-cells = <2>;
      #size-cells = <1>;
      chosen {
        stdout-path = "serial1:115200n8";
      };
    };
  DTS

  # Runs fdtput, since the tree's bytes are what the test compares, and only records the
  # compiler's and linker's argument vectors.
  class TreeRunner
    attr_reader :argvs

    def initialize = @argvs = []

    def run(argv, name:, deadline:)
      @argvs << argv
      system('gtimeout', '-k', '5', deadline.to_s, *argv, in: File::NULL, exception: true) if argv.first == 'fdtput'
    end
  end

  # Stands in for QEMU: records what the boot would load, then ends the cell.
  class Booted < StandardError
    attr_reader :options

    def initialize(options)
      @options = options
      super('booted')
    end
  end

  class RecordingQemu
    def run(**options) = raise(Booted, options)
  end

  def test_the_firmware_writes_the_cells_of_the_tree_qemu_loads
    runner = TreeRunner.new
    # A short root, so the cell's QMP socket path fits a socket address.
    Dir.mktmpdir('r4', '/tmp') do |root|
      tree = File.binread(boot_screen(root, runner).fetch(:dtb))
      expected = FB.defines(FB.cell_addresses(tree, load: Erx::QemuPlan::MACHINES.fetch('raspi4b').loads.dtb))
      compiled = runner.argvs.find { |argv| argv.include?('-c') && argv.any? { |word| word.start_with?('-DFB_') } }
      refute_nil compiled, 'the stand-in program was never compiled'
      assert_equal expected.sort, compiled.select { |word| word.start_with?('-DFB_') }.sort
      assert_includes tree, Erx::Raspi4bShell.model_line(nil)
    end
  end

  private

  # The options the cell's boot hands QEMU.
  def boot_screen(root, runner)
    platform = Erx::Platform.send(:record_path, 'raspi4b')
    FileUtils.mkdir_p(File.dirname(File.join(root, platform)))
    FileUtils.cp(File.expand_path("../../#{platform}", __dir__), File.join(root, platform))
    shell = Erx::Raspi4bShell.new(root: root, runner: runner, compiler: 'clang', linker: 'ld.lld')
    with_qemu(RecordingQemu.new) { shell.send(:screen_boot, inputs(root)) }
    flunk 'the cell never reached QEMU'
  rescue Booted => e
    e.options
  end

  # The model's tree, and an image and a stub small enough for the loads.
  def inputs(root)
    dts = File.join(root, 'model.dts')
    dtb = File.join(root, 'model.dtb')
    File.write(dts, MODEL)
    system('gtimeout', '-k', '5', '30', 'dtc', '-q', '-I', 'dts', '-O', 'dtb', '-o', dtb, dts, in: File::NULL, exception: true)
    image = File.join(root, 'image')
    stub = File.join(root, 'stub')
    [image, stub].each { |path| File.binwrite(path, "\x00".b * 16) }
    { image: image, stub: stub, dtb: dtb }
  end

  # Erx::Qemu.new answers qemu for the block's duration; Erx::Qemu has no new of its own,
  # so removing the singleton method restores Class#new.
  def with_qemu(qemu)
    Erx::Qemu.define_singleton_method(:new) { |**| qemu }
    begin
      yield
    ensure
      Erx::Qemu.singleton_class.remove_method(:new)
    end
  end
end
