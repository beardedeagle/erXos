# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'digest/md5'
require 'fileutils'
require 'json'
require_relative 'abi_model'
require_relative 'abi_source'
require_relative 'bench_guest'
require_relative 'boot_record'
require_relative 'generated_abi'
require_relative 'json_input'
require_relative 'error'
require_relative 'fiasco'
require_relative 'manifest_edit'
require_relative 'output_directory'
require_relative 'production_image'
require_relative 'qemu'
require_relative 'pack_wire'
require_relative 'release_files'
require_relative 'release_medium'
require_relative 'runner'

module Erx
  # The QEMU harness as the firmware of a release medium (docs/design-platforms.md,
  # "Slots and the boot-selection record"): it reads the boot-selection record with the
  # slot parser (BootRecord), copies the committed slot's bootable file out of the
  # medium, boots it with -kernel and the medium as the guest's block device, and
  # writes the boot value into /chosen/bootloader of QEMU's own device tree, which it
  # passes with -dtb. Every boot here is a normal boot: the harness asks for no trial,
  # so tryboot is 0.
  module MediumBoot
    # The kernel's line that names the boot value it took from /chosen.
    BOOT_VALUE = /\Aerx: boot value /n

    # An expression for a shell of the booted system that runs the CRC-32C per-byte
    # primitive, erx_bytes:crc32c/2: over "123456789", whose CRC-32C is RFC 3720's check
    # value E3069283; over 100000 bytes in two calls, the second continuing the first,
    # since one call takes at most 65536 bytes; and over those 100000 bytes in one call,
    # which is refused. It follows another typed expression, whose variables stay bound in
    # the shell, and a shell fun sees them, so it names values only as fun parameters,
    # which shadow them. It starts with a fun, so the shell's echo of it does not start
    # {crc32c, and only the answer matches CRC32C_START.
    CRC32C_EXPRESSION = '(fun(Data)->(fun(Head,Tail)->' \
                        '{crc32c,integer_to_list(erx_bytes:crc32c(0,<<"123456789">>),16),' \
                        'integer_to_list(erx_bytes:crc32c(erx_bytes:crc32c(0,Head),Tail),16),' \
                        'try erx_bytes:crc32c(0,Data) catch error:badarg->badarg end} end)' \
                        '(binary:part(Data,0,65536),binary:part(Data,65536,byte_size(Data)-65536)) end)' \
                        '(binary:copy(<<"erXos">>,20000)).'
    # 2D78517F is the CRC-32C of 20000 copies of "erXos", from the bitwise model in
    # test/host/medium_boot_test.rb.
    CRC32C_ANSWER = '{crc32c,"E3069283","2D78517F",badarg}'
    CRC32C_START = /\A(?:(?:\([a-z0-9_]+@[a-z0-9_.-]+\))?[0-9]+> )?\{crc32c,/n
    # The machine of a medium boot on platform's board: a machine with room
    # for the medium manifest's two domains (manifest). RAM is 768 MiB, QEMU virt's own, of which
    # Fiasco keeps 48 MiB (Platform.fiasco_reserve), and the root sits 192 MiB into RAM, as on the QEMU oracle's machine, so the
    # archive, which carries the domain runtime images and the domain release, stays below it
    # where QEMU loads it and bootstrap need not move it; QEMU puts the device tree 128 MiB
    # into a machine this large (docs/design-platforms.md).
    def self.machine(platform) = ProductionImage::Machine.development(platform).with(memory_mib: 768, root_mib: 192)
    # The domain's own budget and its outer one: what native_domain's ERTS domain runs in.
    DOMAIN_MEMORY = 160 << 20
    DOMAIN_OUTER = 1 << 20
    # The boot script the domain runs, of the applications every domain boots through, as
    # the image's build defines a boot script named by a manifest row (ProductionImage).
    DOMAIN_BOOT = ProductionImage.domain_boot('erts')
    # The halt DOMAIN_ARGS evaluates: erlang:halt(N), N the digits leading its -sname,
    # plus 100 unless init:script_id() names DOMAIN_BOOT, whose release file is named
    # after it (ReleaseFiles#boot_files). Its words hold no space and no double quote,
    # since a manifest row's args are one quoted string split at spaces.
    NAMED_HALT = 'erlang:halt(length(lists:takewhile(fun(C)->(C>=$0)andalso(C=<$9)end,' \
                 'hd(hd(element(2,init:get_argument(sname))))))' \
                 "+100-lists:sum([100||{S,_}<-[init:script_id()],S=:=atom_to_list(#{DOMAIN_BOOT.name})]))"
    # What the domain's ERTS runs: its boot script, which the manifest's packer and the
    # domain service bind as -boot before these words (they start with --, so the
    # binding is init's first flag), over the erx carrier, as every domain's release
    # does, so the domain is a node and its init reports ready before -eval
    # (docs/design-runtime.md, edit 65); then NAMED_HALT. So a halt with status 0 says
    # init ran DOMAIN_BOOT's script and -eval, and that the node is named by the
    # domain's name, not by its id.
    DOMAIN_ARGS = %W[-- -root / -bindir /bin -progname erl -home / -nouser -nocookie
                     -no_epmd -proto_dist erx -eval #{NAMED_HALT}].freeze
    # DOMAIN_ARGS without the halt: a domain that stays up until it is stopped.
    UP_ARGS = DOMAIN_ARGS[0...-2].freeze
    # The share record of the grant that the cells' configured test domains take: an
    # eighth of a CPU on the users share's CPUs. The configured domains' grants together
    # may come to at most the system share's rate less its reserve, 2,325 mcpu of its 3,100
    # (dom_system_reserve, liberx/system/dom_core.c). The development manifest's storage
    # and network domains take the users share, 900 mcpu, each and its web, display, USB, PCIe
    # and media domains, which the site manifest leaves out, 450 mcpu, 150, 100, 100, 50 and 50;
    # without them 525 mcpu remain: room for two eighths, as SystemDomain's erts and peer take. Nothing enforces a grant at run time in Phase 1
    # (docs/design-fiasco.md, property 13 and FD15), and the share's CPUs, which set a runtime's
    # schedulers, are the users share's, so the domains run as with a larger grant.
    EIGHTH_SHARE = "share eighth\n  quota_ns 1250000\n  period_ns 10000000\n  cpuset 15\n  capacity_mcpu 125\n" \
                   "  capacity_first 0\n  slice_us 1000\n  grace_us 5\n  base 16\n  ceiling 31\n  flags none\n"

    # The medium manifest's configured domain: EIGHTH_SHARE, then the interpreter's image
    # on DOMAIN_BOOT, in a limits profile of the domain's budgets granting that share, with
    # DOMAIN_ARGS, the arguments the cell's own creates pass. The domain service starts it
    # at boot and, with restarts 0, never again once it halts.
    DOMAIN_ROW = EIGHTH_SHARE +
                 "limits erts\n  memory #{DOMAIN_MEMORY}\n  outer #{DOMAIN_OUTER}\n  grant @share.eighth\n  spaces none\n" \
                 "  lane 4096\n  connections 0\n  crash 0\n  flags none\n  runtime_limits @runtime_limits.system\n  band interactive\n" \
                 "  peer_held 4096\n  peer_held_total 4096\n" \
                 "domain erts\n  principal @principal.system\n  limits @limits.erts\n  kind service\n  flags none\n" \
                 "  runtime @artifact.#{ProductionImage::DOMAIN_RUNTIME_ARTIFACT}\n  release @artifact.#{DOMAIN_BOOT.name}\n" \
                 "  restarts 0\n  restart_period_s 5\n  args \"#{DOMAIN_ARGS.join(' ')}\"\n"

    # The system domain's id, the ABI's system_domain_id: the library refuses
    # any id at or below it, and the domain service gives ids in turn above it, so the
    # medium manifest's configured domains, the site manifest's (Platform#site_manifest_source)
    # and the cell's erts row, take the first ids in boot order, which is name order: erts,
    # network, storage; the cell's two creates the library refuses the next two, and its
    # seven domains the seven after.
    SYSTEM_DOMAIN_ID = ABI::Generated.constant('system_domain_id')
    CONFIGURED_ID = SYSTEM_DOMAIN_ID + 1
    NETWORK_ID = SYSTEM_DOMAIN_ID + 2
    STORAGE_ID = SYSTEM_DOMAIN_ID + 3
    # The driver-control interface's number, from the ABI's own model of abi/services.
    DRIVER_CONTROL = ABI::Model.validate(ABI::Sources.read(root: File.expand_path('../../..', __dir__)))
                               .services.find { |service| service.fetch(:name) == 'driver_control' }.fetch(:number)
    DOMAIN_IDS = (6..12).map { |offset| SYSTEM_DOMAIN_ID + offset }.freeze
    # An id nothing takes in the cell, for the calls the shell makes of the library itself.
    FREE_ID = DOMAIN_IDS.last + 1

    # Where the domain's runtime images and release are in the archive: the boot image's
    # indexes a create names them by. runtime is the interpreter's image, jit the BeamAsm
    # image's, the one whose manifest carries ERX_IMAGE_JIT.
    Domain = Data.define(:runtime, :jit, :release, :release_files)
    # What the BeamAsm domain evaluates in NAMED_HALT's place: a halt with status 0 says its
    # boot script ran, translated by BeamAsm, which needs a space that allows JIT objects
    # (docs/design-runtime.md, "BeamAsm"), and that the image it runs is BeamAsm's.
    JIT_HALT = 'erlang:halt(case erlang:system_info(emu_flavor) of jit->0;_->2 end)'
    JIT_ARGS = [*DOMAIN_ARGS[0...-1], JIT_HALT].freeze
    # The most, in bytes, a BeamAsm domain of DOMAIN_BOOT may take from the machine's
    # free memory beyond what an interpreter domain of it takes. The interpreter holds its
    # loaded code, about 5 MiB of this release, in ERTS's own memory; BeamAsm holds it in
    # its code space instead, two blocks of 2 and 4 MiB, so the extra is the code space
    # less those 5 MiB. The bound leaves room for one more doubling of the code space as
    # the release grows, and fails a first block of 32 MiB or more, such as upstream's
    # 64 MiB.
    JIT_EXTRA_BOUND = 16 << 20
    # What the faceted domain evaluates in NAMED_HALT's place: a gen_server call of ping
    # to its facet console (erx:cap/1, docs/design-domains.md, "Facets"), which forwards it to
    # the process of the system domain behind it, whose answer is the call's. A halt with
    # status 0 says the domain held the facet before -eval and the call went through it
    # and back; 3 is another answer, 4 a call that raised, as one to undefined does.
    FACET_HALT = 'erlang:halt(try gen_server:call(erx:cap(console),ping,10000) of ping->0;_->3 catch _:_->4 end)'
    FACET_ARGS = [*DOMAIN_ARGS[0...-1], FACET_HALT].freeze
    # The process of the system domain behind the facet: it answers every gen_server call
    # with its request.
    FACET_ECHO = %q{spawn(fun DlEcho()->receive {'$gen_call',DlEF,DlEM}->gen:reply(DlEF,DlEM),DlEcho() end end)}

    # The cell's steps as [variable, call, answer], each bound in turn, since each relies
    # on the ones before it. The answer of each is the line's element in its place
    # (DOMAIN_LIB_ANSWER). DlBadarg turns the NIF's badarg into the atom badarg.
    DOMAIN_LIB_STEPS = [
      # The maps the NIF refuses before the library is reached.
      ['DlCrash', 'DlBadarg(fun()->Lib:create(Spec#{crash=>0})end)', 'badarg'], # a key the library sets
      ['DlWide', 'DlBadarg(fun()->Lib:create(Spec#{id=>1 bsl 32})end)', 'badarg'], # wider than its field
      ['DlArgs', 'DlBadarg(fun()->Lib:create(Spec#{args=><<(binary:copy(<<"a">>,2048))/binary,0>>})end)',
       'badarg'], # one byte past the boot page's strings
      ['DlBoth', 'DlBadarg(fun()->Lib:create(Spec#{args=><<(binary:copy(<<"a">>,2046))/binary,0>>,env=><<"x",0>>})end)',
       'badarg'], # args and env together one past them
      ['DlNotId', 'DlBadarg(fun()->Lib:start(foo)end)', 'badarg'],
      # The domain service registered at its start, so no other process takes its ends
      # or changes the library: a well-formed create, a configured row and a stop from the
      # shell are refused.
      ['DlRegistered', 'Lib:register()', '{error,ebusy}'],
      ['DlNotCreate', 'Lib:create(Spec)', '{error,erights}'],
      ['DlNotService', "Lib:configured(#{FREE_ID},0,self())", '{error,erights}'],
      ['DlNotStop', "Lib:stop(#{CONFIGURED_ID},0)", '{error,erights}'],
      # The catalogue: block on the storage domain and net on the network domain, rows 2
      # and 1 after erts by name, each held by its running domain; the UARTs, which no
      # runtime drives as a given device; and the PL031 clock, which the system domain
      # holds for its wall-clock keeper.
      ['DlDevices', 'lists:usort([{R,W,H}||#{role:=R,row:=W,holder:=H}<-element(2,Lib:devices())])',
       "[{block,2,#{STORAGE_ID}},{net,1,#{NETWORK_ID}},{none,system,system},{rtc,system,system}]"],
      # What /dev shows of each: its unit's name, its kind's compatible string (none for
      # the UARTs), one page range, one interrupt line, and no IOMMU stream.
      ['DlDeviceView', 'lists:usort([{R,N,C,length(Rs),length(Ls),Cf}||#{role:=R,unit_name:=N,compatible:=C,' \
                       'ranges:=Rs,lines:=Ls,confined:=Cf}<-element(2,Lib:devices())])',
       '[{block,<<"block">>,<<"virtio,mmio">>,1,1,false},{net,<<"net">>,<<"virtio,mmio">>,1,1,false},' \
       '{none,<<"console">>,none,1,1,false},{none,<<"hostlink">>,none,1,1,false},' \
       '{rtc,<<"rtc">>,<<"arm,pl031">>,1,1,false}]'],
      # The block device's register window, from config/platforms/qemu-virt.json, and
      # the page that holds it.
      ['DlRegisters', '[{Rg,Rs}||#{unit_name:=<<"block">>,registers:=Rg,ranges:=Rs}<-element(2,Lib:devices())]',
       "[{{#{0xa003e00},512},[{#{0xa003000},4096}]}]"],
      # The storage domain's driver-control facet, on row 2 (rows follow the configured
      # domains by name: erts 0, network 1, storage 2), found by its interface's number.
      ['DlControl', '[I||{2,storage_ctl,I}<-maps:get(services,element(2,Lib:configured()))]',
       "[#{DRIVER_CONTROL}]"],
      # The maps the library itself refuses, asked of the service, which spends an id on each.
      ['DlFiles', 'DlAsk(<<"files">>,#{release_files=>16#ffffffff})', '{error,einval}'], # past the archive
      ['DlUnaligned', 'DlAsk(<<"unaligned">>,#{memory=>4097})', '{error,einval}'], # not whole pages
      # The configured domain halted once, with status 0, and was not restarted: its one
      # death is the system principal's, and the cell's first create takes the next id.
      ['DlConfigured', 'DlFirstDeaths(600)', "[{#{CONFIGURED_ID},{halt,0}}]"],
      # Three ERTS domains of the interpreter through erx_domain (DlRun), each watched by a monitor on its domain
      # pid. A halt and a stop end the pid with {domain_down, Id, Info}; a kill ends it at
      # once, and the service stops the domain behind it. The stopped and the killed
      # domain run UP_ARGS, so no halt of their own races the stop.
      ['DlHalted', 'DlRun(<<"halts">>,fun(_)->ok end)', "{#{DOMAIN_IDS[0]},ok,{domain_down,#{DOMAIN_IDS[0]},{halt,0}}}"],
      ['DlStopped', 'DlRunWith(<<"stops">>,UpFields,fun(DlD)->erx_domain:stop(DlD,shutdown) end)',
       "{#{DOMAIN_IDS[1]},ok,{domain_down,#{DOMAIN_IDS[1]},stopped}}"],
      ['DlKilled', 'DlRunWith(<<"killed">>,UpFields,fun(DlD)->erx_domain:stop(DlD,kill) end)', "{#{DOMAIN_IDS[2]},ok,killed}"],
      # A domain of the BeamAsm image, which the library gives a space that allows JIT
      # objects because the image's manifest marks it: it runs, and halts with status 0.
      ['DlJit', 'DlRunWith(<<"jitted">>,JitFields,fun(_)->ok end)', "{#{DOMAIN_IDS[3]},ok,{domain_down,#{DOMAIN_IDS[3]},{halt,0}}}"],
      # A domain whose spec names an echo process of the system domain under console, the
      # one name besides log that a spec hands on with a process of its own: the
      # domain service mints it a facet in front of the process and answers its init's
      # report with it, and the domain's call through the facet answers, so it halts 0.
      ['DlFacet', 'DlRunWith(<<"faceted">>,FacetFields,fun(_)->ok end)',
       "{#{DOMAIN_IDS[4]},ok,{domain_down,#{DOMAIN_IDS[4]},{halt,0}}}"],
      # What a BeamAsm domain costs the machine beyond an interpreter domain of the same
      # release, each up, measured, then stopped before the next is made: below
      # JIT_EXTRA_BOUND, so BeamAsm's code space grows with the code it holds and does not
      # start at a large fixed block.
      ['DlJitExtra', "begin DlJitCost=DlCost(<<\"jitcost\">>,maps:merge(JitFields,UpFields))," \
                     "DlEmuCost=DlCost(<<\"emucost\">>,UpFields),DlJitCost-DlEmuCost<#{JIT_EXTRA_BOUND} end",
       'true']
    ].freeze
    # DlRunWith: asks the domain service for a domain named Name with the request fields of
    # DlSpec changed by Fields, monitors its domain pid, does Then to it and waits for the
    # monitor's reason, answering the id, Then's result and that reason, or the create's
    # refusal; a missing end is timeout in the reason's place. A domain that reports ready
    # and halts at once may have ended, and its pid with it, by the time the create
    # answers, so the monitor's noproc is read from the service's record of the death,
    # whose Info the pid's reason carries otherwise. DlRun is DlRunWith with DlSpec's own
    # fields.
    DOMAIN_LIB_RUN = 'fun(Name,Fields,Then)->case erx_domain:create(maps:merge(maps:without([id,principal,domain_pid],DlSpec),Fields#{name=>Name,boot=><<"%<boot>s">>})) of ' \
                     '{ok,DlDomain}->DlMonitor=monitor(process,erx_domain:pid(DlDomain)),DlThen=Then(DlDomain),' \
                     'DlWhy=receive {\'DOWN\',DlMonitor,process,_,noproc}->DlDeath(erx_domain:id(DlDomain));' \
                     '{\'DOWN\',DlMonitor,process,_,DlReason}->DlReason after 60000->timeout end,' \
                     '{erx_domain:id(DlDomain),DlThen,DlWhy};' \
                     'DlRefused->DlRefused end end' % { boot: DOMAIN_BOOT.name }
    # DlAsk: the domain service's answer to a create of Name with the request fields of DlSpec
    # changed by Fields.
    DOMAIN_LIB_ASK = 'fun(Name,Fields)->erx_domain:create(maps:merge(maps:without([id,principal,domain_pid],DlSpec),Fields#{name=>Name,boot=><<"%<boot>s">>})) end' % { boot: DOMAIN_BOOT.name }
    # DlFirstDeaths: the system principal's deaths as {Id, Info}, once there is one, polled from the
    # domain service's state every 100 ms at most N times; timeout if none comes.
    DOMAIN_LIB_WAIT = 'fun DlWait(0)->timeout;DlWait(N)->' \
                      'case erx_domain_core:deaths(1,maps:get(core,sys:get_state(erx_domain_srv))) of ' \
                      '[]->timer:sleep(100),DlWait(N-1);' \
                      'DlDeaths->[{DlI,DlInfo}||#{id:=DlI,info:=DlInfo}<-DlDeaths] end end'
    # DlDeath: domain Id's end as its domain pid's reason gives it, {domain_down, Id, Info},
    # from the system principal's deaths in the domain service's state; noproc if none.
    DOMAIN_LIB_DEATH = 'fun(Id)->case [DlDInfo||#{id:=DlDId,info:=DlDInfo}<-erx_domain_core:deaths(1,' \
                       'maps:get(core,sys:get_state(erx_domain_srv))),DlDId=:=Id] of ' \
                       '[DlDInfo1|_]->{domain_down,Id,DlDInfo1};[]->noproc end end'
    # DlFree: the machine's free memory in bytes, as the Fiasco backend's page pool reports it.
    DOMAIN_LIB_FREE = 'fun()->#{attrs:=#{memory_free:={_,{partial,DlFreeB}}}}=erx_kernel_records:machine(),DlFreeB end'
    # DlCost: what a domain named Name with the request fields of DlSpec changed by Fields
    # takes from the machine's free memory once its create has answered, which comes after
    # its init reported ready. The domain is then stopped, and its domain_down awaited,
    # which the service sends only after the library's teardown has returned the domain's
    # pages, so the next DlCost starts from a pool without them. Prints the figure, so a
    # failing DlJitExtra shows both.
    DOMAIN_LIB_COST = 'fun(Name,Fields)->DlCostBefore=DlFree(),' \
                      '{_,DlCostTaken,{domain_down,_,stopped}}=DlRunWith(Name,Fields,fun(DlCostDomain)->' \
                      'DlCostTakenNow=DlCostBefore-DlFree(),erx_domain:stop(DlCostDomain,shutdown),DlCostTakenNow end),' \
                      'io:format("~s ~w~n",[Name,DlCostTaken]),DlCostTaken end'
    # The line the cell prints: every step's answer, in order.
    DOMAIN_LIB_ANSWER = "{domain_lib,#{DOMAIN_LIB_STEPS.map(&:last).join(',')}}".freeze
    DOMAIN_LIB_START = /\A#{ProductionImage::Run::SHELL_PROMPT}\{domain_lib,/n

    module_function

    # The domain service's NIF module, erx_domain_lib, in the system domain, with the
    # library the root built from the medium manifest: DOMAIN_LIB_STEPS in order, then
    # their answers, as two lines the shell reads one at a time (domain_lib_checkpoints),
    # since the console's tty holds no line as long as both: the first binds DlSpec, the
    # create request, and the helpers, the second runs the steps. Variables are fun
    # parameters or carry a Dl prefix no earlier expression binds, since the shell keeps
    # every binding. The domain service is the library's registrant, so the shell's own
    # register is refused and no end reaches it. The answers are printed with ~0kp, on one
    # line however long and with map keys in term order, and the shell's own ok follows on
    # the next. The second line starts with io:format, so the shell's echo of either line
    # does not start {domain_lib, and only the printed answer matches DOMAIN_LIB_START.
    def domain_lib_lines(domain, grant:)
      spec = erlang_map(id: FREE_ID, name: '<<"cell">>', principal: 1, runtime: domain.runtime, release: domain.release,
                        release_files: domain.release_files, memory: DOMAIN_MEMORY, outer: DOMAIN_OUTER,
                        grant: grant,
                        lane: 4096, args: binary_args(DOMAIN_ARGS), env: '<<>>', domain_pid: 'self()')
      jit = erlang_map(runtime: domain.jit, args: binary_args(JIT_ARGS))
      facet = erlang_map(args: binary_args(FACET_ARGS), facets: erlang_map(console: FACET_ECHO))
      up = erlang_map(args: binary_args(UP_ARGS))
      badarg = 'DlBadarg=fun(Call)->try Call() catch error:badarg->badarg end end'
      steps = DOMAIN_LIB_STEPS.map { |name, call, _answer| "#{name}=#{call}" }
      ["DlSpec=#{spec},DlDeath=#{DOMAIN_LIB_DEATH}," \
       "DlRunWith=#{DOMAIN_LIB_RUN},DlRun=fun(Name,Then)->DlRunWith(Name,\#{},Then) end,DlAsk=#{DOMAIN_LIB_ASK}," \
       "DlFirstDeaths=#{DOMAIN_LIB_WAIT},#{badarg},DlFree=#{DOMAIN_LIB_FREE},DlCost=#{DOMAIN_LIB_COST}",
       "io:format(\"~0kp~n\",[(fun(Lib,Spec,JitFields,FacetFields,UpFields)->" \
       "#{steps.join(',')},{domain_lib,#{DOMAIN_LIB_STEPS.map(&:first).join(',')}} end)" \
       "(erx_domain_lib,DlSpec,#{jit},#{facet},#{up})])."]
    end

    # A boot page's argument strings as an Erlang binary expression: each NUL-terminated.
    def binary_args(args) = "<<#{args.map { |arg| "\"#{arg}\",0" }.join(',')}>>"

    # An Erlang map expression of pairs, each value an expression already.
    def erlang_map(pairs) = "\#{#{pairs.map { |key, value| "#{key}=>#{value}" }.join(',')}}"

    # The grant map of a domain a harness creates with erx_domain:create: the domain
    # service charges it to the system principal, whose grant, a share of manifest, must
    # hold it (liberx/system/dom_core.c, dom_check_grants), so it is that share narrowed
    # to its lowest CPU (ProductionImage::Run.narrowed).
    def created_grant(manifest)
      share = Manifest::Edit.referenced(manifest, record: 'principal system', field: 'grant')
      cpuset = share.decimal('cpuset')
      erlang_map(**ProductionImage::Run.narrowed(share, cpuset: cpuset & -cpuset))
    end

    # The board's site manifest (Platform#site_manifest_source), the development manifest
    # without the domains the website leaves out, with a domain row and room for two domains (a medium machine's manifest,
    # with no growth of the system). The row, DOMAIN_ROW, is there so the image
    # carries the release and the runtime image it names, which is how a manifest makes
    # its image carry them (docs/design-fiasco.md, "The production image"). The domain
    # service starts the row at boot; the shell creates the cell's domains through the
    # service, each awaited before the next. By default the room is for two: the configured row, which
    # the build's planner plans against the principal and which runs while the shell starts,
    # and one domain of the shell's, or two at once after a kill, whose domain the service
    # stops behind its pid while the next create runs, once the configured one has ended. So
    # the system principal's quota and max_domains each grow by domains (2), and its memory
    # and root_memory each by that many domains' budgets. ProductionImage.without_sessions drops the system
    # principal's session template, so the console's login at boot starts no session. The
    # site manifest has no web, display, USB, PCIe or media domain, so the ids and the room are the
    # cell's own: the five domains' grants would take 450 mcpu, of what the system share's reserve
    # leaves, that the cells' rows use, and their ids would come before theirs
    # (HostlinkGuest, the production image's host link check, boots the web domain). The production
    # image's own manifest is not grown. row replaces DOMAIN_ROW for a harness whose configured domain runs another
    # way (SystemDomain); domains is how many of domain_memory's domains the principal
    # gains room for.
    def manifest(source, row: DOMAIN_ROW, domains: 2, domain_memory: DOMAIN_MEMORY)
      grown(ProductionImage.without_sessions(source), memory: domains * (domain_memory + DOMAIN_OUTER), domains: domains) + row
    end

    # source with the system principal's memory and root_memory each grown by memory, its
    # domain quota and max_domains each by domains, and max_connections by connections; a
    # negative figure shrinks them.
    def grown(source, memory:, domains:, connections: 0)
      Manifest::Edit.grow(source, { ['principal system', 'memory'] => memory, %w[machine root_memory] => memory,
                                  ['principal system', 'domains'] => domains, %w[machine max_domains] => domains,
                                  %w[machine max_connections] => connections })
    end

    # The domain's runtime images and release in the archive at path: the indexes of the
    # interpreter's image, of the BeamAsm image and of DOMAIN_BOOT's run of entries.
    def domain_in(archive, codec:)
      paths = PackWire.entries_of(File.binread(archive), codec).map(&:first)
      runtime = paths.index(ProductionImage::DOMAIN_RUNTIME_PATH.b)
      jit = paths.index(ProductionImage::JIT_RUNTIME_PATH.b)
      run = ReleaseFiles.domain_runs(paths)[DOMAIN_BOOT.name]
      raise Error, "the archive #{archive} lacks a domain runtime image or the release" unless runtime && jit && run

      Domain.new(runtime: runtime, jit: jit, release: run.fetch('entry'), release_files: run.fetch('files'))
    end

    # The device tree source that adds the firmware's two properties to a tree: dtc
    # merges a node defined twice, so appended to QEMU's own tree it adds them under its
    # /chosen. choice is the slot parser's answer.
    def chosen_source(choice)
      partition = BootRecord::SLOTS.fetch(choice.slot).partition
      "\n/ {\n\tchosen {\n\t\tbootloader {\n\t\t\tpartition = <#{partition}>;\n\t\t\ttryboot = <0>;\n\t\t};\n\t};\n};\n"
    end

    # The checkpoint of the kernel's boot value line: a normal boot of the chosen slot.
    def boot_value_checkpoint(choice)
      whole = /\Aerx: boot value normal slot #{choice.slot}\r?\n\z/n
      { name: 'boot-value', pattern: BOOT_VALUE, seconds: 30,
        verify: ->(text) { raise Error, "the kernel reports #{text.inspect}" unless whole.match?(text) } }.freeze
    end

    # The production boot's checkpoints with the boot value's inserted: the kernel
    # prints "erx: boot image build ..." and then "erx: boot value ...". The boot ends at
    # the console's command shell, where the person starts the Erlang shell. There the
    # person reads a release file from the system partition's image at the storage domain
    # (image_checkpoints), runs the CRC-32C primitive (crc32c_checkpoints), and
    # then starts a nested command shell and types at it (command_shell_checkpoints),
    # whose lines read the mounts. Each list takes the line before it and sets what the
    # person types there.
    def checkpoints(points, choice, release:, domain:, grant:)
      at = points.index { |point| point.fetch(:name) == 'image-identity' }
      raise Error, 'the production checkpoints name no image-identity' unless at
      raise Error, 'the production checkpoints do not end at the shell' unless points.last.fetch(:name) == 'release-shell'

      erlang, image_answer = image_checkpoints(ProductionImage::Run::ERLANG_SHELL, release)
      *crc32c, crc32c_answer = crc32c_checkpoints(image_answer)
      *domain_lib, domain_lib_answer = domain_lib_checkpoints(crc32c_answer, domain, grant: grant)
      [*points[0..at], boot_value_checkpoint(choice), *points[(at + 1)...-1],
       points.last.merge(type: ProductionImage::Run::ERL_LINE).freeze, erlang,
       *crc32c, *domain_lib, *command_shell_checkpoints(domain_lib_answer)].freeze
    end

    # After the shell's line previous, the person types CRC32C_EXPRESSION, and its answer
    # must be CRC32C_ANSWER whole.
    def crc32c_checkpoints(previous)
      whole = /\A(?:(?:\([a-z0-9_]+@[a-z0-9_.-]+\))?[0-9]+> )?#{Regexp.escape(CRC32C_ANSWER)}\r*\n\z/n
      [previous.merge(type: "#{CRC32C_EXPRESSION}\r").freeze,
       { name: 'crc32c', pattern: CRC32C_START, seconds: 30,
         verify: ->(text) { raise Error, "the shell answered #{text.inspect} to the CRC-32C expression" unless whole.match?(text) } }.freeze]
    end

    # After the shell's line previous, the person types domain_lib_lines of the archive's
    # domain as shell parts, and the answer must be DOMAIN_LIB_ANSWER whole. Three ERTS
    # domains boot and end before it, the configured one first, so it has more time than
    # the other answers.
    def domain_lib_checkpoints(previous, domain, grant:)
      whole = /\A#{ProductionImage::Run::SHELL_PROMPT}#{Regexp.escape(DOMAIN_LIB_ANSWER)}\r*\n\z/n
      answer = { name: 'domain-lib', pattern: DOMAIN_LIB_START, seconds: 300,
                 verify: ->(text) { raise Error, "the shell answered #{text.inspect} to the domain library expression" unless whole.match?(text) } }.freeze
      helpers, run = domain_lib_lines(domain, grant: grant)
      ProductionImage::Run.shell_parts(previous, [ProductionImage::Run::ShellPart.new(expression: helpers, answers: []),
                                                  ProductionImage::Run::ShellPart.new(expression: run, answers: [answer])],
                                       name: 'domain-lib')
    end

    # After the Erlang shell's line previous, the person starts a nested command shell, and
    # its lines follow (COMMAND_SHELL).
    def command_shell_checkpoints(previous)
      [previous.merge(type: "erx_shell:start().\r").freeze, *COMMAND_SHELL]
    end

    # `uname -a` on the development machine, in any domain of the image: every field known,
    # the build's identifier and facts among them, so no field is `unknown`.
    UNAME_A = %r{\AerXos erxos [0-9][0-9.]* (?:n[1-9][0-9]{0,9}-)?[0-9a-f]{12}(?:-dirty)? [A-Z][a-z]{2} [A-Z][a-z]{2} [ 1-3][0-9] [0-9]{2}:[0-9]{2}:[0-9]{2} UTC [0-9]{4} qemu-virt/development fiasco-[0-9a-f]{12} arm64\r*\n\z}n

    # A line typed at the command shell's `%` prompt, as the console shows it once the line
    # has ended. The line editor reads one key at a time (docs/design-shell.md, "The
    # console reads on demand") and echoes each, so its echo of a line with a `)` that
    # pairs with a `(` moves the cursor back to the `(` and on again. It then redraws every
    # ended line after cursor up and clear to the end, ESC [A ESC [J, which is matched; a
    # plain echo matches too. The redraw moves up one row, as it does for a line that fits
    # the console's width, as every line typed here does.
    def typed_line(text) = /\A(?:\e\[A\e\[J)?% #{Regexp.escape(text)}\r*\n\z/n

    # The command shell on the console (docs/design-shell.md), started from the Erlang
    # shell: each line it shows, and what the person then types. The banner says it has
    # the input, so nothing is typed before; a variable, a loop that echoes it, a line
    # continued on the next, whose prompt is empty, and a syntax error. Then its Erlang
    # commands: a file in /tmp written by a redirection and read back, a pipeline that
    # lists the release's applications, of which stdlib's line is matched, a directory
    # made beside the file and both listed in order, a name no command has, and `cd`
    # with `pwd`; `ls -1 /`, which lists the mount points proc and tmp among the
    # release's names (docs/design-files.md, Listings across mounts); `uname -a`, whose
    # host is the manifest's and whose version the build facts give (the source revision, its date, the configuration and the kernel), then
    # `uname -i` and `uname -K` alone; `dmesg | grep`, which finds the boot's data partition line in
    # /proc/kernel/log after the console has written it; and exit, after which the Erlang shell answers again. Lines between
    # the matched ones, such as the other applications, are passed over. A line typed at
    # the `%` prompt is matched as typed_line/1 says; the continued line, whose prompt is
    # empty, at its echo, where the line editor rings the bell at a `}` with no `{` on its
    # line.
    COMMAND_SHELL = [
      ['rc-banner', /\Arc: the command shell; exit ends it\r*\n\z/n, "x=(a b c)\r"],
      ['rc-assign', typed_line('x=(a b c)'), "for(i in $x) echo $i\r"],
      ['rc-loop', typed_line('for(i in $x) echo $i'), nil],
      ['rc-loop-a', /\Aa\r*\n\z/n, nil],
      ['rc-loop-b', /\Ab\r*\n\z/n, nil],
      ['rc-loop-c', /\Ac\r*\n\z/n, "{\r"],
      ['rc-open', typed_line('{'), "echo con tinued}\r"],
      ['rc-continued-line', /\Aecho con tinued\}\a?\r*\n\z/n, nil],
      ['rc-continued', /\Acon tinued\r*\n\z/n, "echo a)\r"],
      ['rc-syntax-error', /\Arc: syntax error at line 1, column 7: unexpected '\)'\r*\n\z/n,
       "echo hello >/tmp/x; cat /tmp/x\r"],
      ['rc-file', /\Ahello\r*\n\z/n, "ls /lib | cat\r"],
      ['rc-pipeline', /\Astdlib-[0-9][0-9.]*\r*\n\z/n, "mkdir /tmp/d; ls -1 /tmp\r"],
      ['rc-mkdir', /\Ad\r*\n\z/n, nil],
      ['rc-ls-file', /\Ax\r*\n\z/n, "nosuch\r"],
      ['rc-not-found', /\Anosuch: not found\r*\n\z/n, "cd /tmp; pwd\r"],
      ['rc-pwd', %r{\A/tmp\r*\n\z}n, "ls -1 /\r"],
      ['rc-ls-proc', /\Aproc\r*\n\z/n, nil],
      ['rc-ls-tmp', /\Atmp\r*\n\z/n, "uname -a\r"],
      ['rc-uname', UNAME_A, "uname -i\r"],
      ['rc-uname-i', %r{\Aqemu-virt/development\r*\n\z}n, "uname -K\r"],
      ['rc-uname-k', /\Afiasco-[0-9a-f]{12}\r*\n\z/n, "dmesg | grep 'storage: data partition mounted'\r"],
      ['rc-dmesg', /\A#[0-9]+ [0-9]+\.[0-9]{6} debug space [0-9]+: notice: storage: data partition mounted, f2fs, [0-9]+ MiB\r*\n\z/n, "exit\r"],
      ['rc-exit', typed_line('exit'), nil],
      ['rc-returned', /\Aok\r*\n\z/n, "rc_ended.\r"],
      ['erlang-shell-again', /\Arc_ended\r*\n\z/n, nil]
    ].map { |name, pattern, type| { name: name, pattern: pattern, seconds: 30, **{ type: type }.compact }.freeze }.freeze

    # The release file the shell reads from the image: stdlib's lists module, many blocks long.
    IMAGE_FILE = %r{\Asystem/lib/stdlib-[^/]+/ebin/lists\.beam\z}

    # The storage domain's node, which runs the block driver.
    STORAGE_NODE = 'storage@erxos'

    # At the Erlang shell's banner, the person types an expression that waits for the
    # storage domain to run erx_storage, and so the block driver, and then, at that node
    # over erpc, opens the system partition's EROFS image on the system window, checked
    # against the layout of the node's system_image record (docs/design-fiasco.md, "The
    # booted slot"), mounts it with the EROFS reader itself, so nothing joins the
    # storage domain's namespace, and prints the MD5 of IMAGE_FILE as the reader reads it;
    # it must be the MD5 of the file the packer put in the image. A read that fails answers
    # its class and reason, printed as a binary at the storage domain's node, and a call
    # that raises answers {image_md5, {Class, Reason}}. The storage domain answers only a
    # boolean (the wait) and a binary (the read): the system domain decodes its answers in
    # safe mode and drops one that names an atom it lacks (docs/design-runtime.md, edit 9).
    # The echo of the line does not start {image_md5, so only the answer matches.
    def image_checkpoints(shell, release)
      entry = release.find { |candidate| IMAGE_FILE.match?(candidate.fetch('path')) }
      raise Error, 'the release has no stdlib lists module to read from the image' unless entry

      names = entry.fetch('path').split('/').map { |name| "<<\"#{name}\">>" }.join(',')
      digest = Digest::MD5.file(entry.fetch('artifact')).hexdigest.upcase
      read = "fun()->try {ok,ImLayout}=erx_device_record:system_image(),{ok,ImPid}=erx_blk_service:window(system)," \
             "{ok,ImImage}=erx_verity:open(ImPid,ImLayout),{ok,ImFs}=erx_erofs:mount(ImImage,fun(_)->ok end)," \
             "{ok,B}=erx_erofs:read_file(ImFs,[#{names}]),binary:encode_hex(erlang:md5(B)) " \
             "catch ImRc:ImRr->iolist_to_binary(io_lib:format(\"~0p\",[{ImRc,ImRr}])) end end"
      expression = "ImWait=fun ImW(0)->timeout;ImW(N)->case try erpc:call('#{STORAGE_NODE}'," \
                   "application_controller,is_running,[erx_storage],1000) catch _:_->false end of true->ok;false->timer:sleep(500),ImW(N-1) end end," \
                   "{image_md5,try ok=ImWait(240),erpc:call('#{STORAGE_NODE}',#{read},60000) catch ImC:ImR->{ImC,ImR} end}.\r"
      whole = /\A(?:(?:\([a-z0-9_]+@[a-z0-9_.-]+\))?[0-9]+> )?\{image_md5,<<"#{digest}">>\}\r*\n\z/n
      [shell.merge(type: expression).freeze,
       { name: 'image-md5', pattern: /\A(?:(?:\([a-z0-9_]+@[a-z0-9_.-]+\))?[0-9]+> )?\{image_md5,/n, seconds: 180,
         verify: ->(text) { raise Error, "the shell read #{text.inspect} from the image" unless whole.match?(text) } }.freeze]
    end

    # QEMU's own tree for a boot of machine with cpus, disks and display (a
    # QemuPlan::Display or nil), dumped by qemu with those devices so it lists what the boot
    # attaches, with the firmware's /chosen properties for the slot parser's choice
    # (chosen_source) added; written in directory, whose path it answers.
    def firmware_tree(runner:, qemu:, machine:, image:, disks:, choice:, cpus:, directory:, display: nil)
      stock = File.join(directory, 'virt.dtb')
      tree = File.join(directory, 'firmware.dtb')
      source = File.join(directory, 'firmware.dts')
      argv = QemuPlan.argv(platform: machine.platform, accel: 'hvf', image: image, serial: '/dev/null', cpus: cpus,
                           memory_mib: machine.memory_mib, program: qemu, disks: disks, display: display)
      at = argv.index('-machine') + 1
      runner.run([*argv[0...at], "#{argv[at]},dumpdtb=#{stock}", *argv[(at + 1)..]], name: 'qemu-dumpdtb-firmware', deadline: 30)
      listing = File.read(runner.run(['dtc', '-q', '-I', 'dtb', '-O', 'dts', stock], name: 'dtc-firmware', deadline: 30).fetch('log'))
      File.write(source, listing + chosen_source(choice))
      runner.run(['dtc', '-q', '-I', 'dts', '-O', 'dtb', '-o', tree, source], name: 'dtc-firmware-tree', deadline: 30)
      tree
    end

    # Boots the production image from its release medium to the shell under HVF.
    class Run
      # Under HVF the watchdog numbers are the kernel's defaults, whatever they are.
      WATCHDOG = '[0-9]+,[0-9]+,[0-9]+'

      def initialize(root:, runner: Runner.new(owner_root: root, log_dir: File.join(root, 'build/logs')),
                     compiler: ENV.fetch('ERX_CLANG', ''), linker: ENV.fetch('ERX_LLD', ''), qemu: 'qemu-system-aarch64',
                     platform: Platform.development(root))
        @root = File.expand_path(root)
        @runner = runner
        @compiler = compiler
        @linker = linker
        @qemu = qemu
        @machine = MediumBoot.machine(platform)
        @manifest = MediumBoot.manifest(platform.site_manifest_source(@root))
      end

      # Packs the production image and its release medium once, then boots each CPU
      # count from a fresh copy of the medium. Returns { "hvf-<n>cpu" => 'passed' }; any
      # disagreement raises.
      def call(cpus:, jobs: 4, build: true)
        fiasco = Fiasco.new(root: @root, runner: @runner, compiler: @compiler)
        fiasco.build(jobs: jobs) if build
        directory = ProductionImage.clear_directory(root: @root, path: File.join(@root, 'build/medium-boot/image'))
        built, written = ProductionImage.new(root: @root, runner: @runner, compiler: @compiler, linker: @linker, machine: @machine,
                                             fiasco: fiasco)
                                        .build_medium(directory: directory, machine: @machine, manifest_source: @manifest)
        codec = ABI::Codec.new(ABI::Generator.plan(root: @root).schema)
        domain = MediumBoot.domain_in(built.archive, codec: codec)
        cpus.to_h do |count|
          boot(count, built, written, boot_directory(count)) do |points, choice|
            MediumBoot.checkpoints(points, choice, release: built.release, domain: domain, grant: MediumBoot.created_grant(@manifest))
          end
          ["hvf-#{count}cpu", 'passed']
        end
      end

      # One boot of the packed image on a fresh medium at one CPU, its checkpoints the
      # production ones to the system's command shell and then what the block makes of
      # that shell's point (BlkBench). Returns the serial log's path, the CPU count, QEMU's
      # version, the booted image's SHA-256 and the checkpoint timeout that ended the boot
      # early, or nil.
      def system_shell_boot(jobs: 4, build: true)
        fiasco = Fiasco.new(root: @root, runner: @runner, compiler: @compiler)
        fiasco.build(jobs: jobs) if build
        directory = ProductionImage.clear_directory(root: @root, path: File.join(@root, 'build/medium-boot/image'))
        built, written = ProductionImage.new(root: @root, runner: @runner, compiler: @compiler, linker: @linker, machine: @machine,
                                             fiasco: fiasco)
                                        .build_medium(directory: directory, machine: @machine, manifest_source: @manifest)
        directory = boot_directory(1)
        report, timed_out = begin
          [boot(1, built, written, directory) { |points, _choice| [*points[0...-1], *yield(points.last)] }, nil]
        rescue TranscriptTimeout => e
          [BenchGuest.read_report(File.join(directory, 'boot', 'report.json')), e.message]
        end
        { serial: report.fetch('serial_log') { raise Error, 'QEMU wrote no report of the boot' }, cpus: 1, qemu_version: report['qemu_version'],
          image_sha256: report['image_sha256'], timed_out: timed_out }.freeze
      end

      private

      def boot_directory(count)
        OutputDirectory.prepare(root: @root, mode: 0o700,
                                path: File.join(@root, 'build/medium-boot', "hvf-#{count}cpu-#{Process.pid}-#{Random.bytes(8).unpack1('H*')}"))
      end

      # Boots count CPUs from a fresh copy of the medium in directory, QEMU's files under
      # its boot/, with the checkpoints the block makes of the production ones and the
      # slot chosen; answers Qemu#run's report.
      def boot(count, built, written, directory)
        medium = written.fresh(directory: directory)
        choice = BootRecord.read(medium)
        image = BootRecord.extract(medium, choice, output: File.join(directory, 'slot.boot'))
        raise Error, 'the slot parser chose a file that is not the packed image' unless FileUtils.compare_file(image, built.single)

        disks = [QemuPlan::Disk.new(path: medium)]
        points = ProductionImage::Run.checkpoints(built, root: @root, watchdog: WATCHDOG, cpus: count, manifest_source: @manifest,
                                                  memory_mib: @machine.memory_mib)
        Qemu.new(root: @root, runner: @runner, program: @qemu)
            .run(platform: @machine.platform, accel: 'hvf', cpus: count, image: image, memory_mib: @machine.memory_mib, directory: File.join(directory, 'boot'),
                 checkpoints: yield(points, choice), dtb: firmware_tree(count, image, disks, choice, directory), disks: disks)
      end

      def firmware_tree(count, image, disks, choice, directory)
        MediumBoot.firmware_tree(runner: @runner, qemu: @qemu, machine: @machine, image: image, disks: disks, choice: choice,
                                 cpus: count, directory: directory)
      end
    end

    # The measuring cell of the driver domains' footprint (docs/plan.md, G6 and G9; no
    # product code). It boots a medium machine's image (MediumBoot.machine) with three
    # configured domains that halt at
    # once, so the archive's domain release carries their boot scripts: bare (the domain
    # base, the network client among it), blk (base and erx_blk, named apart from the
    # manifest's own storage domain) and net (base and erx_net, named apart from the
    # manifest's own network domain), each in a small runtime_limits
    # profile. At the system domain's shell it creates a
    # domain booting each script, reads the root's pool pages in use (the system
    # domain's budget record) with the domain up and again once it has stopped, and asks
    # the domain over its system connection for erlang:memory(), its allocators' carriers,
    # its threads and its loaded modules. Pool pages up minus after is the domain's cost
    # to the root, ERTS copy included; it is an upper bound, since nothing of ERTS is
    # shared between domains.
    # erx_net and erx_blk are loaded and not started: erx_net's application needs the
    # system domain's local transport, and erx_blk, a library application, is load-only
    # so that no domain of the cell starts a block driver; the figure is the domain at
    # rest with its modules loaded.
    module Footprint
      RELEASES = {
        'bare' => ReleaseFiles::DOMAIN_BASE,
        'blk' => [*ReleaseFiles::DOMAIN_BASE, 'erx_blk'].freeze,
        'net' => [*ReleaseFiles::DOMAIN_BASE, 'erx_net'].freeze
      }.freeze
      # Applications a release only loads: erx_net's needs the stack's arguments and a device, and
      # erx_blk is kept from any block driver (above). The cell loads the modules of these and of
      # erx_net_client by hand.
      LOAD_ONLY = %w[erx_net erx_blk].freeze
      LOADED = %w[erx_blk erx_net erx_net_client].freeze
      MEMORY = 64 << 20
      # The root's pool pages in use, the figure a domain's cost is read from: an Erlang fun of no
      # arguments, whose one variable is named bound, answering the system domain's budget's used pages.
      def self.pool_used(bound) = "fun()->\#{attrs:=\#{used:={_,{_,#{bound}}}}}=erx_kernel_records:budget(" \
                                  "erx_kernel_records:system_domain()),#{bound} end"
      # The small profile of the session domain, in the configured rows and in every create.
      # Its max_frame is the code protocol's load floor, code_load_max_frame_min, which the
      # manifest check holds every configured domain to (abi/services/code.txt).
      PROCESSES = 1024
      ATOMS = 16_384
      # A step: its name, its release and the cap of the domain's /tmp in bytes. The last step
      # has a tmp cap above 0: the pool figure must not change, since a tmp cap is charged on use.
      STEPS = [['bare', 'bare', 0], ['blk', 'blk', 0], ['net', 'net', 0],
               ['bare-tmp4', 'bare', 4 << 20]].freeze

      PROFILE = <<~ROW
        share drivers
          quota_ns 3000000
          period_ns 10000000
          cpuset 15
          capacity_mcpu 300
          capacity_first 0
          slice_us 1000
          grace_us 5
          base 16
          ceiling 31
          flags none
        runtime_limits small
          max_frame 131072
          max_message_heap 1048576
          funnel_depth 64
          exports 256
          tmp 0
          overlay 0
          atoms #{ATOMS}
          foreign_atoms 1024
          processes #{PROCESSES}
        limits drv
          memory #{MEMORY}
          outer #{DOMAIN_OUTER}
          grant @share.drivers
          spaces none
          lane 4096
          connections 0
          crash 0
          flags none
          runtime_limits @runtime_limits.small
          band driver
          peer_held 4096
          peer_held_total 4096
      ROW

      # Start type load for the modules a domain cannot start, in domain releases; in the
      # system release erx_net and erx_blk are loaded too, so the system domain's figure is
      # the shell's with no device service running.
      module LoadOnly
        private

        def release_entry(application, script:)
          return "{#{application},\"#{version(application)}\",load}" if LOAD_ONLY.include?(application)

          super
        end
      end

      # The build's release table with the three releases of RELEASES.
      module Table
        def domain_boot(name) = RELEASES.key?(name) ? ReleaseFiles.domain_boot(name, applications: RELEASES.fetch(name)) : super
      end

      module_function

      def domain_row(name)
        "domain #{name}\n  principal @principal.system\n  limits @limits.drv\n  kind service\n  flags none\n" \
          "  runtime @artifact.#{ProductionImage::DOMAIN_RUNTIME_ARTIFACT}\n  release @artifact.#{name}\n" \
          "  restarts 0\n  restart_period_s 5\n  args \"#{DOMAIN_ARGS.join(' ')}\"\n"
      end

      # A medium machine's manifest with room for the three domains, the configured rows, and the
      # system domain's /tmp cap at system_tmp bytes.
      def manifest(source, system_tmp:)
        MediumBoot.manifest(Manifest::Edit.set(source, ['runtime_limits system', 'tmp'] => system_tmp), domains: RELEASES.size, domain_memory: MEMORY,
                                                                          row: PROFILE + RELEASES.keys.map { |name| domain_row(name) }.join)
      end

      # The shell expression. Variables carry the prefix Fp, which nothing else binds, since the
      # shell keeps every binding. It waits for the configured domains to end, takes the system
      # domain's own figures, runs every step and prints one {fp_report, ...} line. A step is
      # {Name, Before, PoolPages, Row, Loaded, Stop} or, when the create fails, {Name, Error}.
      # Before is the pool pages in use just before the create, so drift shows as drift; PoolPages
      # is the pages in use with the domain up minus the pages once it has stopped; Row is
      # {Memory, Carriers, Threads, Processes, Atoms, Modules} of the domain at rest, with Carriers
      # the bytes each allocator holds from the system. Loaded is {ModuleCount, LoadResult, Memory,
      # Carriers, PoolPagesUp}: the figures once the modules of the applications a release only
      # loads are loaded, PoolPagesUp being the pages in use then minus the pages once it has
      # stopped. Stop is down, or timeout when the domain did not end within 60 s, in which case
      # PoolPages is no figure. The system's own figures are {Memory, Carriers, Threads, Pool}.
      # The system domain decodes a domain's answers in safe mode and drops one that names an
      # atom it lacks, as a list of the domain's modules does (docs/design-runtime.md, edit 9),
      # so Modules is counted from erlang:system_info(loaded), which is text, and LOADED's
      # modules are found and loaded by a shell fun run at the domain's node. That fun runs in
      # the domain's copy of the shell's evaluator (erl_eval, with shell and erl_internal),
      # loading them if they are not loaded yet, so Loaded's Memory, Carriers and PoolPagesUp
      # may include those modules, and Row's figures do not. The other figures name only
      # ERTS's own atoms, which the system's figures, taken first, have created, since every
      # runtime takes the same allocator flags. A figure whose call fails is its
      # {Class, Reason}, except in Carriers, where a failed call leaves its allocator out.
      # runs: ReleaseFiles.domain_runs(paths).
      def expression(runs:, runtime:, grant:)
        spec = MediumBoot.erlang_map(runtime: runtime, memory: MEMORY, outer: DOMAIN_OUTER, lane: 4096,
                                     grant: grant,
                                     args: MediumBoot.binary_args(UP_ARGS), env: '<<>>', connections: 1)
        calls = STEPS.map do |name, release, tmp|
          run = runs.fetch(release)
          "{<<\"#{name}\">>,<<\"#{release}\">>,#{run.fetch('entry')},#{run.fetch('files')},#{tmp}}"
        end
        [
          'FpEnded=fun FpE(0)->timeout;FpE(FpK)->case length(erx_domain_core:deaths(1,maps:get(core,sys:get_state(erx_domain_srv)))) >= ' \
          "#{RELEASES.size} of true->ok;false->timer:sleep(200),FpE(FpK-1) end end",
          "FpUsed=#{Footprint.pool_used(%q(FpU))}",
          'FpAsk=fun(FpN,FpM,FpF,FpA)->try erpc:call(FpN,FpM,FpF,FpA,20000) catch FpC:FpR->{FpC,FpR} end end',
          'FpList=fun(FpV)->case is_list(FpV) of true->FpV;false->[] end end',
          # The bytes each allocator holds from the system: every mbcs and sbcs carrier of every instance.
          'FpCarriers=fun(FpN)->lists:reverse(lists:keysort(2,[{FpA,FpSz}||FpA<-FpList(FpAsk(FpN,erlang,system_info,[alloc_util_allocators])),' \
          'FpSz<-[lists:sum([lists:sum([FpCs||{FpK,FpL}<-FpIn,FpK=:=mbcs orelse FpK=:=sbcs,{carriers_size,FpCs,_,_}<-FpL])' \
          '||{instance,_,FpIn}<-FpList(FpAsk(FpN,erlang,system_info,[{allocator,FpA}]))])],FpSz>0])) end',
          'FpThreads=fun(FpN)->[FpAsk(FpN,erlang,system_info,[FpT])||FpT<-[schedulers,dirty_cpu_schedulers,dirty_io_schedulers,thread_pool_size]] end',
          # A node's loaded modules: system_info(loaded) is two header lines, then one line per
          # module (loaded/2 in otp/erts/emulator/beam/break.c).
          'FpCount=fun(FpN)->case FpAsk(FpN,erlang,system_info,[loaded]) of FpB when is_binary(FpB)->' \
          'length(binary:matches(FpB,<<"\n">>))-2;FpO->FpO end end',
          # Run at a domain's node: the count of the modules of LOADED's applications and the
          # result of loading them, a failure printed as a binary.
          "FpLoaded=fun()->FpMs=lists:append([case application:get_key(FpAp,modules) of {ok,FpM}->FpM;_->[] end||FpAp<-[#{LOADED.join(',')}]])," \
          '{length(FpMs),case code:ensure_modules_loaded(FpMs) of ok->ok;FpErr->iolist_to_binary(io_lib:format("~0p",[FpErr])) end} end',
          "FpSpec=#{spec}",
          "FpStep=fun(FpName,FpBoot,FpRel,FpNf,FpTmp)->FpU0=FpUsed(),FpLim=\#{processes=>#{PROCESSES},atoms=>#{ATOMS},tmp=>FpTmp}," \
          'case erx_domain:create(FpSpec#{name=>FpName,boot=>FpBoot,release=>FpRel,release_files=>FpNf,limits=>FpLim}) of ' \
          '{ok,FpD}->FpNode=erx_domain:node(FpD),timer:sleep(15000),FpU1=FpUsed(),' \
          'FpRow={FpAsk(FpNode,erlang,memory,[]),FpCarriers(FpNode),FpThreads(FpNode),FpAsk(FpNode,erlang,system_info,[process_count]),' \
          'FpAsk(FpNode,erlang,system_info,[atom_count]),FpCount(FpNode)},' \
          '{FpLc,FpLr}=FpAsk(FpNode,erlang,apply,[FpLoaded,[]]),' \
          'FpRow2={FpLc,FpLr,FpAsk(FpNode,erlang,memory,[]),FpCarriers(FpNode),FpUsed()},' \
          "FpMon=monitor(process,erx_domain:pid(FpD)),erx_domain:stop(FpD,shutdown)," \
          "FpStop=receive {'DOWN',FpMon,process,_,_}->down after 60000->timeout end,timer:sleep(3000),FpU2=FpUsed()," \
          '{FpName,FpU0,case FpStop of down->FpU1-FpU2;_->no_figure end,FpRow,setelement(5,FpRow2,element(5,FpRow2)-FpU2),FpStop};FpBad->{FpName,FpBad} end end',
          'FpWaited=FpEnded(600)',
          'timer:sleep(3000)',
          'FpSys={erlang:memory(),FpCarriers(node()),FpThreads(node()),FpUsed()}',
          "FpRun=lists:map(fun({FpA2,FpE2,FpB2,FpC2,FpD2})->FpStep(FpA2,FpE2,FpB2,FpC2,FpD2) end,[#{calls.join(',')}])",
          'io:format("~0kp~n",[{fp_report,FpWaited,FpSys,FpRun,FpUsed()}])'
        ].join(',') + '.'
      end

      # Packs the image, boots it once with cpus guest CPUs, and runs the cell at the system
      # domain's shell. Returns the paths, in directory, of the archive's sizes (bytes of data per release and runtime
      # image, as JSON) and of the serial log, whose {fp_report, ...} line holds
      # the figures. build_medium and the guest's boot are the production image's own;
      # the table and the load types are replaced in a child process, which only measures.
      class Run
        def initialize(root:, runner: Runner.new(owner_root: root, log_dir: File.join(root, 'build/logs')),
                       compiler: ENV.fetch('ERX_CLANG', ''), linker: ENV.fetch('ERX_LLD', ''), qemu: 'qemu-system-aarch64',
                       platform: Platform.development(root))
          @root = File.expand_path(root)
          @runner = runner
          @compiler = compiler
          @linker = linker
          @qemu = qemu
          @platform = platform
          @machine = MediumBoot.machine(platform)
        end

        # The table and the load types are replaced in a child process, which builds, boots and
        # writes into directory, so nothing of them outlives the call in the caller.
        def call(cpus:, system_tmp:, directory:, jobs: 4, build: true)
          FileUtils.mkdir_p(directory)
          child = fork do
            measure(cpus: cpus, system_tmp: system_tmp, directory: directory, jobs: jobs, build: build)
            exit!(0)
          rescue StandardError => e
            warn "#{e.class}: #{e.message}"
            exit!(1)
          end
          _, status = Process.wait2(child)
          raise Error, "the footprint cell failed (#{status})" unless status.success?

          { archive: File.join(directory, "archive-tmp#{system_tmp}.json"),
            serial_log: File.join(directory, "serial-tmp#{system_tmp}-#{cpus}cpu.log") }
        end

        private

        def measure(cpus:, system_tmp:, directory:, jobs:, build:)
          ProductionImage.singleton_class.prepend(Table)
          ReleaseFiles.prepend(LoadOnly)
          manifest = Footprint.manifest(@platform.site_manifest_source(@root), system_tmp: system_tmp)
          fiasco = Fiasco.new(root: @root, runner: @runner, compiler: @compiler)
          fiasco.build(jobs: jobs) if build
          image = ProductionImage.clear_directory(root: @root, path: File.join(@root, 'build/footprint/image'))
          built, = ProductionImage.new(root: @root, runner: @runner, compiler: @compiler, linker: @linker, machine: @machine,
                                       fiasco: fiasco)
                                  .build_medium(directory: image, machine: @machine, manifest_source: manifest)
          entries = PackWire.entries_of(File.binread(built.archive), ABI::Codec.new(ABI::Generator.plan(root: @root).schema))
          File.write(File.join(directory, "archive-tmp#{system_tmp}.json"),
                     JSON.pretty_generate(archive_sizes(entries, File.size(built.archive))))
          boot(cpus, built, manifest, entries.map(&:first), File.join(directory, "serial-tmp#{system_tmp}-#{cpus}cpu.log"))
        end

        # Bytes of data per group of archive entries: the domain release, each runtime image,
        # the system release and the boot files.
        def archive_sizes(entries, file_bytes)
          sizes = entries.each_with_object(Hash.new(0)) do |(path, entry), by_group|
            by_group[path.b[%r{\A(domains/[^/]+|runtimes/[^/]+|system|boot)}n] || 'other'] += entry.fetch('data_size')
          end
          sizes.merge('archive_file_bytes' => file_bytes)
        end

        def boot(cpus, built, manifest, paths, serial_copy)
          shell = ProductionImage::Run.checkpoints(built, root: @root, watchdog: MediumBoot::Run::WATCHDOG, cpus: cpus,
                                                          manifest_source: manifest, memory_mib: @machine.memory_mib)
          raise Error, 'the production checkpoints do not end at the release shell' unless shell.last.fetch(:name) == 'release-shell'

          expression = Footprint.expression(runs: ReleaseFiles.domain_runs(paths),
                                            runtime: paths.index(ProductionImage::DOMAIN_RUNTIME_PATH.b),
                                            grant: MediumBoot.created_grant(manifest))
          checkpoints = [*shell[0...-1], shell.last.merge(type: ProductionImage::Run::ERL_LINE).freeze,
                         ProductionImage::Run::ERLANG_SHELL.merge(type: "#{expression}\r").freeze,
                         { name: 'fp-report', pattern: REPORT_START, seconds: 900,
                           verify: ->(text) { raise Error, "the report: #{text[0, 300].inspect}" unless REPORT.match?(text) },
                           type: "erlang:halt().\r" }.freeze].freeze
          run_directory = File.join(@root, 'build/footprint/run')
          FileUtils.rm_rf(run_directory)
          run = Qemu.new(root: @root, runner: @runner, program: @qemu)
                    .run(platform: @platform, accel: 'hvf', cpus: cpus, image: built.single, memory_mib: @machine.memory_mib, machine_end: true,
                         directory: run_directory,
                         checkpoints: checkpoints)
          FileUtils.cp(run.fetch('serial_log'), serial_copy)
        end
      end

      REPORT_START = /\A(?:(?:\([a-z0-9_]+@[a-z0-9_.-]+\))?[0-9]+> )?\{fp_report,/n
      REPORT = /\A(?:(?:\([a-z0-9_]+@[a-z0-9_.-]+\))?[0-9]+> )?\{fp_report,.*\}\r*\n\z/mn
    end
  end
end
