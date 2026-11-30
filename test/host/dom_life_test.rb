# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true
# erx-gate: sanitizers

require 'fileutils'
require 'minitest/autorun'
require 'tmpdir'
require_relative '../../tools/lib/erx/runner'
require_relative '../fixtures/generated_tree'

# Judges the domain library's core after creation (liberx/system/dom_life.c)
# through its host driver, test/fixtures/dom_life_driver.c
# (docs/design-system.md, "Introducing two domains" and "Ending a domain").
# Bounds: one connection failed at every step and undone against the
# driver's own model of who pays for what, then disconnected whole; every
# refusal and result of connect, disconnect, retire and stop; the record
# step over each kind of record and record state; seeded plans that break
# the one-installer and reader-pays rules; and mutants, each judged by the
# line its seed must change.
class DomLifeTest < Minitest::Test
  LIFE = 'liberx/system/dom_life.c'
  CORE = 'liberx/system/dom_core.c'
  EINVAL = -1
  ELIMIT = -7
  EBUSY = -8
  CRASH = -9_223_372_036_854_775_804
  NOTHREAD = -9_223_372_036_854_775_805
  # Kinds: teardown 1 disconnect, 2 destroy, 3 retire; action 0 drop, 1 stop,
  # 2 end; end 1 halt, 2 crash, 3 fault, 4 stopped.
  DROP = '0 kind=0'

  # Two carves, two sides, two bells, three installs into each party.
  LINK_STEPS = %w[CARVE CARVE MEM MEM BELL BELL INSTALL INSTALL INSTALL INSTALL INSTALL INSTALL].freeze
  # The same with the pixel area made after the bells and installed into each party.
  AREA_STEPS = (LINK_STEPS[0, 6] + %w[MEM] + LINK_STEPS[6..] + %w[INSTALL INSTALL]).freeze

  # The side a reads is b's, 64 KiB of data plus its two pages, and a's bell:
  # a's child; b reads 16 KiB.
  CASES = {
    'connect_ok' => '0 number=20 row=2 slots=0,1 labels=2,4 children=77824,28672',
    'connect_same' => EINVAL, 'connect_unknown' => EINVAL, 'connect_system' => EINVAL,
    'connect_ended' => EINVAL, 'connect_building' => EINVAL, 'connect_lane_odd' => EINVAL,
    'connect_lane_zero' => EINVAL, 'connect_lane_large' => EINVAL,
    'connect_quota' => ELIMIT, 'connect_quota_closing' => ELIMIT, 'connect_table_full' => ELIMIT,
    'connect_numbers_spent' => ELIMIT, 'connect_labels_spent' => ELIMIT,
    'connect_labels_last' => '0 number=20 row=2 slots=0,1 labels=2147483647,4 children=77824,77824',
    'connect_labels_unset' => ELIMIT,
    # A pixel area: whole pages, charged with the side its reader reads to
    # that reader's child, written by the other party and read by the reader.
    'area_a_reads' => '0 reader=5 children=86016,28672 mem=B,a,8192 install=a,r install=b,rw recorded=5',
    'area_b_reads' => '0 reader=6 children=77824,36864 mem=A,b,8192 install=a,rw install=b,r recorded=6',
    'area_one_page' => '0 reader=5 children=81920,28672 mem=B,a,4096 install=a,r install=b,rw recorded=5',
    'area_unaligned' => EINVAL, 'area_half_page' => EINVAL, 'area_no_reader' => EINVAL,
    'area_third_reader' => EINVAL, 'area_reader_alone' => EINVAL, 'area_child_wraps' => EINVAL,
    # erx_dom_link_record: row 2, the parties' labels and the next number after it.
    'record_ok' => '0 row=20,5,6 labels=2,4 next=21', 'record_then_quota' => ELIMIT,
    'record_twice' => '-1 row=20,5,6 labels=2,4 next=21',
    'record_stale_slot' => '-1 row=0,0,0 labels=1,3 next=20',
    'record_not_next' => '-1 row=0,0,0 labels=1,3 next=21',
    'record_row_out' => '-1 row=0,0,0 labels=1,3 next=20',
    'record_last_number' => '0 row=4294967295,5,6 labels=2,4 next=0',
    'disconnect_system' => '0 kind=1 index=0 destroy=511',
    'disconnect_pair' => '0 kind=1 index=3 destroy=521,621',
    'disconnect_zero' => EINVAL, 'disconnect_unknown' => EINVAL,
    'retire_ok' => '0 kind=3 index=2 destroy=702',
    'retire_running' => EINVAL, 'retire_unknown' => EINVAL, 'retire_zero' => EINVAL,
    'retire_busy_system' => EBUSY,
    # A survivor holds row 9 with 7: the retire destroys the crash area and
    # moves the outer budget to remains row 0, which the last row's disconnect
    # destroys with it.
    'retire_held' => '0 kind=3 index=2 destroy=703 remains=0',
    'retire_held_record' => 'principal=0,8192 remains=7,702,8192;0,0,0 record7=0 row9=9',
    'disconnect_last' => '0 kind=1 index=2 destroy=521,721 remains=0',
    'disconnect_last_record' => 'principal=0,0 remains=0,0,0;0,0,0 record7=0 row9=0',
    'disconnect_named' => '0 kind=1 index=2 destroy=521,721', 'disconnect_unheld' => EINVAL,
    'disconnect_both' => '0 kind=1 index=2 destroy=721,1121 remains=0,3',
    'disconnect_both_record' => 'principal=1,0 remains=0,0,0;0,0,0 record7=0 row9=0',
    'retire_remains_full' => EINVAL
  }.freeze

  ACTS = {
    'stop_ok' => '0 kind=1 slot=0 status=3 end=4,0',
    'stop_crash_status' => "0 kind=1 slot=1 status=#{CRASH} end=4,0",
    'stop_ended' => EINVAL, 'stop_building' => EINVAL, 'stop_unknown' => EINVAL,
    'stop_parent_status' => EINVAL, 'stop_released_status' => EINVAL, 'stop_nothread_status' => EINVAL,
    'fault_running' => "0 kind=1 slot=0 status=#{CRASH} end=3,1 fault=1,0,0,0",
    'exit_halt' => '0 kind=2 slot=0 status=0 end=1,0 teardown=2,0,501',
    'exit_halt_status' => '0 kind=2 slot=1 status=0 end=1,42 teardown=2,1,601',
    'exit_nothread' => "0 kind=2 slot=0 status=0 end=1,#{NOTHREAD} teardown=2,0,501",
    'exit_crash' => '0 kind=2 slot=0 status=0 end=2,0 teardown=2,0,501',
    'exit_library_unnoted' => '0 kind=2 slot=0 status=0 end=4,0 teardown=2,0,501',
    'exit_ended' => DROP, 'fault_ended' => DROP, 'exit_building' => DROP, 'exit_unknown' => DROP,
    'exit_system' => DROP, 'exit_wide_label' => DROP,
    'stop_again' => DROP, 'fault_stopping' => DROP,
    'exit_fault_noted' => '0 kind=2 slot=0 status=0 end=3,3 teardown=2,0,501',
    'exit_stopped' => '0 kind=2 slot=1 status=0 end=4,0 teardown=2,1,601',
    'exit_fault_unknown_stopper' => '0 kind=2 slot=0 status=0 end=3,3 teardown=2,0,501',
    'exit_halt_first' => '0 kind=2 slot=0 status=0 end=1,2 teardown=2,0,501',
    'exit_crash_first' => '0 kind=2 slot=1 status=0 end=2,0 teardown=2,1,601',
    # The fault record that stopped 5 rides its STOP and its end, location and all.
    'fault_located' => "0 kind=1 slot=0 status=#{CRASH} end=3,7 fault=7,0xbf000002,0,0x40002cd4c4",
    'fault_located_again' => DROP,
    'exit_fault_located' => '0 kind=2 slot=0 status=0 end=3,7 teardown=2,0,501 fault=7,0xbf000002,0,0x40002cd4c4',
    'exit_halt_after_fault' => '0 kind=2 slot=0 status=0 end=1,2 teardown=2,0,501'
  }.freeze

# A unit's give: the unconfined transport 0's unit and the confined device 1's,
# each kept, busy, refused or full; and device 2 in device 0's unit, whose give
# makes one window per page run and one IRQ object per line of the two
# (docs/design-shared-devices.md, "The unit rule").
UNCONFINED_FIRST = 'RESOURCE,WINDOW,IRQ,CONTIGUOUS,INSTALL,INSTALL,INSTALL'
# Devices 0 and 2, both driven: two resources, the windows and lines, device 0's
# memory, and an install of each but the resources.
TWO_DRIVEN = lambda do |windows:, lines:|
  ['RESOURCE', 'RESOURCE', *['WINDOW'] * windows, *['IRQ'] * lines, 'CONTIGUOUS',
   *['INSTALL'] * (windows + lines + 1)].join(',')
end
KINDLESS_SECOND = 'RESOURCE,RESOURCE,WINDOW,IRQ,CONTIGUOUS,INSTALL,INSTALL,INSTALL'
UNCONFINED_KEPT = 'RESOURCE,WINDOW,IRQ,INSTALL,INSTALL,INSTALL'
FULL = ['RESOURCE', *['WINDOW'] * 8, *['IRQ'] * 8, 'DMA', *['INSTALL'] * 17].join(',')
DEVICES = {
  'dev_unconfined_first' => "0 slot=4 steps=#{UNCONFINED_FIRST} undo=3",
  'dev_confined' => '0 slot=4 steps=RESOURCE,WINDOW,WINDOW,IRQ,IRQ,DMA,INSTALL,INSTALL,INSTALL,INSTALL,INSTALL undo=6',
  'dev_unconfined_kept' => "0 slot=4 steps=#{UNCONFINED_KEPT} undo=3",
  'dev_holder_ended' => "0 slot=4 steps=#{UNCONFINED_KEPT} undo=3",
  'dev_holder_retired' => "0 slot=4 steps=#{UNCONFINED_KEPT} undo=3",
  'dev_adjacent' => "0 slot=4 steps=#{UNCONFINED_FIRST} undo=3",
  'dev_no_memory' => '0 slot=4 steps=RESOURCE,WINDOW,IRQ,INSTALL,INSTALL undo=3',
  'dev_full' => "0 slot=4 steps=#{FULL} undo=18",
  'dev_unit_shared_line' => "0 steps=#{TWO_DRIVEN.call(windows: 2, lines: 1)} " \
                            'windows=0xa003000+0x1000,0xa005000+0x1000 devices=0:0@0:0:1,2:1@0:0:1',
  'dev_unit_other_line' => "0 steps=#{TWO_DRIVEN.call(windows: 2, lines: 2)} " \
                           'windows=0xa003000+0x1000,0xa005000+0x1000 devices=0:0@0:0:0,2:1@0:1:0',
  'dev_unit_shared_page' => "0 steps=#{TWO_DRIVEN.call(windows: 1, lines: 2)} " \
                            'windows=0xa003000+0x1000 devices=0:0@0:0:0,2:0@0x200:1:0',
  'dev_unit_run' => "0 steps=#{TWO_DRIVEN.call(windows: 1, lines: 2)} " \
                    'windows=0xa003000+0x2000 devices=0:0@0:0:0,2:0@0x1000:1:0',
  'dev_unit_overlap' => "0 steps=#{TWO_DRIVEN.call(windows: 1, lines: 2)} " \
                        'windows=0xa002000+0x2000 devices=0:0@0x1000:0:0,2:0@0:1:0',
  'dev_unit_other_unit' => "0 steps=#{UNCONFINED_FIRST} windows=0xa003000+0x1000 devices=0:0@0:0:0",
  'dev_unit_lines_over' => ELIMIT,
  'dev_kindless_second' => "0 steps=#{KINDLESS_SECOND} windows=0xa003000+0x1000 devices=0:0@0:0:1,2:-@0:-:0",
  'dev_kindless_alone' => "0 steps=#{KINDLESS_SECOND} windows=0xa003000+0x1000 devices=0:0@0:0:0,2:-@0:-:0",
  'dev_kindless_memory' => "0 steps=#{KINDLESS_SECOND} windows=0xa003000+0x1000 devices=0:0@0:0:0,2:-@0:-:0",
  'dev_kindless_page' => "0 steps=#{KINDLESS_SECOND} windows=0xa003000+0x1000 devices=0:0@0:0:0,2:-@0:-:0",
  'dev_kindless_unit' => '0 steps=RESOURCE,RESOURCE windows= devices=0:-@0:-:0,2:-@0:-:0',
  'dev_framebuffer_placed' => '0 slot=4 steps=RESOURCE,WINDOW,INSTALL undo=2',
  'dev_busy' => EBUSY, 'dev_busy_self' => EBUSY,
  'dev_unknown_domain' => EINVAL, 'dev_ended_domain' => EINVAL, 'dev_building_domain' => EINVAL,
  'dev_index_past' => EINVAL, 'dev_overlap' => EINVAL, 'dev_overlap_wrapping' => EINVAL,
  'dev_ranges_over' => EINVAL, 'dev_lines_over' => EINVAL, 'dev_registers_past_window' => EINVAL, 'dev_range_unaligned' => EINVAL,
  'dev_range_empty' => EINVAL, 'dev_range_wraps' => EINVAL, 'dev_confined_memory' => EINVAL,
  'dev_memory_unaligned' => EINVAL,
  'dev_wrong_holder' => EINVAL, 'dev_system_device' => EINVAL, 'dev_requested_domain' => EINVAL,
  'dev_requested_domain_row' => EINVAL
}.freeze

  SEEDED = %w[foreign_gate creation_object extra_right peer_side_writable creation_space writer_pays
              child_from_peer child_from_principal bell_on_peer_group bell_label_zero bell_label_split
              out_of_order made_twice too_many obj_range same_party number_zero
              area_writer_pays area_reader_unset area_reader_writer area_reader_writable area_twice area_unaligned
              dev_gate dev_install_resource dev_install_unmade dev_window_phys dev_foreign_space
              dev_resource_not_root dev_window_system_pays dev_memory_holder_pays dev_window_unaligned
              dev_window_meets dev_out_of_order dev_dma_and_memory dev_system_holder dev_too_many
              dev_kept_not_last dev_record_index dev_line_unmade dev_offset_outside
              dev_resource_unmade dev_window_elsewhere dev_install_twice dev_kindless_dma
              pci_line_apart pci_msi_for_intx pci_line_for_msi].freeze

  # PCIe functions' gives (docs/design-pcie.md, "The catalogue and gives"): qemu-xhci
  # behind an open bridge, by MSI, MSI-X or polled, and the VL805 behind a closed one, by
  # its row's line; a BAR outside its bridge's windows refuses the give, and a function its
  # catalogue does not give, or whose identity or pin is not its row's, is held with
  # nothing but its resource.
  PCI_HELD = '0 route=0 steps=RESOURCE'
  PCI_MESSAGE = 'steps=RESOURCE,WINDOW,MSI,CONTIGUOUS,INSTALL,INSTALL,INSTALL window=0x10000000+0x4000'
  PCIS = {
  'xhci' => "0 route=1 #{PCI_MESSAGE}",
  'xhci_msix' => "0 route=2 #{PCI_MESSAGE}",
  'xhci_mask_unplaced' => "0 route=2 #{PCI_MESSAGE}",
  'xhci_polled' => '0 route=0 steps=RESOURCE,WINDOW,CONTIGUOUS,INSTALL,INSTALL window=0x10000000+0x4000',
  'vl805' => '0 route=3 steps=RESOURCE,WINDOW,IRQ,CONTIGUOUS,INSTALL,INSTALL,INSTALL window=0x600000000+0x1000',
  'bar_outside' => EINVAL, 'bar_below' => EINVAL,
  'unconfirmed' => PCI_HELD, 'identity' => PCI_HELD, 'wrong_pin' => PCI_HELD, 'place_unlisted' => PCI_HELD,
  'firmware_lost' => PCI_HELD, 'no_catalogue' => PCI_HELD
  }.freeze

  # One-line edits of the domain core, each with the driver line it must change.
  CORE_MUTANTS = {
  'an install run crosses spaces' => ['steps[run].target == steps[0].target)', '1)', 'passes link '],
  'a bar is given outside its bridge windows' =>
    ["if (window->size == 0 || (window->flags & ERX_PCIE_WINDOW_IO) != 0 || bar->address < window->pci ||\n" \
     "\t\t    bar->address - window->pci > window->size || span > window->size - (bar->address - window->pci))",
     'if (window->size == 0 || (window->flags & ERX_PCIE_WINDOW_IO) != 0)', 'pci bar_outside ']
  }.freeze

  # One-line edits of the core, each with the driver line it must change.
  MUTANTS = {
    'a shared line made twice' =>
      ['if (found == *nlines) {', 'if (true) {', 'dev dev_unit_shared_line '],
    'abutting pages windowed apart' =>
      ['if (runs[at].base > end || base > run_end) {', 'if (runs[at].base >= end || base >= run_end) {',
       'dev dev_unit_run '],
    'a shared page refused within a unit' =>
      ['if (other->unit == mine->unit)', 'if (each == index)', 'dev dev_unit_shared_page '],
    'a driven window kept off the page of a device of no kind' =>
      ['if (other->unit == mine->unit)', 'if (other->unit == mine->unit && erx_dom_entry_driven(other))',
       'dev dev_kindless_page '],
    'a window given to a device of no kind' =>
      ["if (!device->driven)\n\t\t\tcontinue;\n\t\tif (device->nranges",
       "if (false)\n\t\t\tcontinue;\n\t\tif (device->nranges", 'dev dev_kindless_second '],
    'a line object no driven device reads' =>
      ["if (!device->driven || (device->pci && device->route != ERX_PCIE_ROUTE_INTX))\n\t\t\tcontinue;",
       "if (device->pci && device->route != ERX_PCIE_ROUTE_INTX)\n\t\t\tcontinue;", 'dev dev_kindless_unit '],
    'memory given to a device of no kind' =>
      ["if (!draft.devices[d].driven)\n\t\t\tcontinue;\n\t\tkept[d]", "if (false)\n\t\t\tcontinue;\n\t\tkept[d]",
       'dev dev_kindless_memory '],
    'registers past their window' =>
      ['offset >= run->size || end > run->size)', 'offset >= run->size)', 'dev dev_registers_past_window '],
    'the check takes a window step\'s base on trust' =>
      ['step->base != layout.runs[w].base ||', '', 'seeded dev_window_elsewhere '],
    'the check lets an object be installed twice' =>
      ['else if (installed[step->obj])', 'else if (false)', 'seeded dev_install_twice '],
    'the check makes objects from a device of no kind' =>
      ["made[step->target] &&\n\t    plan->devices[d].driven;", 'made[step->target];', 'seeded dev_kindless_dma '],
    'an area charged to its writer' =>
      [".budget = area_reader == b ? ERX_DOM_OBJ_LINK_BUDGET_B :\n\t\t    ERX_DOM_OBJ_LINK_BUDGET_A",
       ".budget = area_reader == b ? ERX_DOM_OBJ_LINK_BUDGET_A :\n\t\t    ERX_DOM_OBJ_LINK_BUDGET_B",
       'case area_a_reads '],
    'the check takes an area off a page boundary' =>
      ["(obj == ERX_DOM_OBJ_AREA_B && !made[ERX_DOM_OBJ_AREA_A] &&\n\t\t    step->size % ERX_PAGE_SIZE == 0 &&",
       "(obj == ERX_DOM_OBJ_AREA_B && !made[ERX_DOM_OBJ_AREA_A] &&", 'seeded area_unaligned '],
    'two areas in one connection' =>
      ["(obj == ERX_DOM_OBJ_AREA_A && !made[ERX_DOM_OBJ_AREA_B] &&", "(obj == ERX_DOM_OBJ_AREA_A &&",
       'seeded area_twice '],
    'an area reader nobody checks' =>
      ["made[ERX_DOM_OBJ_AREA_B] ? plan->a : 0))\n\t\treturn (ERX_EINVAL);",
       "made[ERX_DOM_OBJ_AREA_B] ? plan->a : 0) && false)\n\t\treturn (ERX_EINVAL);",
       'seeded area_reader_writer '],
    'quota counts the system connection' =>
      ['if (row->number != 0 && row->a != ERX_SYSTEM_DOMAIN_ID &&', 'if (row->number != 0 &&', 'case connect_ok '],
    'side charged to the writer' =>
      ['.budget = ERX_DOM_OBJ_LINK_BUDGET_A, .size = side_b };',
       '.budget = ERX_DOM_OBJ_LINK_BUDGET_B, .size = side_b };', 'case connect_ok '],
    'retire ignores the system connection' =>
      ['row->a == ERX_SYSTEM_DOMAIN_ID && row->b == id)', 'row->a == ERX_SYSTEM_DOMAIN_ID && row->b == 0)',
       'case retire_busy_system '],
    'retire destroys the outer budget a survivor maps' =>
      ['if (life_rows_naming(view, id) == 0) {', 'if (life_rows_naming(view, id) <= 1) {', 'case retire_held '],
    'remains outlive their last connection' =>
      ['life_rows_naming(view, id) != 1)', 'life_rows_naming(view, id) != 0)', 'case disconnect_last '],
    'a retire gives back the bytes its remains keep' =>
      ['principal->carved -= dom->own_bytes;', 'principal->carved -= dom->own_bytes + dom->outer_bytes;',
       'case retire_held_record '],
    'disconnect destroys a system connection\'s null child' =>
      ["if (row->a != ERX_SYSTEM_DOMAIN_ID)\n\t\t\tdraft.destroy", "draft.destroy", 'case disconnect_system '],
    'classify trusts a stop the library did not make' =>
      ["\tif (exit->space == system_space)\n",
       "\tif (exit->space == system_space || noted.kind != ERX_DOM_END_NONE)\n", 'act exit_halt_first '],
    'stopper space ignored' =>
      ['if (exit->space == system_space)', 'if (exit->space == ~system_space)', 'act exit_library_unnoted '],
    'a second fault restarts the stop' => ["\tif (dom->stop.kind != ERX_DOM_END_NONE)\n\t\treturn;\n", '', 'act fault_stopping '],
    'connect admits an ended domain' =>
      ['dom->state == ERX_DOM_RUNNING);', 'dom->state == ERX_DOM_RUNNING ||' \
                                          ' dom->state == ERX_DOM_ENDED);', 'case connect_ended '],
    'link record skips a label' => ["\tda->labels++;\n", '', 'case record_ok '],
    'link record keeps the next number' =>
      ['view->next_connection = plan->number == UINT32_MAX ? 0 : plan->number + 1;',
       'view->next_connection = plan->number;', 'case record_ok '],
    'a record with no system label connects' =>
      ['dom->labels >= ERX_DOM_SYSTEM_LABEL &&', 'true &&', 'case connect_labels_unset '],
    'stop takes a kernel status' => ['status == ERX_EXIT_PARENT || ', '', 'act stop_parent_status '],
    'install check ignores the space' =>
      ["if (row->obj == life_grant_key(step->obj) &&\n\t\t    row->target == step->target &&",
       'if (row->obj == life_grant_key(step->obj) &&',
       'seeded creation_space '],
    'contiguous memory charged to the holder' =>
      [".budget = ERX_DOM_OBJ_SYSTEM_BUDGET,\n\t\t\t    .target = ERX_DOM_OBJ_DEV_RESOURCE + d,",
       ".budget = ERX_DOM_OBJ_HOLDER_BUDGET,\n\t\t\t    .target = ERX_DOM_OBJ_DEV_RESOURCE + d,",
       'dev dev_unconfined_first '],
    'a living holder does not keep its device' =>
      ['if (held != view->max_domains && life_alive(&view->domains[held]))',
       'if (held != view->max_domains && false)', 'dev dev_busy '],
    'overlapping devices given' =>
      ["!life_entry_ok(entry) ||\n\t\t    life_overlaps(view, index))",
       "!life_entry_ok(entry) ||\n\t\t    (life_overlaps(view, index) && false))", 'dev dev_overlap '],
    'kept memory made again' => ["memory.raw !=\n\t\t    ERX_CAP_NULL;", "memory.raw ==\n\t\t    ERX_CAP_NULL;",
                                 'dev dev_unconfined_kept '],
    'a give skips the assigned holder' =>
      ['if (!erx_dom_from_row(&holder->spec.origin, entry->row))',
       'if (!erx_dom_from_row(&holder->spec.origin, entry->row) && false)', 'dev dev_wrong_holder '],
    'a device install ignores its row' =>
      ["life_granted(step));\n\tcase ERX_DOM_STEP_CARVE:", "true);\n\tcase ERX_DOM_STEP_CARVE:", 'seeded dev_window_phys ']
  }.freeze

  def setup
    @root = File.expand_path('../..', __dir__)
    @directory = Dir.mktmpdir('erx-dom-life-')
    @runner = Erx::Runner.new(owner_root: @directory, log_dir: File.join(@directory, 'logs'))
    sanitizers = ENV.fetch('ERX_SANITIZERS', '').split(',').reject(&:empty?)
    @flags = sanitizers.empty? ? [] : ["-fsanitize=#{sanitizers.join(',')}", '-fno-omit-frame-pointer']
  end

  def teardown
    FileUtils.remove_entry(@directory) if passed? && File.directory?(@directory)
  end

  def driver
    @driver ||= build_driver(File.join(@root, LIFE), name: 'dom-life')
  end

  def test_every_failed_connection_is_undone_and_a_disconnect_leaves_nothing
    lines = run_driver(driver, 'explore')
    assert_empty lines.grep(/\AFAIL/), 'a failed or disconnected connection left something behind'
    assert_equal "steps #{LINK_STEPS.join(' ')}", lines.first
    assert_equal "explore steps=#{LINK_STEPS.size} failures=0", lines.last
    assert_includes lines, 'dev-explore 0 steps=7'
    assert_includes lines, 'dev-explore 1 steps=35'
    assert_includes lines, "area-steps #{AREA_STEPS.join(' ')}"
    assert_includes lines, "area-b-steps #{AREA_STEPS.join(' ')}"
  end

  # Each party's installs, and a give's into its holder, take ceil(K / 4)
  # passes through the library's funnel (dom_install_spy.c): a connection
  # three into each party, with a pixel area four, and the full give 17.
  PASSES = [
    'passes link installs=6 passes=2 items=6 wrong=0',
    'passes area installs=8 passes=2 items=8 wrong=0',
    'passes give installs=17 passes=5 items=17 wrong=0'
  ].freeze

  def test_a_connection_and_a_give_pass_their_installs_four_at_a_time
    assert_equal PASSES, run_driver(driver, 'passes')
  end

  def test_every_result_of_connect_disconnect_and_retire
    assert_results('case', CASES, run_driver(driver, 'cases'))
  end

  # A stop the library made is the end it noted, whichever record comes
  # first; a stop the domain made is its own status.
  def test_the_record_step_and_stop_classify_every_end
    assert_results('act', ACTS, run_driver(driver, 'cases'))
  end

  def test_every_result_of_a_device_give
    assert_results('dev', DEVICES, run_driver(driver, 'cases'))
  end

  def test_every_result_of_a_pci_give
    assert_results('pci', PCIS, run_driver(driver, 'cases'))
  end

  def test_each_core_mutant_changes_its_line
    clean = %w[cases passes].flat_map { |mode| run_driver(driver, mode) }
    CORE_MUTANTS.each do |name, (from, to, line)|
      text = File.read(File.join(@root, CORE))
      assert_equal 1, text.scan(from).size, "the #{name} seed no longer applies"
      mutated = File.join(@directory, "core-#{name.tr(" '", '--')}.c")
      File.write(mutated, text.sub(from) { to })
      mutant = build_driver(File.join(@root, LIFE), name: "core-#{name.tr(" '", '--')}", core: mutated)
      lines = %w[cases passes].flat_map { |mode| run_driver(mutant, mode, check: false) }
      refute_equal clean.grep(/\A#{Regexp.escape(line)}/), lines.grep(/\A#{Regexp.escape(line)}/),
                   "mutant survived: #{name}"
    end
  end

  def test_seeded_connections_fail_the_check
    lines = run_driver(driver, 'seeded')
    assert_includes lines, 'seeded valid 0'
    assert_includes lines, 'seeded dev_valid 0'
    assert_includes lines, 'seeded area_valid 0'
    SEEDED.each { |name| assert_includes lines, "seeded #{name} #{EINVAL}", name }
    assert_equal SEEDED.size + 3, lines.size
  end

  def test_each_mutant_changes_its_line
    clean = %w[explore cases seeded].flat_map { |mode| run_driver(driver, mode) }
    MUTANTS.each do |name, (from, to, line)|
      text = File.read(File.join(@root, LIFE))
      assert_equal 1, text.scan(from).size, "the #{name} seed no longer applies"
      mutated = File.join(@directory, "mutant-#{name.tr(" '", '--')}.c")
      File.write(mutated, text.sub(from) { to })
      mutant = build_driver(mutated, name: "mutant-#{name.tr(" '", '--')}")
      lines = %w[explore cases seeded].flat_map { |mode| run_driver(mutant, mode, check: false) }
      refute_equal clean.grep(/\A#{Regexp.escape(line)}/), lines.grep(/\A#{Regexp.escape(line)}/),
                   "mutant survived: #{name}"
    end
  end

  private

  def assert_results(prefix, expected, lines)
    results = lines.grep(/\A#{prefix} /).to_h { |entry| entry.split(' ', 3).then { |_, name, rest| [name, rest] } }
    assert_equal expected.keys.sort, results.keys.sort, 'the driver and the test name the same cases'
    expected.each { |name, want| assert_equal want.to_s, results.fetch(name), name }
  end

  def compiler = ENV.fetch('ERX_CLANG', 'clang')

  def build_driver(life, name:, core: File.join(@root, CORE))
    output = File.join(@directory, name)
    @runner.run([compiler, '-std=c17', '-D_DARWIN_C_SOURCE', '-Wall', '-Wextra', '-Werror', '-Wswitch-enum',
                 '-pedantic', '-O1', '-g', *@flags, *Erx::Generated.include_flags(root: @root),
                 '-I', File.join(@root, 'include'), '-I', @root, '-I', File.join(@root, 'test/fixtures'),
                 core, life,
                 File.join(@root, 'liberx/system/dom_install.c'),
                 File.join(@root, 'test/fixtures/dom_install_spy.c'),
                 File.join(@root, 'liberx/erx_lane.c'),
                 Erx::Generated.path('liberx/generated/abi_reader.c', root: @root),
                 File.join(@root, 'test/fixtures/dom_life_driver.c'), '-o', output],
                name: "dom-life-#{name}", deadline: 120)
    output
  end

  # A mutant may exit non-zero; its lines are still judged.
  def run_driver(path, mode, check: true)
    record = @runner.run([path, mode], name: "dom-life-run-#{mode}", deadline: 60)
    File.readlines(record.fetch('log'), chomp: true)
  rescue Erx::CommandError => error
    raise if check

    File.readlines(error.result.fetch('log'), chomp: true)
  end
end
