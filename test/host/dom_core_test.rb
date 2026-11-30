# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true
# erx-gate: sanitizers

require 'fileutils'
require 'minitest/autorun'
require 'tmpdir'
require_relative '../../tools/lib/erx/generated_abi'
require_relative '../../tools/lib/erx/runner'
require_relative '../fixtures/generated_tree'

# Judges the domain library's pure core (liberx/system/dom_core.c) through
# its host driver, test/fixtures/dom_core_driver.c (docs/design-system.md,
# "The domain library" and "Creating a domain"). Bounds: four creation
# variants (a request, a request with sub-spaces and a JIT runtime, a
# configured domain, a partial-boot program), each failed at every step
# in turn and undone against the driver's own model of budgets; one
# mutation of a valid specification per refusal the planner makes; and
# seeded plans that break the one-installer rule and the charging rule.
class DomCoreTest < Minitest::Test
  CORE = 'liberx/system/dom_core.c'
  EINVAL = -1
  ENOMEM = -6
  ELIMIT = -7
  EBUSY = -8
  ENOTSUP = -12

  # The creation order of design-system.md, "Creating a domain", step 2.
  REQUEST_STEPS = %w[CARVE:BUDGET CARVE:OUTER SPACE:SPACE GROUP:GROUP MEM:BOOTINFO MEM:CRASH
                     CARVE:SYS_BUDGET MEM:SYS_SIDE MEM:DOM_SIDE BELL:SYS_BELL BELL:DOM_BELL
                     SLICE:SLICE IMAGE_MAP:SPACE MAP:SLICE MAP:BOOTINFO
                     INSTALL:BUDGET INSTALL:GROUP INSTALL:DOM_SIDE INSTALL:SYS_SIDE INSTALL:SYS_BELL
                     INSTALL:TIME_PAGE INSTALL:SLICE INSTALL:CRASH BOOTINFO:BOOTINFO THREAD:THREAD].freeze
  PARTIAL_STEPS = %w[CARVE:BUDGET CARVE:OUTER SPACE:SPACE GROUP:GROUP MEM:BOOTINFO MEM:CRASH
                     IMAGE_MAP:SPACE MAP:BOOTINFO INSTALL:BUDGET INSTALL:GROUP INSTALL:TIME_PAGE
                     INSTALL:CRASH BOOTINFO:BOOTINFO THREAD:THREAD].freeze
  # What the outer budget pays for (design-system.md, "Where each object is charged").
  OUTER_KEEPS = %w[OUTER CRASH SYS_BUDGET SYS_SIDE DOM_SIDE SYS_BELL DOM_BELL].freeze

  OK_CASES = %w[ok_request ok_configured ok_partial partial_connections_full env_ok spaces_ok grant_slice_min spaces_slice_max
                services_room services_request narrow_share_configured limits_reserved_cleared
                ok_session].freeze
  OTHER_CASES = { 'quota_full' => ELIMIT, 'table_full' => ELIMIT, 'connections_full' => ELIMIT,
                  'principal_memory' => ENOMEM, 'ending' => EBUSY,
                  'session_quota_full' => ELIMIT, 'session_principal_memory' => ENOMEM }.freeze
  EINVAL_CASES = %w[id_zero id_system id_last id_in_use unknown_flag secret unknown_principal
                    configured_row_out partial_row_out name_empty name_lead name_upper name_dot name_long runtime_out runtime_file runtime_bad
                    release_past_end release_empty release_system release_sealed release_image release_wraps
                    memory_zero memory_unaligned outer_small lane_small lane_large connections_over
                    strings_long strings_wrap args_no_nul env_no_nul limits_ceiling
                    limits_frame_zero grant_cpus grant_empty grant_rate grant_ceiling grant_period grant_quota
                    grant_padding grant_slice_zero grant_slice_low grant_slice_high spaces_slice
                    spaces_no_flag spaces_over services_over services_outside
                    narrow_share_request configured_outside configured_ceiling configured_flags
                    session_no_spaces session_ceiling session_template_at session_template_past].freeze

  # One-line edits of the core, each a failure the driver must catch.
  MUTANTS = {
    'installs passed one at a time' => ['while (run < nsteps && run < ERX_MSG_CAPS &&',
                                        'while (run < 1 && run < ERX_MSG_CAPS &&'],
    'a virtio region held to no bar size' =>
      ["\t\t    this->end > UINT64_C(1) << record->bars[this->bar].size_log2)\n", "\t\t    false)\n"],
    'placement asked of a structure bar' =>
      ['if (this->bar >= PCI_BARS || record->bars[this->bar].kind != ERX_PCIE_BAR_MEMORY ||',
       'if (this->bar >= PCI_BARS || !pci_placed(&record->bars[this->bar]) ||'],
    'principal ceiling not checked on its own' =>
      ["!dom_limits_within(&config->ceiling_limits,\n\t    &config->ceiling_limits) ||\n", ""],
    'principal counts kept from the configuration' => ["\trecord->carved = 0;\n", ""],
    'crash area charged to the principal' =>
      [".obj = ERX_DOM_OBJ_CRASH, .budget = ERX_DOM_OBJ_OUTER,\n",
       ".obj = ERX_DOM_OBJ_CRASH, .budget = ERX_DOM_OBJ_PRINCIPAL_BUDGET,\n"],
    'install without a grants row' => ['if (row->obj == step->obj && row->target == step->target &&',
                                     'if (row->target == step->target &&'],
    'undo forgets the first carve' => ['for (uint32_t index = applied; index > 0; index--)',
                                       'for (uint32_t index = applied; index > 1; index--)'],
    'charge check accepts the principal' => ['bool charged = dom_carved_budget(made, step->budget);',
                                             "bool charged = dom_carved_budget(made, step->budget) ||\n\t    step->budget == ERX_DOM_OBJ_PRINCIPAL_BUDGET;"],
    'reserve predicate drops the reserve' => ['uint64_t keep = DOM_MILLI - view->system_reserve;',
                                              'uint64_t keep = DOM_MILLI;'],
    'quota off by one' => ['principal->domains >= principal->domains_max)',
                           'principal->domains > principal->domains_max)'],
    'configured grant not fitted to system' =>
      ["if (!dom_grant_fits(&spec->grant, &view->system_grant) ||\n\t\t    !dom_system_reserve",
       'if (!dom_system_reserve'],
'a configured creation gives nothing' =>
  ["if (!erx_dom_from_row(&plan->spec.origin, entry->row))\n\t\t\tcontinue;", "continue;"],
'a give after the boot page passes the check' =>
  ["(step->kind == ERX_DOM_STEP_BOOTINFO && gives != plan->ngives))", "false)"],
'a give for another holder passes the check' =>
  ["plan->gives[step->index].holder == plan->spec.id &&\n", ""],
    'a device given twice passes the check' =>
      ['if (give->devices[d].index == other->devices[e].index)', 'if (false)'],
    'a unit given twice passes the check' => ['if (other->unit == give->unit)', 'if (false)'],
    'request strings tail kept' => ['memset(spec->strings + used, 0, sizeof(spec->strings) - used);', '(void)used;'],
    'record forgets the principal domain count' => ["\tprincipal->domains++;\n", ''],
    'record skips the reserve' => ["\tif (spec->origin.kind == ERX_DOM_CONFIGURED &&\n\t    !dom_system_reserve(view, &spec->grant))\n\t\treturn (ERX_EINVAL);\n", ''],
    'record forgets the grant' => ["\tdom->grant = spec->grant;\n", ''],
    'reserve counts every origin' => ["\tif (dom->origin.kind != ERX_DOM_CONFIGURED)\n\t\treturn (false);\n", ''],
    'reserve counts an ended domain' => ["\tcase ERX_DOM_RUNNING:\n\t\treturn (true);\n\tcase ERX_DOM_FREE:\n\tcase ERX_DOM_ENDED:\n",
                                         "\tcase ERX_DOM_RUNNING:\n\tcase ERX_DOM_ENDED:\n\t\treturn (true);\n\tcase ERX_DOM_FREE:\n"],
    'record overwrites a taken slot' => ["plan->slot >= view->max_domains ||\n\t    view->domains[plan->slot].id != 0)\n",
                                       "plan->slot >= view->max_domains)\n"],
    'session origin without the spaces flag' =>
      ["spec->origin.record < view->ntemplates &&\n\t\t    (spec->flags & ERX_DOM_SPACES) != 0 ?",
       'spec->origin.record < view->ntemplates ?'],
    'session name not copied' => ["\t\tmemcpy(spec->name, name, name_len);\n", ''],
    'app sessions not held to the apps budget together' =>
      ["!dom_apps_hold(view, need)", "!dom_apps_hold(view, 0)"],
    'the apps sum leaves out the last entry' =>
      ['index < view->apps.max; index++)', 'index + 1 < view->apps.max; index++)'],
    'an app entry may run two sessions' => [".domains_max = 1, .share = source->grant,", ".domains_max = 2, .share = source->grant,"],
    'a refused placement keeps its entries' => ["\t\t\tview->nprincipals = first - 1;\n", ""],
    'an app session takes the template memory' => ["\tspec->memory = memory;\n", "\tspec->memory = memory > 0 ? source->memory : 0;\n"],
    'an app session takes the template band' => ["\tspec.band = ERX_BAND_APP;\n", ""],
    'a principal request keeps its own band' =>
      ["\tspec->band = ERX_BAND_APP;\n\tspec->space_band = ERX_BAND_APP;\n\tmemset(", "\tmemset("],
    'configured sub-spaces run in the app band' =>
      ["\tspec->space_band = source->band;\n", "\tspec->space_band = ERX_BAND_APP;\n"],
    'a partial boot runs in the app band' => ["\tspec->band = view->native_band;\n", "\tspec->band = ERX_BAND_APP;\n"],
    'session programs take the session band' => ["\tspec->band = source->band;\n\tspec->space_band = ERX_BAND_APP;\n", "\tspec->band = source->band;\n\tspec->space_band = source->band;\n"],
    'a bar is taken outside the bridge windows' =>
      ["bar->address < window->pci ||\n\t\t    bar->address - window->pci > window->size || " \
       'span > window->size - (bar->address - window->pci))', 'false)'],
    'an unplaced bar is held to the placing bound' =>
      ["\t\treturn (!ready || bar->kind != ERX_PCIE_BAR_MEMORY);\n",
       "\t\treturn (bar->size_log2 <= ERX_PCIE_BAR_SIZE_LOG2_MAX && (!ready || bar->kind != ERX_PCIE_BAR_MEMORY));\n"],
    'a power row resolves for a device with no power line' =>
      ["\tif (!view->devices[device].power_line)\n\t\treturn (ERX_ENOTSUP);\n", ''],
    'a bridge notification resolves for a device with no catalogue' =>
      ['if (view->pci_bridges[at].facts.index == bridge)', 'if (true)'],
    'a give that waits for an answered report' =>
      ["return (layout->confirmed && layout->state == ERX_PCIE_STATE_READY ? layout : NULL);",
       "return (bridge->answered != 0 && layout->confirmed && layout->state == ERX_PCIE_STATE_READY ? layout : NULL);"],
    'a firmware row of another tag resolves' =>
      ['if (view->firmware[at].tag != tag)', 'if (view->firmware[at].tag != tag && false)'],
    'a plan takes the sub-spaces grant on every cpu' =>
      ['erx_grant_effective(&spec->spaces, view->cpus_online, &plan->spaces)',
       'erx_grant_effective(&spec->spaces, UINT64_MAX, &plan->spaces)']
  }.freeze

  # The effective grant is decided in its header, which the core's build reads through a
  # mutated copy placed ahead of the tree's.
  GRANT = 'include/erx/grant.h'
  GRANT_MUTANTS = {
    'the effective grant keeps the declared set' => ['narrowed.cpuset = grant->cpuset & cpus;', 'narrowed.cpuset = grant->cpuset & (cpus | grant->cpuset);'],
    'the effective quota is left unlowered' => ["\tif (narrowed.quota_ns != ERX_QUOTA_NONE && narrowed.quota_ns > most)\n", "\tif (false)\n"],
    'a zero quota has an effective grant' => ['if (narrowed.quota_ns == 0)', 'if (false)']
  }.freeze

  def setup
    @root = File.expand_path('../..', __dir__)
    @directory = Dir.mktmpdir('erx-dom-core-')
    @runner = Erx::Runner.new(owner_root: @directory, log_dir: File.join(@directory, 'logs'))
    sanitizers = ENV.fetch('ERX_SANITIZERS', '').split(',').reject(&:empty?)
    @flags = sanitizers.empty? ? [] : ["-fsanitize=#{sanitizers.join(',')}", '-fno-omit-frame-pointer']
  end

  def teardown
    FileUtils.remove_entry(@directory) if passed? && File.directory?(@directory)
  end

  def driver
    @driver ||= build_driver(File.join(@root, CORE), name: 'dom-core')
  end

  def test_every_failed_step_is_undone_and_the_end_keeps_only_the_outer_budget
    lines = run_driver(driver, 'explore')
    assert_empty lines.grep(/\AFAIL/), 'a failed creation left something behind'
    assert_match(/\Aexplore variants=4 applied=\d+ undone=\d+ failures=0\z/, lines.last)
    steps = lines.grep(/\Asteps /).to_h { |line| line.split.then { |_, name, *rest| [name, rest] } }
    assert_equal REQUEST_STEPS, steps.fetch('request')
    assert_equal PARTIAL_STEPS, steps.fetch('partial'), 'a partial-boot domain has no connection'
    assert_equal steps.fetch('request-spaces-jit'), steps.fetch('configured')
    assert_includes steps.fetch('configured'), 'INSTALL:SPACES_GROUP'
    after = lines.grep(/\Aafter-destroy /).to_h { |line| line.split.then { |_, name, *rest| [name, rest] } }
    %w[request request-spaces-jit configured].each { |name| assert_equal OUTER_KEEPS, after.fetch(name) }
    assert_equal %w[OUTER CRASH], after.fetch('partial')
    spaces = lines.grep(/\Aspace /).to_h { |line| line.split.then { |_, name, kind| [name, kind] } }
    assert_equal({ 'request' => 'plain', 'request-jit' => 'jit', 'request-spaces' => 'plain', 'request-spaces-jit' => 'jit',
                   'configured' => 'jit', 'partial' => 'plain' }, spaces,
                 'only a runtime whose manifest marks JIT gets a space that allows JIT objects')
  end

  # erx_dom_principal's validation: the record keeps the configuration with
  # its counts zeroed, and each broken field has its status. A domain quota
  # of 0 is a principal holding no domain, which the library admits.
  PRINCIPAL_CASES = {
    'ok' => '0 number=2 carved=0 domains=0 same=1', 'number_taken' => '-11',
    'number_zero' => '-1', 'memory_zero' => '-1', 'memory_unaligned' => '-1', 'share_empty' => '-1',
    'share_padding' => '-1', 'domains_zero' => '0 number=2 carved=0 domains=0 same=1', 'default_over' => '-1', 'default_frame_zero' => '-1',
    'ceiling_frame_zero' => '-1', 'ceiling_frame_over' => '-1', 'ceiling_reserved' => '-1'
  }.freeze

  def test_every_principal_refusal_has_its_status
    results = run_driver(driver, 'principal').to_h { |line| line.split(' ', 3).then { |_, name, rest| [name, rest] } }
    assert_equal PRINCIPAL_CASES, results
  end

  def test_every_refusal_has_its_status
    results = run_driver(driver, 'cases').to_h { |line| line.split.then { |_, name, status| [name, Integer(status)] } }
    expected = OK_CASES.to_h { |name| [name, 0] }.merge(OTHER_CASES)
                       .merge(EINVAL_CASES.to_h { |name| [name, EINVAL] })
    assert_equal expected.keys.sort, results.keys.sort, 'the driver and the test name the same cases'
    expected.each { |name, status| assert_equal status, results.fetch(name), name }
  end

  # erx_dom_plan_record: the record, the principal's domains and carved bytes, the
  # built configured records keeping their grant, the next connection number and the plan's connection row after
  # each record. Recorded plans are what the next plan sees, so the fourth domain
  # is past the quota of three; a plan that no longer fits leaves the view as it was.
  RECORDS = {
    'configured' => '0 id=6 state=2 labels=1 connection=1 principal=1,5242880 services=1 next=2 row=1,4,6',
    'configured_again' => '0 id=7 state=2 labels=1 connection=2 principal=2,10485760 services=2 next=3 row=2,4,7',
    'partial' => '0 id=8 state=2 labels=0 connection=0 principal=3,11599872 services=2 next=3 row=-',
    'quota_spent' => ELIMIT.to_s,
    'twice' => '-1 id=6 state=2 labels=1 connection=1 principal=1,5242880 services=1 next=2 row=1,4,6',
    'slot_taken' => '-1 id=9 state=0 labels=0 connection=0 principal=0,0 services=0 next=1 row=0,0,0',
    'not_next' => '-1 id=0 state=0 labels=0 connection=0 principal=0,0 services=0 next=2 row=0,0,0',
    'unknown_principal' => '-1 id=0 state=0 labels=0 connection=0 principal=0,0 services=0 next=1 row=0,0,0',
    'carve_overflow' => '-1 id=0 state=0 labels=0 connection=0 principal=0,18446744073709551615 services=0 next=1 row=0,0,0',
    'restart_living' => EINVAL.to_s,
    'restart_running' => EINVAL.to_s,
    'restart_ended' => '0',
    'restart_retired' => '0 id=0 principal=0,0',
    'restart_held_retire' => '0',
    'restart_held' => '0 principal=0,1048576',
    'restart_held_same_id' => EINVAL.to_s,
    'restart_stale' => EINVAL.to_s,
    'restart_stale_fits' => '0'
  }.freeze

  def test_each_record_moves_the_view_as_the_domain_then_lives
    results = run_driver(driver, 'record').to_h { |line| line.split(' ', 3).then { |_, name, rest| [name, rest] } }
    assert_equal RECORDS, results
  end

  # The planning entries build the specification themselves: what a
  # request leaves out is the principal's default, and the origin, the
  # version, the crash area, the system lane and the CPU parent are the
  # constructor's whatever the request says.
  def test_constructors_own_the_origin_and_fill_defaults
    lines = run_driver(driver, 'seeded').grep(/\Actor /)
    assert_includes lines, 'ctor given_atoms 0 5000 1024', 'atoms given, processes the default'
    assert_includes lines, 'ctor spans 3 65536', 'the slice maps its files\' pages; the reader is the lane alone'
    %w[unknown_mask null_limits unknown_principal configured_row_out partial_row_out].each do |name|
      assert_includes lines, "ctor #{name} #{EINVAL}", name
    end
    assert_includes lines, 'ctor request_owned 0 1 1 4294967295 16384 16384 2 0',
                    'a forged origin and library fields are overwritten; the strings tail is zeroed'
    assert_includes lines, 'ctor configured_owned 0 2 0 1 srv', 'a configured domain goes under system, named by its row'
    assert_includes lines, 'ctor configured_display 0 LANG=C|display=screen|display_policy=single|' \
                           'display_idle_dim_s=60|display_idle_off_s=4294967295|display_palette=dark|',
                    'a display domain\'s environment is its row\'s words, then its display record\'s'
    assert_includes lines, "ctor session_owned 0 4 0 2 2 6000 4 3 sess #{'principal=1'.bytesize + 1}",
                    'a session is its template: under its principal, SPACES, the template\'s limits and memory, ' \
                    'with the caller\'s pid and name, its principal\'s word alone, and with no display no word of one'
    assert_includes lines, 'ctor session_display 0 LANG=C|principal=1|display=screen|',
                    'a session\'s principal, its template\'s, then its default display are words after its ' \
                    'template\'s environment'
    assert_includes lines, "ctor session_display_refused #{EINVAL} #{EINVAL}",
                    'a display name holding a NUL, or longer than a name, is refused'
    assert_includes lines, 'ctor partial_owned 0 3 0 4294967295 7',
                    'a partial-boot domain has no connection row and its id for a name'
    # No plan sets the boot page's supervised flag until erx_code sends start loads
    # (docs/todo-domains.md): a supervised code server would wait for one until its
    # domain's boot timeout ended it.
    # The machine's flags, those abi/erx_abi.txt marks inherited, are det and data_format,
    # which every domain inherits; root, installed_only and supervised stay each page's own.
    inherited = Erx::ABI::Generated::CODEC.constant('boot_flags_inherited')
    assert_equal %w[det data_format].sum { |bit| Erx::ABI::Generated::CODEC.constant("boot_#{bit}") }, inherited,
                 'the inherited boot flags are det and data_format alone'
    %w[request configured session partial].each do |origin|
      assert_includes lines, "ctor boot_flags #{origin} 0 #{inherited}",
                      "#{origin}'s boot flags carry no supervised, or not the machine's"
    end
    assert_includes lines, 'ctor bands partial=2,2 request=0,3,3 configured=0,1,1 session=0,2,3',
                    'a partial boot runs at its native_limits record\'s band, a principal\'s request at the app ' \
                    'band whatever it asks, a configured domain at its record\'s with its sub-spaces, and a ' \
                    'session at its template\'s with its programs at the app band'
  end

  # A7: a plan that installs a foreign gate, or more rights than its grants
  # row, or charges an object outside the plan's budgets, fails the check.
  def test_seeded_plans_fail_the_check
    lines = run_driver(driver, 'seeded').grep(/\Aseeded /)
    assert_includes lines, 'seeded valid 0'
    %w[foreign_gate extra_right spaces_right principal_charge out_of_order obj_range].each do |name|
      assert_includes lines, "seeded #{name} #{EINVAL}", name
    end
  end

  # A configured row's creation gives each unit the manifest places on it,
  # before the boot page and none of another holder's; a living earlier domain of
  # the row keeps its device, and once it has ended the next creation is
  # given it again over the kept memory. A plan whose gives are out of
  # order, unplanned, missing, for another holder or past their rights
  # fails the check.
  def test_a_configured_creation_gives_its_units
    lines = run_driver(driver, 'gives')
    assert_includes lines, 'gives first 0 ngives=1 index=0 before_boot=1 holder=1 last=DEV_MEMORY0'
    assert_includes lines, 'gives seeded valid 0'
    %w[after_boot unplanned no_step other_holder other_slot window_phys].each do |name|
      assert_includes lines, "gives seeded #{name} #{EINVAL}", name
    end
    assert_includes lines, "gives busy #{EBUSY} nsteps=0", 'a refused plan is zeroed'
    assert_includes lines, 'gives again 0 ngives=1 last=DEV_KEPT0'
    assert_includes lines, 'gives direct shared=0 line=0', 'a line no other device of the unit names is direct'
  end

  # Two devices of one unit on one line (docs/design-shared-devices.md, "The unit
  # rule"): the unit's one give makes the line's one IRQ object, which both devices
  # name, both marked shared. A plan that gives a device twice, or a unit twice,
  # fails the check.
  def test_devices_that_share_a_line_share_its_one_irq_object
    lines = run_driver(driver, 'gives')
    assert_includes lines, 'gives shared 0 ngives=1 devices=2 irqs=1 lines=0,0 marks=1,1'
    assert_includes lines, 'gives seeded shared_valid 0'
    assert_includes lines, 'gives seeded units_apart 0', 'a second unit of other devices is planned'
    %w[device_twice unit_twice].each do |name|
      assert_includes lines, "gives seeded #{name} #{EINVAL}", name
    end
  end

  # App entries (docs/design-packaging.md, "An app's principal"): placed after the
  # manifest's principals, each with a domain quota of one, the apps budget for its
  # memory and the app template's grant for its share, and placed once, whole or not
  # at all. An app's session is the app template's under the entry's principal with
  # its record's memory; the app template is planned for no other principal, and
  # every app's sessions together stay within the apps budget.
  APPS = [
    'apps place 0 first=2 max=3 principals=4 last=4,16,1,1',
    "apps place_twice #{EINVAL} 4",
    "apps place_refused #{([EINVAL] * 6).join(' ')} 1",
    "apps place_entry_refused #{EINVAL} 1 0",
    'apps session 0 principal=4 memory=8 outer=1 origin=4,1 band=3,3 words=principal=4|display=screen|',
    "apps session_refused #{([EINVAL] * 4).join(' ')}",
    "apps budget 0 second=#{ELIMIT} over=#{ENOMEM} fits=0 full=#{ENOMEM}"
  ].freeze

  def test_app_entries_and_app_sessions
    assert_equal APPS, run_driver(driver, 'apps')
  end

  # The intake of a PCIe report (docs/design-pcie.md, "The catalogue and gives"), as the
  # driver's pci mode prints each case: its status, the field refused, and whether the
  # function at 1.0.0 is givable after it. A placing report is taken whole, its BAR
  # translated by the window from PCI 0xc0000000 to CPU 0x600000000; a later report
  # gives only what it repeats ready; a BAR outside the window, unaligned, over an
  # entry's registers or another BAR, an MSI-X table past its BAR, or a virtio region
  # past its BAR's hardware size, over the table, absent with a field set or strided off
  # notify, refuses the report whole, so the next places again, while an unplaced
  # record's regions are held to its hardware size alone; a report with a record that is not one record's bytes
  # or past the bound is refused whole too, leaving no earlier confirmation.
  PCI = [
    'pci placed 0 none givable=1', 'pci cpu 1 0x600000000+0x1000', 'pci unanswered answered=0 givable=1 unlisted=0',
    'pci same 0 none givable=1',
    *%w[changed missing not_ready firmware_lost].map { |name| "pci #{name} 0 none givable=0" },
    'pci before_mark 0 none givable=1', 'pci marked givable=0', 'pci laid 0 none givable=1',
    "pci refused_later #{EINVAL} function givable=0", 'pci read 0 none givable=1',
    "pci unread #{EINVAL} 1 record givable=0", "pci reread 0 none givable=1",
    "pci no_bytes #{EINVAL} 1 record givable=0", "pci reread 0 none givable=1",
    "pci too_many #{EINVAL} 33 functions givable=0", 'pci empty 0 none givable=0', 'pci after_empty 0 none givable=1',
    *%w[below past_end unaligned entry overlap].map { |name| "pci #{name} #{EINVAL} bars givable=0" },
    "pci msix_past #{EINVAL} msix_table_offset givable=0", 'pci msix_inside 0 none givable=1',
    'pci regions 0 none givable=1', "pci region_past #{EINVAL} virtio_device givable=0",
    "pci region_over_table #{EINVAL} msix_table_offset givable=0",
    "pci absent_region_set #{EINVAL} virtio_isr givable=0", "pci stride_off_notify #{EINVAL} virtio_common givable=0",
    'pci unplaced_regions 0 none givable=1', "pci unplaced_region_past #{EINVAL} virtio_notify givable=0",
    "pci region_upper_half #{EINVAL} virtio_notify givable=0",
    "pci upper_half #{EINVAL} bars givable=0", "pci other_bridge #{EINVAL} bridge givable=0",
    "pci bus #{EINVAL} bus givable=0", "pci twice #{EINVAL} function givable=0",
    "pci state #{EINVAL} state givable=0", 'pci after_refusals 0 none givable=1',
    'pci unplaced_huge 0 none givable=0',
    *%w[size_64 io_placed ready_unplaced placed_huge narrow_above_4g].map { |name| "pci #{name} #{EINVAL} bars givable=0" },
    'pci wide_above_4g 0 none givable=1', "pci device_bound #{EINVAL} device givable=0",
    "pci function_bound #{EINVAL} function givable=0",
    'pci firmware busy lost=0', 'pci firmware timedout lost=1', 'pci firmware ok lost=1'
  ].freeze

  # Each of the allow-list's checks refuses a case no other does: a power row of a
  # bridge's notification, and a notification of a power line, are refused by the
  # tag; a power row of a device with no line by the line; a notification of a
  # device with no catalogue by the catalogue (docs/design-fiasco.md, "The firmware
  # request"; docs/design-bluetooth.md, "The power line").
  FIRMWARE = [
    'firmware bridge 0 tag=0x30058 argument=0x100000', "firmware bridge_power_tag #{ENOTSUP}",
    'firmware line 0 tag=0x38041 argument=0x80', "firmware line_notify_tag #{ENOTSUP}",
    "firmware line_past_rows #{ENOTSUP}", "firmware no_line #{ENOTSUP}", "firmware no_catalogue #{ENOTSUP}",
    "firmware outside #{EINVAL}", "firmware outside_line #{EINVAL}"
  ].freeze

  def test_a_firmware_row_resolves_only_on_the_allow_list
    assert_equal FIRMWARE, run_driver(driver, 'firmware')
  end

  def test_a_pci_report_is_taken_whole_or_refused
    assert_equal PCI, run_driver(driver, 'pci')
  end

  # A creation's K installs into its space take ceil(K / 4) passes
  # (ERX_MSG_CAPS items each) through the library's funnel, counted by the
  # erx_cap_pass spy (test/fixtures/dom_install_spy.c), with every item's
  # rights, handle and value its step's; a pass refused at its sixth item
  # writes no value and ends the creation at its second pass.
  PASSES = [
    'passes request installs=8 passes=2 items=8 wrong=0 refused=2,6,0',
    'passes request-spaces installs=9 passes=3 items=9 wrong=0 refused=2,6,0',
    'passes configured installs=9 passes=3 items=9 wrong=0 refused=2,6,0'
  ].freeze

  def test_a_creation_passes_its_installs_four_at_a_time
    assert_equal PASSES, run_driver(driver, 'passes')
  end

  # The effective grant (docs/design-runtime.md, "CPUs and threads"): the cpuset narrowed to
  # the machine's CPUs, the quota lowered to what they can spend, everything else as
  # declared; a grant with no CPU of the machine or a zero quota has none, and a plan that
  # meets one holds no step. One rounding, up, for every rate.
  EFFECTIVE = [
    'effective users_1 cpuset=0x1 quota=9000000 rate=900 slice=1000 ceiling=40',
    'effective users_4 cpuset=0xf quota=9000000 rate=900 slice=1000 ceiling=40',
    'effective system_1 cpuset=0x1 quota=10000000 rate=1000 slice=1000 ceiling=47',
    'effective system_4 cpuset=0xf quota=31000000 rate=3100 slice=1000 ceiling=47',
    'effective system_sparse cpuset=0x5 quota=20000000 rate=2000 slice=1000 ceiling=47',
    'effective uncapped cpuset=0x2 quota=18446744073709551615 rate=1000 slice=1000 ceiling=47',
    "effective outside refused cpuset=0xdead: the grant's CPU set names no CPU this machine has",
    "effective quota_zero refused cpuset=0xdead: the grant's quota is 0: its runtime could never run",
    'effective narrowing pairs=65025 wrong=0',
    'effective rate 1001 900 1 18446744073709552'
  ].freeze

  def test_a_grant_takes_effect_on_the_machines_cpus
    lines = run_driver(driver, 'effective')
    assert_equal EFFECTIVE, lines.take(EFFECTIVE.size)
    plans = lines.drop(EFFECTIVE.size).to_h { |line| line.split(' ', 3).then { |_, name, rest| [name, rest] } }
    assert_match(/\A0 steps=[1-9][0-9]* grant=0x1,10000000 spaces=0x1,2500000\z/, plans.fetch('plan'))
    assert_equal "#{EINVAL} steps=0", plans.fetch('plan_spaces_offline')
    assert_equal "#{EINVAL} steps=0", plans.fetch('plan_offline')
    assert_equal "#{EINVAL} steps=0", plans.fetch('plan_quota_zero')
    assert_equal '0 grant=0x3 spaces=0x1', plans.fetch('configured_4')
  end

  # The three places a grant leaves the domain library take only an effective grant, so a
  # path that hands one of them the grant as declared, assigned or wrapped in an initializer,
  # does not build.
  APPLY = 'liberx/system/dom_apply.c'
  DECLARED_GRANT = {
    'the domain row' => ['.effective = apply->plan->grant }', '.effective = apply->plan->spec.grant }'],
    'the boot page' => ['inputs.effective = plan->grant;', 'inputs.effective = spec->grant;'],
    "the group's configuration" => ['&apply->plan->spaces : &apply->plan->grant));',
                                    '&apply->plan->spec.spaces : &apply->plan->spec.grant));'],
    'the boot page in braces' => ['inputs.effective = plan->grant;', 'inputs.effective = (erx_grant_effective_t){ spec->grant };'],
    'the boot page as a designated member' =>
      ['inputs.effective = plan->grant;', 'inputs.effective = (erx_grant_effective_t){ .grant = spec->grant };']
  }.freeze

  def test_a_declared_grant_does_not_leave_the_library
    text = File.read(File.join(@root, APPLY))
    assert syntax_ok?(File.join(@root, APPLY), name: 'apply'), 'the library does not build as it stands'
    DECLARED_GRANT.each do |name, (from, to)|
      assert_equal 1, text.scan(from).size, "the #{name} seed no longer applies"
      declared = File.join(@directory, "declared-#{name.tr(" '", '--')}.c")
      File.write(declared, text.sub(from) { to })
      refute syntax_ok?(declared, name: "declared-#{name.tr(" '", '--')}"), "#{name} builds with a declared grant"
    end
  end

  def test_each_mutant_is_caught
    MUTANTS.each do |name, (from, to)|
      text = File.read(File.join(@root, CORE))
      assert_equal 1, text.scan(from).size, "the #{name} seed no longer applies"
      mutated = File.join(@directory, "mutant-#{name.tr(' ', '-')}.c")
      File.write(mutated, text.sub(from) { to })
      mutant = build_driver(mutated, name: "mutant-#{name.tr(' ', '-')}")
      lines = MODES.flat_map { |mode| run_driver(mutant, mode, check: false) }
      refute_equal clean_lines, lines, "mutant survived: #{name}"
    end
  end

  def test_each_grant_mutant_is_caught
    text = File.read(File.join(@root, GRANT))
    GRANT_MUTANTS.each do |name, (from, to)|
      assert_equal 1, text.scan(from).size, "the #{name} seed no longer applies"
      include = File.join(@directory, "grant-#{name.tr(' ', '-')}")
      FileUtils.mkdir_p(File.join(include, 'erx'))
      File.write(File.join(include, GRANT.delete_prefix('include/')), text.sub(from) { to })
      mutant = build_driver(File.join(@root, CORE), name: "grant-mutant-#{name.tr(' ', '-')}", include: include)
      lines = MODES.flat_map { |mode| run_driver(mutant, mode, check: false) }
      refute_equal clean_lines, lines, "mutant survived: #{name}"
    end
  end

  private

  MODES = %w[explore cases seeded principal record gives apps pci firmware effective passes].freeze

  def clean_lines = @clean_lines ||= MODES.flat_map { |mode| run_driver(driver, mode) }

  def compiler = ENV.fetch('ERX_CLANG', 'clang')

  # Whether source, a file of the library, compiles as the library's own build would.
  def syntax_ok?(source, name:)
    @runner.run([compiler, '-std=c17', '-D_DARWIN_C_SOURCE', '-Wall', '-Wextra', '-Werror', '-pedantic', '-fsyntax-only',
                 *Erx::Generated.include_flags(root: @root), '-I', File.join(@root, 'include'), '-I', @root, source],
                name: "dom-core-syntax-#{name}", deadline: 60)
    true
  rescue Erx::CommandError
    false
  end

  # include, a directory searched ahead of the tree's headers, carries a mutated header.
  def build_driver(core, name:, include: nil)
    output = File.join(@directory, name)
    @runner.run([compiler, '-std=c17', '-D_DARWIN_C_SOURCE', '-Wall', '-Wextra', '-Werror', '-Wswitch-enum',
                 '-pedantic', '-O1', '-g', *@flags, *(include ? ['-I', include] : []),
                 *Erx::Generated.include_flags(root: @root), '-I', File.join(@root, 'include'), '-I', @root, '-I', File.join(@root, 'test/fixtures'),
                 core, File.join(@root, 'liberx/system/dom_life.c'),
                 File.join(@root, 'liberx/system/dom_install.c'),
                 File.join(@root, 'test/fixtures/dom_install_spy.c'),
                 File.join(@root, 'liberx/erx_lane.c'),
                 Erx::Generated.path('liberx/generated/abi_reader.c', root: @root),
                 File.join(@root, 'test/fixtures/dom_core_driver.c'), '-o', output],
                name: "dom-core-#{name}", deadline: 120)
    output
  end

  # A mutant may exit non-zero; its output still differs from the core's.
  def run_driver(path, mode, check: true)
    record = @runner.run([path, mode], name: "dom-core-run-#{mode}", deadline: 60)
    File.readlines(record.fetch('log'), chomp: true)
  rescue Erx::CommandError => error
    raise if check

    File.readlines(error.result.fetch('log'), chomp: true)
  end
end
