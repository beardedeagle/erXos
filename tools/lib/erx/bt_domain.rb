# frozen_string_literal: true

# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause

require 'json'
require 'socket'
require_relative 'abi'
require_relative 'boot_record'
require_relative 'bt_pair_peer'
require_relative 'bumble'
require_relative 'display_domain'
require_relative 'error'
require_relative 'fiasco'
require_relative 'gatt_decl'
require_relative 'image_apps'
require_relative 'manifest_edit'
require_relative 'medium_boot'
require_relative 'output_directory'
require_relative 'pcie_domain'
require_relative 'process_group'
require_relative 'production_image'
require_relative 'qemu'
require_relative 'qemu_cells'
require_relative 'runner'
require_relative 'session_domain'

module Erx
  # QEMU virt's Bluetooth suite (docs/design-bluetooth.md, "On QEMU against Bumble"). Its
  # manifest is the development manifest with the Bluetooth domain added (manifest): the
  # line unit, the virtio console of the platform's line row, placed on the system domain,
  # which serves its line tree; the domain's rows; and its one `line` grant, naming that
  # console. The harness serves Bumble's two controllers on loopback ports (Controllers),
  # boots that manifest on MediumBoot's machine with the line's console joined to the first
  # controller's port (QemuPlan::Line), and from the system's Erlang shell, as a person
  # would type it, waits for the Bluetooth domain and then for its controller process's
  # bring-up, whose facts the line prints (line). The bring-up case passes when those facts
  # are a map: every step from the line's reset through the identify answered by Bumble's
  # controller over the console (check_ready).
  module BtDomain
    DOMAIN = 'bt'
    NODE = "#{DOMAIN}@erxos".freeze
    LINE_UNIT = 'line'
    # The GAP name the domain's arguments give it (ROWS), which a scanner on the board shows
    # and stage 2's dump reads over GATT (GattRows).
    NAME = 'erxos-bt'

    # The domain's memory, 32 MiB, a first figure above the PCIe domain's 25 MiB for an
    # interpreter domain of the same base with erx_bt and crypto loaded; it is not yet
    # measured at rest. Its outer budget is MediumBoot's, 1 MiB, as every service domain's.
    MEMORY = 32 << 20
    # The domain's rows (docs/design-bluetooth.md, "The Bluetooth domain"). Its runtime
    # limits are the PCIe domain's, whose max_frame, 131,072, is the line tree's floor,
    # files_max_frame_min (property 16). Its grant is a share of its own, 50 mcpu on CPU
    # 0, as the PCIe domain's. Its arguments name it, so a scanner tells
    # it from the host. Its release's script starts erx_bt, whose start names the mints of
    # ble and of bluetooth, its control tree, and its -eval starts the rest of the stack
    # once init holds the ready answer's facets, the line grant among them. The services
    # ble and bluetooth, which the domain serves, have no grant here: their rows make the
    # domain service accept the mints the domain names. The service bt_state is the
    # store's development grant, which the storage domain mints only where a row declares
    # it and whose one row the build derives, read-write to the server of ble
    # (docs/design-bluetooth.md, "The Bluetooth domain"): a connection between the domain
    # and the storage domain. A connection counts against both its ends' quotas, so the
    # domain's connections quota of 5 holds its bt_state grant, the one client of ble each
    # cell has, the echo domain, the app or bleuart, with bleuart's successor while the
    # bleuart cell's stop and start overlap, and in that cell root's session's grant of
    # bluetooth and its replacement's (BLEUART_ROOT_RECORDS). The rows' restarts are 0, so
    # no successor of the domain itself needs room, except in the pairing cell, which
    # restarts it (pair_manifest) and makes the room.
    ROWS = <<~ROWS.freeze
      runtime_limits #{DOMAIN}
        max_frame 131072
        max_message_heap 131072
        funnel_depth 64
        exports 256
        tmp 0
        overlay 0
        atoms 16384
        foreign_atoms 1024
        processes 1024
      share #{DOMAIN}
        quota_ns 500000
        period_ns 10000000
        cpuset 1
        capacity_mcpu 50
        capacity_first 0
        slice_us 1000
        grace_us 5
        base 16
        ceiling 31
        flags none
      limits #{DOMAIN}
        memory #{MEMORY}
        outer #{MediumBoot::DOMAIN_OUTER}
        grant @share.#{DOMAIN}
        spaces none
        lane 4096
        connections 5
        crash 0
        flags none
        runtime_limits @runtime_limits.#{DOMAIN}
        band driver
        peer_held 4096
        peer_held_total 4096
      domain #{DOMAIN}
        principal @principal.system
        limits @limits.#{DOMAIN}
        kind service
        flags none
        runtime @artifact.emu
        release @artifact.#{DOMAIN}
        restarts 0
        restart_period_s 600
        args "-- -root / -bindir /bin -progname erl -home / -nouser -nocookie -no_epmd -proto_dist erx -erx_bt name \\"#{NAME}\\" -eval ok=erx_bt_top:start_stack()"
      service ble
        server @domain.#{DOMAIN}
        interface ble
      service bluetooth
        server @domain.#{DOMAIN}
        interface svc
      service bt_state
        server @domain.storage
        interface files
    ROWS

    # The echo domain (docs/design-bluetooth.md, "On QEMU against Bumble"): the handler of
    # nus that the serial peer talks to, erx_gatt_echo_test, in a domain of the suite's own,
    # since ble_grant refuses a grant to the system domain (B8). Its boot script, ECHO_BOOT,
    # is MediumBoot's with the client library and the echo, which only a test image carries
    # (ProductionImage#build_test_image).
    #
    # Its grant is a grant of its own from the Bluetooth domain's share record, 50 mcpu on
    # CPU 0: MediumBoot's eighth of a CPU does not fit the system share's reserve beside
    # the medium manifest's other domains (the planner refuses the web domain then), and
    # the suite leaves the media domain out (medium) for the same reason. Its
    # memory is the Bluetooth domain's MEMORY, reused unmeasured. Its arguments are
    # MediumBoot's without the halt, so it stays up.
    #
    # Its one facet is ble for nus, bondcheck, the bond check's service, which runs no
    # handler (docs/design-bluetooth.md, "The bond check"), and gattcheck, the exchange
    # check's ("The exchange check"): the grant names bondcheck so the Bluetooth domain
    # serves it, and the echo app attaches nus and gattcheck. The domain service makes it by introducing the two
    # domains, so the echo's limits allow one connection (the Bluetooth domain's already
    # allow one) and the machine's max_connections grows by ECHO_CONNECTIONS (manifest). Its
    # quantities are the ble interface's, which abi/services/ble.txt states and the row
    # leaves out.
    # The connections the echo domain's one facet, ble for its three services, adds to the machine's
    # max_connections (manifest).
    ECHO_CONNECTIONS = 1
    ECHO_DOMAIN = 'echo'
    # The services the echo domain's ble grant names (ECHO_ROWS), whose declarations stages 1
    # and 2 check (GattRows); the echo's serial service, its rx and its tx; and the exchange
    # check's service (abi/gatt/gattcheck.txt), its held write and its indication.
    ECHO_SERVICES = %w[nus bondcheck gattcheck].freeze
    ECHO_SERIAL = { service: 'nus', rx: 'rx', tx: 'tx' }.freeze
    ECHO_CHECK = { check: 'gattcheck', slow: 'slow', indicated: 'indicated' }.freeze
    ECHO_NODE = "#{ECHO_DOMAIN}@erxos".freeze
    ECHO_BOOT = ReleaseFiles.domain_boot('gatt_echo', applications: [*MediumBoot::DOMAIN_BOOT.applications, 'erx_bt_client',
                                                                     'erx_gatt_echo_test'], test: true)
    ECHO_ROWS = <<~ROWS.freeze
      limits #{ECHO_DOMAIN}
        memory #{MEMORY}
        outer #{MediumBoot::DOMAIN_OUTER}
        grant @share.#{DOMAIN}
        spaces none
        lane 4096
        connections 1
        crash 0
        flags none
        runtime_limits @runtime_limits.system
        band interactive
        peer_held 4096
        peer_held_total 4096
      domain #{ECHO_DOMAIN}
        principal @principal.system
        limits @limits.#{ECHO_DOMAIN}
        kind service
        flags none
        runtime @artifact.#{ProductionImage::DOMAIN_RUNTIME_ARTIFACT}
        release @artifact.#{ECHO_BOOT.name}
        restarts 0
        restart_period_s 5
        args "#{MediumBoot::UP_ARGS.join(' ')}"
      facet ble
        grantee @domain.#{ECHO_DOMAIN}
        service @service.ble
        operations none
      #{ECHO_SERVICES.map { |service| "  parameter services \"#{service}\"" }.join("\n")}
    ROWS
    # The line grant (docs/design-bluetooth.md, "The controller's line"): the device the
    # platform's line unit holds, a virtio console, which states no rate or flow, and a
    # files tree's quantities, as the data volume's grants: requests of the floor
    # files_max_frame_min, 16 in flight.
    def self.line_grant(device) = "facet line\n  grantee @domain.#{DOMAIN}\n  service @service.line\n  operations none\n" \
                                  "  max_request 131072\n  in_flight 16\n  reductions 100000\n  period_ns 1000000000\n" \
                                  "  max_heap_size 262144\n  parameter device \"#{device}\"\n"

    # The device of platform's line unit, a Platform of QEMU virt: its one device's path.
    def self.line_device(platform)
      devices = platform.record.fetch('units').select { |unit| unit.fetch('key') == LINE_UNIT }.flat_map { |unit| unit.fetch('devices') }
      raise Error, "the platform's line unit is not one serial device" unless devices.size == 1 && devices.first.fetch('role') == 'serial'

      devices.first.fetch('path')
    end

    # The suite's manifest from the development manifest's text, source, on platform: the
    # cells' medium manifest (medium) with the echo domain's rows (ECHO_ROWS), and room
    # for the echo domain: one more domain of MEMORY in the principal's quota and
    # max_domains, and the ECHO_CONNECTIONS its grant makes in max_connections.
    def self.manifest(source, platform:)
      MediumBoot.grown(medium(source, platform: platform) + ECHO_ROWS, memory: MEMORY + MediumBoot::DOMAIN_OUTER,
                                                                       domains: 1, connections: ECHO_CONNECTIONS)
    end

    # The medium manifest both cells start from, from the development manifest's text,
    # source, on platform: the line unit on the system domain, with root_memory grown by its
    # DMA memory (Manifest::Edit.with_unit), without the media domain, then MediumBoot's
    # medium manifest with the Bluetooth domain's rows (ROWS) and line grant and room for
    # one domain of MEMORY. The echo cell leaves the media domain out for the 50 mcpu its
    # Bluetooth and echo domains' 100 need beside the others (2,325 at most); the app cell
    # starts from the same manifest, so it boots no domain the echo cell leaves out.
    # MediumBoot drops the system principal's session template, as for every medium cell:
    # the shell the line is typed at runs on the console, and the room one more domain
    # gives the principal makes no more sessions that the display's grants would have to
    # fit in its outer budget. The restarts are 0, so a failed bring-up that ends a domain
    # stays ended, unless a cell sets them (pair_manifest).
    def self.medium(source, platform:)
      units = platform.record.fetch('units')
      lined = Manifest::Edit.with_unit(Manifest::Edit.without_domain(source, 'media', units: units), LINE_UNIT,
                                       holder: 'system', units: units)
      MediumBoot.manifest(lined, row: ROWS + line_grant(line_device(platform)), domains: 1, domain_memory: MEMORY)
    end
    private_class_method :medium
    # The app cell (docs/design-bluetooth.md, "On QEMU against Bumble", and "Decisions", 7):
    # the installed-app echo of decisions 6 and 7, examples/echo (ImageApps::ECHO), which
    # declares gatt nus, lies in the image's system partition enabled, and answers through
    # its own session's ble grant, which the build derives from the apps row and the
    # domain service narrows to the package's gatt. APP_NAME is its package's name,
    # ADMITTED and ECHOING the lines the system logs at its admission and the app once its
    # handler has attached nus, and APP_SECONDS how long the shell's check waits for both.
    APP_CELL = '-app'
    APP_NAME = 'echo'
    APP_GATT = %w[nus].freeze
    ADMITTED = /packages: admitted #{APP_NAME}\r?\n/n
    ECHOING = /erx_echo: echoing nus/n
    APP_SECONDS = 240

    # The app cell's manifest from the development manifest's text, source, on platform:
    # the cells' medium manifest (medium) without the echo domain's rows, and with the apps
    # row offering ble beside its services and APP_GATT as its gatt (Manifest::Edit.offering),
    # so the one grant of ble for nus is the app template's.
    def self.app_manifest(source, platform:)
      Manifest::Edit.offering(medium(source, platform: platform), service: 'ble', gatt: APP_GATT)
    end

    # The bleuart cell (docs/design-bluetooth.md, "The console", and "Decisions", 7):
    # bleuart in the echo's place, since both handle nus. Its records are the Raspberry
    # Pi 4's development manifest's, their one source (BLEUART_RECORDS): the principal,
    # its session template, its ble and login grants and its start row. STOPPED and STARTED
    # are the lines the console prints at `service bleuart stop` and `start`.
    BLEUART_CELL = '-bleuart'
    BLEUART_PLATFORM = 'raspi4b'
    BLEUART_RECORDS = [%w[principal bleuart], %w[session bleuart], %w[facet bleuart_ble], %w[facet bleuart_login],
                       %w[start bleuart]].freeze
    # Root's session's grants that the cell keeps, from the development manifest it boots
    # (config/manifest/development.txt) for `service bleuart stop`: inspect, through which
    # it reads the rows at /proc/apps, and start, the start service's tree, through which
    # it stops bleuart's row.
    ROOT_SESSION_RECORDS = [%w[facet inspect], %w[facet start]].freeze
    # The connections bleuart's session makes: its system connection, its ble connection
    # and the line root_line mints (config/manifest/raspi4b-development.txt).
    BLEUART_CONNECTIONS = 3
    # Root's grant of the Bluetooth domain's control tree, which every development
    # manifest with a bt row gives root's template (docs/design-bluetooth.md, "Who is
    # granted it"), from the Pi 4's manifest, its one source. The bleuart cell is the one
    # with root's template, so the one that carries it. ROOT_BLUETOOTH_CONNECTIONS is what
    # it adds to max_connections, root's session's connection and its replacement's.
    # STORAGE_CONNECTIONS is what the storage domain's quota grows by in that cell, the
    # Bluetooth domain's bt_state beside root's session's data connection, its
    # replacement's and the four apps' packages, which take the quota's six; that cell does
    # not restart the Bluetooth domain, so it has no successor to make room for.
    BLEUART_ROOT_RECORDS = [%w[facet bluetooth_root]].freeze
    ROOT_BLUETOOTH_CONNECTIONS = 2
    STORAGE_CONNECTIONS = 1
    STOP_BLEUART = "service bleuart stop\r"
    STOPPED = /\AStopping bleuart\.\r\n/n
    STOP_SECONDS = 60
    START_BLEUART = "service bleuart start\r"
    STARTED = /\AStarting bleuart\.\r\n/n

    # The bleuart cell's manifest from the development manifest's text, source, on platform,
    # and the Pi 4's, board: the cells' medium manifest (medium) with the system principal's
    # session templates back, which MediumBoot drops, so the console logs root in and
    # root_line has root's session to answer; and bleuart's records, with room for its
    # principal's memory, its domain and its connections. Root's session gets back its
    # grants of ROOT_SESSION_RECORDS from source, which MediumBoot drops with the template,
    # and its grant of the control tree (BLEUART_ROOT_RECORDS) from board.
    def self.bleuart_manifest(source, platform:, board:)
      rows = named_records(board, BLEUART_RECORDS)
      text = medium(source, platform: platform) + ProductionImage.sessions(source) +
             Manifest::Frontend.records_text(named_records(source, ROOT_SESSION_RECORDS) + rows +
                                             named_records(board, BLEUART_ROOT_RECORDS))
      Manifest::Edit.grow(text, { %w[machine root_memory] => rows.first.decimal('memory'), %w[machine max_domains] => 1,
                                  %w[machine max_connections] => BLEUART_CONNECTIONS + ROOT_BLUETOOTH_CONNECTIONS,
                                  ['limits storage', 'connections'] => STORAGE_CONNECTIONS })
    end

    # The records of the manifest text source that names lists as [kind, name] pairs, in
    # that order; a name the manifest does not have is refused.
    def self.named_records(source, names)
      records = Manifest::Frontend.read(source).records
      names.map do |kind, name|
        records.fetch(kind, []).find { |record| record.name == name } ||
          raise(Error, "the development manifest has no #{kind} #{name}")
      end
    end
    private_class_method :named_records

    # The line typed at the Erlang shell, one expression per element: the wait for the
    # domain (PcieDomain::WAIT); BtFacts, run at the domain, its controller process's
    # bring-up facts (erx_bt_hci:facts/0) printed there as a string, or none before the
    # bring-up is ready: the facts' atoms are the Bluetooth domain's, and a frame to the
    # system domain creates no atom, so a term holding one of them arrives as an opaque
    # erx_foreign_reason; then BtReady(Last, K), which runs BtFacts every 100 ms at most
    # K times until it answers a string, and answers it, or {timeout, Last}, the last
    # answer. Every variable of its own starts with Bt, which nothing else the shell runs
    # binds. BRING_UP is the line without its answer, which the restart line shares.
    BRING_UP = [
      *PcieDomain::WAIT,
      "BtDom=PcWait(#{NODE},1200)",
      # BtFacts(): run at the domain, the bring-up's facts as a string, or none.
      'BtFacts=fun()->case erx_bt_hci:facts() of #{ready:=none}->none;' \
      '#{ready:=BtM}->lists:flatten(io_lib:format("~0p",[BtM])) end end',
      # BtReady(Last, K): BtFacts every 100 ms, each call given 1 s, at most K times.
      "BtReady=fun BtR(BtA,0)->{timeout,BtA};BtR(_,BtK)->case catch erpc:call(#{NODE},BtFacts,1000) of " \
      '[$#|_]=BtF->BtF;BtO->timer:sleep(100),BtR(BtO,BtK-1) end end'
    ].freeze
    def self.line = [
      *BRING_UP,
      # The answer: the facts, or why none came.
      "io:format(\"~0kp~n\",[{bt_ready,case BtDom of timeout->{no_domain,PcFind(#{NODE})};_->BtReady(none,600) end}])"
    ].join(',').concat(".\r").freeze

    # The line typed once the bring-up answered, in the same shell, whose PcWait and PcFind
    # it reuses: the wait for the echo domain, then BtEcho(K), which asks the echo domain
    # every 100 ms, at most K times, whether both its handlers have attached, the serial
    # handler nus and erx_gatt_echo_check gattcheck, and answers attached or timeout. Each,
    # an erx_gatt_service, answers sys:get_state/2 only once its init returned, which is
    # after its attach succeeded, so a state means the registry has the handler the peer's
    # writes reach. The question runs at the echo domain and answers a boolean, so no atom
    # of its own crosses back.
    def self.echo_line = [
      "BtEchoDom=PcWait(#{ECHO_NODE},1200)",
      'BtEchoRuns=fun()->lists:all(fun(BtH)->case catch sys:get_state(BtH,500) of {\'EXIT\',_}->false;_->true end end,' \
      '[erx_gatt_serial,erx_gatt_echo_check]) end',
      "BtEcho=fun BtE(0)->timeout;BtE(BtK)->case catch erpc:call(#{ECHO_NODE},BtEchoRuns,1000) of " \
      'true->attached;_->timer:sleep(100),BtE(BtK-1) end end',
      "io:format(\"~0kp~n\",[{bt_echo,case BtEchoDom of timeout->{no_domain,PcFind(#{ECHO_NODE})};_->BtEcho(100) end}])"
    ].join(',').concat(".\r").freeze

    # The line typed once stages 1 and 2 have run, in the same shell, whose BtReady it
    # reuses: a reset of the controller (docs/design-bluetooth.md, "A reset"), made by
    # killing the controller process, whose group's restart resets the line and brings
    # the controller up again (erx_bt_host_sup); then BtAgain(K), which asks every 100 ms,
    # at most K times, for the controller process until it is another than the one killed,
    # and answers the new one's bring-up facts through BtReady, or timeout.
    def self.reset_line = [
      'BtHci=fun()->whereis(erx_bt_hci) end',
      "BtOld=erpc:call(#{NODE},BtHci,1000)",
      "true=erpc:call(#{NODE},fun()->exit(BtOld,kill) end,1000)",
      "BtAgain=fun BtG(0)->timeout;BtG(BtK)->case catch erpc:call(#{NODE},BtHci,1000) of " \
      'BtOld->timer:sleep(100),BtG(BtK-1);BtP when is_pid(BtP)->BtReady(none,600);_->timer:sleep(100),BtG(BtK-1) end end',
      'io:format("~0kp~n",[{bt_reset,BtAgain(100)}])'
    ].join(',').concat(".\r").freeze

    # The answers' lines, which the shell's prompt may precede.
    ANSWER = /\A#{PcieDomain::PROMPT}\{bt_ready,/n
    ECHO_ANSWER = /\A#{PcieDomain::PROMPT}\{bt_echo,/n
    RESET_ANSWER = /\A#{PcieDomain::PROMPT}\{bt_reset,/n
    # How long the echo line may take: the domain's wait, 1,200 polls of 100 ms, and the
    # handler's 100 polls of at most 1.1 s, so the line answers within it, timeout included.
    ECHO_SECONDS = 240
    # How long the line may take to print its answer: the domain's wait (1,200 polls of
    # 100 ms), its boot, and the bring-up's 600 polls of at most 1.1 s; a bring-up that
    # needs them all fails the checkpoint without the line's own timeout answer.
    READY_SECONDS = 240

    # The pairing cell (docs/design-bluetooth.md, "On QEMU against Bumble", stage 4's
    # display, nodisplay, reconnection, forget and copier rows): on a medium, whose data volume holds the
    # store's bt_state, so the bonds the windows make outlive the Bluetooth domain's
    # restart, root's session runs `btpair display` and then `btpair nodisplay` as an
    # administrator would, each window answered by its own pairing peer
    # (BtPairPeer::Cells.pairing), and then the refusal rows run (REFUSALS,
    # BtPairPeer::Cells.refusals), and the nodisplay row's bond is forgotten while its
    # peer holds a link, after which a stranger and a copier connect
    # (BtPairPeer::Cells.forget); the system's Erlang shell then ends the domain
    # (restart_line), whose one restart (PAIR_RESTARTS) brings up its successor, and the
    # display row's peer reconnects with its kept key (BtPairPeer::Cells.reconnect). The
    # apps row offers ble with PAIR_GATT, the bond check, so the domain serves it with no
    # app installed ("The bond check").
    PAIR_CELL = '-pair'
    PAIR_GATT = %w[bondcheck].freeze
    PAIR_RESTARTS = 1
    # The successor's connections beside what its predecessor's end may still leave: its
    # bt_state and a spare, as SystemDomain::Regrant's (root's grant made again to the
    # successor is ROOT_BLUETOOTH_CONNECTIONS' replacement, since root's session is not
    # replaced in this cell); and the storage domain's for the successor's bt_state.
    SUCCESSOR_CONNECTIONS = 2
    SUCCESSOR_STORAGE_CONNECTIONS = 1
    # The rows' peers, each a static random address of its own and a key store in the
    # cell's directory; the reconnection reuses the display row's, the forget's held
    # link and stranger the nodisplay row's, and the copier takes the display row's
    # address with an empty key store of its own (copier).
    PAIR_PEERS = { 'display' => 'F0:E0:B1:00:00:01', 'nodisplay' => 'F0:E0:B1:00:00:02' }.freeze
    # The refusal rows (BtPairPeer::Cells.refusals), each with its peer's mode, flags and
    # window, the reason its window fails it with and the Pairing Failed reason the peer
    # hears: a peer with no window open; a legacy pairing; a peer with the display row's
    # address and an empty key store; a wrong passkey, then a pairing in the wait. Each
    # has an address of its own but copied, which takes the display row's.
    REFUSALS = {
      'nowindow' => { address: 'F0:E0:B1:00:00:03', mode: :none, flags: [], window: nil,
                      reason: nil, answer: 'PAIRING_NOT_SUPPORTED' },
      'legacy' => { address: 'F0:E0:B1:00:00:04', mode: :none, flags: %i[no_sc], window: 'nodisplay',
                    reason: 'secure_connections_required', answer: 'AUTHENTICATION_REQUIREMENTS' },
      'copied' => { address: PAIR_PEERS.fetch('display'), mode: :none, flags: %i[copied], window: 'nodisplay',
                    reason: 'already_bonded', answer: 'UNSPECIFIED_REASON' },
      'repeat' => { address: 'F0:E0:B1:00:00:05', mode: :keyboard, flags: [], window: 'display',
                    reason: 'confirm', answer: 'CONFIRM_VALUE_FAILED' }
    }.freeze
    RECONNECT = 'reconnect'

    # The pairing cell's manifest from the development manifest's text, source, on
    # platform, and the Pi 4's, board: the cells' medium manifest (medium) with the
    # Bluetooth domain's PAIR_RESTARTS, the system principal's session templates back, so
    # the console logs root in, root's grant of the control tree from board
    # (BLEUART_ROOT_RECORDS), the apps row offering ble with PAIR_GATT, and room for root's
    # grant and its replacement, the successor's (ROOT_BLUETOOTH_CONNECTIONS), for the
    # domain's successor (one more domain of MEMORY and SUCCESSOR_CONNECTIONS) and for the
    # storage domain's connections to root's session (STORAGE_CONNECTIONS, as the bleuart
    # cell's) and to the successor (SUCCESSOR_STORAGE_CONNECTIONS).
    def self.pair_manifest(source, platform:, board:)
      restarted = Manifest::Edit.set(medium(source, platform: platform), { ["domain #{DOMAIN}", 'restarts'] => PAIR_RESTARTS })
      text = restarted + ProductionImage.sessions(source) +
             Manifest::Frontend.records_text(named_records(board, BLEUART_ROOT_RECORDS))
      offered = Manifest::Edit.offering(text, service: 'ble', gatt: PAIR_GATT)
      grown = MediumBoot.grown(offered, memory: MEMORY + MediumBoot::DOMAIN_OUTER, domains: 1,
                                        connections: ROOT_BLUETOOTH_CONNECTIONS + SUCCESSOR_CONNECTIONS)
      Manifest::Edit.grow(grown, { ['limits storage', 'connections'] => STORAGE_CONNECTIONS + SUCCESSOR_STORAGE_CONNECTIONS })
    end

    # The line typed at the system's Erlang shell to restart the Bluetooth domain, one
    # expression per element: the waits (PcieDomain::WAIT), BtFacts and BtReady as line has
    # them, then BtNext(Id, K), which polls every 100 ms at most K times until the domain's
    # node has one ready domain whose id is not Id, and answers it or timeout. The answer:
    # the running domain found, erx_bt_fs killed there, whose end ends erx_bt_sup and so
    # the domain (erx_bt_sup's moduledoc), then the successor's bring-up facts, or why none
    # came. The kill's own answer is not waited on: the domain may end before it replies.
    def self.restart_line = [
      *BRING_UP,
      "BtNext=fun BtN(_,0)->timeout;BtN(BtI,BtK)->case PcFind(#{NODE}) of [\#{id:=BtJ}=BtD] when BtJ=/=BtI->BtD;" \
      '_->timer:sleep(100),BtN(BtI,BtK-1) end end',
      "io:format(\"~0kp~n\",[{bt_restart,case BtDom of \#{id:=BtWas}->" \
      "catch erpc:call(#{NODE},fun()->erlang:exit(erlang:whereis(erx_bt_fs),kill) end,1000)," \
      "case BtNext(BtWas,1200) of timeout->{no_successor,PcFind(#{NODE})};_->BtReady(none,600) end;" \
      "_->{no_domain,PcFind(#{NODE})} end}])"
    ].join(',').concat(".\r").freeze

    RESTART_ANSWER = /\A#{PcieDomain::PROMPT}\{bt_restart,/n
    # The restart's longest answer: the successor's wait (1,200 polls of 100 ms), its boot
    # and its bring-up, as READY_SECONDS bounds the first incarnation's.
    RESTART_SECONDS = READY_SECONDS

    module_function

    # The bring-up case: the answer, its prompt removed, is {bt_ready, Facts} with Facts a
    # map, printed at the Bluetooth domain as a string, or Error naming what came.
    READY_LINE = /\A\{bt_ready,"#\{.*\}"\}\z/n
    def check_ready(text)
      line = text.b.sub(/\A#{PcieDomain::PROMPT}/n, '').strip
      raise Error, "the Bluetooth domain's bring-up answered #{line.inspect}, not its facts" unless READY_LINE.match?(line)
    end

    # The reset case: the answer, its prompt removed, is {bt_reset, Facts}, the new
    # controller process's bring-up facts, or Error naming what came.
    RESET_LINE = /\A\{bt_reset,"#\{.*\}"\}\z/n
    def check_reset(text)
      line = text.b.sub(/\A#{PcieDomain::PROMPT}/n, '').strip
      raise Error, "the bring-up after a reset answered #{line.inspect}, not its facts" unless RESET_LINE.match?(line)
    end

    # The echo case: the answer, its prompt removed, is {bt_echo,attached}, or Error naming
    # what came.
    def check_echo(text)
      line = text.b.sub(/\A#{PcieDomain::PROMPT}/n, '').strip
      raise Error, "the echo domain answered #{line.inspect}, not that its handler attached nus" unless line == '{bt_echo,attached}'
    end

    # The production checkpoints to the command shell, then the Erlang shell, the line and
    # its answer, checked as the bring-up case, then the echo line and its answer, checked
    # as the echo case, after which serial runs the rows of stages 1 and 2 (gatt,
    # GattRows.scripts) and then the serial row, each for at most Serial::SECONDS; then the reset line
    # and its answer, checked as the reset case, after which the scan runs again. points
    # must end at the command shell.
    def checkpoints(points, serial:, gatt:)
      raise Error, 'the production checkpoints do not end at the shell' unless points.last.fetch(:name) == 'release-shell'

      [*points[0...-1], points.last.merge(type: ProductionImage::Run::ERL_LINE).freeze,
       ProductionImage::Run::ERLANG_SHELL.merge(type: BtDomain.line).freeze,
       { name: 'bt-ready', pattern: ANSWER, seconds: READY_SECONDS, verify: ->(text) { check_ready(text) },
         type: BtDomain.echo_line }.freeze,
       { name: 'bt-serial', pattern: ECHO_ANSWER, seconds: ECHO_SECONDS, verify_seconds: 4 * Serial::BOUND_SECONDS,
         verify: lambda { |text|
           check_echo(text)
           # Stage order, so stage 1's seeded fault fails the scan, not a later row's search for nus.
           gatt.values_at(:scan, :dump, :exchange).each { |script| serial.call(script) }
           serial.call
         }, type: BtDomain.reset_line }.freeze,
       { name: 'bt-reset', pattern: RESET_ANSWER, seconds: READY_SECONDS, verify_seconds: Serial::BOUND_SECONDS,
         verify: lambda { |text|
           check_reset(text)
           serial.call(gatt.fetch(:rescan))
         } }.freeze].freeze
    end

    # The app cell's checkpoints: the production checkpoints, the last at the command shell,
    # which waits in the serial log at log for the echo's ECHOING line, checks that the
    # system admitted the package (ADMITTED), and then runs the serial row through the app
    # (serial). points must end at the command shell.
    def app_checkpoints(points, log:, serial:)
      raise Error, 'the production checkpoints do not end at the shell' unless points.last.fetch(:name) == 'release-shell'

      check = lambda do |_text|
        seen = DisplayDomain.await_log(log, wait_seconds: APP_SECONDS) { |text| text.match?(ECHOING) }
        raise Error, "the #{APP_NAME} app logged no attach of nus within #{APP_SECONDS} s" unless seen.match?(ECHOING)
        raise Error, "the system did not admit the #{APP_NAME} package" unless seen.match?(ADMITTED)

        serial.call
      end
      [*points[0...-1], points.last.merge(verify: check, verify_seconds: APP_SECONDS + Serial::BOUND_SECONDS).freeze].freeze
    end

    # The bleuart cell's checkpoints: the production checkpoints, the last at the command
    # shell, where the shell peer (Serial::BLEUART_SHELL, run by peer) gets root's shell on
    # the line, interrupts a command with Ctrl-C, and reconnects to a new shell with the
    # one before it gone; then `service bleuart stop` typed at the console, and at its
    # STOPPED line the absent peer finds nus gone from the advertising data; then
    # `service bleuart start`, and at its STARTED line the present peer finds nus back.
    # points must end at the command shell.
    def bleuart_checkpoints(points, peer:)
      raise Error, 'the production checkpoints do not end at the shell' unless points.last.fetch(:name) == 'release-shell'

      [*points[0...-1],
       points.last.merge(verify: ->(_text) { peer.call(Serial::BLEUART_SHELL) }, verify_seconds: Serial::BOUND_SECONDS,
                         type: STOP_BLEUART).freeze,
       { name: 'bleuart-stopped', pattern: STOPPED, seconds: STOP_SECONDS, verify_seconds: Serial::BOUND_SECONDS,
         verify: ->(_text) { peer.call(Serial::BLEUART_ABSENT) }, type: START_BLEUART }.freeze,
       { name: 'bleuart-started', pattern: STARTED, seconds: STOP_SECONDS, verify_seconds: Serial::BOUND_SECONDS,
         verify: ->(_text) { peer.call(Serial::BLEUART_PRESENT) } }.freeze].freeze
    end

    # The restart case: the answer, its prompt removed, is {bt_restart, Facts} with Facts
    # the successor's bring-up facts, a map printed at the Bluetooth domain as a string, or
    # Error naming what came.
    RESTART_LINE_ANSWER = /\A\{bt_restart,"#\{.*\}"\}\z/n
    def check_restart(text)
      line = text.b.sub(/\A#{PcieDomain::PROMPT}/n, '').strip
      raise Error, "the Bluetooth domain's restart answered #{line.inspect}, not its successor's facts" unless
        RESTART_LINE_ANSWER.match?(line)
    end

    # The pairing rows, display then nodisplay, each with its peer's identity
    # (PAIR_PEERS) and a key store of its own in directory.
    def pair_rows(directory)
      [%w[display keyboard authenticated], %w[nodisplay none unauthenticated]].map do |window, mode, level|
        identity = BtPairPeer::Identity.new(address: PAIR_PEERS.fetch(window), address_type: 'random',
                                            keystore: File.join(directory, "#{window}.keys.json"))
        BtPairPeer::Cells::Row.new(name: window, mode: mode.to_sym, identity: identity, window: window, level: level)
      end
    end

    # The refusal rows' Refusals by name (REFUSALS), each peer's key store of its own in
    # directory; repeat's row bonds at authenticated in its second window.
    def refusal_rows(directory)
      REFUSALS.to_h do |name, row|
        identity = BtPairPeer::Identity.new(address: row.fetch(:address), address_type: 'random',
                                            keystore: File.join(directory, "#{name}.keys.json"))
        [name.to_sym,
         BtPairPeer::Cells::Refusal.new(
           row: BtPairPeer::Cells::Row.new(name: name, mode: row.fetch(:mode), identity: identity,
                                           window: row.fetch(:window), level: 'authenticated'),
           flags: row.fetch(:flags), reason: row.fetch(:reason), answer: row.fetch(:answer))]
      end
    end

    # The copier's identity: the display row's address, a key store of its own in
    # directory, which no pairing fills.
    def copier(directory)
      BtPairPeer::Identity.new(address: PAIR_PEERS.fetch('display'), address_type: 'random',
                               keystore: File.join(directory, 'copier.keys.json'))
    end

    # The pairing cell's checkpoints: the production checkpoints, the last at the command
    # shell, then root_1's shell, which root's login gives the line, where the display and
    # nodisplay windows run (BtPairPeer::Cells.pairing) with the peers that peers starts,
    # then the refusal rows (BtPairPeer::Cells.refusals) and the forget
    # (BtPairPeer::Cells.forget), whose answer types Ctrl-G, whose menu's system shell runs the Erlang
    # shell and the restart line, and at its answer, the successor's facts, the display
    # row's peer reconnects (BtPairPeer::Cells.reconnect). points must end at the command
    # shell and type nothing there, since root_1 takes the line next.
    def pair_checkpoints(points, peers:, directory:)
      raise Error, 'the production checkpoints do not end at the shell' unless points.last.fetch(:name) == 'release-shell'
      raise Error, 'the production checkpoints type at the shell' if points.last.key?(:type)

      rows = pair_rows(directory)
      bonds = BtPairPeer::Cells::Bonds.new
      root = { name: 'root_1-shell', pattern: SessionDomain.line(SessionDomain::SESSION_SHELL_BANNER),
               seconds: SessionDomain::SESSION_SECONDS }.freeze
      paired = BtPairPeer::Cells.refusals(BtPairPeer::Cells.pairing([*points, root], peers: peers, rows: rows, bonds: bonds),
                                          peers: peers, bonded: rows.first, bonds: bonds, **refusal_rows(directory))
      held, forgot = BtPairPeer::Cells.forget(paired.last, peers: peers, row: rows.last, kept: rows.first,
                                                           copier: copier(directory), bonds: bonds)
      reconnect = BtPairPeer::Cells.reconnect(peers, name: RECONNECT, row: rows.first, bonds: bonds)
      [*paired[0...-1], held, forgot.merge(type: ProductionImage::Run::CTRL_G).freeze,
       { name: 'menu', pattern: ProductionImage::Run::CTRL_G_MENU, seconds: 30, type: 's' }.freeze,
       { name: 'system-shell', pattern: ProductionImage::Run::MENU_LEFT, seconds: 30, type: ProductionImage::Run::ERL_LINE }.freeze,
       ProductionImage::Run::ERLANG_SHELL.merge(type: BtDomain.restart_line).freeze,
       { name: 'bt-restarted', pattern: RESTART_ANSWER, seconds: RESTART_SECONDS,
         verify_seconds: BtPairPeer::Cells::RECONNECT_SECONDS,
         verify: lambda { |text|
           check_restart(text)
           reconnect.call(text)
         } }.freeze].freeze
    end

    # Bumble's apps/controllers.py, unmodified, with its two controllers joined by its local
    # link, each on a TCP server transport bound to 127.0.0.1 (docs/design-bluetooth.md, "On
    # QEMU against Bumble"): the first for erXos's line, the second for a peer. It runs
    # under the runner's deadline tool in a process group of its own, standard input closed,
    # its output and Bumble's debug log, which shows every HCI packet, in log.
    module Controllers
      SCRIPT = 'apps/controllers.py'
      LOG_LEVEL = { 'BUMBLE_LOGLEVEL' => 'DEBUG' }.freeze
      LISTEN_SECONDS = 30
      KILL_AFTER_SECONDS = 10

      Ports = Data.define(:line, :peer)

      module_function

      # Runs the block with the controllers' Ports once both listen, and ends their process
      # group (ProcessGroup.terminate) when it returns or raises. seconds is their deadline,
      # timeout_program the tool that enforces it.
      def serve(environment, log:, seconds:, timeout_program:)
        line, peer = free_ports(2)
        ports = Ports.new(line: line, peer: peer)
        argv = [timeout_program, '-k', KILL_AFTER_SECONDS.to_s, seconds.to_s,
                *environment.argv(File.join(environment.tree, SCRIPT), *[ports.line, ports.peer].map { |port| "tcp-server:127.0.0.1:#{port}" })]
        pid = nil
        # The spawn and the pid's assignment are one step, so an interrupt cannot come between.
        Thread.handle_interrupt(Object => :never) do
          pid = Process.spawn(LOG_LEVEL, *argv, in: File::NULL, %i[out err] => [log, 'w', 0o600], pgroup: true)
        end
        begin
          listening(ports, pid: pid, log: log)
          yield ports
        ensure
          Thread.handle_interrupt(Object => :never) { ProcessGroup.terminate(pid) }
        end
      end

      # count distinct loopback ports the kernel picks, each held until all are picked.
      # Another process may take one between its release and Bumble's bind; Bumble then
      # ends, which listening reports.
      def free_ports(count)
        servers = []
        count.times { servers << TCPServer.new('127.0.0.1', 0) }
        servers.map { |server| server.addr[1] }
      ensure
        servers.each(&:close)
      end

      # Waits until the peer's port accepts a connection, which it closes at once, and the
      # controllers still run. controllers.py opens the line's transport first, so the peer's
      # listening means the line's does; the line's port is never touched, since every
      # connection to a Bumble server transport shares one sink, which a probe's end would
      # clear after QEMU had connected. Refused when the controllers end or LISTEN_SECONDS
      # pass first.
      def listening(ports, pid:, log:)
        limit = Process.clock_gettime(Process::CLOCK_MONOTONIC) + LISTEN_SECONDS
        begin
          Socket.tcp('127.0.0.1', ports.peer, connect_timeout: 1).close
        rescue Errno::ECONNREFUSED, Errno::ETIMEDOUT
          ended!(pid, log)
          raise Error, "Bumble's controllers did not listen on #{ports.peer} within #{LISTEN_SECONDS} s; see #{log}" if
            Process.clock_gettime(Process::CLOCK_MONOTONIC) > limit

          sleep(0.2)
          retry
        end
        ended!(pid, log)
      end

      # Refuses controllers that have ended, as they do when another process holds a port.
      def ended!(pid, log)
        raise Error, "Bumble's controllers ended before both their ports listened; see #{log}" if Process.wait(pid, Process::WNOHANG)
      end
    end

    # A peer of test/bt/peer on the controllers' second port (docs/design-bluetooth.md, "On
    # QEMU against Bumble"), under the runner's deadline tool, standard input closed, its
    # standard output in STEM.out and its standard error, where Bumble's warnings go, in
    # STEM.log. A run passes when the peer exits 0 having printed its one passing line,
    # PASSED; check reads at most MAX_OUTPUT bytes of what it printed. words come before the
    # transport on its command line.
    module Serial
      Script = Data.define(:path, :words, :passed, :stem)
      # The serial row, stage 3: 64 KiB through the handler of nus and back.
      SERIAL = Script.new(path: 'test/bt/peer/serial_peer.py', words: [].freeze,
                          passed: /\Aserial passed [0-9]+ [0-9]+\n\z/, stem: 'serial-peer')
      # bleuart's rows ("The console"): root's shell on the line, nus gone from the
      # advertising data once bleuart has stopped, and back once it has started again
      # (BtDomain.bleuart_checkpoints).
      BLEUART_SHELL = Script.new(path: 'test/bt/peer/bleuart_peer.py', words: %w[shell].freeze,
                                 passed: /\Ableuart passed shell\n\z/, stem: 'bleuart-shell')
      BLEUART_ABSENT = Script.new(path: 'test/bt/peer/bleuart_peer.py', words: %w[absent].freeze,
                                  passed: /\Ableuart passed absent\n\z/, stem: 'bleuart-absent')
      BLEUART_PRESENT = Script.new(path: 'test/bt/peer/bleuart_peer.py', words: %w[present].freeze,
                                   passed: /\Ableuart passed present\n\z/, stem: 'bleuart-present')
      # A peer's own bounds: the serial peer's scan, its connection, 64 KiB of writes with
      # response and their drain, with a margin, which bound bleuart's peers too. A
      # checkpoint's verify may take this long.
      SECONDS = 300
      # The longest the row may take: the peer's deadline, its kill's grace and the
      # interpreter's start.
      BOUND_SECONDS = SECONDS + Controllers::KILL_AFTER_SECONDS + 10
      MAX_OUTPUT = 4096
      # The deadline tool's status when the deadline passed (GNU timeout).
      TIMED_OUT = 124

      module_function

      def run(environment, root:, port:, directory:, timeout_program:, script: SERIAL)
        out = File.join(directory, "#{script.stem}.out")
        log = File.join(directory, "#{script.stem}.log")
        argv = [timeout_program, '-k', Controllers::KILL_AFTER_SECONDS.to_s, SECONDS.to_s,
                *environment.argv(File.join(root, script.path), *script.words, "tcp-client:127.0.0.1:#{port}")]
        status = nil
        Thread.handle_interrupt(Object => :never) do
          pid = Process.spawn(*argv, in: File::NULL, out: [out, 'w', 0o600], err: [log, 'w', 0o600], pgroup: true)
          begin
            Thread.handle_interrupt(Object => :immediate) { _, status = Process.wait2(pid) }
          ensure
            ProcessGroup.terminate(pid) unless status
          end
        end
        raise Error, "the peer #{script.stem} did not end within #{SECONDS} s; see #{log}" if status.exitstatus == TIMED_OUT

        check(File.open(out, 'rb') { |file| file.read(MAX_OUTPUT) }.to_s, log: log, script: script)
        raise Error, "the peer #{script.stem} exited #{status.exitstatus.inspect} after its passing line; see #{log}" unless status.success?
      end

      # The peer's output is its one passing line, or Error with what it printed, escaped,
      # and the log its standard error went to.
      def check(output, log:, script: SERIAL)
        raise Error, "the peer #{script.stem} printed #{output.b.inspect}, not its passing line; see #{log}" unless
          script.passed.match?(output.b)
      end
    end

    # Stages 1 and 2 of the echo cell (docs/design-bluetooth.md, "On QEMU against Bumble"):
    # test/bt/peer/gatt_peer.py's modes as Serial scripts, each given as words the facts it
    # checks, derived from abi/gatt's declarations of the services the echo's grant names
    # (ECHO_SERVICES): scan the advertised services' UUIDs, before the reset and after it
    # (rescan); dump the table and the domain's NAME; exchange the table, the echo's
    # serial service (ECHO_SERIAL) and the exchange check's service (ECHO_CHECK).
    module GattRows
      PEER = 'test/bt/peer/gatt_peer.py'

      module_function

      def scripts(root)
        services = served(root)
        table = JSON.generate({ name: NAME, services: services.map { |service| service_term(service) } })
        uuids = services.select(&:advertise).flat_map { |service| ['--uuid', uuid_text(service.uuid)] }
        scan = script('scan', uuids)
        { scan: scan, rescan: scan.with(stem: 'gatt-rescan'), dump: script('dump', ['--table', table]),
          exchange: script('exchange', ['--table', table, *ECHO_SERIAL.merge(ECHO_CHECK).flat_map { |key, name| ["--#{key}", name] }]) }.freeze
      end

      # The declarations of ECHO_SERVICES, in that order.
      def served(root)
        declared = GattDecl.services(root: root, schema: ABI::Model.validate(ABI::Sources.read(root: root)))
        ECHO_SERVICES.map do |name|
          declared.find { |service| service.name == name } || raise(Error, "abi/gatt declares no service #{name}")
        end
      end

      def service_term(service)
        { name: service.name, uuid: uuid_text(service.uuid), advertise: service.advertise,
          characteristics: service.characteristics.map do |characteristic|
            { name: characteristic.name, uuid: uuid_text(characteristic.uuid), max: characteristic.max,
              access: characteristic.access, value: characteristic.value&.unpack1('H*') }
          end }
      end

      # A UUID as Bumble's UUID() reads it: four hex digits, or the 8-4-4-4-12 form.
      def uuid_text(uuid)
        return format('%04X', uuid.value) if uuid.bits == 16

        format('%032x', uuid.value).unpack('a8a4a4a4a12').join('-')
      end

      def script(mode, words) = Serial::Script.new(path: PEER, words: [mode, *words].freeze,
                                                   passed: /\Agatt passed #{mode}\n\z/, stem: "gatt-#{mode}")
    end

    # Boots the echo domain's image, then the app cell's medium, then the bleuart cell's,
    # then the pairing cell's, each under HVF with one CPU against Bumble's controllers.
    # Returns { "hvf-1cpu" => 'passed', "hvf-1cpu-app" => 'passed', "hvf-1cpu-bleuart" =>
    # 'passed', "hvf-1cpu-pair" => 'passed' }; a boot that does not reach the bring-up's
    # facts, the echo's start, the serial row's pass, stages 1 and 2's passes (GattRows), the
    # reset's bring-up, bleuart's, or the pairings, the restart and the reconnection raises.
    class Run
      CELL_CPUS = 1

      def initialize(root:, runner: Runner.new(owner_root: root, log_dir: File.join(root, 'build/logs')),
                     compiler: ENV.fetch('ERX_CLANG', ''), linker: ENV.fetch('ERX_LLD', ''), qemu: 'qemu-system-aarch64',
                     platform: Platform.development(root))
        @root = File.expand_path(root)
        @runner = runner
        @compiler = compiler
        @linker = linker
        @qemu = qemu
        @machine = MediumBoot.machine(platform)
        @manifest = BtDomain.manifest(platform.manifest_source(@root), platform: platform)
        @app_manifest = BtDomain.app_manifest(platform.manifest_source(@root), platform: platform)
        board = Platform.load(root: @root, name: BLEUART_PLATFORM).manifest_source(@root)
        @bleuart_manifest = BtDomain.bleuart_manifest(platform.manifest_source(@root), platform: platform, board: board)
        @pair_manifest = BtDomain.pair_manifest(platform.manifest_source(@root), platform: platform, board: board)
      end

      # The cells' names: the echo domain's, the app cell's, the bleuart cell's, then the
      # pairing cell's.
      def self.cells
        cell = "#{QemuCells::LOCAL_ACCELERATOR}-#{CELL_CPUS}cpu"
        [cell, "#{cell}#{APP_CELL}", "#{cell}#{BLEUART_CELL}", "#{cell}#{PAIR_CELL}"].freeze
      end

      # Packs the test image, which carries ECHO_BOOT, once, and boots it; then packs the
      # app cell's medium, which carries the echo package, and boots it; then the bleuart
      # cell's, which carries bleuart's release; then the pairing cell's.
      def call(jobs: 4, build: true)
        fiasco = Fiasco.new(root: @root, runner: @runner, compiler: @compiler)
        fiasco.build(jobs: jobs) if build
        echo_cell, app_cell, bleuart_cell, pair_cell = Run.cells
        echo_boot(echo_cell, fiasco)
        app_boot(app_cell, fiasco)
        bleuart_boot(bleuart_cell, fiasco)
        pair_boot(pair_cell, fiasco)
        { echo_cell => 'passed', app_cell => 'passed', bleuart_cell => 'passed', pair_cell => 'passed' }
      end

      # The pairing cell: a medium of pair_manifest with no package, booted as the app
      # cell's is, to the command shell, where root's session takes the line for the
      # windows and the system shell restarts the Bluetooth domain
      # (BtDomain.pair_checkpoints). The peers' key stores lie in the cell's directory.
      def pair_boot(cell, fiasco)
        directory = cell_directory(cell)
        medium_boot(directory, fiasco, manifest: @pair_manifest, apps: ImageApps.none) do |points, _log|
          ->(_serial, peers) { BtDomain.pair_checkpoints(points, peers: peers, directory: directory) }
        end
      end

      private

      # The echo domain's cell: one boot of the test image to the command shell, then the
      # lines' answers and the serial row.
      def echo_boot(cell, fiasco)
        image = ProductionImage.clear_directory(root: @root, path: File.join(@root, 'build/bt/image'))
        nothing = ProductionImage::Added.new(entries: [].freeze, inputs: [].freeze, imports: {}.freeze)
        built = production(fiasco).build_test_image(directory: image, added: nothing, domains: [ECHO_BOOT],
                                                    manifest_source: @manifest)
        directory = cell_directory(cell)
        points = ProductionImage::Run.checkpoints(built, root: @root, watchdog: MediumBoot::Run::WATCHDOG, cpus: CELL_CPUS,
                                                         manifest_source: @manifest, memory_mib: @machine.memory_mib,
                                                         test_image: true)
        served(directory, ->(serial, _peers) { BtDomain.checkpoints(points, serial: serial, gatt: GattRows.scripts(@root)) }) do |checkpoints, line|
          qemu.run(platform: @machine.platform, accel: QemuCells::LOCAL_ACCELERATOR, cpus: CELL_CPUS, image: built.single,
                   memory_mib: @machine.memory_mib, directory: directory, line: line, checkpoints: checkpoints)
        end
      end

      # The app cell: the echo package (ImageApps::ECHO) packed as the card packs an
      # example and added to a medium of app_manifest, enabled; the harness plays the
      # firmware (MediumBoot.firmware_tree) and boots the medium's committed slot to the
      # command shell, where the echo's line and the serial row are checked
      # (BtDomain.app_checkpoints).
      def app_boot(cell, fiasco)
        directory = cell_directory(cell)
        package = ImageApps.packed(FileUtils.mkdir_p(File.join(directory, 'package')).first, example: ImageApps::ECHO,
                                                                                            root: @root, runner: @runner,
                                                                                            compiler: @compiler, linker: @linker).package
        apps = ImageApps.plan([package], enable: [APP_NAME])
        medium_boot(directory, fiasco, manifest: @app_manifest, apps: apps) do |points, log|
          ->(serial, _peers) { BtDomain.app_checkpoints(points, log: log, serial: serial) }
        end
      end

      # The bleuart cell: a medium of bleuart_manifest with no package, whose start table
      # runs bleuart at boot, booted as the app cell's is, to the command shell, where
      # bleuart's rows are checked (BtDomain.bleuart_checkpoints).
      def bleuart_boot(cell, fiasco)
        medium_boot(cell_directory(cell), fiasco, manifest: @bleuart_manifest, apps: ImageApps.none) do |points, _log|
          ->(peer, _peers) { BtDomain.bleuart_checkpoints(points, peer: peer) }
        end
      end

      # A medium of manifest carrying apps, in directory: the harness plays the firmware
      # (MediumBoot.firmware_tree) and boots the medium's committed slot under the
      # checkpoints the block answers, given the production checkpoints and the boot's
      # serial log, as a lambda of the peer runner and the pairing peers (served).
      def medium_boot(directory, fiasco, manifest:, apps:)
        built, written = production(fiasco).build_medium(directory: File.join(directory, 'image'), manifest_source: manifest,
                                                         apps: apps)
        medium = written.fresh(directory: directory)
        choice = BootRecord.read(medium)
        image = BootRecord.extract(medium, choice, output: File.join(directory, 'slot.boot'))
        disks = [QemuPlan::Disk.new(path: medium)].freeze
        tree = MediumBoot.firmware_tree(runner: @runner, qemu: @qemu, machine: @machine, image: image, disks: disks,
                                        choice: choice, cpus: CELL_CPUS, directory: directory)
        boot = File.join(directory, 'boot')
        points = ProductionImage::Run.checkpoints(built, root: @root, watchdog: MediumBoot::Run::WATCHDOG, cpus: CELL_CPUS,
                                                         manifest_source: manifest, memory_mib: @machine.memory_mib)
        served(directory, yield(points, Qemu.serial_log(boot))) do |checkpoints, line|
          qemu.run(platform: @machine.platform, accel: QemuCells::LOCAL_ACCELERATOR, cpus: CELL_CPUS, image: image,
                   memory_mib: @machine.memory_mib, directory: boot, dtb: tree, disks: disks, line: line,
                   checkpoints: checkpoints)
        end
      end

      def production(fiasco) = ProductionImage.new(root: @root, runner: @runner, compiler: @compiler, linker: @linker,
                                                   machine: @machine, fiasco: fiasco)

      def qemu = Qemu.new(root: @root, runner: @runner, program: @qemu)

      # The cell's owner-only directory under build/bt, emptied.
      def cell_directory(cell)
        path = ProductionImage.clear_directory(root: @root, path: File.join(@root, 'build/bt', cell))
        OutputDirectory.prepare(root: @root, path: path, mode: 0o700)
      end

      # Bumble's controllers served for a boot's length, their log bumble.log in directory
      # beside the peers', and the block given the checkpoints that points_for answers for
      # the peer runner's lambda, which runs a Serial::Script (the serial row's by default),
      # and the cell's pairing peers (BtPairPeer::Peers), each a Session of pair_peer.py on
      # the controllers' second port with its files in directory, ended with the boot; and
      # the line to join to the first controller. Their deadline outlasts QEMU's and the
      # checkpoints' seconds, each verify's included, by their own wait to listen and a
      # minute for QEMU's start.
      def served(directory, points_for)
        Bumble.use(root: @root, runner: @runner) do |environment|
          serial = nil
          spawn = nil
          # serial and spawn are set below, once the controllers' ports are known, before any
          # checkpoint runs.
          spawner = ->(name, **options) { spawn.call(name, **options) }
          BtPairPeer::Peers.serve(spawner) do |peers|
            checkpoints = points_for.call(->(script = Serial::SERIAL) { serial.call(script) }, peers)
            seconds = checkpoints.sum { |point| point.fetch(:seconds) + point.fetch(:verify_seconds, 0) } +
                      Controllers::LISTEN_SECONDS + 60
            Controllers.serve(environment, log: File.join(directory, 'bumble.log'), seconds: seconds,
                                           timeout_program: @runner.timeout_program) do |ports|
              serial = lambda do |script|
                Serial.run(environment, root: @root, port: ports.peer, directory: directory,
                                        timeout_program: @runner.timeout_program, script: script)
              end
              spawn = lambda do |name, mode:, identity:, subscribe:, flags:|
                argv = BtPairPeer.argv(environment, root: @root, port: ports.peer, mode: mode, identity: identity,
                                                    subscribe: subscribe, flags: flags,
                                                    timeout_program: @runner.timeout_program)
                BtPairPeer::Session.spawn(argv, directory: directory, stem: name)
              end
              yield checkpoints, QemuPlan::Line.new(port: ports.line)
            end
          end
        end
      end
    end
  end
end
