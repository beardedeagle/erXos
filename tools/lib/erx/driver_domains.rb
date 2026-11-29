# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require_relative 'block_device'
require_relative 'net_device'
require_relative 'platform'

module Erx
  # The drivers' domains on QEMU virt: what ends a domain that holds a device, and how it
  # comes back. The storage domain holds the block unit and runs the block driver and
  # littlefs's /data (docs/design-stopgap.md, "littlefs in the storage domain"); a failure
  # of littlefs ends that domain, whose restart gives it the device again and mounts /data
  # afresh.
  #
  # The littlefs restart boots the block device suite's test image (block_device.rb, which
  # builds it with the test module erx_blk_check) on a fresh medium and starts the module's
  # `lfs_restart` entry in the system domain. Its lines, in this order and no others
  # starting with "blk: ", each the text of a debug log record (BlockDevice::DRIVER_LINE):
  #
  #   blk: lfs wrote 10000 bytes    at the storage domain's node, /data/restarted written
  #                                 with DATA_BYTES bytes and closed
  #   blk: lfs worker found         the node's littlefs worker, the process the erx_lfs
  #                                 owner links to besides its supervisor, is found,
  #                                 and is killed a moment after this line leaves the node
  #   blk: storage domain ended     the system domain sees storage@erxos go down
  #   blk: storage domain back      the domain's next incarnation runs erx_storage
  #   blk: lfs read back 10000 bytes
  #                                 /data/restarted, read at the new incarnation, holds
  #                                 what was written: the same volume, mounted afresh
  #   blk: done
  #
  # A domain that stays up prints "blk: storage domain did not end" after a minute, one
  # that does not come back "blk: storage domain not back", and a step that fails at the
  # storage node "blk: no driver: REASON" or its own "failed" line.
  #
  # The block driver's kill boots the same image on a fresh medium and starts the module's
  # `blk_kill` entry, which kills the driver while a transfer runs through /data. A failure
  # of the driver ends the domain as littlefs's does (docs/design-stopgap.md), and the
  # restart's driver resets the device before littlefs mounts the volume again. Its lines:
  #
  #   blk: lfs wrote kept files     at the storage domain's node, a few files written and
  #                                 closed under /data
  #   blk: transfer running         a process there writes /data/transfer piece by piece,
  #                                 synced every few pieces, telling the system domain of
  #                                 each sync that answered ok, and its first sync is done
  #   blk: block driver found       the node's block driver, the device process registered
  #                                 as erx_blk, is found and is killed a moment after this
  #                                 line leaves the node, while the transfer writes on
  #   blk: storage domain ended
  #   blk: storage domain back
  #   blk: lfs read back kept files each kept file holds what was written
  #   blk: transfer cut at a sync   /data/transfer holds the transfer's bytes up to a
  #                                 sync, at least to the last that answered ok and not
  #                                 all of them, and the transfer stopped at the driver's
  #                                 end or not before the domain's: the kill came
  #                                 mid-transfer and lost nothing synced
  #   blk: done
  #
  # Any other cut prints "blk: transfer cut at N bytes, S synced, HOW", where HOW is done
  # for a transfer that ended before the kill and driver_up for one that failed with the
  # driver still up.
  #
  # The corrupt volume boots the same image on a fresh medium whose /data a first boot
  # fills (the block device suite's data_write), and whose volume's superblock pair, both
  # copies of the root's metadata pair, the host then inverts. littlefs's mount never formats
  # (docs/design-f2fs.md, "What the switch deletes"), so each boot of the storage domain fails its mount with eintegrity and ends the domain,
  # and the domain service restarts it until its row's five restarts are spent. The second
  # boot starts the module's `lfs_corrupt` entry in the system domain, which prints
  #
  #   blk: storage domain ended 6 times
  #                                 its first boot and five restarts each ended, as the
  #                                 domain service's death records show
  #   blk: storage domain not restarted
  #                                 no incarnation is live, and none comes for a while
  #   blk: done
  #
  # and the harness then finds the data partition's bytes as the host left them. An
  # incarnation that runs erx_storage, which has mounted /data, prints "blk: storage
  # domain mounted /data after N ends" instead.
  #
  # The network domain holds the unit `net` and runs the network stack, which serves root's
  # session its grant, `net`, and the system domain its driver-control facet, `network_ctl`
  # (docs/design-system.md, "The network domain"). Its cells boot the development image with
  # a network device, as the network device suite does, and type at the console's shells.
  # The harness plays a host on the guest's link (NetDevice::Link): the guest answering its
  # ARP request and ICMP echo (NetDevice.exchange) shows that the guest's link holds a
  # lease. The system domain's Erlang shell finds the network domain's row by name in the
  # domain service, and reads root's `net` by erpc in root's session (NETWORK_LINE).
  #
  # * network_ctl (control_checkpoints): erx_driver_ctl's restart, stop and start of the
  #   unit `net` each answer ok (CONTROL_LINE). Afterwards the network domain's only ready
  #   row is still the first incarnation, root's `net` is the same pid, and vtnet0's link
  #   supervisor is a new pid (SAME_LINE). Once the link has its lease again, root's
  #   command shell pings slirp's gateway once (PING_ONCE).
  # * exhaustion (exhaust_checkpoints): the system's shell checks that the first
  #   incarnation is still the live one, then spawns a fun in the network domain that kills
  #   the stack's interfaces supervisor. The stack's top supervisor does not survive that
  #   (erx_net_sup, intensity 0), so the permanent erx_net application ends the domain. The
  #   shell then polls (EXHAUST_LINE) until the network domain's only row is a new
  #   incarnation that is ready, the system domain holds a new `network_ctl` and root's
  #   session a new `net`. Once the new incarnation has its lease, root's command shell
  #   pings the gateway, and its Erlang shell connects through slirp's guest forward and
  #   closes the connection.
  # * a connection across both restarts (demo_checkpoints), in root's Erlang shell: it
  #   opens a connection T through slirp's guest forward (DEMO_CONNECT_LINE); the system's
  #   shell restarts the unit `net` (DRIVER_RESTART_LINE), and once the link has its lease
  #   again, T still carries bytes both ways (SURVIVE_LINE). A process of root's session
  #   then echoes TRANSFER_PIECE bytes at a time over T (TRANSFER_LINE) while the system's
  #   shell kills the network domain's domain pid and polls, as for the exhaustion, until a
  #   new incarnation and both facets are new (KILL_LINE). The transfer must have ended
  #   with at least one round done and the end's answer: {error, econnaborted} to a call
  #   waiting when the connection ended with its domain, {error, closed} to one made
  #   after (docs/design-network-stack.md); a send on T after that is {error, closed}
  #   (RESULT_LINE). Once the new
  #   incarnation has its lease, a new connection opens through root's new `net`. A ping
  #   after the kill would cross the same new grant and lease as the exhaustion's.
  #
  # The funs are the harness's own, typed at the shells: no image carries a trigger.
  module DriverDomains
    RESTART_ARGUMENTS = ['-pa', BlockDevice::GUEST_PATH, '-run', BlockDevice::GUEST_MODULE, 'lfs_restart'].freeze
    # Seconds the guest has, after its banner, to print "blk: done": the storage domain
    # boots twice, and the kill waits up to a minute for the first to end.
    RESTART_SECONDS = 300
    KILL_ARGUMENTS = ['-pa', BlockDevice::GUEST_PATH, '-run', BlockDevice::GUEST_MODULE, 'blk_kill'].freeze
    CORRUPT_ARGUMENTS = ['-pa', BlockDevice::GUEST_PATH, '-run', BlockDevice::GUEST_MODULE, 'lfs_corrupt'].freeze
    # Seconds the corrupt volume's guest has: six boots of the storage domain, each ending
    # at its mount, within the guest's five-minute watch.
    CORRUPT_SECONDS = 360

    # An Erlang expression written over several lines, typed as the shell takes it: one
    # line, each line break with its indentation a single space, the slots filled.
    def self.erlang_line(template, **slots) = "#{format(template, **slots).gsub(/\s*\n\s*/, " ").strip}\r".freeze

    # The network cells' Erlang lines, each written as Erlang and typed as one line
    # (erlang_line). NETWORK_LINE binds, in the system's Erlang shell, the funs Net, the
    # network domain's rows in the domain service, and Link, vtnet0's link supervisor in
    # the network domain as a list; and the first incarnation's id I0 and node N0, root's
    # `net` R0, the system's `network_ctl` C0 and vtnet0's link supervisor L0. Every later
    # system-shell line reads these bindings. Link picks the supervisor at the network
    # domain's node, so the answer is pids alone: the system domain decodes the domain's
    # answers in safe mode and drops one that names an atom it lacks, as which_children's
    # module lists do (docs/design-runtime.md, edit 9).
    ROOT_NET = 'erpc:call(root_1@erxos, erx, cap, [net])'
    NETWORK_TEMPLATE = <<~'ERLANG'
      Net = fun() -> [D || #{name := {erx_ident, <<"network">>}} = D <-
                           erx_domain_core:domains(maps:get(core, sys:get_state(erx_domain_srv)))] end,
      [#{id := I0, node := N0}] = Net(),
      Link = fun() -> erpc:call(N0, fun() -> [P || {vtnet0, P, _, _} <- supervisor:which_children(erx_net_interfaces)] end) end,
      [L0] = Link(), R0 = %<root_net>s, C0 = erx:cap(network_ctl),
      {is_pid(L0), is_pid(R0), is_pid(C0)}.
    ERLANG
    CONTROL_TEMPLATE = <<~'ERLANG'
      {erx_driver_ctl:restart(C0, net), erx_driver_ctl:stop(C0, net), erx_driver_ctl:start(C0, net)}.
    ERLANG
    SAME_TEMPLATE = <<~'ERLANG'
      [L1] = Link(),
      {[I || #{id := I, state := ready} <- Net()] =:= [I0], %<root_net>s =:= R0, is_pid(L1) andalso L1 =/= L0}.
    ERLANG
    # Polls every 500 ms, at most RESTART_POLLS times, until the network domain's only row
    # is a ready incarnation other than the one whose id the slot id names, and both
    # facets are pids other than those the slots ctl and net name; then answers restarted.
    RESTART_POLL_TEMPLATE = <<~'ERLANG'
      (fun Poll(0) -> timeout;
           Poll(K) ->
               case {Net(), erx:cap(network_ctl), %<root_net>s} of
                   {[#{id := NewId, state := ready}], NewCtl, NewNet}
                     when NewId =/= %<id>s, is_pid(NewCtl), NewCtl =/= %<ctl>s, is_pid(NewNet), NewNet =/= %<net>s ->
                       restarted;
                   _ -> timer:sleep(500), Poll(K - 1)
               end
       end)(%<polls>d).
    ERLANG
    # Checks that the first incarnation is still the live one, kills erx_net_interfaces in
    # it, then polls for the next incarnation.
    EXHAUST_TEMPLATE = <<~'ERLANG' + RESTART_POLL_TEMPLATE
      [I0] = [Id || #{id := Id, state := ready} <- Net()], C0 = erx:cap(network_ctl), R0 = %<root_net>s,
      ok = erpc:cast(N0, fun() -> exit(whereis(erx_net_interfaces), kill) end),
    ERLANG
    # Binds the live incarnation's id I1 and domain pid P1 and its facets C1 and R1, kills
    # P1, which ends the domain, then polls for the next incarnation.
    KILL_TEMPLATE = <<~'ERLANG' + RESTART_POLL_TEMPLATE
      [#{id := I1, pid := P1}] = Net(), C1 = erx:cap(network_ctl), R1 = %<root_net>s,
      true = exit(P1, kill),
    ERLANG
    RESTART_POLLS = 400
    NETWORK_LINE = DriverDomains.erlang_line(NETWORK_TEMPLATE, root_net: ROOT_NET)
    CONTROL_LINE = DriverDomains.erlang_line(CONTROL_TEMPLATE)
    SAME_LINE = DriverDomains.erlang_line(SAME_TEMPLATE, root_net: ROOT_NET)
    EXHAUST_LINE = DriverDomains.erlang_line(EXHAUST_TEMPLATE, root_net: ROOT_NET, polls: RESTART_POLLS,
                                                               id: 'I0', ctl: 'C0', net: 'R0')
    KILL_LINE = DriverDomains.erlang_line(KILL_TEMPLATE, root_net: ROOT_NET, polls: RESTART_POLLS,
                                                         id: 'I1', ctl: 'C1', net: 'R1')
    # The demo's lines in root's Erlang shell, whose bindings are T, the connection, T2,
    # the one after the kill, Shell and Piece, TRANSFER_LINE's, and Result, RESULT_LINE's.
    # TRANSFER_LINE spawns a process that sends TRANSFER_PIECE
    # random bytes over T and reads them back, pausing TRANSFER_PAUSE_MS between rounds,
    # until a call fails or TRANSFER_ROUNDS are done, and sends the shell
    # {transfer, {Rounds, Answer}}; RESULT_LINE waits for that, then sends on T again.
    TRANSFER_PIECE = 65_536
    TRANSFER_PAUSE_MS = 100
    TRANSFER_ROUNDS = 600
    TRANSFER_TEMPLATE = <<~'ERLANG'
      Shell = self(), Piece = rand:bytes(%<piece>d),
      spawn(fun() ->
                Shell ! {transfer,
                         (fun Round(N) when N =:= %<rounds>d -> {N, done};
                              Round(N) ->
                                  case erx_gen_tcp:send(T, Piece) of
                                      ok ->
                                          case erx_gen_tcp:recv(T, %<piece>d, 10000) of
                                              {ok, Piece} -> timer:sleep(%<pause>d), Round(N + 1);
                                              Answer -> {N, Answer}
                                          end;
                                      Refused -> {N, Refused}
                                  end
                          end)(0)}
            end),
      started.
    ERLANG
    TRANSFER_LINE = DriverDomains.erlang_line(TRANSFER_TEMPLATE, piece: TRANSFER_PIECE, rounds: TRANSFER_ROUNDS,
                                                                 pause: TRANSFER_PAUSE_MS)
    DEMO_CONNECT_LINE = "{ok, T} = erx_gen_tcp:connect(#{NetDevice::ECHO_TUPLE}, #{QemuPlan::NIC_ECHO_PORT}, " \
                        "[binary, {active, false}], 10000), ok.\r".freeze
    SURVIVE_LINE = "ok = erx_gen_tcp:send(T, <<\"survives\">>), erx_gen_tcp:recv(T, 8, 10000).\r"
    RESULT_LINE = '{receive {transfer, Result} -> Result after 30000 -> timeout end, ' \
                  "erx_gen_tcp:send(T, <<\"after\">>)}.\r"
    # RESULT_LINE's answer: rounds done, the transfer's end, and the later send's.
    KILL_ANSWER = '\{\{[1-9][0-9]*,\{error,(?:econnaborted|closed)\}\},\{error,closed\}\}'
    NEW_CONNECT_LINE = "{ok, T2} = erx_gen_tcp:connect(#{NetDevice::ECHO_TUPLE}, #{QemuPlan::NIC_ECHO_PORT}, " \
                       "[binary, {active, false}], 10000), ok.\r".freeze
    DRIVER_RESTART_LINE = "erx_driver_ctl:restart(erx:cap(network_ctl), net).\r"
    # The guest forward carries every connection's bytes to the echo server in one stream:
    # these cells send SURVIVE_LINE's bytes and at most TRANSFER_ROUNDS pieces, and the
    # suite's own limit stays as headroom over them.
    ECHO_LIMIT = NetDevice::ECHO_LIMIT + TRANSFER_ROUNDS * TRANSFER_PIECE
    # Longer than the poll, which waits for a whole boot of the network domain.
    POLL_SECONDS = 240
    PING_ONCE = "ping -c 1 10.0.2.2\r"
    PING_ONCE_COUNTS = Regexp.escape('1 packets transmitted, 1 packets received, 0.0% packet loss')
    # From a checkpoint whose verify waits for the lease: that wait and a shell answer.
    AFTER_LEASE_SECONDS = NetDevice::LEASE_SECONDS + NetDevice::REPLY_SECONDS + NetDevice::SHELL_SECONDS
    # The menu's line for root's first session, the first listed, with whatever id it took.
    ROOT_ENTRY = /\A  1[ *] root_1 \(domain [0-9]+\)\r*\n\z/n
    CTRL_G = ProductionImage::Run::CTRL_G

    module_function

    # From the shell that has the line, through the Ctrl-G menu, to the system's shell
    # (key `s`) or root's session (key `1`), then typed; each checkpoint's name starts
    # with the cell's.
    def to_system(cell, typed, seconds: NetDevice::SHELL_SECONDS)
      [{ name: "#{cell}-system-menu", pattern: SessionDomain::CTRL_G_MENU, seconds: seconds, type: 's' }.freeze,
       { name: "#{cell}-system-shell", pattern: SessionDomain::MENU_LEFT, seconds: NetDevice::SHELL_SECONDS,
         type: typed }.freeze]
    end

    def to_root(cell, typed, seconds:)
      [{ name: "#{cell}-root-menu", pattern: SessionDomain::CTRL_G_MENU, seconds: seconds }.freeze,
       { name: "#{cell}-root-entry", pattern: ROOT_ENTRY, seconds: NetDevice::SHELL_SECONDS, type: '1' }.freeze,
       { name: "#{cell}-root-shell", pattern: SessionDomain::MENU_LEFT, seconds: NetDevice::SHELL_SECONDS,
         type: typed }.freeze]
    end

    # The network cells' checkpoints after root's session's banner, whose verify waits for
    # the first lease; lease waits for the next one (NetDevice.exchange).
    def network_checkpoints(lease)
      [*control_checkpoints(lease), *exhaust_checkpoints(lease), *demo_checkpoints(lease)].freeze
    end

    # From root's command shell to the system's Erlang shell, then network_ctl's cell,
    # ending at root's command shell with Ctrl-G typed.
    def control_checkpoints(lease)
      [*to_system('ctl', ProductionImage::Run::ERL_LINE, seconds: AFTER_LEASE_SECONDS),
       ProductionImage::Run::ERLANG_SHELL.merge(name: 'system-erlang-shell', type: NETWORK_LINE).freeze,
       NetDevice.erl_point('network-found', Regexp.escape('{true,true,true}'), type: CONTROL_LINE),
       NetDevice.erl_point('ctl-restart-stop-start', Regexp.escape('{ok,ok,ok}'), type: SAME_LINE),
       NetDevice.erl_point('ctl-same-incarnation', Regexp.escape('{true,true,true}'), verify: lease, type: CTRL_G),
       *to_root('ctl', PING_ONCE, seconds: AFTER_LEASE_SECONDS),
       NetDevice.shell_point('ctl-ping', PING_ONCE_COUNTS, type: CTRL_G)]
    end

    # From root's command shell back to the system's Erlang shell, then the exhaustion's
    # cell, ending at root's Erlang shell with the demo's connection typed.
    def exhaust_checkpoints(lease)
      [*to_system('exhaust', EXHAUST_LINE),
       NetDevice.erl_point('exhaust-restarted', 'restarted', seconds: POLL_SECONDS, verify: lease, type: CTRL_G),
       *to_root('exhaust', PING_ONCE, seconds: AFTER_LEASE_SECONDS),
       NetDevice.shell_point('exhaust-ping', PING_ONCE_COUNTS, type: ProductionImage::Run::ERL_LINE),
       ProductionImage::Run::ERLANG_SHELL.merge(name: 'root-erlang-shell', type: NetDevice::CONNECT_LINE).freeze,
       NetDevice.erl_point('exhaust-tcp-connect', 'ok', type: NetDevice::CLOSE_LINE),
       NetDevice.erl_point('exhaust-tcp-close', 'ok', type: DEMO_CONNECT_LINE)]
    end

    # From root's Erlang shell, the demo: the connection across the driver's restart, then
    # the transfer across the domain's kill, and a new connection after it.
    def demo_checkpoints(lease)
      [NetDevice.erl_point('demo-tcp-connect', 'ok', type: CTRL_G),
       *to_system('demo', DRIVER_RESTART_LINE),
       NetDevice.erl_point('demo-driver-restart', 'ok', verify: lease, type: CTRL_G),
       *to_root('demo', SURVIVE_LINE, seconds: AFTER_LEASE_SECONDS),
       NetDevice.erl_point('demo-tcp-survives', Regexp.escape('{ok,<<"survives">>}'), type: TRANSFER_LINE),
       NetDevice.erl_point('demo-transfer', 'started', type: CTRL_G),
       *to_system('kill', KILL_LINE),
       NetDevice.erl_point('kill-restarted', 'restarted', seconds: POLL_SECONDS, verify: lease, type: CTRL_G),
       *to_root('kill', RESULT_LINE, seconds: AFTER_LEASE_SECONDS),
       NetDevice.erl_point('kill-closed', KILL_ANSWER, type: NEW_CONNECT_LINE),
       NetDevice.erl_point('kill-new-connect', 'ok')]
    end

    def restart_expected_lines
      bytes = BlockDevice::DATA_BYTES
      ["blk: lfs wrote #{bytes} bytes", 'blk: lfs worker found', 'blk: storage domain ended',
       'blk: storage domain back', "blk: lfs read back #{bytes} bytes", 'blk: done']
    end

    def kill_expected_lines
      ['blk: lfs wrote kept files', 'blk: transfer running', 'blk: block driver found', 'blk: storage domain ended',
       'blk: storage domain back', 'blk: lfs read back kept files', 'blk: transfer cut at a sync', 'blk: done']
    end

    def corrupt_expected_lines = ['blk: storage domain ended 6 times', 'blk: storage domain not restarted', 'blk: done']

    class Run
      def initialize(root:, runner: Runner.new(owner_root: root, log_dir: File.join(root, 'build/logs')),
                     compiler: ENV.fetch('ERX_CLANG', ''), linker: ENV.fetch('ERX_LLD', ''), platform: Platform.development(root))
        @root = File.expand_path(root)
        @machine = ProductionImage::Machine.development(platform)
        @runner = runner
        @compiler = compiler
        @linker = linker
        @block = BlockDevice::Run.new(root: root, runner: runner, compiler: compiler, linker: linker, platform: platform)
      end

      # Runs the littlefs restart, the block driver's kill, the corrupt volume and the
      # network cells under each accelerator at one CPU. Returns
      # { "<accelerator>-1cpu" => 'passed' }; any disagreement raises.
      def call(accels:, jobs: 4, build: true)
        image = @block.test_image_for(accels: accels, jobs: jobs, build: build)
        development = development_image
        accels.to_h do |accel|
          ["#{accel}-1cpu", @block.boot_fresh_medium(accel, image, arguments: RESTART_ARGUMENTS,
                                                                   expected: DriverDomains.restart_expected_lines,
                                                                   seconds: RESTART_SECONDS) &&
                                @block.boot_fresh_medium(accel, image, arguments: KILL_ARGUMENTS,
                                                                       expected: DriverDomains.kill_expected_lines,
                                                                       seconds: RESTART_SECONDS) &&
                                @block.boot_corrupt_medium(accel, image, arguments: CORRUPT_ARGUMENTS,
                                                                         expected: DriverDomains.corrupt_expected_lines,
                                                                         seconds: CORRUPT_SECONDS) &&
                                boot_network(accel, development)]
        end
      end

      private

      # The development image, built as the network device suite builds it, in a directory
      # of this suite's own. The block image's build has built the kernel when asked to.
      def development_image
        fiasco = Fiasco.new(root: @root, runner: @runner, compiler: @compiler)
        directory = ProductionImage.clear_directory(root: @root,
                                                    path: File.join(@root, 'build/driver-domains/network-image'))
        ProductionImage.new(root: @root, runner: @runner, compiler: @compiler, linker: @linker,
                            machine: @machine, fiasco: fiasco)
                       .build(directory: directory).single
      end

      # The network cells in one boot: network_ctl first, whose incarnation must stay, then
      # the exhaustion, which ends it, then the demo, which restarts the driver and ends the
      # next incarnation. Returns 'passed'; a missed checkpoint raises.
      def boot_network(accel, image)
        name = "network-#{accel}-#{Process.pid}-#{Random.bytes(8).unpack1('H*')}"
        directory = OutputDirectory.prepare(root: @root, path: File.join(@root, 'build/driver-domains', name),
                                            mode: 0o700)
        link = NetDevice::Link.new
        echo = NetDevice::EchoServer.new(limit: ECHO_LIMIT).start
        nic = QemuPlan::Nic.new(frames_port: link.frames_port, peer_port: link.peer_port, echo_port: echo.port)
        lease = ->(_line) { NetDevice.exchange(link) }
        session = SessionDomain.session_shell('root_1-shell', ProductionImage::Run::CTRL_G).merge(verify: lease).freeze
        checkpoints = [*Qemu.boot_transcript(memory_mib: @machine.memory_mib), ProductionImage::Run::SLOGAN,
                       ProductionImage::Run::RELEASE_SHELL, session, *DriverDomains.network_checkpoints(lease)]
        Qemu.new(root: @root, runner: @runner).run(platform: @machine.platform, accel: accel, image: image, memory_mib: @machine.memory_mib,
                                                   directory: directory, checkpoints: checkpoints, nic: nic,
                                                   command_line: ProductionImage::Run::COMMAND_LINES[accel])
        failed = echo.stop
        raise failed if failed

        'passed'
      ensure
        echo&.stop
        link&.close
      end
    end
  end
end
