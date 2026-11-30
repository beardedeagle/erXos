# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'digest'
require 'fileutils'
require 'json'
require_relative 'backend_core'
require_relative 'compile_memo'
require_relative 'counter_reads'
require_relative 'error'
require_relative 'fiasco'
require_relative 'generated_abi'
require_relative 'musl'
require_relative 'platform'
require_relative 'interpreter_image'
require_relative 'pack_provenance'

module Erx
  # A program that runs as the root task on Fiasco: C17 from liberx's fiasco
  # backend, plus whatever a caller adds, freestanding, linked with Fiasco's own
  # l4sys and libsigma0 and at the fixed address its link gives root.ld. Fiasco's build
  # must have run: its headers and libraries are this build's inputs.
  class NativeRoot
    BACKEND = 'liberx/backend/fiasco'
    LINK_SCRIPT = "#{BACKEND}/root.ld"
    TASK_LINK_SCRIPT = "#{BACKEND}/task.ld"
    # A section task.ld does not name would take the segments of the one before it, and a
    # writable one after .tbss would shrink every thread's TLS, so such a link fails.
    # Where task.ld places a task, from the ABI (abi/protocols/prog.txt): its base, the
    # loader's window's, and the exec record's page, which its image ends below.
    TASK_PLACE_FLAGS = [format('--defsym=erx_base=0x%x', ABI::Generated::CODEC.constant('exec_window_base')),
                        format('--defsym=erx_exec_record_page=0x%x',
                               ABI::Generated::CODEC.constant('exec_record_page'))].freeze
    TASK_LINK_FLAGS = [*TASK_PLACE_FLAGS, '--orphan-handling=error'].freeze
    # Flags of every link that build makes, root and task. The scripts place each segment
    # on a page of its own and the program has nothing to relocate, so the linker adds no
    # RELRO header: root.ld names no program headers and would get one for it, and task.ld
    # names its own, so there the flag changes nothing.
    ROOT_LINK_FLAGS = %w[-z max-page-size=4096 -z norelro].freeze
    # A root's place is an address in its board's RAM that root.ld takes from its link
    # (place_flags): a system image's comes from its machine
    # (ProductionImage::Machine#root_address), and every other root, a test's, takes
    # development_place, DEVELOPMENT_ROOT_MIB into RAM, the place of the development machine.
    DEVELOPMENT_ROOT_MIB = 64
    def self.development_place(platform) = platform.ram_first + (DEVELOPMENT_ROOT_MIB << 20)
    # What every root task needs: its entry, its console and its compiler's memcpy.
    RUNTIME = %W[#{BACKEND}/arch/aarch64/root_start.S #{BACKEND}/console.c #{BACKEND}/root_mem.c].freeze
    # The root's own memory and objects: the effects over sigma0 and the four pure cores.
    VM = %W[#{BACKEND}/vm.c #{BACKEND}/vm_rules.c #{BACKEND}/page_pool.c #{BACKEND}/object.c liberx/backend/core/vm_table.c
            liberx/backend/core/grow_table.c liberx/backend/core/handles.c #{BACKEND}/fault_gate.c #{BACKEND}/budget.c
            liberx/backend/core/gate.c].freeze
    # The root service and what it runs on: threads, waits and the end path. The
    # crash writer comes in source, since Fiasco's boot archive holds no crash core.
    SERVICE = %W[#{BACKEND}/service.c #{BACKEND}/service_task.c #{BACKEND}/band.c liberx/backend/core/slot_pool.c #{BACKEND}/service_wire.c #{BACKEND}/reply_slots.c #{BACKEND}/arch/aarch64/exception.c #{BACKEND}/arch/aarch64/cache.c #{BACKEND}/service_stubs.c #{BACKEND}/slice.c #{BACKEND}/verdict.c #{BACKEND}/thread.c
                 #{BACKEND}/arch/aarch64/thread_start.S #{BACKEND}/thread_claim.c #{BACKEND}/umtx.c #{BACKEND}/umtx_table.c
                 liberx/backend/core/object_info.c
                 #{BACKEND}/park.c liberx/backend/core/park_table.c #{BACKEND}/group.c #{BACKEND}/irq.c #{BACKEND}/msi_lines.c #{BACKEND}/time.c #{BACKEND}/time_page.c #{BACKEND}/time_table.c
                 #{BACKEND}/entropy.c liberx/backend/core/entropy_line.c liberx/backend/core/entropy_take.c kernel/core/rng.c kernel/core/rng_seed.c kernel/crypto/blake3/blake3.c kernel/crypto/blake3/blake3_portable.c
                 kernel/crypto/chacha20/chacha.c
                 #{BACKEND}/watchdog_thread.c #{BACKEND}/pm_wdt.c #{BACKEND}/vc_mbox.c #{BACKEND}/bcm2711_pins.c kernel/core/bcm2711_pins.c kernel/core/vc_mailbox.c kernel/core/vc_property.c #{BACKEND}/end.c #{BACKEND}/end_record.c #{BACKEND}/end_how.c kernel/core/trace_ring.c liberx/backend/core/trace_ring.c #{BACKEND}/trace.c #{BACKEND}/trace_window.c
                 #{BACKEND}/arch/aarch64/clock.c kernel/core/crash.c kernel/core/crash_frame.c kernel/core/log.c
                 kernel/core/watchdog.c kernel/core/pm_wdt.c kernel/core/admit.c kernel/core/console_ring.c kernel/core/debug_log.c kernel/core/dispatch.c
                 build/gen/kernel/generated/abi_decode.c build/gen/kernel/generated/abi_run.c].freeze
    # What ERTS's lane port driver (erx_lane_drv.c) calls: the lanes, the funnel and the
    # ETF reader and writer, which hashes atoms with BLAKE3.
    CONNECTION = %w[liberx/erx_lane.c liberx/erx_funnel.c liberx/erx_etf.c].freeze
    # What ERTS's pipe NIF (erx_pipe_nif.c) calls: the pipe core, its checks and the runner
    # that performs the core's steps on an end's mapped pages (docs/design-pipes.md).
    PIPE = %w[liberx/erx_pipe_check.c liberx/erx_pipe_core.c liberx/erx_pipe_run.c].freeze
    # The domain library: its pure core, its apply phase and install funnel, and the lanes it sizes.
    DOMAIN_LIBRARY = %w[liberx/system/dom_core.c liberx/system/dom_life.c liberx/system/dom_apply.c
                        liberx/system/dom_args.c liberx/system/dom_boot.c liberx/system/dom_boot_view.c liberx/system/dom_install.c
                        liberx/system/dom_dump.c].freeze
    # The root's way to the archive: the record, the release every domain starts from
    # (erx_release_open), the launcher and the manifest's reader.
    LAUNCH = %W[#{BACKEND}/root_open.c liberx/release.c #{BACKEND}/root_handoff.c #{BACKEND}/launcher.c kernel/core/boot_args.c kernel/core/boot_handoff.c build/gen/liberx/generated/abi_reader.c].freeze
    # A task's own program: its entry, its console and memcpy, and the stubs and
    # threads it reaches the service through.
    TASK = %W[#{BACKEND}/arch/aarch64/task_start.S #{BACKEND}/task_start.c #{BACKEND}/console.c #{BACKEND}/root_mem.c
              #{BACKEND}/service_stubs.c liberx/backend/core/entropy_take.c liberx/backend/core/gate.c liberx/backend/core/grow_table.c #{BACKEND}/thread.c
              #{BACKEND}/arch/aarch64/thread_start.S #{BACKEND}/thread_claim.c #{BACKEND}/umtx.c #{BACKEND}/umtx_table.c #{BACKEND}/park.c liberx/backend/core/park_table.c #{BACKEND}/time.c #{BACKEND}/time_table.c
              #{BACKEND}/arch/aarch64/clock.c #{BACKEND}/arch/aarch64/cache.c #{BACKEND}/trace_stub.c].freeze
    # A task's test program linked with musl: TASK's entry, less root_mem.c, whose memcpy
    # musl gives, with libc_task.c, which stops the task with main's return. libc-test's
    # tasks are built from it.
    LIBC_TASK = [*(TASK - ["#{BACKEND}/root_mem.c"]), "#{BACKEND}/libc_start.c", "#{BACKEND}/libc_task.c"].freeze
    # A session's program (docs/design-programs.md, "Starting a program"): LIBC_TASK's
    # entry with program_task.c for libc_task.c, liberx's program layer, which takes the
    # startup message from the channel's inbound lane and checks it with the generated
    # profile reader over the ETF reader, which hashes atoms with BLAKE3, and the backend
    # names the layer calls by, with task_refused.c for those a task has no service answer
    # for. The layer's descriptor table holds the pipe ends the startup message gives, run by
    # the pipe core (PIPE). The programs suite's programs are built from it.
    PROGRAM_LAYER = [*%w[liberx/program/program.c liberx/program/channel.c liberx/program/startup.c liberx/program/inbound.c
                         liberx/program/pages.c liberx/program/fd.c liberx/program/fd_plan.c liberx/program/file.c
                         liberx/program/data.c liberx/program/pipe.c liberx/program/wake.c
                         liberx/program/poll.c liberx/program/signal.c liberx/program/spawn.c
                         liberx/program/spawn_plan.c liberx/program/image.c liberx/exec/release.c liberx/erx_lane.c
                         liberx/erx_profile.c build/gen/liberx/generated/prog_profile.c liberx/erx_etf.c
                         kernel/crypto/blake3/blake3.c kernel/crypto/blake3/blake3_portable.c], *PIPE].freeze
    PROGRAM = [*(LIBC_TASK - ["#{BACKEND}/libc_task.c"]), "#{BACKEND}/program_task.c", "#{BACKEND}/api_names.c",
               "#{BACKEND}/task_refused.c",
               *PROGRAM_LAYER].freeze
    # The root that checks the handoff and the archive and has nothing to run: the boot
    # suite's. The archive's core comes from Fiasco's boot archive, which does not hold the
    # handoff record's core, since bootstrap only writes it. boot_manifest.c counts the
    # manifest's devices' memory, which sizes the contiguous pool.
    NO_PROGRAM = [*RUNTIME, *VM, *SERVICE, *LAUNCH, "#{BACKEND}/root.c", "#{BACKEND}/root_no_program.c",
                  'liberx/backend/core/boot_manifest.c'].freeze
    # The device-tree reader over libfdt with every check on (docs/design-device-tree.md, "The
    # reader"), with its architecture's interrupt controller binding, as tools/fuzz/dt_target.rb
    # builds it: the root accepts the firmware's tree once and reads each given device's
    # facts from it. libfdt includes musl's string.h and stdlib.h, so these read musl's
    # headers too.
    LIBFDT = 'fiasco/libfdt/lib/contrib'
    DEVICE_TREE = ['kernel/core/dt.c', 'kernel/arch/aarch64/dt_interrupt.c',
                   *%w[fdt.c fdt_ro.c fdt_check.c fdt_addresses.c fdt_rw.c fdt_wip.c].map { |name| "#{LIBFDT}/#{name}" }].freeze
    DEVICE_TREE_FLAGS = ['-I', LIBFDT, '-DFDT_ASSUME_MASK=0'].freeze
    # The system's root task, less what its link takes from musl and ERTS: musl supplies
    # the memcpy and the rest of what root_mem.c gives a freestanding root.
    # A runtime's C output as debug log records (output_line.h), which a root linked with
    # musl and a domain's runtime both link.
    OUTPUT_LINE = ["#{BACKEND}/output_line.c", 'liberx/backend/core/line_gather.c'].freeze
    SYSTEM = [*(RUNTIME - ["#{BACKEND}/root_mem.c"]), *VM, *SERVICE, *LAUNCH, "#{BACKEND}/root.c",
              'liberx/backend/core/boot_info.c', 'liberx/backend/core/boot_manifest.c', BackendCore::REFUSED,
              'liberx/backend/core/arch/aarch64/cpu_features.c',
              "#{BACKEND}/api_names.c", "#{BACKEND}/libc_start.c", "#{BACKEND}/libc_root_start.c", "#{BACKEND}/libc_root_write.c", *OUTPUT_LINE, "#{BACKEND}/runtime_entry.c",
              "#{BACKEND}/park_report.c", "#{BACKEND}/runtime_main.c", "#{BACKEND}/rng200.c", "kernel/core/rng200.c", 'liberx/release_fs.c',
              *DOMAIN_LIBRARY, *CONNECTION, *PIPE, *DEVICE_TREE].freeze
    # A domain's runtime image: the interpreter ERTS as a task's program, at task.ld's
    # fixed addresses, since erx_image_map loads only an ERX_IMAGE_FIXED image. musl's
    # start enters ERTS's main through domain_entry.c, which first checks the boot page;
    # the boot information reader comes as it comes to the root, release_task.c reads the
    # release from its slice through the service, and
    # task_refused.c answers the calls the service does not answer a task, and dom_lib_none.c
    # the domain library's entries, since only the root builds a library. One
    # image serves every domain (docs/design-runtime.md, "The build").
    # What a domain's runtime writes, the system domain's root included, reaches the console as
    # debug log records of its space, one per line (docs/design-runtime.md, "The console and
    # standard I/O"): this is a record's head,
    # as erx_log_render writes it, for a pattern to put before the line it expects. A Regexp, so
    # it keeps its own flags inside an extended pattern, whose # would otherwise open a comment.
    DOMAIN_RECORD = /\#\d+ \d+\.\d+ debug space \d+(?: dropped \d+)?: /n
    DOMAIN_RUNTIME = [*(TASK - ["#{BACKEND}/root_mem.c"]), "#{BACKEND}/libc_start.c", "#{BACKEND}/domain_entry.c", *OUTPUT_LINE,
                      "#{BACKEND}/runtime_main.c", 'liberx/backend/core/boot_info.c', 'liberx/backend/core/boot_manifest.c',
                      BackendCore::REFUSED, 'liberx/backend/core/object_info.c', 'kernel/core/log.c', "#{BACKEND}/api_names.c",
                      "#{BACKEND}/task_refused.c", 'liberx/system/dom_lib_none.c', "#{BACKEND}/release_task.c", 'liberx/release_fs.c', 'liberx/system/dom_dump.c',
                      'kernel/crypto/blake3/blake3.c', 'kernel/crypto/blake3/blake3_portable.c', *CONNECTION, *PIPE].freeze
    # The sources that read musl's headers, which only NativeRuntime's sysroot holds:
    # - the boot page builder and the domain library;
    # - the native_domain root and the string functions that link it;
    # - a program's entry (program_task.c), whose descriptor seam answers in errno values;
    # - liberx's program layer, which that entry calls;
    # - the programs suite's programs that read what the layer keeps or call its seam;
    # - erx-lvgl's own (Lvgl::Program) and the display suite's stand-in for it (DisplayDomain::PROBE).
    # - the kiosk suite's stand-in for Doom (Kiosk::FRONT_PROGRAM).
    # libc-test and the native_musl suite compile none of them, so they build without the runtime.
    LIBC_SOURCES = %w[liberx/backend/core/boot_info.c liberx/system/dom_core.c liberx/system/dom_life.c
                      liberx/system/dom_apply.c liberx/system/dom_args.c liberx/system/dom_boot.c
                      liberx/system/dom_boot_view.c liberx/system/dom_install.c liberx/system/dom_dump.c
                      liberx/erx_lane.c liberx/erx_funnel.c
                      liberx/erx_pipe_check.c liberx/erx_pipe_core.c liberx/erx_pipe_run.c
                      liberx/erx_etf.c test/guest/native_domain/guest.c
                      test/guest/native_domain/string.c
                      liberx/backend/fiasco/program_task.c
                      liberx/program/program.c liberx/program/channel.c liberx/program/startup.c
                      liberx/program/fd.c liberx/program/fd_plan.c liberx/program/file.c liberx/program/data.c
                      liberx/program/pipe.c liberx/program/wake.c
                      liberx/program/poll.c liberx/program/signal.c liberx/program/spawn.c
                      liberx/program/spawn_plan.c liberx/erx_profile.c
                      build/gen/liberx/generated/prog_profile.c test/guest/programs/args.c
                      test/guest/programs/bigargs.c test/guest/programs/note.c test/guest/programs/pipeio.c
                      test/guest/programs/uiprobe.c test/guest/programs/fileio.c test/guest/programs/pathcalls.c test/guest/programs/rcio.c
                      test/guest/programs/frontfill.c bench/peer/erx_peer_bench.c
                      display/lvgl/erx_lvgl.c build/gen/display/generated/erx_ui_wire.c].freeze
    # The native runtime's sysroot (NativeRuntime), whose header tree LIBC_SOURCES compile with.
    LIBC_SYSROOT = 'build/runtime/native/sysroot'
    # The sources that use the FP registers, which a task may (only the kernel runs no FP
    # instruction): erx_etf.c reads and writes floats, and erx_peer_bench.c, built for
    # erXos as for Linux (docs/design-bench.md, "Fairness"), is denied no register Linux's
    # build may use.
    FP_SOURCES = %w[liberx/erx_etf.c bench/peer/erx_peer_bench.c].freeze
    # The sources that include LVGL's headers (Lvgl::Program), and their view of it:
    # lv_conf.h beside them, and LVGL's headers as system headers, so -pedantic and
    # -Werror judge erXos's code alone.
    LVGL_SOURCES = %w[display/lvgl/erx_lvgl.c].freeze
    LVGL_FLAGS = %w[-isystem display/lvgl/lvgl -I display/lvgl -DLV_CONF_INCLUDE_SIMPLE].freeze
    # The code generation of every task's C, erXos's own and a third party's alike:
    # Lvgl::Program compiles LVGL with these and the libc's headers.
    CODE_FLAGS = %w[--target=aarch64-none-elf -std=c17 -O2 -ffreestanding -fno-stack-protector -mno-outline-atomics].freeze
    FLAGS = [*CODE_FLAGS, *%w[-Wall -Wextra -Werror -pedantic -mgeneral-regs-only -I build/gen -I build/gen/include -I include
                              -I kernel/crypto -I build/gen/kernel/generated -I kernel/core -I .]].freeze
    LIBRARIES = Fiasco::USER_LIBRARIES.keys.freeze

    # source is the tree the C comes from, which a test may seed with a fault.
    def initialize(root:, runner:, compiler:, linker:, platform:, source: root, fiasco: Fiasco.new(root: root, runner: runner, compiler: compiler))
      raise Error, 'set ERX_CLANG to the installed LLVM clang' if compiler.to_s.empty?
      raise Error, 'set ERX_LLD to the installed ld.lld' if linker.to_s.empty?

      raise Error, "a root is linked for a Platform" unless platform.is_a?(Platform)

      @root = File.expand_path(root)
      @platform = platform
      @source = File.expand_path(source)
      @runner = runner
      @compiler = compiler
      @linker = linker
      @fiasco = fiasco
    end

    # The system's root task, as the archive's boot/fiasco-root entry: SYSTEM over the
    # archives that hold ERTS and musl, with the objects' debug information left out. It is
    # the system image, which this one link of it checks for JIT and C++ before anything
    # packs it; archives name the system image's static NIF table, which names neither
    # crypto nor asn1rt_nif (NativeRuntime::Built#system_archives).
    def build_system(directory:, archives:, place:)
      program = build(name: 'fiasco-root', sources: SYSTEM, directory: directory, archives: archives, strip_debug: true,
                      place: place)
      InterpreterImage.check(program: program, nm: nm, runner: @runner)
      program
    end

    # A root with nothing to run, as the archive's boot/fiasco-root entry.
    def build_no_program(directory:)
      build(name: 'fiasco-root', sources: NO_PROGRAM, directory: directory)
    end

    # The system's root task with the receipt that binds it to what the link took: its
    # objects, their dependency files and its input list (PackProvenance reads these). The
    # dependency files leave out Fiasco's, musl's and the compiler's headers, system
    # headers here, so the receipt names erXos's own sources. Fiasco's audit answers for
    # Fiasco's; TODO.md holds musl's. Returns the program, its receipt, and every file those name.
    def build_system_receipted(directory:, archives:, place:)
      program = build_system(directory: directory, archives: archives, place: place)
      receipted(program, sources: SYSTEM, script: LINK_SCRIPT, directory: directory)
    end

    # A domain's runtime image (DOMAIN_RUNTIME) over the archives that hold ERTS and musl,
    # with its receipt, as build_system_receipted gives the root's. It is the interpreter
    # image, which InterpreterImage checks for JIT and C++ before anything packs it;
    # archives hold crypto's NIF table, NIFs and libcrypto (NativeRuntime::Built#domain_archives).
    def build_domain_runtime_receipted(directory:, archives:)
      program = build(name: 'erts-emu', sources: DOMAIN_RUNTIME, directory: directory, archives: archives, strip_debug: true,
                      script: TASK_LINK_SCRIPT, link_flags: TASK_LINK_FLAGS, place: nil)
      InterpreterImage.check(program: program, nm: nm, runner: @runner)
      receipted(program, sources: DOMAIN_RUNTIME, script: TASK_LINK_SCRIPT, directory: directory)
    end

    # The BeamAsm image: DOMAIN_RUNTIME over the archives of ERTS's BeamAsm flavour, musl
    # and the C++ runtime (NativeJitRuntime), with its receipt. The check that it links
    # BeamAsm and asmjit keeps an interpreter link from passing as it.
    def build_jit_runtime_receipted(directory:, archives:)
      program = build(name: 'erts-jit', sources: DOMAIN_RUNTIME, directory: directory, archives: archives, strip_debug: true,
                      script: TASK_LINK_SCRIPT, link_flags: TASK_LINK_FLAGS, place: nil)
      InterpreterImage.check_beamasm(program: program, nm: nm, runner: @runner)
      receipted(program, sources: DOMAIN_RUNTIME, script: TASK_LINK_SCRIPT, directory: directory)
    end

    # musl's headers as one tree (Musl#merge_headers), relative to root as a compile names
    # it: the tree's name follows its content, so a compile keyed on its arguments follows
    # a changed header.
    def self.libc_headers(root) = File.join(LIBC_SYSROOT, File.basename(Musl.headers(File.join(root, LIBC_SYSROOT))))

    # A link's options before its output and inputs: script, flags, then what every link
    # takes. The SDK's recipe (SdkSysroot) states its programs' link with it.
    def self.link_options(script:, flags:, strip_debug:) = ['-T', script, *flags, *ROOT_LINK_FLAGS, *(strip_debug ? ['--strip-debug'] : [])]

    # A link's archives after its objects: the caller's, then Fiasco's boot cores and its
    # libraries. They name one another's symbols in no fixed order, so the linker rescans
    # them as a group until nothing new resolves.
    def self.archive_group(archives, boot_core:, libraries:) = ['--start-group', *archives, boot_core, *libraries, '--end-group']

    # The linker flag that gives root.ld its place: an address in RAM, which starts at
    # ram_first, on a page boundary.
    def self.place_flags(place, ram_first:)
      raise Error, format('a root place must be a page-aligned address in RAM, not 0x%x', place) unless
        place.is_a?(Integer) && place >= ram_first && (place % 4096).zero?

      [format('--defsym=erx_fiasco_image_start=0x%x', place)]
    end

    # A task's program over archives, at task.ld's fixed addresses, with its receipt, as
    # build_domain_runtime_receipted gives the runtime's: what a production image's packer
    # takes for a program it carries in a release (the programs suite's, ProductionImage's
    # Added entries). flags are compile flags beyond the tree's, such as a test program's define.
    def build_task_receipted(name:, sources:, directory:, archives:, flags: [])
      program = build(name: name, sources: sources, directory: directory, archives: archives, flags: flags, strip_debug: true,
                      script: TASK_LINK_SCRIPT, link_flags: TASK_LINK_FLAGS, place: nil)
      receipted(program, sources: sources, script: TASK_LINK_SCRIPT, directory: directory)
    end

    # A task's program for the boot image: fixed addresses, as task.ld gives.
    def build_task(name:, sources:, directory:, flags: [])
      build(name: name, sources: sources, directory: directory, flags: flags, script: TASK_LINK_SCRIPT, link_flags: TASK_LINK_FLAGS,
            place: nil)
    end

    # Compiles sources in source's tree and links them into directory/name, with Fiasco's
    # boot archive, which holds the cores the service reads a program with, and any
    # further archives. Headers of
    # Fiasco are system headers here: they are inherited, so -pedantic judges only
    # erXos's own code. place is where root.ld puts the program; a task.ld link, whose
    # addresses are task.ld's own, passes nil.
    def build(name:, sources:, directory:, archives: [], flags: [], script: LINK_SCRIPT, link_flags: [], strip_debug: false,
              place: self.class.development_place(@platform))
      objects = compile_all(sources: sources, directory: directory, flags: flags)
      libraries = LIBRARIES.map { |library| @fiasco.user_library(library) }
      program = File.join(directory, name)
      link = [*(place ? self.class.place_flags(place, ram_first: @platform.ram_first) : []), *link_flags]
      # --trace lists every input the link loads on standard output, the receipt's record of
      # them (PackProvenance.link_inputs); a link that fails raises before a receipt names it.
      @runner.run([@linker, *self.class.link_options(script: script, flags: link, strip_debug: strip_debug), '--trace',
                   '-o', program, *objects,
                   *self.class.archive_group(archives, boot_core: @fiasco.boot_core_archive, libraries: libraries)],
                  name: "native-root-#{name}-link", deadline: 60, chdir: @source, stdout: inputs_path(program))
      CounterReads.check(program: program, objdump: File.join(File.dirname(@compiler), 'llvm-objdump'), runner: @runner)
      program
    end

    # The objects of sources, for a caller that links many programs from them. A source
    # whose inputs did not change since a compile of it is not compiled again (CompileMemo).
    def compile_all(sources:, directory:, flags: [])
      FileUtils.mkdir_p(directory)
      memo = CompileMemo.new(root: @root, runner: @runner)
      sources.map { |source| compile(source, directory: directory, flags: flags, memo: memo) }
    end

    private

    def compile(source, directory:, flags:, memo:)
      object = object_path(source, directory)
      headers = @fiasco.user_include_directories.flat_map { |path| ['-isystem', path] }
      # musl declares the BSD memory primitives (bcmp, bcopy, bzero) only under _BSD_SOURCE,
      # which -std=c17 leaves undefined.
      libc = (LIBC_SOURCES + DEVICE_TREE).include?(source) ? ['-isystem', self.class.libc_headers(@source), '-D_BSD_SOURCE'] : []
      tree = DEVICE_TREE.include?(source) ? DEVICE_TREE_FLAGS : []
      lvgl = LVGL_SOURCES.include?(source) ? LVGL_FLAGS : []
      base = FP_SOURCES.include?(source) ? FLAGS - ['-mgeneral-regs-only'] : FLAGS
      argv = [@compiler, *base, *flags, *headers, *libc, *tree, *lvgl, '-MMD', '-MF', "#{object}.d", '-c', source, '-o', object]
      memo.compile(argv, chdir: @source, object: object, depfile: "#{object}.d") do |command, environment|
        @runner.run(command, name: "native-root-#{File.basename(source).tr('.', '-').downcase}", deadline: 60, chdir: @source,
                             env: environment)
      end
      object
    end

    def object_path(source, directory) = File.join(directory, "#{source.tr('/', '_').tr('.', '_')}.o")

    def inputs_path(program) = "#{program}.inputs"

    def nm = File.join(File.dirname(@compiler), 'llvm-nm')

    # A linked receipt over program: its objects, compiled from sources into directory,
    # their dependency files, the inputs its link loaded and the link script; and every
    # file it names.
    def receipted(program, sources:, script:, directory:)
      compiles = sources.map { |source| compile_record(source, directory: directory) }
      linked = {
        'version' => 1, 'kind' => 'linked', 'artifact' => reference(program),
        'linker_inputs' => reference(inputs_path(program)).merge('directory' => '.'),
        'compiles' => compiles, 'archives' => [], 'inputs' => [reference(File.join(@root, script))]
      }
      receipt = File.join(directory, "#{File.basename(program)}.receipt.json")
      File.write(receipt, JSON.pretty_generate(linked) + "\n")
      named = compiles.flat_map { |record| [record.fetch('object'), record.fetch('dependency'), *record.fetch('sources')] }
      inputs = [program, inputs_path(program), receipt, File.join(@root, script),
                *named.map { |file| File.expand_path(file.fetch('path'), @root) }].uniq
      { program: program, receipt: receipt, inputs: inputs.freeze }.freeze
    end

    def compile_record(source, directory:)
      object = object_path(source, directory)
      _targets, sources = PackProvenance.dependencies(File.binread("#{object}.d"))
      { 'object' => reference(object), 'dependency' => reference("#{object}.d"), 'directory' => '.',
        'sources' => sources.map { |path| reference(File.expand_path(path, @root)) } }
    end

    def reference(path)
      { 'path' => path.delete_prefix("#{@root}/"), 'sha256' => Digest::SHA256.file(path).hexdigest }
    end
  end
end
