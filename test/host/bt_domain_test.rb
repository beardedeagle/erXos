# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require_relative '../../tools/lib/erx/bt_domain'

# The Bluetooth suite's harness (tools/lib/erx/bt_domain.rb): the bring-up case's check of
# the shell's answer, and the manifest's line grant on the platform's line unit. The
# manifest's admission and plan are dom_planner_test's.
class BtDomainTest < Minitest::Test
  ROOT = File.expand_path('../..', __dir__)
  PLATFORM = Erx::Platform.development(ROOT)
  LOG = 'serial-peer.log'

  # The facts the Bluetooth domain prints come as a string after the prompt; a timeout, a
  # missing domain or a term that arrived as a foreign reason is refused with what came.
  def test_the_bring_up_case_wants_the_facts_as_a_string
    Erx::BtDomain.check_ready(%(4> {bt_ready,"\#{core => \#{free => 8},ready => \#{free => 8}}"}\r\n))
    ['{bt_ready,{timeout,none}}', '{bt_ready,{no_domain,[]}}',
     "{bt_ready,{timeout,{'EXIT',{signal,{erx_foreign_reason,<<131>>}}}}}"].each do |answer|
      error = assert_raises(Erx::Error) { Erx::BtDomain.check_ready(answer) }
      assert_includes error.message, answer
    end
  end

  # The grant names the platform's line unit's virtio console and states no rate or flow,
  # and the manifest places that unit on the system domain.
  def test_the_manifest_grants_the_line_unit_s_console
    source = Erx::BtDomain.manifest(PLATFORM.manifest_source(ROOT), platform: PLATFORM)
    assert_includes source, "unit line\n  placement \"line\"\n  holder system\n"
    assert_includes source, "  parameter device \"/virtio_mmio@a000e00\"\n"
    refute_match(/^  parameter (rate|flow)/, source[source.index("facet line\n")..])
  end

  # The echo domain's grant of ble names nus, which its handler attaches, bondcheck, which
  # runs no handler (docs/design-bluetooth.md, "The bond check"), and gattcheck, which
  # erx_gatt_echo_check attaches ("The exchange check"), and its row boots the test-only
  # release that starts erx_gatt_echo_test.
  def test_the_manifest_grants_ble_for_the_test_services_to_the_echo_domain
    source = Erx::BtDomain.manifest(PLATFORM.manifest_source(ROOT), platform: PLATFORM)
    grant = source[source.index("facet ble\n")..]
    assert grant.start_with?("facet ble\n  grantee @domain.echo\n  service @service.ble\n")
    assert_equal %w[nus bondcheck gattcheck].map { |service| "  parameter services \"#{service}\"\n" },
                 grant.lines.grep(/^  parameter /)
    assert_includes source, "domain echo\n"
    assert_includes source, "  release @artifact.#{Erx::BtDomain::ECHO_BOOT.name}\n"
    assert_includes Erx::BtDomain::ECHO_BOOT.applications, 'erx_gatt_echo_test'
  end

  # The app cell's manifest: the apps row offers ble beside its services and gatt nus,
  # each of its apps gains the connection to ble's server, and no echo domain or grant of
  # ble to one is left, so the echo answers only through the app's own grant. Both cells
  # start from one medium manifest, so the app cell leaves out the media domain as the
  # echo cell does, and its connections are the echo cell's without the echo's own
  # (BtDomain::ECHO_CONNECTIONS) and with one per app.
  def test_the_app_cell_offers_ble_and_nus_to_apps_in_place_of_the_echo_domain
    source = Erx::BtDomain.app_manifest(PLATFORM.manifest_source(ROOT), platform: PLATFORM)
    apps = source[source.index("\napps\n")..][/\A\napps\n(?:  [^\n]*\n)+/]
    assert_includes apps, "  services display net ble\n"
    assert_includes apps, "  gatt nus\n"
    refute_includes source, "domain echo\n"
    refute_includes source, "facet ble\n"
    refute_includes source, "domain media\n"
    assert_includes source, "service ble\n  server @domain.bt\n"
    assert_includes source, "service bluetooth\n  server @domain.bt\n  interface svc\n"
    plain = Erx::BtDomain.manifest(PLATFORM.manifest_source(ROOT), platform: PLATFORM)
    connections = ->(text) { Erx::Manifest::Edit.value(text, record: 'machine', field: 'max_connections') }
    max = Erx::Manifest::Edit.value(source, record: 'apps', field: 'max')
    assert_equal connections.call(plain) - Erx::BtDomain::ECHO_CONNECTIONS + max, connections.call(source)
  end

  # The echo case passes only when the echo domain answers that its handler attached nus.
  def test_the_echo_case_wants_the_application_started
    Erx::BtDomain.check_echo("5> {bt_echo,attached}\r\n")
    ['{bt_echo,timeout}', '{bt_echo,{no_domain,[]}}', '{bt_echo,attached,more}'].each do |answer|
      error = assert_raises(Erx::Error) { Erx::BtDomain.check_echo(answer) }
      assert_includes error.message, answer
    end
  end

  # The serial row passes on the peer's one passing line; any other output fails with it
  # escaped, so a control byte the peer printed never reaches the terminal raw.
  def test_the_serial_row_wants_the_peer_s_passing_line
    Erx::BtDomain::Serial.check("serial passed 65536 247\n", log: LOG)
    ["serial failed 12 of 65536 octets back within 60 s\n", '', "serial passed 65536 247\nmore\n"].each do |output|
      assert_raises(Erx::Error) { Erx::BtDomain::Serial.check(output, log: LOG) }
    end
    error = assert_raises(Erx::Error) { Erx::BtDomain::Serial.check("serial failed \e]0;x\a\n", log: LOG) }
    refute_includes error.message, "\e"
  end

  # The bleuart cell's manifest keeps the system principal's session template, so the
  # console logs root in and root_line has a session to answer, carries the Pi 4's
  # bleuart records whole, and grows max_domains by its one domain; it has no echo
  # domain, so nus has one handler.
  def test_the_bleuart_manifest_runs_bleuart_beside_root_s_session
    board = Erx::Platform.load(root: ROOT, name: Erx::BtDomain::BLEUART_PLATFORM).manifest_source(ROOT)
    source = Erx::BtDomain.bleuart_manifest(PLATFORM.manifest_source(ROOT), platform: PLATFORM, board: board)
    assert_includes source, "session system\n"
    assert_includes source, "start bleuart\n  enable YES\n  published_enable NO\n"
    assert_includes source, "  operations root_line\n"
    %w[inspect start].each { |facet| assert_includes source, "facet #{facet}\n  grantee @session.system\n" }
    refute_includes source, "domain echo\n"
    plain = Erx::BtDomain.app_manifest(PLATFORM.manifest_source(ROOT), platform: PLATFORM)
    domains = ->(text) { Erx::Manifest::Edit.value(text, record: 'machine', field: 'max_domains') }
    assert_equal domains.call(plain) + 1, domains.call(source)
  end

  # Every cell declares the store's development grant, bt_state, whose row the build
  # derives to the Bluetooth domain; the bleuart cell, the one with root's template,
  # carries root's grant of the control tree from the Pi 4's manifest, with room for it
  # and its replacement in max_connections.
  def test_the_cells_declare_the_store_and_the_bleuart_cell_grants_root_the_tree
    store = "service bt_state\n  server @domain.storage\n  interface files\n"
    plain = Erx::BtDomain.app_manifest(PLATFORM.manifest_source(ROOT), platform: PLATFORM)
    [Erx::BtDomain.manifest(PLATFORM.manifest_source(ROOT), platform: PLATFORM), plain].each do |source|
      assert_includes source, store
      refute_includes source, "facet bluetooth_root\n"
    end
    board = Erx::Platform.load(root: ROOT, name: Erx::BtDomain::BLEUART_PLATFORM).manifest_source(ROOT)
    source = Erx::BtDomain.bleuart_manifest(PLATFORM.manifest_source(ROOT), platform: PLATFORM, board: board)
    grant = source[source.index("facet bluetooth_root\n")..][/\Afacet bluetooth_root\n(?:  [^\n]*\n)+/]
    assert_includes grant, "  grantee @session.system\n  service @service.bluetooth\n"
    assert_includes grant, "  parameter rights rw\n"
    connections = ->(text) { Erx::Manifest::Edit.value(text, record: 'machine', field: 'max_connections') }
    echo = Erx::BtDomain.manifest(PLATFORM.manifest_source(ROOT), platform: PLATFORM)
    assert_equal connections.call(echo) - Erx::BtDomain::ECHO_CONNECTIONS + Erx::BtDomain::BLEUART_CONNECTIONS +
                 Erx::BtDomain::ROOT_BLUETOOTH_CONNECTIONS, connections.call(source)
    storage = ->(text) { Erx::Manifest::Edit.value(text, record: 'limits storage', field: 'connections') }
    assert_equal storage.call(echo) + Erx::BtDomain::STORAGE_CONNECTIONS, storage.call(source)
  end

  # bleuart's peers pass on their own passing lines alone: the shell peer's is not the
  # absent peer's, nor the serial peer's.
  def test_the_bleuart_rows_want_their_own_peer_s_line
    shell = Erx::BtDomain::Serial::BLEUART_SHELL
    Erx::BtDomain::Serial.check("bleuart passed shell\n", log: LOG, script: shell)
    Erx::BtDomain::Serial.check("bleuart passed absent\n", log: LOG, script: Erx::BtDomain::Serial::BLEUART_ABSENT)
    ["bleuart passed absent\n", "bleuart failed ps on the line lists the system domain's login service\n",
     "serial passed 65536 247\n"].each do |output|
      assert_raises(Erx::Error) { Erx::BtDomain::Serial.check(output, log: LOG, script: shell) }
    end
  end

  # The reset case wants the new controller process's facts; a timeout or a missing domain
  # is refused with what came.
  def test_the_reset_case_wants_the_new_bring_up_s_facts
    Erx::BtDomain.check_reset(%(6> {bt_reset,"\#{core => \#{free => 8},ready => \#{free => 8}}"}\r\n))
    ['{bt_reset,timeout}', '{bt_reset,{timeout,none}}', '{bt_ready,ok}'].each do |answer|
      error = assert_raises(Erx::Error) { Erx::BtDomain.check_reset(answer) }
      assert_includes error.message, answer
    end
  end

  # Stages 1 and 2 take their facts from abi/gatt's declarations of the echo's grant's
  # services: the scan the advertised UUIDs (nus's, not bondcheck's, which does not say
  # advertise), the dump and the exchange the table with each characteristic's access and
  # initial value, and the domain's GAP name.
  def test_the_gatt_rows_take_their_facts_from_the_declarations
    scripts = Erx::BtDomain::GattRows.scripts(ROOT)
    assert_equal %w[scan --uuid 6e400001-b5a3-f393-e0a9-e50e24dcca9e], scripts.fetch(:scan).words
    assert_equal scripts.fetch(:scan).words, scripts.fetch(:rescan).words
    refute_equal scripts.fetch(:scan).stem, scripts.fetch(:rescan).stem
    table = JSON.parse(scripts.fetch(:dump).words.fetch(2))
    assert_equal Erx::BtDomain::NAME, table.fetch('name')
    assert_equal Erx::BtDomain::ECHO_SERVICES, table.fetch('services').map { |service| service.fetch('name') }
    nus, bondcheck, gattcheck = table.fetch('services').map { |service| service.fetch('characteristics') }
    rx, tx = nus
    assert_equal({ 'write' => 'open', 'write_without_response' => 'open' }, rx.fetch('access'))
    assert_equal [244, { 'notify' => 'open' }, nil], [rx.fetch('max'), tx.fetch('access'), tx.fetch('value')]
    encrypted = bondcheck.first
    assert_equal ['encrypted', 'encrypted'.unpack1('H*')], [encrypted.fetch('access').fetch('read'), encrypted.fetch('value')]
    assert_equal %w[slow indicated], gattcheck.map { |characteristic| characteristic.fetch('name') }
    assert_equal({ 'write' => 'open', 'indicate' => 'open' }, gattcheck.last.fetch('access'))
    assert_equal %w[--service nus --rx rx --tx tx --check gattcheck --slow slow --indicated indicated],
                 scripts.fetch(:exchange).words.last(12)
  end

  # The echo cell runs the scan, the dump, the exchange and the serial row after the echo's
  # answer, then types the reset line, and scans again once the reset's answer came.
  def test_the_echo_cell_scans_again_after_the_reset
    shell = { name: 'release-shell', pattern: /x/, seconds: 1 }.freeze
    ran = []
    gatt = Erx::BtDomain::GattRows.scripts(ROOT)
    points = Erx::BtDomain.checkpoints([shell], serial: ->(script = :serial) { ran << script }, gatt: gatt)
    assert_equal %w[release-shell erlang-shell bt-ready bt-serial bt-reset], points.map { |point| point.fetch(:name) }
    serial, reset = points.last(2)
    assert_equal Erx::BtDomain.reset_line, serial.fetch(:type)
    serial.fetch(:verify).call("5> {bt_echo,attached}\r\n")
    assert_equal [*gatt.values_at(:scan, :dump, :exchange), :serial], ran
    reset.fetch(:verify).call(%(6> {bt_reset,"\#{ready => 1}"}\r\n))
    assert_equal gatt.fetch(:rescan), ran.last
  end

  # The pairing cell's manifest (stage 4's display, nodisplay and reconnection rows):
  # root's session template and its grant of the control tree, so btpair runs at root's
  # shell; the apps row offering ble with gatt bondcheck alone, so the Bluetooth domain
  # serves the bond check with no app; no echo domain and no bleuart; and the Bluetooth
  # domain restarted once, with room for its successor beside what its end leaves: one
  # more domain of its memory, its bt_state and root's grant made again, and the storage
  # domain's quota for root's data connection and both incarnations' bt_state.
  def test_the_pairing_manifest_restarts_the_domain_once_and_offers_the_bond_check
    board = Erx::Platform.load(root: ROOT, name: Erx::BtDomain::BLEUART_PLATFORM).manifest_source(ROOT)
    source = Erx::BtDomain.pair_manifest(PLATFORM.manifest_source(ROOT), platform: PLATFORM, board: board)
    domain = source[source.index("domain bt\n")..][/\Adomain bt\n(?:  [^\n]*\n)+/]
    assert_includes domain, "  restarts 1\n"
    assert_includes source, "session system\n"
    grant = source[source.index("facet bluetooth_root\n")..][/\Afacet bluetooth_root\n(?:  [^\n]*\n)+/]
    assert_includes grant, "  grantee @session.system\n  service @service.bluetooth\n"
    apps = source[source.index("\napps\n")..][/\A\napps\n(?:  [^\n]*\n)+/]
    assert_includes apps, "  gatt bondcheck\n"
    ["domain echo\n", "facet ble\n", "start bleuart\n", "domain media\n"].each { |text| refute_includes source, text }
    plain = Erx::BtDomain.app_manifest(PLATFORM.manifest_source(ROOT), platform: PLATFORM)
    value = ->(text, record, field) { Erx::Manifest::Edit.value(text, record: record, field: field) }
    assert_equal value.call(plain, 'machine', 'max_domains') + 1, value.call(source, 'machine', 'max_domains')
    assert_equal value.call(plain, 'machine', 'max_connections') + Erx::BtDomain::ROOT_BLUETOOTH_CONNECTIONS +
                 Erx::BtDomain::SUCCESSOR_CONNECTIONS, value.call(source, 'machine', 'max_connections')
    assert_equal value.call(plain, 'limits storage', 'connections') + Erx::BtDomain::STORAGE_CONNECTIONS +
                 Erx::BtDomain::SUCCESSOR_STORAGE_CONNECTIONS,
                 value.call(source, 'limits storage', 'connections')
    echo = Erx::BtDomain.manifest(PLATFORM.manifest_source(ROOT), platform: PLATFORM)
    assert_includes echo[echo.index("domain bt\n")..][/\Adomain bt\n(?:  [^\n]*\n)+/], "  restarts 0\n"
  end

  # The restart passes only when the domain's next incarnation answers its bring-up's
  # facts; no successor, no domain or a timeout is refused with what came.
  def test_the_restart_case_wants_the_successor_s_facts
    Erx::BtDomain.check_restart(%(7> {bt_restart,"\#{core => \#{free => 8}}"}\r\n))
    ['{bt_restart,{no_successor,[]}}', '{bt_restart,{no_domain,[]}}', '{bt_restart,{timeout,none}}'].each do |answer|
      error = assert_raises(Erx::Error) { Erx::BtDomain.check_restart(answer) }
      assert_includes error.message, answer
    end
    line = Erx::BtDomain.restart_line
    assert line.end_with?(".\r")
    assert_includes line, 'erlang:exit(erlang:whereis(erx_bt_fs),kill)'
  end

  # The pairing cell's checkpoints: the display and nodisplay windows at root's shell,
  # once root_1 has the line; then Ctrl-G, the menu's system shell and its Erlang shell,
  # where the restart line is typed, and at its answer the reconnection runs. Each row's
  # peer has its own address and key store in the cell's directory.
  def test_the_pairing_checkpoints_pair_twice_then_restart_then_reconnect
    shell = { name: 'release-shell', pattern: /\A# /n, seconds: 60 }.freeze
    points = Erx::BtDomain.pair_checkpoints([shell], peers: :peers, directory: '/cell')
    assert_equal %w[release-shell root_1-shell display-waiting display-passkey display-bonded nodisplay-waiting
                    nodisplay-bonded legacy-refused-waiting legacy-failed copied-refused-waiting copied-failed
                    repeat-refused-waiting repeat-refused-passkey repeat-failed repeat-wait repeat-waiting
                    repeat-passkey repeat-bonded forgot menu system-shell erlang-shell bt-restarted],
                 points.map { |point| point.fetch(:name) }
    assert_equal "btpair display\r", points[1].fetch(:type)
    assert_equal ["btpair nodisplay\r", "btpair nodisplay\r", "btpair display\r", "btpair display\r"],
                 points.values_at(6, 8, 10, 13).map { |point| point.fetch(:type) }
    rows = Erx::BtDomain.pair_rows('/cell')
    assert_equal Erx::BtPairPeer::Cells.forget_line(rows.last), points[17].fetch(:type)
    assert_equal Erx::ProductionImage::Run::CTRL_G, points[18].fetch(:type)
    assert_equal Erx::BtDomain.restart_line, points[21].fetch(:type)
    assert points.last.key?(:verify)
    assert_equal %w[authenticated unauthenticated], rows.map(&:level)
    refute_equal rows.first.identity.address, rows.last.identity.address
    refute_equal rows.first.identity.keystore, rows.last.identity.keystore
    assert(rows.all? { |row| row.identity.keystore.start_with?('/cell/') })
    # The copied row's and the copier's peers take the display row's address, each with a
    # key store of its own.
    refusals = Erx::BtDomain.refusal_rows('/cell')
    copier = Erx::BtDomain.copier('/cell')
    assert_equal [rows.first.identity.address] * 2, [refusals.fetch(:copied).row.identity.address, copier.address]
    keystores = [*rows, *refusals.values.map(&:row)].map { |row| row.identity.keystore } << copier.keystore
    assert_equal keystores.uniq, keystores
  end

  # The suite names its pairing cell after the others.
  def test_the_suite_names_the_pairing_cell
    assert_equal "#{Erx::QemuCells::LOCAL_ACCELERATOR}-1cpu-pair", Erx::BtDomain::Run.cells.last
  end
end
