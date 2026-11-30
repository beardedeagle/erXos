# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require_relative 'console_lines'
require_relative 'crash_frame'
require_relative 'error'
require_relative 'fiasco'
require_relative 'generated_abi'
require_relative 'hostlink_guest'
require_relative 'medium_boot'
require_relative 'output_directory'
require_relative 'production_image'
require_relative 'qemu'
require_relative 'qemu_cells'
require_relative 'release_medium'
require_relative 'runner'
require_relative 'web_build'
require_relative 'web_guest'

module Erx
  # Root's session domain on the board manifest's machine (ProductionImage::Machine.development;
  # docs/design-live.md, "The console";
  # docs/design-domains.md, "Principals, sessions and quotas"). It boots the production
  # image itself, whose development manifest carries the system principal's session
  # template, and types at the UART as a person would. Each boot has a fresh copy of the
  # image's release medium as its disk, so the storage domain serves /data from the
  # medium's new littlefs volume.
  #
  # Its one cell, root_session, at each CPU count. The system domain's command shell
  # prints its banner at boot; the console logs root in, and root's session, root_1,
  # takes the line once its tty names itself, so the next banner is the session's own
  # command shell's. There `ls /data` lists the storage domain's tree at the first prompt, since
  # the console takes the line only with the session's namespace in place (docs/design-system.md,
  # "A session takes the console"), `mount` shows /data as the storage domain's littlefs
  # grant, `echo hi` answers, `echo $home; pwd` prints /root twice, root's home, where the
  # login starts the shell, `ls /tmp` lists a file the shell wrote, and
  # `ps` lists none of the system domain's processes, and `dmesg` writes the kernel log, which
  # the session reads through the system domain (KERNEL_LOG); `uname -a` prints every field the
  # system shell's does (MediumBoot::UNAME_A), the build facts among them, and `uname -b`
  # the build identifier, so none is `unknown`. The session's Erlang shell answers
  # node() as root_1@erxos, passes bytes between its processes through the session's pipes
  # (PIPES), and writes 64 KiB in numbered lines while Ctrl-G opens the menu and Esc leaves
  # it mid-burst; the serial log, with the menu taken out, holds every line whole and in
  # order (burst_whole!). Before the burst it writes a line to /data/across, the storage
  # domain's tree, through the session's `data` facet once that grant has arrived
  # (with_data), syncs the file and reads it back: the storage domain's restart
  # (RESTART_STORAGE) keeps only what an fsync or a checkpoint made durable
  # (docs/design-f2fs.md, "What is durable when").
  # halt(3) ends the session's domain: the console writes `session root_1 ended:
  # {halt,3}` and logs root in again, and the new session, root_1 again in a new domain,
  # takes the line. The menu lists it, refuses "start a session" past the principal's
  # domain quota, which the manifest's configured domains and the session fill, and gives the line to
  # the system shell, whose `ps` lists the domain service and whose `cat` reads
  # /data/across through the system domain's own `data` facet. Its Erlang shell answers
  # node() as system@erxos, shows root_1's init process with its runtime attributes, which
  # the session's agent answers to the system domain's query worker (session_process), and
  # ends the storage domain with exit(DomainPid, kill); once
  # the domain's restart has installed a new `data` grant, a new read of /data/across
  # answers the line the session wrote (RESTART_STORAGE). exit(DomainPid, kill) of the
  # session then ends it as halt does, the next login's session takes the line, and its
  # Erlang shell reads /data/across through the restarted storage domain's grant and
  # starts the idle processes of the GW measurement's fixture (IDLE_PROCESSES), whose
  # listing the web check then opens (WebGuest).
  module SessionDomain
    # The prompt an Erlang shell's answer line may carry, of either domain's shell.
    PROMPT = '(?:(?:\([a-z0-9_]+@[a-z0-9_.-]+\))?[0-9]+> )?'
    CTRL_G = ProductionImage::Run::CTRL_G
    CTRL_G_MENU = ProductionImage::Run::CTRL_G_MENU
    ESC = ProductionImage::Run::ESC
    MENU_LEFT = ProductionImage::Run::MENU_LEFT
    ERL = ProductionImage::Run::ERL_LINE
    # The domain ids root's sessions take, read from the manifest the cell boots (Ids.of).
    # The boot starts each configured domain row and the session the console's login starts
    # for root, each taking the next id from CONFIGURED_ID on, in an order the boot's holds
    # decide: the domain service holds the login's session until the system release's boot
    # has ended (erx_domain_srv), and the rows holding a pci device until the device service
    # has answered the PCIe domain's report (docs/design-pcie.md, "The hold at boot"), so
    # root's first session takes one of the boot's ids (boot_ids). Root's next session
    # takes the id after them (next_session), and each later start of a session or of a
    # configured domain takes the next, a refused one too, since admission spends the id.
    # A start or package row would start a domain at boot too, which the count leaves out,
    # so a manifest with one is refused.
    Ids = Data.define(:boot_starts) do
      def self.of(manifest_source)
        records = Manifest::Frontend.read(manifest_source).records
        uncounted = %w[start package].select { |kind| records.key?(kind) }
        raise Error, "the session ids count no #{uncounted.join(' or ')} row" unless uncounted.empty?

        new(boot_starts: records.fetch('domain', []).size + 1)
      end

      def boot_ids = (MediumBoot::CONFIGURED_ID...next_session)
      def next_session = MediumBoot::CONFIGURED_ID + boot_starts
    end
    # A domain id no domain takes in a boot of this cell, which starts far fewer: a path
    # that names it answers `scope` at every scope, root's `all` among them, as a domain
    # outside the scope does (docs/design-live.md, "The /proc tree").
    NEVER_USED_DOMAIN = 4000
    # Typed at the last session's Erlang shell: WebGuest::IDLE_PROCESSES processes that
    # wait for ever.
    IDLE_PROCESSES = "[spawn(timer, sleep, [infinity]) || _ <- lists:seq(1, #{WebGuest::IDLE_PROCESSES})], ok.\r".freeze
    # From a session's start to its tty naming itself, which a domain creation under HVF
    # with one CPU takes seconds to reach.
    SESSION_SECONDS = 120
    # The banner of a session's command shell (erx_shell:server/1), which names no erl.
    SESSION_SHELL_BANNER = ConsoleLines::SESSION_BANNER
    # How many numbered lines the burst writes, each `NNNN ` and 58 x's: 64 bytes with its
    # newline, 64 KiB in all.
    BURST_LINES = 1024
    BURST = 'lists:foreach(fun(N) -> io:format("~4..0B ~s~n", [N, lists:duplicate(58, $x)]) end, ' \
            "lists:seq(1, #{BURST_LINES})).\r".freeze
    # The menu as the console draws it over whatever the line holds: the line's last holder
    # ended, an optional notice, the menu, and the line ended again as it is left.
    MENU_BLOCK = /\e\\\e\[0m\r\n(?:[^\r\n]*\r\n)?erx_console: Ctrl-G menu\r\n.*?Esc returns\. \e\\\e\[0m\r\n/mn
    # Typed at the system's Erlang shell: the domain pid of the one session domain the
    # domain service holds, beside the configured storage, network, web, display, PCIe and USB domains, killed, as a person
    # would end a session from there.
    KILL_SESSION = '[P] = [Pid || #{origin := {session, _}, pid := Pid} <- ' \
                   'erx_domain_core:domains(maps:get(core, sys:get_state(erx_domain_srv)))], ' \
                   "exit(P, kill).\r".freeze
    # Typed at root_1's Erlang shell: two starts the driver refuses (docs/design-runtime.md,
    # "Programs as ports"). The first names a program the release does not hold, so the
    # start makes the program's budget, group, IRQ object and spaces, the image map fails
    # with einval, and the start undoes what it made; the second asks for a guarantee above
    # its cap, which the driver's spec check refuses with einval before anything is made.
    # Each spec carries what the program's startup message needs. The
    # production image's session release holds no program; the programs suite's test image
    # adds some and runs them (tools/lib/erx/programs.rb).
    PROGRAM_SPEC = 'image => <<"bin/none">>, pid => 2, ppid => 1, pgid => 2, argv => [<<"none">>], env => [], ' \
                   'cwd => <<"/">>, spawn => false, sigmask => [], sigignore => [], umask => 8#022'
    PROGRAM_REFUSED = "{erx_program:start(\#{#{PROGRAM_SPEC}}), " \
                      "erx_program:start(\#{#{PROGRAM_SPEC}, guarantee => 2, cap => 1})}.\r"
    # Typed at root_1's Erlang shell: the session's pipes between its processes
    # (docs/design-pipes.md, "The session's pipe NIF"). PpGive spawns a process that waits
    # for an end, gives it one inherited from the shell's end X, and runs F on it. The cases:
    # a 4,096-byte write that a child reads whole in one read; a child writer that writes
    # `abc` and exits, after which the shell reads `abc` and then eof; a child reader that
    # exits, after which the shell's writes fail with epipe; and the pipe server killed while
    # a child reader waits, which gets {error,eio}, never eof, before a pipe made through
    # the restarted server passes `z`. PIPES types the first two, PIPES_LOST the other two.
    # The supervisor's report of the kill is held back while it restarts the server: it would
    # reach the console late, inside a later answer's line.
    PIPES = 'PpSelf=self(),' \
            'PpGive=fun(PpX,PpF)->PpC=spawn(fun()->receive {e,PpE}->PpF(PpE) end end),' \
            '{ok,PpCE}=erx_pipe_srv:inherit(PpX,PpC),PpC!{e,PpCE},PpC end,' \
            '{ok,PpR1,PpW1}=erx_pipe_srv:pipe(),PpBin=list_to_binary([PpN rem 256||PpN<-lists:seq(1,4096)]),' \
            '_=PpGive(PpR1,fun(PpE)->PpSelf!{p1,erx_pipe_srv:read(PpE,8192,5000)} end),' \
            'ok=erx_pipe_srv:write(PpW1,PpBin,5000),' \
            'PpA1=receive {p1,PpG1}->PpG1=:=PpBin after 10000->timeout end,' \
            '{ok,PpR2,PpW2}=erx_pipe_srv:pipe(),' \
            '_=PpGive(PpW2,fun(PpE)->ok=erx_pipe_srv:write(PpE,<<"abc">>,5000) end),' \
            'ok=erx_pipe_srv:close(PpW2),' \
            'PpA2=[erx_pipe_srv:read(PpR2,100,5000),erx_pipe_srv:read(PpR2,100,5000)],' \
            "io:format(\"~0kp~n\",[{pipes,PpA1,PpA2}]).\r"
    PIPES_ANSWER = '{pipes,true,[<<"abc">>,eof]}'
    # The rest, a line of its own, so that neither line nears a terminal's line limit.
    PIPES_LOST = '{ok,PpR3,PpW3}=erx_pipe_srv:pipe(),_=PpGive(PpR3,fun(_)->ok end),ok=erx_pipe_srv:close(PpR3),' \
                 'PpWr=fun PpL(0)->timeout;PpL(PpK)->case erx_pipe_srv:write(PpW3,<<"x">>,1000) of ' \
                 '{error,epipe}->epipe;ok->timer:sleep(20),PpL(PpK-1);PpO->PpO end end,PpA3=PpWr(250),' \
                 '{ok,PpR4,_PpW4}=erx_pipe_srv:pipe(),PpOld=whereis(erx_pipe_srv),' \
                 '_=PpGive(PpR4,fun(PpE)->PpSelf!{p4,erx_pipe_srv:read(PpE,100,20000)} end),' \
                 'timer:sleep(500),logger:set_module_level(supervisor,critical),exit(PpOld,kill),PpA4=receive {p4,PpG4}->PpG4 after 30000->timeout end,' \
                 'PpNew=fun PpM(0)->timeout;PpM(PpK)->case whereis(erx_pipe_srv) of ' \
                 'PpP when is_pid(PpP),PpP=/=PpOld->ok;_->timer:sleep(100),PpM(PpK-1) end end,ok=PpNew(100),logger:unset_module_level(supervisor),' \
                 '{ok,PpR5,PpW5}=erx_pipe_srv:pipe(),ok=erx_pipe_srv:write(PpW5,<<"z">>,5000),' \
                 'PpA5=erx_pipe_srv:read(PpR5,10,5000),' \
                 "io:format(\"~0kp~n\",[{pipes_lost,PpA3,PpA4,PpA5}]).\r"
    PIPES_LOST_ANSWER = '{pipes_lost,epipe,{error,eio},<<"z">>}'
    # The file root's session writes and every later step reads, in Erlang and at the system
    # shell, and its one line, `across`, as file:read_file/1 answers it in the shell. The
    # write ends in file:sync, the volume's fsync: the storage domain may be killed before
    # the volume's next checkpoint, one at least every 30 s while anything is dirty, and a
    # killed volume keeps only its durable view.
    WRITE_ACROSS = '{ok, AcrossF} = file:open("/data/across", [write, binary]), ' \
                   'ok = file:write(AcrossF, <<"across\n">>), ok = file:sync(AcrossF), ' \
                   'ok = file:close(AcrossF), file:read_file("/data/across")'
    READ_ACROSS = 'file:read_file("/data/across")'
    ACROSS_READ = '{ok,<<"across\n">>}'
    CAT_ACROSS = "cat /data/across\r"
    # Typed at the system's Erlang shell: the storage domain, the configured domain whose
    # node is storage@erxos, ended through its domain pid, and the file read again once the domain's restart has
    # installed a `data` grant other than the one the registry held before; a read before
    # that reaches the dead grant and answers eio.
    # Typed at the system domain's Erlang shell: the record of root_1's init process, the
    # first process of every runtime, in the session domain whose id is id.
    def self.session_process(id) = "erx:i([processes, {pid, #{id}, 0, 0}]).\r"
    # erx:i/1's reductions line, whose value only the session's runtime reports; a
    # missed or refused answer shows a status in its place.
    SESSION_REDUCTIONS = /\A +reductions +runtime +[0-9]+\r*\n\z/n
    RESTART_STORAGE = '[S] = [Pid || #{origin := {configured, _}, node := storage@erxos, pid := Pid} <- ' \
                      'erx_domain_core:domains(maps:get(core, sys:get_state(erx_domain_srv)))], ' \
                      'Old = erx:cap(data), exit(S, kill), '
    # Typed at either command shell: the domain service runs in the system domain only, so
    # the session's `ps` counts 0 of it and the system's 1.
    COUNT_SERVICE = "ps | grep -c erx_domain_srv\r"
    # Typed at root's session's command shell: the kernel log's line for the storage domain's
    # volume. dmesg reads /proc/kernel/log, which the session's /proc tree answers through the
    # session's inspect facet at the facet's scope, `all` for root in a development build, as
    # the system shell reads it through its own tree (MediumBoot).
    # root's home (docs/design-files.md, "A user's home"): the login sets rc's $home to
    # /root and starts the shell there, so both lines are /root.
    HOME = "echo $home; pwd\r"
    # `mount`'s line for /data: the storage domain's grant, the tree data, and the type its
    # server answers statfs with (docs/design-files.md, "Showing the table").
    MOUNT_DATA = "mount | grep ' on /data '\r"
    MOUNT_DATA_LINE = %r{\A<[0-9]+\.[0-9]+\.[0-9]+>:/data on /data \(f2fs\)\r*\n\z}n
    KERNEL_LOG = "dmesg | grep 'storage: data partition mounted'\r"
    KERNEL_LOG_LINE = /\A#[0-9]+ [0-9]+\.[0-9]{6} debug space [0-9]+: notice: storage: data partition mounted, f2fs, [0-9]+ MiB\r*\n\z/n
    # `uname -b` at the session's command shell: the boot image's build identifier, which
    # the domain library gives every domain it starts, as the root gives the system domain.
    # A library that never set the identifier would give 0, which is no build's.
    BUILD_ID = /\A(?!0{16})[0-9a-f]{16}\r*\n\z/n
    # `top -b` at root_1's command shell: one display, whose header reads the machine's
    # figures and the session domain's through the session's inspect facet.
    TOP = "top -b\r"
    TOP_FIRST = /\Arun queue: [0-9]+;  up [0-9]+\+[0-9]{2}:[0-9]{2}:[0-9]{2}    /n
    TOP_MEMORY = /\AMem \(root pool\): [0-9]+[KMG] Total, [0-9]+[KMG] Free\r*\n\z/n
    # Its line for the session's domain, whose id is one of ids.
    def self.top_budget(ids) = /\ADomain (?:#{ids.to_a.join('|')}) budget(?: \([^)]+\)| \[[a-z ]+\])?: /n
    # `cat /proc/status` at root_1's command shell: the machine's record through the
    # session's /proc tree, its uptime line first.
    PROC_STATUS = "cat /proc/status\r"
    PROC_UPTIME = /\Auptime\t[0-9]+\tkernel\r*\n\z/n
    # /proc/cpufreq at root_1's command shell (docs/design-frequency.md, "Verification"):
    # QEMU virt's manifest lists no CPU clock, so the frequency service holds none and
    # the directory holds its status file alone: grep counts one name. A clock, or
    # `.unknown` for a service that is not running or does not answer (which ls shows
    # under -a only), is a second name, and a tree without the directory counts none.
    CPUFREQ_NAMES = "ls -a /proc/cpufreq | grep -c .\r"
    # The start service's tree at root_1's command shell (docs/design-apps.md,
    # "Interfaces"): root's template holds the start grant, so /svc/start lists its one
    # file, ctl, and a ctl write naming no manifest row is refused with einval, which the
    # shell's $status names as the machine tree's refusal below does.
    START_LISTED = "ls /svc/start && echo start-listed\r"
    START_CTL_REFUSED = "echo enable ghost > /svc/start/ctl || echo start-ctl-refused-$status\r"
    # `service -e` there: the configured domains in boot order and the enabled rows, read
    # from /proc/apps through the session's inspect facet, with status 0.
    SERVICE_E = "service -e && echo service-listed\r"
    # The real-time clock at boot (docs/design-time.md, "The real-time clock at boot"): the
    # system domain's wall-clock keeper read QEMU virt's PL031, which the harness starts at
    # the host's time (it passes no -rtc outside deterministic mode), so a reading date at
    # the session writes the hour of the host's clock when the boot began, or the next one
    # (date_boot_hours).
    DATE_BOOT = "date +%Y%m%d%H\r"
    # Set by hand (docs/design-time.md, "Verification and testing"): root's session sets
    # the wall clock with date through its clock grant, which writes the time it set, and a
    # reading date writes it back; 12:30 UTC that day is SET_EPOCH_S. Its Erlang shell's
    # sample through the same grant is refused eperm, since root's row grants set alone,
    # and its monotonic clock has not moved with the set; the system shell then reads the
    # set time in another domain.
    DATE_SET = "date 202611161230 +%Y%m%d%H%M\r"
    DATE_READ = "date +%Y%m%d%H%M\r"
    DATE_SET_LINE = '202611161230'
    # The session reads the funnel limits of its runtime_limits profile, the development
    # manifest's session one, and its boot page marks it unsupervised: no specification
    # restarts a session (docs/design-live.md, "The code server").
    LIMITS = "{erx:limits() =:= \#{max_frame => 524288, max_message_heap => 131072, funnel_depth => 64}, " \
             "erx_dist:supervised()}.\r"
    CLOCK_SAMPLE = "gen_server:call(erx:cap(clock), {sample, 0, 0, 1, {0, 0, 0, 0}}).\r"
    MONOTONIC_KEPT = "os:perf_counter(second) < 3600.\r"
    SET_EPOCH_S = 1_794_832_200
    WALL_SET = "abs(os:system_time(second) - #{SET_EPOCH_S}) < 900.\r".freeze
    # erx:i([]) at root_1's Erlang shell: the machine's record through the session's facet.
    MACHINE = "erx:i([]).\r"
    MACHINE_UPTIME = /\A +uptime +kernel +[0-9]+\r*\n\z/n
    # V10 across the session's facet (docs/design-live.md, Invariants): the records of the
    # system domain's processes <S.N.0>, S its id, below N = V10_PROCESSES, each a query of its own, as
    # either domain asks for them (V10_RECORDS). The system domain's Erlang shell notes
    # erx:exports/1 of every process those records name as a group leader, a link or a
    # monitor; root's session reads the same records through its facet, at scope `all`; and
    # the system shell then finds each of those names, of a process still alive, exported
    # exactly as before, so the answers handed root's domain no name.
    V10_PROCESSES = 100
    V10_RECORDS = "V10Rs = [V10R || V10N <- lists:seq(0, #{V10_PROCESSES - 1}), " \
                  '{ok, V10R} <- [erx_inspector:inspect([processes, ' \
                  "{pid, #{ABI::Generated.constant('system_domain_id')}, V10N, 0}])]], "
    V10_BEFORE = 'V10Pid = fun({pid, V10D, V10N, V10S}) -> ' \
                 'list_to_pid(lists:flatten(io_lib:format("<~b.~b.~b>", [V10D, V10N, V10S]))) end, ' \
                 "#{V10_RECORDS}" \
                 'V10Names = lists:usort([V10Pid(V10I) || #{attrs := V10A} <- V10Rs, ' \
                 'V10K <- [group_leader, links, monitors], {_, {ok, V10V}} <- [maps:get(V10K, V10A, none)], ' \
                 "V10I <- lists:flatten([V10V]), element(2, V10I) =:= #{ABI::Generated.constant('system_domain_id')}]), " \
                 'V10Before = [{V10X, erx:exports(V10X)} || V10X <- V10Names, is_process_alive(V10X)], ' \
                 'io:format("~0kp~n", [{v10_names, length(V10Names) > 10, ' \
                 "[V10M || \#{attrs := \#{monitors := {_, {ok, [_ | _] = V10M}}}} <- V10Rs] =/= []}]).\r"
    V10_BEFORE_ANSWER = '{v10_names,true,true}'
    V10_READ = "#{V10_RECORDS}io:format(\"~0kp~n\", [{v10_read, length(V10Rs) > 10}]).\r"
    V10_READ_ANSWER = '{v10_read,true}'
    V10_AFTER = 'io:format("~0kp~n", [{v10_changed, [{V10X, V10E, erx:exports(V10X)} || ' \
                "{V10X, V10E} <- V10Before, is_process_alive(V10X), erx:exports(V10X) =/= V10E]}]).\r"
    V10_AFTER_ANSWER = '{v10_changed,[]}'

    module_function

    # A checkpoint matches the probe's printed text literally, so a probe prints with
    # ~0kp: one line, and every map's keys in term order. Plain ~p prints a small map's
    # atom keys in atom-table order, which differs from boot to boot.
    def answer(text) = /\A#{PROMPT}#{Regexp.escape(text)}\r*\n\z/n

    def line(text) = /\A#{Regexp.escape(text)}\r*\n\z/n

    # Typed at an Erlang shell: polls until erx:cap(data) is a pid Grant that satisfies
    # guard, an Erlang guard, then evaluates action, an expression; `timeout` after 240
    # polls 500 ms apart. A session's grant arrives some time after its shell starts, since
    # the storage domain mints it once the session has reported ready, and until it arrives
    # every lookup under /data answers eio.
    def with_data(action, guard: 'true')
      '(fun Wait(0) -> timeout; Wait(N) -> case erx:cap(data) of ' \
        "Grant when is_pid(Grant), #{guard} -> #{action}; _ -> timer:sleep(500), Wait(N - 1) end end)(240).\r"
    end

    # A menu line with key and label, marked as the line's return or not.
    def menu_line(key, label) = /\A  #{key}[ *] #{Regexp.escape(label)}\r*\n\z/n

    # The menu line listing session name of domain id.
    def menu_entry(key, name, id) = menu_line(key, "#{name} (domain #{id})")

    def burst_line(number) = format("%04d %s\r\n", number, 'x' * 58)

    # The session's own command shell, whose banner its tty held until the line connected.
    def session_shell(name, typed)
      { name: name, pattern: line(SESSION_SHELL_BANNER), seconds: SESSION_SECONDS, type: typed }.freeze
    end

    # The burst's lines in the serial log's text: raises unless the menu opened between its
    # first and last lines and, with each menu taken out, every line is there whole and in
    # order. The console ends a line it interrupts, so a burst line the menu cut is whole
    # again once the menu is out.
    def burst_whole!(text)
      text = text.b
      first = text.index(burst_line(1)) or raise Error, 'the burst never started'
      menu = text.index(MENU_BLOCK, first)
      last = text.index(burst_line(BURST_LINES), first)
      raise Error, 'the menu did not open while the burst was being written' unless menu && (last.nil? || menu < last)

      expected = (1..BURST_LINES).map { |number| burst_line(number) }.join
      raise Error, 'the burst did not arrive whole and in order' unless text.gsub(MENU_BLOCK, '').include?(expected)

      true
    end

    # The machine's end, whose console line (docs/design-fiasco.md, "The end path") names
    # the kind of end asked for, a reset or a power-off, after the one log line that names
    # the end and the principal, root (docs/design-system.md, "A session's request").
    # `reboot` runs in root_1's own session, which holds the machine grant: a malformed
    # line written to /svc/machine/ctl is refused first, with einval, whose text is echo's status,
    # and then `reboot` ends the machine through the tree. `halt` runs in the system's command
    # shell, whose machine entry is local. points must end at the command shell.
    MACHINE_ENDS = { 'reboot' => 'reset', 'halt' => 'off' }.freeze
    MACHINE_END_LOG = { 'reboot' => /rebooted by root/n, 'halt' => /powered off by root/n }.freeze
    MACHINE_CTL_REFUSED = "echo trial > /svc/machine/ctl || echo machine-ctl-refused-$status\r"

    def machine_end_checkpoints(points, command:)
      [*points, *machine_end_route(command), machine_end_point(command)]
    end

    # The last checkpoint of a boot that command ends: the end's console line. The root
    # writes it past the console driver, straight to the console, so it may follow
    # whatever the console had begun on that line, such as the prompt a shell redraws
    # when the session it gave the line to ends.
    def machine_end_point(command)
      { name: "end-#{command}", pattern: /erx: end #{MACHINE_ENDS.fetch(command)}\r*\n\z/n, seconds: 120 }.freeze
    end

    # Raises unless log, a boot's serial log that command ended, holds command's log line
    # and no crash frame, so a watchdog's end does not pass for command's.
    def machine_ended!(log, command:)
      raise Error, "#{command} logged no line before the end" unless log.match?(MACHINE_END_LOG.fetch(command))
      raise Error, "#{command} ended through a crash" unless CrashFrame.read(log).status == :absent
    end

    def machine_end_route(command)
      case command
      in 'reboot'
        [session_shell('end-session-shell', MACHINE_CTL_REFUSED),
         { name: 'end-ctl-refused', pattern: line('machine-ctl-refused-invalid argument'), seconds: 60,
           type: "reboot\r" }.freeze]
      in 'halt'
        [session_shell('end-session-shell', CTRL_G),
         { name: 'end-menu', pattern: CTRL_G_MENU, seconds: 30, type: 's' }.freeze,
         { name: 'end-system-shell', pattern: MENU_LEFT, seconds: 30, type: "halt\r" }.freeze]
      end
    end

    # The lines a reading date (DATE_BOOT) may write at the session on a clock the PL031 set
    # at a boot that began at boot_time on the host's clock: its hour, or the next one.
    def date_boot_hours(boot_time)
      hours = [boot_time, boot_time + 3600].map { |time| time.utc.strftime('%Y%m%d%H') }
      /\A(?:#{hours.join('|')})\r*\n\z/n
    end

    # The production checkpoints to the system's command shell, then the cell, on an image
    # that began at boot_time on the host's clock, from manifest_source, the manifest the
    # image boots. points must end at the command shell.
    def root_session_checkpoints(points, boot_time:, manifest_source:)
      raise Error, 'the production checkpoints do not end at the shell' unless points.last.fetch(:name) == 'release-shell'

      ids = Ids.of(manifest_source)
      shell = ProductionImage::Run::ERLANG_SHELL
      [*points,
       session_shell('root_1-shell', "ls /data && echo data-listed\r"),
       { name: 'data-listed', pattern: line('data-listed'), seconds: 60, type: MOUNT_DATA }.freeze,
       { name: 'session-mount', pattern: MOUNT_DATA_LINE, seconds: 60, type: "echo hi\r" }.freeze,
       { name: 'echo-hi', pattern: line('hi'), seconds: 60, type: HOME }.freeze,
       { name: 'home-var', pattern: line('/root'), seconds: 60 }.freeze,
       { name: 'home-cwd', pattern: line('/root'), seconds: 60, type: "echo x > /tmp/session; ls /tmp\r" }.freeze,
       { name: 'ls-tmp', pattern: line('session'), seconds: 60, type: COUNT_SERVICE }.freeze,
       { name: 'session-ps', pattern: line('0'), seconds: 60, type: KERNEL_LOG }.freeze,
       { name: 'session-dmesg', pattern: KERNEL_LOG_LINE, seconds: 60, type: "uname -a\r" }.freeze,
       { name: 'session-uname', pattern: MediumBoot::UNAME_A, seconds: 60, type: "uname -b\r" }.freeze,
       { name: 'session-build', pattern: BUILD_ID, seconds: 60, type: TOP }.freeze,
       { name: 'session-top', pattern: TOP_FIRST, seconds: 60 }.freeze,
       { name: 'session-top-memory', pattern: TOP_MEMORY, seconds: 30 }.freeze,
       { name: 'session-top-budget', pattern: top_budget(ids.boot_ids), seconds: 30, type: PROC_STATUS }.freeze,
       { name: 'session-proc-status', pattern: PROC_UPTIME, seconds: 60, type: CPUFREQ_NAMES }.freeze,
       { name: 'session-cpufreq-status-alone', pattern: line('1'), seconds: 60, type: START_LISTED }.freeze,
       { name: 'session-start-listed', pattern: line('start-listed'), seconds: 60, type: START_CTL_REFUSED }.freeze,
       { name: 'session-start-ctl-refused', pattern: line('start-ctl-refused-invalid argument'), seconds: 60, type: SERVICE_E }.freeze,
       { name: 'session-service-e', pattern: line('service-listed'), seconds: 60, type: DATE_BOOT }.freeze,
       { name: 'session-date-boot', pattern: date_boot_hours(boot_time), seconds: 60, type: DATE_SET }.freeze,
       { name: 'session-date-set', pattern: line(DATE_SET_LINE), seconds: 60, type: DATE_READ }.freeze,
       { name: 'session-date-read', pattern: line(DATE_SET_LINE), seconds: 60, type: ERL }.freeze,
       shell.merge(name: 'root_1-erlang-shell', type: "node().\r").freeze,
       { name: 'root_1-node', pattern: answer('root_1@erxos'), seconds: 60, type: LIMITS }.freeze,
       { name: 'root_1-limits', pattern: answer('{true,false}'), seconds: 60, type: CLOCK_SAMPLE }.freeze,
       { name: 'root_1-sample-refused', pattern: answer('{error,eperm}'), seconds: 60, type: MONOTONIC_KEPT }.freeze,
       { name: 'root_1-monotonic-kept', pattern: answer('true'), seconds: 60, type: MACHINE }.freeze,
       { name: 'root_1-machine', pattern: MACHINE_UPTIME, seconds: 60, type: PROGRAM_REFUSED }.freeze,
       { name: 'program-refused', pattern: answer('{{error,einval},{error,einval}}'), seconds: 60,
         type: PIPES }.freeze,
       { name: 'session-pipes', pattern: answer(PIPES_ANSWER), seconds: 120, type: PIPES_LOST }.freeze,
       { name: 'session-pipes-lost', pattern: answer(PIPES_LOST_ANSWER), seconds: 120,
         type: with_data(WRITE_ACROSS) }.freeze,
       { name: 'session-data', pattern: answer(ACROSS_READ), seconds: 180, type: BURST }.freeze,
       { name: 'burst-first', pattern: line(burst_line(1).chomp("\r\n")), seconds: 60, type: CTRL_G }.freeze,
       { name: 'burst-menu', pattern: CTRL_G_MENU, seconds: 30, type: ESC }.freeze,
       { name: 'burst-end', pattern: answer('ok'), seconds: 120, type: "halt(3).\r" }.freeze,
       { name: 'root_1-ended', pattern: line('session root_1 ended: {halt,3}'), seconds: 60 }.freeze,
       session_shell('relogin-shell', CTRL_G),
       { name: 'relogin-menu', pattern: CTRL_G_MENU, seconds: 30 }.freeze,
       { name: 'relogin-listed', pattern: menu_entry(1, 'root_1', ids.next_session), seconds: 30 }.freeze,
       { name: 'start-entry', pattern: menu_line('n', 'start a session'), seconds: 30, type: 'n' }.freeze,
       { name: 'start-refused', pattern: /\Aerx_console: cannot start a session: /n, seconds: 60, type: 's' }.freeze,
       { name: 'system-shell', pattern: MENU_LEFT, seconds: 30, type: COUNT_SERVICE }.freeze,
       { name: 'system-ps', pattern: line('1'), seconds: 60, type: CAT_ACROSS }.freeze,
       { name: 'system-data', pattern: line('across'), seconds: 60, type: ERL }.freeze,
       shell.merge(name: 'system-erlang-shell', type: "node().\r").freeze,
       { name: 'system-node', pattern: answer('system@erxos'), seconds: 60, type: WALL_SET }.freeze,
       { name: 'system-wall-set', pattern: answer('true'), seconds: 60, type: session_process(ids.next_session) }.freeze,
       { name: 'session-process', pattern: SESSION_REDUCTIONS, seconds: 60,
         type: RESTART_STORAGE + with_data(READ_ACROSS, guard: 'Grant =/= Old') }.freeze,
       { name: 'storage-regranted', pattern: answer(ACROSS_READ), seconds: 180, type: KILL_SESSION }.freeze,
       { name: 'session-killed', pattern: answer('true'), seconds: 60 }.freeze,
       session_shell('killed-relogin-shell', CTRL_G),
       { name: 'killed-relogin-menu', pattern: CTRL_G_MENU, seconds: 30 }.freeze,
       # After the relogin's id, the refused start (start-refused) and the storage domain's
       # restart (storage-regranted) each spend one, so the relogin after the kill is the third.
       { name: 'killed-relogin-listed', pattern: menu_entry(1, 'root_1', ids.next_session + 3), seconds: 30,
         type: ESC }.freeze,
       { name: 'killed-relogin-left', pattern: MENU_LEFT, seconds: 30, type: ERL }.freeze,
       shell.merge(name: 'relogin-erlang-shell', type: with_data(READ_ACROSS)).freeze,
       { name: 'relogin-data', pattern: answer(ACROSS_READ), seconds: 180, type: CTRL_G }.freeze,
       { name: 'v10-menu', pattern: CTRL_G_MENU, seconds: 30, type: 's' }.freeze,
       { name: 'v10-system', pattern: MENU_LEFT, seconds: 30, type: V10_BEFORE }.freeze,
       { name: 'v10-before', pattern: answer(V10_BEFORE_ANSWER), seconds: 120, type: CTRL_G }.freeze,
       { name: 'v10-session-menu', pattern: CTRL_G_MENU, seconds: 30, type: '1' }.freeze,
       { name: 'v10-session', pattern: MENU_LEFT, seconds: 30, type: V10_READ }.freeze,
       { name: 'v10-read', pattern: answer(V10_READ_ANSWER), seconds: 120, type: CTRL_G }.freeze,
       { name: 'v10-after-menu', pattern: CTRL_G_MENU, seconds: 30, type: 's' }.freeze,
       { name: 'v10-after-system', pattern: MENU_LEFT, seconds: 30, type: V10_AFTER }.freeze,
       { name: 'v10-unchanged', pattern: answer(V10_AFTER_ANSWER), seconds: 120, type: CTRL_G }.freeze,
       { name: 'v10-back-menu', pattern: CTRL_G_MENU, seconds: 30, type: '1' }.freeze,
       { name: 'v10-back', pattern: MENU_LEFT, seconds: 30, type: IDLE_PROCESSES }.freeze,
       { name: 'idle-processes', pattern: answer('ok'), seconds: 60 }.freeze].freeze
    end

    # Boots the production image under HVF at each CPU count, where placement puts each
    # cell, each from a fresh copy of the release medium. Returns { "<accel>-<n>cpu" =>
    # 'passed' }; any disagreement raises.
    class Run
      def self.cells(cpus) = cpus.map { |count| QemuCells::Cell.new(accel: QemuCells::LOCAL_ACCELERATOR, cpus: count).name }

      def initialize(root:, runner: Runner.new(owner_root: root, log_dir: File.join(root, 'build/logs')),
                     compiler: ENV.fetch('ERX_CLANG', ''), linker: ENV.fetch('ERX_LLD', ''), qemu: 'qemu-system-aarch64',
                     platform: Platform.development(root))
        @root = File.expand_path(root)
        @runner = runner
        @compiler = compiler
        @linker = linker
        @qemu = qemu
        @machine = ProductionImage::Machine.development(platform)
        @manifest = platform.manifest_source(@root)
      end

      # Packs the production image once and builds the web client the one-CPU cell's
      # front end serves (web_check), then boots the image at each CPU count.
      def call(cpus:, jobs: 4, build: true, placement: QemuCells::HERE)
        fiasco = Fiasco.new(root: @root, runner: @runner, compiler: @compiler)
        fiasco.build(jobs: jobs) if build
        WebBuild.build(root: @root, runner: @runner) if cpus.include?(1)
        directory = ProductionImage.clear_directory(root: @root, path: File.join(@root, 'build/session-domain/image'))
        built, written = ProductionImage.new(root: @root, runner: @runner, compiler: @compiler, linker: @linker, machine: @machine,
                                             fiasco: fiasco)
                                        .build_medium(directory: directory, machine: @machine, manifest_source: @manifest)
        placement.each(accels: [QemuCells::LOCAL_ACCELERATOR], cpus: cpus) do |accel, count, remote|
          root_session(accel, count, remote, built, written)
          ends = count == 1 ? MACHINE_ENDS.keys : []
          ends.each { |command| machine_end(accel, count, remote, built, written, command: command) }
          ["#{accel}-#{count}cpu", 'passed']
        end
      end

      private

      def root_session(accel, count, remote, built, written)
        run = "#{accel}-#{count}cpu-#{Process.pid}-#{Random.bytes(8).unpack1('H*')}"
        directory = OutputDirectory.prepare(root: @root, mode: 0o700, path: File.join(@root, 'build/session-domain', run))
        medium = written.fresh(directory: directory)
        points = ProductionImage::Run.checkpoints(built, root: @root, watchdog: MediumBoot::Run::WATCHDOG, cpus: count,
                                                         manifest_source: @manifest, memory_mib: @machine.memory_mib)
        # The host's time as the boot begins, which QEMU's PL031 starts at.
        boot_time = Time.now
        report = Qemu.new(root: @root, runner: @runner, program: @qemu)
                     .run(platform: @machine.platform, accel: accel, cpus: count, remote: remote, image: built.single,
                          memory_mib: @machine.memory_mib,
                          disks: [QemuPlan::Disk.new(path: medium)],
                          checkpoints: SessionDomain.root_session_checkpoints(points, boot_time: boot_time, manifest_source: @manifest),
                          **web_check(accel, count, built, directory: File.join(directory, 'boot')))
        SessionDomain.burst_whole!(File.binread(report.fetch('serial_log')))
      end

      # A boot of its own that `command` ends, which QEMU's exit under -no-reboot shows,
      # with the command's log line on the console before the end's and no crash frame, so
      # a watchdog's end does not pass for it. The end line is not read: init's halt
      # after a refused commit ends the root with its own stop, which resets, so only the
      # halt boot's `erx: end off` would tell the commit from it (TODO.md).
      def machine_end(accel, count, remote, built, written, command:)
        run = "#{accel}-#{count}cpu-#{command}-#{Process.pid}-#{Random.bytes(8).unpack1('H*')}"
        directory = OutputDirectory.prepare(root: @root, mode: 0o700, path: File.join(@root, 'build/session-domain', run))
        medium = written.fresh(directory: directory)
        points = ProductionImage::Run.checkpoints(built, root: @root, watchdog: MediumBoot::Run::WATCHDOG, cpus: count,
                                                         manifest_source: @manifest, memory_mib: @machine.memory_mib)
        report = Qemu.new(root: @root, runner: @runner, program: @qemu)
                     .run(platform: @machine.platform, accel: accel, cpus: count, remote: remote, image: built.single,
                          memory_mib: @machine.memory_mib, disks: [QemuPlan::Disk.new(path: medium)],
                          checkpoints: SessionDomain.machine_end_checkpoints(points, command: command), machine_end: true)
        SessionDomain.machine_ended!(File.binread(report.fetch('serial_log')), command: command)
      end

      # At one CPU, once the transcript is whole, the host opens the web facet and a
      # browser's open of the machine's path is answered with the machine's record
      # through root's line (HostlinkGuest.machine), and then again through the host
      # tool's front end, tools/erx web, as a browser makes it (WebGuest): the one cell
      # whose console has logged root in and has a host link. The link's time is the
      # first check's two waits and the second's worst case. The boot's directory, which
      # holds the host link's socket, is then a short one under build/qemu, as the
      # production image's host link boot's is, since a UNIX socket's path is short;
      # otherwise it is directory.
      def web_check(accel, count, built, directory:)
        return { directory: directory } unless count == 1

        hash = HostlinkGuest.web_hash(@root)
        { directory: File.join(@root, 'build/qemu', "sd-#{accel}-#{Process.pid}"),
          link: lambda do |socket|
            { machine: HostlinkGuest.machine(socket, build: built.build_id, web_hash: hash),
              front_end: WebGuest.call(socket, root: @root, build: built.build_id, web_hash: hash, foreign: NEVER_USED_DOMAIN) }
          end,
          link_seconds: (HostlinkGuest::WEB_SECONDS * 2) + WebGuest::SECONDS }
      end
    end
  end
end
