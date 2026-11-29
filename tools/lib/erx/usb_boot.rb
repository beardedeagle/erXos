# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'digest'
require 'fileutils'
require_relative 'bounded_file'
require_relative 'fat_second_opinion'
require_relative 'fat_volume'
require_relative 'fsimg'
require_relative 'pcie_domain'
require_relative 'qemu'
require_relative 'session_domain'

module Erx
  # The first cases of the `usb` QEMU suite (docs/design-usb.md, "QEMU suites"): qemu-xhci
  # with a usb-kbd and a usb-storage stick behind the PCIe domain, held by the USB domain of QEMU virt's
  # development manifest, usb, whose application, erx_usb, starts the places at the
  # domain's start and the controller's bus group once the domain holds its facets
  # (docs/design-usb.md, "Who holds a controller"). The suite boots that manifest without
  # its web domain, which it tests nothing of, and, but for the restart cell's boot, with
  # the USB domain's restarts 0, so a failure is seen, not restarted away. It keeps the
  # session template, so the console's login at boot starts root's session, root_1, with
  # the media tree mounted at /media, and root_1's command shell takes the line; Ctrl-G
  # opens the console's menu, whose s gives it to the system's shell, where erl starts
  # the Erlang shell (first_key).
  #
  # From the system's Erlang shell the keyboard's two lines run. The first (line) waits for
  # the domain and polls, at the USB domain's node, the controller's and the bus's states
  # until both devices' descriptors are read or the wait runs out. Its answer names four
  # stages: the controller running, a root port seeing a device, both devices addressed,
  # and both device descriptors read. The same line then, at the display domain's
  # node, arms a tracer of the records the display's readers route (erx_winfs:input/2,
  # each from a source named after its facet, usb_input/hidN) and waits until the
  # display's follower reads the USB domain's input tree (erx_input_follower), so the key
  # is typed only once a reader waits for it. Then the harness types the key a, down and
  # up, through QMP's input-send-event (Qmp#input_events), and the second line
  # (typed_line) asks the tracer for the records it saw: a fifth stage, typed, passes when
  # KEY_A's down and then its up reached the display from the input tree. Each stage is a
  # cell of its own (STAGES); the answers' text reaches the notes through the line escape.
  #
  # Beside the keyboard sits a removable usb-storage stick over a raw image the harness
  # writes into the boot's directory (Stick), served by the mass-storage function,
  # erx_usb_bot (docs/design-usb.md, "Mass storage"). Once the key's records are read, a
  # third line (stick_line) waits at the USB domain for the stick's medium transport,
  # erx_blk_usb, and reads the first stages of STICK_STAGES there: the function's reported
  # status (its format_status) showing unit 0 served, and the transport's capacity the
  # image's. No USB device has an inspection path (abi/inspection.txt), so the reported
  # status stands in for the design's case of the unit's path. The same line then waits at
  # the media domain, the holder of the manifest's drive disk0, until its drive process
  # holds the medium, a window proxy its facet {drive, 0} answers, and through the proxy
  # reads the harness's sectors equal, writes a pattern, reads it back equal and flushes,
  # all in the gap before the medium's one volume, a FAT32 volume: the medium's path from
  # the stick to the media domain (docs/design-drives.md, "How the grant reaches the media
  # domain"). Last, at root's session's node, it lists the volume at /media/disk0/s1 and
  # reads its one file (root_body), through the session's own namespace. A fourth line
  # (written_line) then changes the volume there with a user's rc lines (rc_body,
  # RC_STEPS) and writes `eject` to the drive's ctl (eject_body), which runs the volume's
  # finish, its last batch and the clean bit: the write answers ok, status shows the
  # medium `idle ejected`, and the drive's directory lists status and ctl alone, its
  # mounts ended (docs/design-drives.md, "Finishing a volume").
  # Then the harness ejects the stick's medium through QMP, and a fifth line (ended_line)
  # waits for its transport to end while the function runs on; then it unplugs the stick
  # through device_del, and a sixth (gone_line) waits for the function to end. After QEMU
  # stops, the harness checks HOST_STAGES itself: the image holds the written pattern, the
  # console shows the medium's served line and then its ended one, the volume's every FAT
  # copy holds the clean bit, and fsimg verifies the volume and extracts the tree the rc
  # lines left (Stick.check, the one effect step; host_passed decides).
  #
  # The restart cell is a second boot at each CPU count (BOOTS), whose manifest alone allows the
  # USB domain one restart (docs/design-system.md, "Waiting for a grant", "Verification").
  # It runs the first two lines, typing the key between them, then the restart line
  # (restart_line) kills the domain's first incarnation, waits for another to be ready and
  # its keyboard described, and waits at the display until the follower reads the
  # usb_input tree on a grant other than the one it read before the kill. Then the harness
  # types the key again, and the last line (retyped_line) asks the new tracer for the
  # records it saw. RESTART_SIDES names its cells. The off boot's cells are OFF_SIDES's, and the
  # devices boot's, of a tablet and a hub with a second keyboard behind it, DEVICE_SIDES's
  # (device_checkpoints).
  module UsbBoot
    DOMAIN = 'usb'
    NODE = "#{DOMAIN}@erxos".freeze
    DISPLAY_NODE = 'display@erxos'
    MEDIA_NODE = 'media@erxos'
    LEFT_OUT = 'web'

    # The development manifest's text for platform, a Platform of QEMU virt, from root's
    # sources, without the web domain.
    def self.manifest_source(root, platform:) =
      Manifest::Edit.without_domain(platform.manifest_source(root), LEFT_OUT, units: platform.record.fetch('units'))

    # The suite's manifest, from manifest_source's text: that text with the USB domain's
    # restarts, none but in the restart cell's boot. It keeps the session template and the
    # facets granted to it, the media facet among them, so the console's login at boot
    # starts root's session with the media tree at /media, as the production image does.
    def self.manifest(source, restarts: 0) = Manifest::Edit.set(source, { ["domain #{DOMAIN}", 'restarts'] => restarts })

    # The keyboard's five stages, in order; the stick's, read at the USB domain; and those
    # the harness reads after the boot. Each is a side cell.
    STAGES = %w[started connected addressed described typed].freeze
    STICK_STAGES = %w[reported sized read written read_back flushed listed file_read raw_read raw_written raw_remounted status_read created appended
                      made_dir moved removed removed_dir ejected status_ejected mounts_ended ended unplugged].freeze
    HOST_STAGES = %w[persisted logged_served logged_ended clean verified extracted].freeze
    # The restart boot's cells, by the stage of its answers each is: the first key typed;
    # after the kill, another incarnation ready, its keyboard described and the follower on
    # its tree; and the second key typed.
    RESTART_SIDES = { first: { 'typed' => '-restart-first-key' },
                      restart: { 'restarted' => '-restart-domain', 'described' => '-restart-described',
                                 'followed' => '-restart-followed' },
                      second: { 'typed' => '-restart-second-key' } }.freeze
    # The off boot's cells: the off line's stages, then those the harness reads after the
    # machine has powered off.
    OFF_STAGES = %w[off_mounted off_written].freeze
    OFF_HOST_STAGES = %w[off_ended off_froze off_clean off_verified off_extracted].freeze
    OFF_SIDES = OFF_STAGES.to_h { |stage| [stage, "-#{stage}"] }.freeze
    # The devices boot's cells (DEVICE_PLUGS): the keyboard's stages over a bus of
    # DEVICE_COUNT devices, and the tablet's position; then the devices' stages, from the
    # keyboard behind the hub to the one plugged in after it on its port (device_checkpoints).
    DEVICE_STAGES = %w[started connected addressed described typed pointed behind_hub root_detached pressed hub_typed
                       added_held held_through_add held held_released new_reference reattached_typed].freeze
    DEVICE_SIDES = DEVICE_STAGES.to_h { |stage| [stage, "-devices-#{stage}"] }.freeze
    SIDE_CELLS = [*[*STAGES, *STICK_STAGES, *HOST_STAGES, *OFF_STAGES, *OFF_HOST_STAGES].map { |stage| "-#{stage}" },
                  *RESTART_SIDES.values.flat_map(&:values), *DEVICE_SIDES.values].freeze
    # The stick boot's cells, by the stage of its answers each is.
    STAGE_SIDES = [*STAGES, *STICK_STAGES].to_h { |stage| [stage, "-#{stage}"] }.freeze

    # The stick's raw image and what the cases do with it. It holds SECTORS sectors of
    # SECTOR bytes: sector 0 an MBR whose one entry is a FAT32 volume of VOLUME_SECTORS
    # sectors at VOLUME_START, which fsimg writes (write/3) holding FILE with FILE_TEXT;
    # each of the next READ - 1 sectors its own line, repeated; and zeros up to the
    # volume. The third line reads the first READ sectors and compares their MD5 with
    # read_md5, then writes WRITTEN, WRITE_SECTORS sectors of WRITE_TEXT, at WRITE_SECTOR,
    # inside the gap before the volume, reads it back and flushes; and root's session
    # lists the volume, s1, and reads FILE.
    module Stick
      SECTOR = 512
      READ = 8
      WRITE_SECTOR = 16
      WRITE_SECTORS = 4
      WRITE_TEXT = 'erxos usb write!'
      VOLUME_START = 2048
      # 40 MiB, which FAT32 of 512-byte clusters fills with at least FAT32's minimum of
      # 65,525 clusters (FatVolume::FAT32_MIN), a little over 32 MiB with the FATs.
      VOLUME_SECTORS = 81_920
      SECTORS = VOLUME_START + VOLUME_SECTORS
      FILE = 'hello.txt'
      FILE_TEXT = "erxos usb stick file\n"
      # The MBR type of a FAT32 volume addressed by LBA.
      FAT32_LBA = 0x0c
      # The unit save_sparse skips: a run of this many zero bytes is left a hole.
      ZERO_RUN = 65_536
      # The clean bit of FAT32's entry 1, which fsimg's volumes and the FAT server's share.
      CLEAN_BIT = 0x0800_0000

      module_function

      # Sector n's line, repeated to fill the sector. Pure.
      def sector(number)
        line = format("erxos usb-storage sector %04d\n", number)
        (line * ((SECTOR / line.bytesize) + 1)).byteslice(0, SECTOR)
      end

      # Sector 0: the MBR, its one entry the volume's, with no CHS address. Pure.
      def mbr
        entry = [0, 0, 0, 0, FAT32_LBA, 0, 0, 0, VOLUME_START, VOLUME_SECTORS].pack('C8V2')
        ("\0" * 446) + entry + ("\0" * 48) + "\x55\xAA".b
      end

      # The first READ sectors: the MBR, then a line a sector. Pure.
      def head = [mbr, *(1...READ).map { |number| sector(number) }].join.b

      # The whole image around the volume's bytes, as the harness writes it. Pure.
      def image(volume)
        raise Error, "the stick's volume is #{volume.bytesize} bytes, not #{VOLUME_SECTORS * SECTOR}" unless
          volume.bytesize == VOLUME_SECTORS * SECTOR

        head.ljust(VOLUME_START * SECTOR, "\0") + volume.b
      end

      # What fsimg is given to create the volume file: a FAT32 volume of VOLUME_SECTORS
      # sectors in 512-byte clusters, labelled ERXOS. Pure.
      def format_arguments(volume)
        ['cW', '-f', volume, '-F', 'fat32', '-s', (VOLUME_SECTORS * SECTOR).to_s, '-L', 'ERXOS',
         '-o', 'cluster=512', *FatVolume::FSIMG_EPOCH]
      end

      # Writes the image at path; the volume's tree and its image lie beside it.
      def write(path, root:, runner:)
        tree = File.join(File.dirname(path), 'stick-tree')
        volume = File.join(File.dirname(path), 'stick-volume.img')
        FileUtils.mkdir_p(tree)
        File.binwrite(File.join(tree, FILE), FILE_TEXT)
        runner.run([Fsimg.checked(root: root, runner: runner), *format_arguments(volume), '-C', tree, '.'],
                   name: 'usb-stick-volume', deadline: 60)
        save_sparse(path, image(BoundedFile.read(volume, maximum: VOLUME_SECTORS * SECTOR)))
      end

      # Writes bytes at path, seeking over each ZERO_RUN-byte run of zeros so the file
      # keeps holes where the image is empty, as fsimg's own volume does. Effect.
      def save_sparse(path, bytes)
        zeros = "\0".b * ZERO_RUN
        File.open(path, 'wb') do |file|
          (0...bytes.bytesize).step(ZERO_RUN) do |at|
            run = bytes.byteslice(at, ZERO_RUN)
            if run == zeros
              file.seek(ZERO_RUN, :CUR)
            else
              file.write(run)
            end
          end
          file.truncate(bytes.bytesize)
        end
      end

      # The bytes the third line writes. Pure.
      def written = (WRITE_TEXT * (WRITE_SECTORS * SECTOR / WRITE_TEXT.bytesize)).b

      # The MD5 of the first READ sectors, in upper-case hex as binary:encode_hex/1 gives it.
      def read_md5 = Digest::MD5.hexdigest(head).upcase

      # Whether the image bytes, read back after the boot, hold the written pattern where
      # the third line wrote it. Pure.
      def persisted?(bytes) = bytes.b.byteslice(WRITE_SECTOR * SECTOR, WRITE_SECTORS * SECTOR) == written

      # Whether every FAT copy of the image's FAT32 volume holds the clean bit, bit 27 of
      # FAT entry 1, which the volume clears at its first change and sets again only at its
      # finish (erx_media_volume). Pure.
      def clean?(bytes)
        volume = bytes.b.byteslice(VOLUME_START * SECTOR, VOLUME_SECTORS * SECTOR)
        return false unless volume&.bytesize == VOLUME_SECTORS * SECTOR

        reserved, copies, fat16_sectors, fat_sectors = volume.unpack('@14v C @22v @36V')
        entries = (0...copies).map { |copy| ((reserved + (copy * fat_sectors)) * SECTOR) + 4 }
        reserved.positive? && copies.positive? && fat16_sectors.zero? && fat_sectors.positive? && entries.all? do |at|
          at + 4 <= volume.bytesize && (volume.byteslice(at, 4).unpack1('V') & CLEAN_BIT) != 0
        end
      end

      # The effect step after a boot: fsimg verifies the volume inside the image at path,
      # sliced at VOLUME_START, and extracts it into stick-extracted beside it; the host's
      # BSD checker gives its opinion of the volume, cut out as stick-after.img beside it.
      # Returns whether it verified, the tree it extracted (tree_of), or nil when the
      # extraction failed, and the checker's verdict (FatSecondOpinion.check), which the
      # harness notes and which passes or fails nothing.
      def check(path, root:, runner:)
        fsimg = Fsimg.checked(root: root, runner: runner)
        slice = ['-f', path, "--offset=#{VOLUME_START * SECTOR}", "--length=#{VOLUME_SECTORS * SECTOR}"]
        verified = succeeded { runner.run([fsimg, 'W', '-d', *slice], name: 'usb-stick-verify', deadline: 60) }
        into = File.join(File.dirname(path), 'stick-extracted')
        FileUtils.rm_rf(into)
        FileUtils.mkdir_p(into, mode: 0o700)
        extracted = succeeded do
          runner.run([fsimg, 'x', '-E', *slice, '-C', into], name: 'usb-stick-extract', deadline: 60)
        end
        after = File.join(File.dirname(path), 'stick-after.img')
        save_sparse(after, BoundedFile.read(path, maximum: SECTORS * SECTOR).byteslice(VOLUME_START * SECTOR, VOLUME_SECTORS * SECTOR) || '')
        { verified: verified, tree: extracted ? tree_of(into) : nil, second: FatSecondOpinion.check(after) }
      end

      # The tree under directory: each entry's path, relative, with :directory or its
      # file's bytes.
      def tree_of(directory)
        Dir.glob('**/*', File::FNM_DOTMATCH, base: directory).reject { |name| File.basename(name) == '.' }.sort
           .to_h { |name| [name, File.directory?(File.join(directory, name)) ? :directory : File.binread(File.join(directory, name))] }
      end

      # Whether the command block runs succeeds; a command that fails is false.
      def succeeded
        yield
        true
      rescue CommandError
        false
      end
      private_class_method :succeeded
    end

    # The console's lines of the stick's medium: served with the image's capacity, then
    # ended (erx_usb_bot's log lines).
    SERVED_LINE = /erx_usb_bot: medium LUN 0 ready: #{Stick::SECTORS} blocks of #{Stick::SECTOR} bytes/n
    ENDED_LINE = /erx_usb_bot: medium LUN 0 ended: /n

    # The host stages the image's bytes, the console's text and Stick.check's answer,
    # checked, show passed: the ended line counts only after the served one, and the
    # extracted tree must be TREE_AFTER exactly. Pure.
    def self.host_passed(image:, console:, checked:)
      served = console.b =~ SERVED_LINE
      { 'persisted' => Stick.persisted?(image), 'logged_served' => !served.nil?,
        'logged_ended' => !served.nil? && console.b.index(ENDED_LINE, served).is_a?(Integer),
        'clean' => Stick.clean?(image), 'verified' => checked.fetch(:verified), 'extracted' => checked.fetch(:tree) == TREE_AFTER }
        .filter_map { |stage, passed| stage if passed }
    end

    # The longest image and console log the harness reads back after a boot.
    MAX_CONSOLE_BYTES = 64 * 1024 * 1024

    # The devices on the controller's bus: the keyboard and the stick. The enumeration
    # stages addressed and described wait for each.
    DEVICES = 2

    # How long the first line may take to print its answer: the domain's wait (the hold at
    # boot, which PcieDomain::HOLD_SECONDS covers), the enumeration poll's 150 rounds of
    # 200 ms and the follower poll's 100. The second waits at most 15 s for the tracer.
    ANSWER_SECONDS = PcieDomain::HOLD_SECONDS + 90
    TYPED_SECONDS = 30
    # How long UbAt (AT) lets a call run; the third line's wait follows from it
    # (STICK_SECONDS).
    AT_SECONDS = 60
    # The fifth's and sixth's polls take 20 s each, and the fifth's another second.
    GONE_SECONDS = 30
    # The restart line's wait for another incarnation, 1200 rounds of 100 ms, then the
    # enumeration's and the follower's polls as in the first line.
    RESTART_SECONDS = 120 + 90

    # The key the harness types, a, as the display's records name it: evdev's KEY_A.
    KEY_A = ABI::Generated::CODEC.member('evdev', 'key_a')

    # The body of the fun the first line runs at the USB domain, one expression per element,
    # for a bus of devices devices, the count it waits for: it returns the stages, the function's peripheral words and what the stages were read
    # from, as text.
    def self.enum_body(devices: DEVICES) = [
      'UbPe=[list_to_atom(UbP)||["function","usb",UbP|_]<-erx_device_record:records()]',
      # UbChild(Sup, Id): the child Id of Sup.
      'UbChild=fun(UbSu,UbId)->hd([UbP||{UbI,UbP,_,_}<-supervisor:which_children(UbSu),UbI=:=UbId]) end',
      # UbCore(Pid, Key): the map holding Key among Pid's state's elements, a core's state.
      'UbCore=fun(UbPid,UbK)->hd([UbM||UbM<-tuple_to_list(sys:get_state(UbPid)),is_map(UbM),is_map_key(UbK,UbM)]) end',
      # UbLook(): the stages, read from the bus group of controller 0 below the application's
      # supervisor, and the controller's phase, the root ports and the devices they
      # were read from, or the failure of the reading.
      'UbLook=fun()->try UbB=UbChild(erx_usb,{controller,0}),' \
      'UbPh=maps:get(phase,UbCore(UbChild(UbB,controller),phase)),UbBc=UbCore(UbChild(UbB,bus),devices),' \
      'UbPs=maps:get(ports,maps:get(root,maps:get(hubs,UbBc),#{}),#{}),UbDs=maps:values(maps:get(devices,UbBc)),' \
      '{[{started,is_tuple(UbPh) andalso element(1,UbPh)=:=running},' \
      '{connected,UbDs=/=[] orelse [UbX||UbX:=UbV<-UbPs,UbV=/=off,UbV=/=empty]=/=[]},' \
      "{addressed,length([UbD||\#{slot:=UbSl}=UbD<-UbDs,is_integer(UbSl)])>=#{devices}}," \
      "{described,length([UbD||\#{descriptor:=UbDe}=UbD<-UbDs,UbDe=/=none])>=#{devices}}]," \
      '{UbPh,UbPs,[maps:with([speed,slot,descriptor],UbD)||UbD<-UbDs]}} ' \
      'catch UbC2:UbR2->{[],{UbC2,UbR2}} end end',
      # UbPoll(K): looks every 200 ms at most K times until every device's descriptor is read.
      'UbPoll=fun UbPo(0)->UbLook();UbPo(UbK)->case UbLook() of {[_,_,_,{described,true}],_}=UbL->UbL;' \
      '_->timer:sleep(200),UbPo(UbK-1) end end',
      '{UbStages,UbSeen}=UbPoll(150)',
      # The answer as text: an exit reason the system domain decodes holds no atom it lacks.
      'UbText=iolist_to_binary(io_lib:format("~0kP",[{UbStages,UbPe,UbSeen},40]))',
      'binary:part(UbText,0,min(byte_size(UbText),3000))'
    ].join(',').freeze

    # UbTree(): the display's follower's tree usb_input, or an empty map while it has none.
    FOLLOWER_TREE = 'UbTree=fun()->[UbFo]=[UbP||UbP<-processes(),' \
                    'case proc_lib:initial_call(UbP) of {erx_input_follower,_,_}->true;_->false end],' \
                    'maps:get(usb_input,maps:get(trees,sys:get_state(UbFo)),#{}) end'

    # The body of the fun a line runs at the display domain once the keyboard is described.
    # UbTr keeps the first 64 records routed from the input tree's files until asked, then
    # waits up to 5 s at a time for more until it holds KEY_A's up. UbFollow() is whether
    # the follower's readers run on the tree usb_input, and the tree, polled every 200 ms at
    # most 100 times until they do; a tree read with no reader does not count. Given past,
    # an Erlang expression of the shell's, they count only when past is a grant, a 3-tuple,
    # and theirs is another, so a failed read of past never passes. It returns whether they
    # do, and the tree, as text.
    def self.follow_body(past: nil)
      another = past ? " when tuple_size(#{past})=:=3,UbG=/=#{past}" : ''
      follow_body_with(another)
    end

    # follow_body's expressions, given the guard another of its pass.
    private_class_method def self.follow_body_with(another) = [
      'UbTr=spawn(fun()->(fun UbTl(UbA)->receive ' \
      "{trace,_,call,{_,_,[<<\"usb_input/\",_/binary>>,UbR]}} when length(UbA)<64->UbTl([UbR|UbA]);" \
      "{ub_get,UbP}->(fun UbGe(UbB)->case lists:member({key,up,#{KEY_A}},UbB) of true->UbP!{ub_records,lists:reverse(UbB)};" \
      "false->receive {trace,_,call,{_,_,[<<\"usb_input/\",_/binary>>,UbR2]}}->UbGe([UbR2|UbB]) " \
      'after 5000->UbP!{ub_records,lists:reverse(UbB)} end end end)(UbA);' \
      '_->UbTl(UbA) end end)([]) end)',
      'true=register(ub_tracer,UbTr)',
      'erlang:trace_pattern({erx_winfs,input,2},true,[global])',
      'erlang:trace(all,true,[call,{tracer,UbTr}])',
      FOLLOWER_TREE,
      "UbFollow=fun()->try UbTree() of \#{grant:=UbG,phase:={reading,[_|_]}}=UbT#{another}->{true,UbT};" \
      'UbT->{false,UbT} catch UbC3:UbR3->{false,{UbC3,UbR3}} end end',
      'UbFpoll=fun UbFp(0)->UbFollow();UbFp(UbK)->case UbFollow() of {true,_}=UbF->UbF;' \
      '_->timer:sleep(200),UbFp(UbK-1) end end',
      '{UbFok,UbFtree}=UbFpoll(100)',
      'UbFtext=iolist_to_binary(io_lib:format("~0kP",[{[{followed,UbFok}],UbFtree},40]))',
      'binary:part(UbFtext,0,min(byte_size(UbFtext),1000))'
    ].join(',').freeze

    # The body of the fun the second line runs at the display domain: the records the
    # tracer saw, as text, after which the tracing is off. Given pointed, its stages hold
    # pointed too, whether an absolute position, the tablet's, is among the records.
    def self.typed_body(pointed: false) = [
      'ub_tracer!{ub_get,self()}',
      'UbRs=receive {ub_records,UbRe}->UbRe after 15000->[] end',
      'erlang:trace(all,false,[call])', 'erlang:trace_pattern({erx_winfs,input,2},false,[global])',
      "UbTyped=lists:member({key,up,#{KEY_A}},lists:dropwhile(fun(UbRd)->UbRd=/={key,down,#{KEY_A}} end,UbRs))",
      "UbText=iolist_to_binary(io_lib:format(\"~0kP\",[{[{typed,UbTyped}#{pointed ? POINTED : ''}],UbRs},40]))",
      'binary:part(UbText,0,min(byte_size(UbText),2000))'
    ].join(',').freeze

    # typed_body's pointed stage, after its typed one: an absolute position whose axes both
    # lie in the middle quarter of a record's axis, where the tablet's position at the middle
    # of QEMU's range lands once it is spread across the axis (docs/design-usb.md, "Pointer"),
    # so a position passed through unspread, or spread from a misread logical range, fails it.
    POINTED = begin
      max = ABI::Generated.constant('input_axis_max')
      low = max * 3 / 8
      high = max * 5 / 8
      ",{pointed,lists:any(fun({pointer,abs,UbX,UbY})->lists:all(fun(UbV)->UbV>=#{low} andalso UbV=<#{high} end," \
        '[UbX,UbY]);(_)->false end,UbRs)}'
    end.freeze

    # StOf(Module): the USB domain's processes started as Module's, by their initial call.
    STICK_OF = 'StOf=fun(StMo)->[StP||StP<-processes(),' \
               'case proc_lib:initial_call(StP) of {StMo,_,_}->true;_->false end] end'

    # How long a stick line's request to the transport may wait, inside UbAt's AT_SECONDS with
    # its 20 s poll: the engine answers within 28 s (erx_blk_usb's moduledoc), so a stuck
    # request is reported as timed out, not left to the checkpoint.
    STICK_CALL_MS = 9000

# The body of the fun the third line runs at the USB domain. StPoll(K) is the one
# mass-storage function and the one transport, polled every 200 ms at most K times
# until both run. StRep is the function's reported status, its format_status; StInfo
# is the transport's info as erx_blk sends it, and StCall gives the class and reason
# of a call that fails.
STICK_BODY = [
  STICK_OF,
  'StPoll=fun StPo(0)->{StOf(erx_usb_bot),StOf(erx_blk_usb)};StPo(StK)->' \
  'case {StOf(erx_usb_bot),StOf(erx_blk_usb)} of {[_],[_]}=StL->StL;_->timer:sleep(200),StPo(StK-1) end end',
  "StCall=fun(StTp,StQ)->try gen_server:call(StTp,StQ,#{STICK_CALL_MS}) catch StC:StR->{StC,StR} end end",
  'StAnswer=case StPoll(100) of {[StB],[StTp]}->' \
  'StRep=try hd([StS||{data,[{"State",StS}]}<-lists:last(element(4,sys:get_status(StB)))]) catch _:_->none end,' \
  'StInfo=StCall(StTp,info),' \
  "{[{reported,case StRep of \#{units:=\#{0:=serving}}->true;_->false end}," \
  "{sized,case StInfo of {ok,\#{capacity:=#{Stick::SECTORS}}}->true;_->false end}],{StRep,StInfo}};" \
  'StOther->{[],StOther} end',
  'StText=iolist_to_binary(io_lib:format("~0kP",[StAnswer,40]))',
  'binary:part(StText,0,min(byte_size(StText),2000))'
].join(',').freeze

# The body of the fun the third line then runs at the media domain, the drive disk0's
# holder (docs/design-drives.md, "How the grant reaches the media domain"). MdPoll(K)
# is the drive's medium, erx_media_drive:medium(0), polled every 200 ms at most K times
# until the drive process holds a window proxy, beside the table it read: the facet {drive, 0} is installed
# once the USB domain is ready. Through the proxy it reads the harness's READ sectors
# and compares their MD5, writes WRITTEN at WRITE_SECTOR, reads it back and flushes,
# each request as a volume of the medium would send it; MdCall gives the class and
# reason of a call that fails.
MEDIA_BODY = [
  'MdPoll=fun MdPo(0)->erx_media_drive:medium(0);MdPo(MdK)->' \
  'case erx_media_drive:medium(0) of {ok,_}=MdM->MdM;_->timer:sleep(200),MdPo(MdK-1) end end',
  "MdCall=fun(MdPx,MdQ)->try gen_server:call(MdPx,MdQ,#{STICK_CALL_MS}) catch MdC:MdR->{MdC,MdR} end end",
  "MdData=binary:copy(<<\"#{Stick::WRITE_TEXT}\">>,#{Stick.written.bytesize / Stick::WRITE_TEXT.bytesize})",
  'MdAnswer=case MdPoll(100) of {ok,#{proxy:=MdPx}}->' \
  "MdRead=MdCall(MdPx,{read,0,#{Stick::READ}})," \
  "MdW=MdCall(MdPx,{write,#{Stick::WRITE_SECTOR},MdData})," \
  "MdBack=MdCall(MdPx,{read,#{Stick::WRITE_SECTOR},#{Stick::WRITE_SECTORS}})," \
  'MdFl=MdCall(MdPx,flush),' \
  "{[{read,case MdRead of {ok,MdD}->binary:encode_hex(erlang:md5(MdD))=:=<<\"#{Stick.read_md5}\">>;_->false end}," \
  '{written,MdW=:=ok},{read_back,MdBack=:={ok,MdData}},{flushed,MdFl=:=ok}],' \
  '{MdW,MdFl,case MdRead of {ok,_}->ok;_->MdRead end,case MdBack of {ok,_}->ok;_->MdBack end}};' \
  'MdOther->{[],MdOther} end',
  'MdText=iolist_to_binary(io_lib:format("~0kP",[MdAnswer,40]))',
  'binary:part(MdText,0,min(byte_size(MdText),2000))'
].join(',').freeze

    # Root's first session, whose namespace mounts the media tree at /media, and the stick's
    # volume there (docs/design-drives.md, "Paths").
    ROOT_NODE = 'root_1@erxos'
    STICK_VOLUME = '/media/disk0/s1'

    # The body of the fun the third line runs last, in root's session, once the media domain
    # holds the medium: whether volume, a directory, lists Stick::FILE and reads it as
    # Stick::FILE_TEXT, through the session's own namespace. The paths and the name are
    # written as their characters' list (chars) and the file's text as its bytes, so
    # nothing of them needs quoting in the shell's line.
    def self.root_body(volume: STICK_VOLUME) = [
      "RtList=file:list_dir(#{chars(volume)})",
      "RtRead=file:read_file(#{chars("#{volume}/#{Stick::FILE}")})",
      "RtAnswer={[{listed,case RtList of {ok,RtNames}->lists:member(#{chars(Stick::FILE)},RtNames);_->false end}," \
      "{file_read,RtRead=:={ok,<<#{Stick::FILE_TEXT.bytes.join(',')}>>}}],{RtList,RtRead}}",
      'RtText=iolist_to_binary(io_lib:format("~0kP",[RtAnswer,40]))',
      'binary:part(RtText,0,min(byte_size(RtText),1000))'
    ].join(',').freeze

    # The stick's first volume as raw sectors in root's session's namespace
    # (docs/design-drives.md, "Raw sectors").
    STICK_RAW = '/media/raw/disk0/s1.data'

    # The body of the fun the third line runs after root_body, in root's session: whether
    # a writing open of raw, the volume's raw sectors, reads the volume's boot sector
    # (raw_read, its last two bytes 0x55 0xaa), writes it back and closes (raw_written),
    # and whether the volume, taken out of service by that open, mounts again at its last
    # close and reads Stick::FILE as Stick::FILE_TEXT within ten seconds (raw_remounted).
    def self.raw_body(raw: STICK_RAW, volume: STICK_VOLUME) = [
      "RwOpen=file:open(#{chars(raw)},[read,write,binary])",
      'RwRead=case RwOpen of {ok,RwFd}->file:pread(RwFd,0,512);_->RwOpen end',
      'RwWrite=case {RwOpen,RwRead} of {{ok,RwFd2},{ok,RwB}}->file:pwrite(RwFd2,0,RwB);_->skipped end',
      'RwClose=case RwOpen of {ok,RwFd3}->file:close(RwFd3);_->skipped end',
      "RwUntil=fun RwU(0)->false;RwU(RwK)->case file:read_file(#{chars("#{volume}/#{Stick::FILE}")}) of " \
      "{ok,<<#{Stick::FILE_TEXT.bytes.join(',')}>>}->true;_->timer:sleep(200),RwU(RwK-1) end end",
      'RwBack=RwUntil(50)',
      'RwAnswer={[{raw_read,case RwRead of {ok,<<_:510/binary,85,170>>}->true;_->false end},' \
      '{raw_written,RwWrite=:=ok andalso RwClose=:=ok},{raw_remounted,RwBack}],' \
      '{RwOpen,case RwRead of {ok,RwB2}->{ok,byte_size(RwB2)};RwOther->RwOther end,RwWrite,RwClose}}',
      'RwText=iolist_to_binary(io_lib:format("~0kP",[RwAnswer,40]))',
      'binary:part(RwText,0,min(byte_size(RwText),1000))'
    ].join(',').freeze

    # The body of the fun the fourth line runs first, in root's session: RC_STEPS in
    # order, or the steps given, each line through erx_shell_script:run/2, the command
    # shell's own evaluator, with its output collected from a terminal descriptor (RtRc);
    # a step's stage passes when its output holds (RtHolds).
    def self.rc_body(volume: STICK_VOLUME, steps: RC_STEPS)
      steps = steps.each_with_index.map { |step, index| [step, "RtS#{index}"] }
      [
        # RtRc(Line): how Line ended and what it wrote to descriptors 1 and 2, a terminal
        # that holds no size, so ls writes the width FreeBSD's default gives.
        'RtRc=fun(RtLine)->RtSelf=self(),RtTty={tty,fun(RtB)->RtSelf!{rt_out,RtB},ok end},' \
        'RtEnd=try erx_shell_script:run(RtLine,#{fds=>#{0=>null,1=>RtTty,2=>RtTty}}) catch RtC:RtR->{RtC,RtR} end,' \
        'RtOut=fun RtO(RtA)->receive {rt_out,RtB2}->RtO([RtA,RtB2]) after 0->iolist_to_binary(RtA) end end,' \
        '{RtEnd,RtOut([])} end',
        # RtHolds(Out, Exact, Has, Lacks): Out is Exact, unless that is any, and holds each
        # of Has and none of Lacks.
        'RtHolds=fun(RtO2,RtE,RtH,RtL)->(RtE=:=any orelse RtO2=:=RtE) andalso ' \
        'lists:all(fun(RtX)->binary:match(RtO2,RtX)=/=nomatch end,RtH) andalso ' \
        'lists:all(fun(RtX)->binary:match(RtO2,RtX)=:=nomatch end,RtL) end',
        *steps.map { |step, var| "#{var}=RtRc(#{bytes(step.line(volume))})" },
        "RtAnswer={[#{steps.map { |step, var| "{#{step.stage},#{holds(step, var)}}" }.join(',')}]," \
        "[#{steps.map(&:last).join(',')}]}",
        'RtText=iolist_to_binary(io_lib:format("~0kP",[RtAnswer,60]))',
        'binary:part(RtText,0,min(byte_size(RtText),3000))'
      ].join(',').freeze
    end

    # A user's rc line in root's session and what its output must show for its stage to
    # pass: exactly exact, unless nil, holding each of has and none of lacks. Each line
    # chains its change with && into the command that shows it, so a change that fails
    # prints nothing the check asks for. The line names the volume as %<v>s.
    RcStep = Data.define(:stage, :template, :exact, :has, :lacks) do
      def line(volume) = format(template, v: volume)
    end
    RC_STEPS = [
      RcStep.new(stage: 'status_read', template: 'cat /media/disk0/status', exact: nil, has: ["medium\tready\n"], lacks: []),
      RcStep.new(stage: 'created', template: 'echo hello > %<v>s/hello.txt && cat %<v>s/hello.txt',
                 exact: "hello\n", has: [], lacks: []),
      RcStep.new(stage: 'appended', template: 'echo again >> %<v>s/hello.txt && cat %<v>s/hello.txt',
                 exact: "hello\nagain\n", has: [], lacks: []),
      RcStep.new(stage: 'made_dir', template: 'mkdir %<v>s/docs && ls %<v>s', exact: nil, has: ['docs'], lacks: ['mkdir']),
      RcStep.new(stage: 'moved', template: 'mv %<v>s/hello.txt %<v>s/docs/hello.txt && cat %<v>s/docs/hello.txt',
                 exact: "hello\nagain\n", has: [], lacks: []),
      RcStep.new(stage: 'removed', template: 'echo bye > %<v>s/bye.txt && rm %<v>s/bye.txt && ls %<v>s',
                 exact: nil, has: ['docs'], lacks: ['bye.txt', 'hello.txt']),
      RcStep.new(stage: 'removed_dir', template: 'mkdir %<v>s/empty && rmdir %<v>s/empty && ls %<v>s',
                 exact: nil, has: ['docs'], lacks: ['empty'])
    ].freeze
    # The volume's tree the steps leave, as fsimg extracts it (Stick.tree_of): FILE
    # rewritten, appended to and moved into docs.
    TREE_AFTER = { 'docs' => :directory, 'docs/hello.txt' => "hello\nagain\n".b }.freeze

    # The stage expression of step, whose RtRc answer var binds. Pure.
    private_class_method def self.holds(step, var) =
      "RtHolds(element(2,#{var}),#{step.exact ? bytes(step.exact) : 'any'}," \
      "[#{step.has.map { |text| bytes(text) }.join(',')}],[#{step.lacks.map { |text| bytes(text) }.join(',')}])"

    # text as an Erlang binary written as its bytes, so nothing of it needs quoting. Pure.
    private_class_method def self.bytes(text) = "<<#{text.b.bytes.join(',')}>>"

    # The stick's drive in root's session's namespace.
    STICK_DRIVE = '/media/disk0'

    # The body of the fun the fourth line runs after rc_body, in root's session: whether
    # writing `eject` to drive's ctl answers ok, drive's status then shows the medium
    # `idle ejected`, and drive's directory lists status and ctl alone. The paths and the
    # bytes are written as lists of numbers, as root_body writes its own.
    def self.eject_body(drive: STICK_DRIVE) = [
      "EjWrite=file:write_file(#{chars("#{drive}/ctl")},<<#{"eject\n".bytes.join(',')}>>)",
      "EjStatus=file:read_file(#{chars("#{drive}/status")})",
      "EjList=file:list_dir(#{chars(drive)})",
      "EjAnswer={[{ejected,EjWrite=:=ok},{status_ejected,case EjStatus of {ok,EjText}->" \
      "binary:match(EjText,<<#{"medium\tidle ejected\n".bytes.join(',')}>>)=/=nomatch;_->false end}," \
      "{mounts_ended,case EjList of {ok,EjNames}->lists:sort(EjNames)=:=[#{chars('ctl')},#{chars('status')}];" \
      "_->false end}],{EjWrite,EjStatus,EjList}}",
      'EjOut=iolist_to_binary(io_lib:format("~0kP",[EjAnswer,40]))',
      'binary:part(EjOut,0,min(byte_size(EjOut),1000))'
    ].join(',').freeze

    # The off boot's stick and what its lines leave on it. Root's session writes OFF_FILE
    # with OFF_STEPS and nothing syncs it; then the system's shell runs `halt`
    # (OFF_HALT), the machine's ordered end, whose freeze finishes every mounted volume
    # (docs/design-system.md, "Shutting down", step 2; docs/design-drives.md, "The ordered
    # end"). The host reads the volume back (off_host_passed): only that finish leaves
    # the file on it and the clean bit set.
    OFF_FILE = 'off.txt'
    OFF_TEXT = "written before the off\n"
    OFF_STEPS = [RcStep.new(stage: 'off_written', template: "echo #{OFF_TEXT.chomp} > %<v>s/#{OFF_FILE} && cat %<v>s/#{OFF_FILE}",
                            exact: OFF_TEXT, has: [], lacks: [])].freeze
    OFF_TREE = { Stick::FILE => Stick::FILE_TEXT.b, OFF_FILE => OFF_TEXT.b }.freeze

    # The body of the fun the off line runs first, in root's session: whether the stick's
    # volume serves Stick::FILE within 50 s, polled every 200 ms, as the medium's path
    # from the stick to the session takes a while after the boot.
    def self.mounted_body(volume: STICK_VOLUME) = [
      "MtUntil=fun MtU(0)->false;MtU(MtK)->case file:read_file(#{chars("#{volume}/#{Stick::FILE}")}) of " \
      "{ok,<<#{Stick::FILE_TEXT.bytes.join(',')}>>}->true;_->timer:sleep(200),MtU(MtK-1) end end",
      'MtAnswer={[{off_mounted,MtUntil(250)}],[]}',
      'MtText=iolist_to_binary(io_lib:format("~0kP",[MtAnswer,40]))',
      'binary:part(MtText,0,min(byte_size(MtText),1000))'
    ].join(',').freeze

    # The system's shell's `halt`, typed at the system domain's Erlang shell and run by the
    # command shell's own evaluator, as the system's command shell runs it: a write of
    # `off` to /svc/machine/ctl, which reaches the coordinator (erx_cmd_reboot,
    # erx_machine_fs). It never returns: the end ends the shell too.
    OFF_HALT = 'erx_shell_script:run(<<"halt">>,#{fds=>#{0=>null,1=>{tty,fun(_)->ok end},2=>{tty,fun(_)->ok end}}}).' \
               "\r"

    # The host stages of the off boot, from the image's bytes, the console's text and
    # Stick.check's answer: the end logged as root's power-off and no crash frame
    # (off_ended), the coordinator's line for the media service's durability facet that froze, erx_machine:outcome/2 (off_froze), and the volume
    # clean, verified and holding OFF_TREE exactly. Pure.
    def self.off_host_passed(image:, console:, checked:)
      { 'off_ended' => console.b.match?(SessionDomain::MACHINE_END_LOG.fetch('halt')) &&
                       CrashFrame.read(console.b).status == :absent,
        'off_froze' => console.b.match?(/ system: durability froze\r?$/n),
        'off_clean' => Stick.clean?(image), 'off_verified' => checked.fetch(:verified),
        'off_extracted' => checked.fetch(:tree) == OFF_TREE }.filter_map { |stage, passed| stage if passed }
    end
    # text, UTF-8, as an Erlang string written as the list of its characters' code
    # points, which Erlang reads as that string whatever the text holds. Pure.
    private_class_method def self.chars(text) = "[#{text.encode(Encoding::UTF_8).codepoints.join(',')}]"

    # StUntil(F, K): whether F() turns true, polled every 200 ms at most K times.
    STICK_UNTIL = 'StUntil=fun StU(_,0)->false;StU(StF,StK)->case StF() of true->true;' \
                  '_->timer:sleep(200),StU(StF,StK-1) end end'

    # The body of the fun the fifth line runs at the USB domain once the medium is
    # ejected: whether its transport ends while the function runs on, then a second for
    # the medium's ended line to reach the console.
    ENDED_BODY = [
      STICK_OF, STICK_UNTIL,
      'StEnded=StUntil(fun()->{length(StOf(erx_usb_bot)),StOf(erx_blk_usb)}=:={1,[]} end,100)', 'timer:sleep(1000)',
      'StText=iolist_to_binary(io_lib:format("~0kP",[{[{ended,StEnded}],StOf(erx_usb_bot)},40]))',
      'binary:part(StText,0,min(byte_size(StText),1000))'
    ].join(',').freeze

    # The body of the fun the sixth line runs at the USB domain once the stick is unplugged:
    # whether the functions the fifth line saw, UbBots, were some and all end.
    GONE_BODY = [
      STICK_OF, STICK_UNTIL,
      'StGone=is_list(UbBots) andalso UbBots=/=[] andalso ' \
      'StUntil(fun()->not lists:any(fun erlang:is_process_alive/1,UbBots) end,100)',
      'StText=iolist_to_binary(io_lib:format("~0kP",[{[{unplugged,StGone}],StOf(erx_usb_bot)},40]))',
      'binary:part(StText,0,min(byte_size(StText),1000))'
    ].join(',').freeze

    # UbAt(Node, Fun): Fun run at Node, or the class and reason of its failure.
    AT = "UbAt=fun(UbN,UbF)->try erpc:call(UbN,UbF,#{AT_SECONDS * 1000}) catch UbC:UbR->{UbC,UbR} end end"

    # The first line typed at the Erlang shell: the enumeration at the USB domain, and only
    # then the tracer and the follower's wait at the display domain, each bound in turn.
    # Every variable starts with Ub or Pc (PcieDomain::WAIT). devices is the bus's device
    # count, as enum_body takes it.
    def self.line(devices: DEVICES) = [
      *PcieDomain::WAIT,
      "UbDomain=PcWait(#{NODE},1200)",
      AT,
      "UbEnum=UbAt(#{NODE},fun()->#{enum_body(devices: devices)} end)",
      "UbFollowed=UbAt(#{DISPLAY_NODE},fun()->#{follow_body} end)",
      'io:format("~0kp~n",[{usb_enum,UbEnum,UbFollowed}])'
    ].join(',').concat(".\r").freeze

    # The second line, typed once the key has been sent, its answer tagged tag. The shell
    # keeps the first line's bindings, UbAt among them.
    def self.typed_line(tag: 'usb_typed', body: typed_body) =
      "io:format(\"~0kp~n\",[{#{tag},UbAt(#{DISPLAY_NODE},fun()->#{body} end)}]).\r".freeze

    # The restart boot's line once the first key's records are read, each expression bound
    # in turn: UbPast, the grant the follower reads usb_input on; the first incarnation,
    # UbDomain's pid, killed, or none when the first line found no domain; UbAgain, another
    # incarnation once one is ready; at it, the enumeration; and at the display, the tracer
    # and the wait for a grant other than UbPast. Its answer holds three texts: the
    # restarted stage's, the follower's and the enumeration's, the longest, last.
    def self.restart_line = [
      'UbFirst=case UbDomain of #{pid:=UbP0} when is_pid(UbP0)->UbP0;_->none end',
      "UbPast=UbAt(#{DISPLAY_NODE},fun()->#{FOLLOWER_TREE},maps:get(grant,UbTree(),none) end)",
      'is_pid(UbFirst) andalso exit(UbFirst,kill)',
      # UbNext(K): polls every 100 ms at most K times until the domain has one ready
      # incarnation other than the first.
      "UbNext=fun UbNx(0)->timeout;UbNx(UbK)->case [UbD||\#{pid:=UbPd}=UbD<-PcFind(#{NODE}),UbPd=/=UbFirst] of " \
      '[UbD]->UbD;_->timer:sleep(100),UbNx(UbK-1) end end',
      'UbAgain=case UbFirst of none->none;_->UbNext(1200) end',
      'UbRestartedAll=iolist_to_binary(io_lib:format("~0kP",[{[{restarted,is_map(UbAgain)}],UbAgain},40]))',
      'UbRestarted=binary:part(UbRestartedAll,0,min(byte_size(UbRestartedAll),600))',
      "UbEnumAgain=UbAt(#{NODE},fun()->#{enum_body} end)",
      "UbFollowedAgain=UbAt(#{DISPLAY_NODE},fun()->#{follow_body(past: 'UbPast')} end)",
      'io:format("~0kp~n",[{usb_restart,UbRestarted,UbFollowedAgain,UbEnumAgain}])'
    ].join(',').concat(".\r").freeze

    # The restart boot's last line, typed once the key has been sent again.
    def self.retyped_line = typed_line(tag: 'usb_retyped')

    # The third line's calls, in order: each a node and the body of the fun UbAt runs there.
    STICK_CALLS = [[NODE, STICK_BODY], [MEDIA_NODE, MEDIA_BODY], [ROOT_NODE, root_body], [ROOT_NODE, raw_body]].freeze
    # The fourth line's calls, both in root's session: the rc steps, then the drive's eject,
    # which finishes the volume. A line of its own, since the terminal holds at most
    # tty_max_input bytes of one line.
    WRITTEN_CALLS = [[ROOT_NODE, rc_body], [ROOT_NODE, eject_body]].freeze
    # How long the third line may take: each of its calls bounded by AT_SECONDS, and ten
    # seconds more for the shell to print the answer.
    STICK_SECONDS = (STICK_CALLS.size * AT_SECONDS) + 10
    WRITTEN_SECONDS = (WRITTEN_CALLS.size * AT_SECONDS) + 10

    # The third and fourth lines, typed once the key's records and the stick's answer are
    # read, and the fifth and sixth, once the volume is finished and the medium has ended.
    def self.stick_line = calls_line('usb_stick', STICK_CALLS)
    def self.written_line = calls_line('usb_written', WRITTEN_CALLS)

    # The line printing, tagged tag, each call's answer.
    private_class_method def self.calls_line(tag, calls) =
      "io:format(\"~0kp~n\",[{#{tag},#{calls.map { |node, body| "UbAt(#{node},fun()->#{body} end)" }.join(',')}}]).\r".freeze

    # The off line's calls, both in root's session: the wait for the volume, then the
    # write with no sync.
    OFF_CALLS = [[ROOT_NODE, mounted_body], [ROOT_NODE, rc_body(steps: OFF_STEPS)]].freeze
    OFF_SECONDS = (OFF_CALLS.size * AT_SECONDS) + 10
    def self.off_line = calls_line('usb_off', OFF_CALLS)

    # The fifth binds UbBots, the functions running before the stick is unplugged, which
    # the sixth waits on.
    def self.ended_line = "UbBots=UbAt(#{NODE},fun()->#{STICK_OF},StOf(erx_usb_bot) end)," \
                          "io:format(\"~0kp~n\",[{usb_ended,UbAt(#{NODE},fun()->#{ENDED_BODY} end)}]).\r".freeze
    def self.gone_line = "io:format(\"~0kp~n\",[{usb_gone,UbAt(#{NODE},fun()->#{GONE_BODY} end)}]).\r".freeze

    # A stage of an answer's line, true or false, as the domain printed it.
    STAGE = /\{([a-z_]+),(true|false)\}/n

    # The stages the answer's text of the line tagged tag shows passed: those of each text
    # the answer holds, a binary whose term starts with its list of stages. A binary
    # inside such a text is printed with its quotes escaped, so only a text starts <<".
    def self.passed(text, tag:)
      line = text.b.sub(/\A#{PcieDomain::PROMPT}/n, '')
      return [] unless line.start_with?("{#{tag},".b)

      line.scan(/<<"\{\[([^\]]*)\]/n).flatten.flat_map do |stages|
        stages.scan(STAGE).filter_map { |stage, value| stage if value == 'true' }
      end
    end

    # The key the harness types, down then up, each a batch QEMU ends with a report, which
    # QEMU's usb-kbd sends on its interrupt pipe.
    TYPED = [true, false].map do |down|
      [{ 'type' => 'key', 'data' => { 'down' => down, 'key' => { 'type' => 'qcode', 'data' => 'a' } } }]
    end.freeze

    # Types TYPED through the QMP socket at socket.
    def self.type_key(socket) = qmp(socket) { |client| TYPED.each { |events| client.input_events(events) } }

    # Runs a QMP command, given the connected client, through the QMP socket at socket.
    def self.qmp(socket)
      client = Qmp.connect(socket)
      yield client
    ensure
      client&.close
    end

    # The production checkpoints to the system's command shell; root's session's command
    # shell, which the console's login gives the line; through the Ctrl-G menu to the
    # system's shell, where erl starts the Erlang shell; then the first line, first, and
    # its answer, after which sends is called with socket, typing the key, and the second
    # line, typed, and its answer, after which next_line is typed. Each answer's text goes through note, and
    # each stage of it that sides names through side as its cell. points must end at the
    # command shell and type nothing there, since root's session takes the line next.
    def self.first_key(points, socket:, sides:, side:, note:, next_line:, first: line, typed: typed_line, sends: method(:type_key))
      raise Error, 'the production checkpoints do not end at the shell' unless points.last.fetch(:name) == 'release-shell'
      raise Error, 'the production checkpoints type at the shell' if points.last.key?(:type)

      [*points, SessionDomain.session_shell('root_1-shell', ProductionImage::Run::CTRL_G),
       { name: 'menu', pattern: ProductionImage::Run::CTRL_G_MENU, seconds: 30, type: 's' }.freeze,
       { name: 'system-shell', pattern: ProductionImage::Run::MENU_LEFT, seconds: 30,
         type: ProductionImage::Run::ERL_LINE }.freeze,
       ProductionImage::Run::ERLANG_SHELL.merge(type: first).freeze,
       { name: 'usb-enum', pattern: /\A#{PcieDomain::PROMPT}\{usb_enum,/n, seconds: ANSWER_SECONDS,
         verify: lambda do |text|
           answer('usb_enum', sides: sides, side: side, note: note).call(text)
           sends.call(socket)
         end, type: typed }.freeze,
       { name: 'usb-typed', pattern: /\A#{PcieDomain::PROMPT}\{usb_typed,/n, seconds: TYPED_SECONDS,
         verify: answer('usb_typed', sides: sides, side: side, note: note), type: next_line }.freeze]
    end

    # The verify of the answer tagged tag: its text through note, and through side the cell
    # sides names for each stage the text shows passed. A stage sides does not name is in
    # the text only.
    def self.answer(tag, sides:, side:, note:)
      lambda do |text|
        note.call(LineEscape.escape(text.b.strip[0, 3000]))
        passed(text, tag: tag).filter_map { |stage| sides[stage] }.each { |cell| side.call(cell) }
      end
    end

    # The stick boot's checkpoints: first_key's, then the third line, the fourth, after
    # whose answer the stick's medium is ejected through socket, the fifth, after whose
    # answer the stick is unplugged, and the sixth. Each answer's stages are reported through side and
    # its text through note.
    def self.checkpoints(points, socket:, side:, note:, **)
      stick_answer = ->(tag) { answer(tag, sides: STAGE_SIDES, side: side, note: note) }
      [*first_key(points, socket: socket, sides: STAGE_SIDES, side: side, note: note, next_line: stick_line),
       { name: 'usb-stick', pattern: /\A#{PcieDomain::PROMPT}\{usb_stick,/n, seconds: STICK_SECONDS,
         verify: stick_answer.call('usb_stick'), type: written_line }.freeze,
       { name: 'usb-written', pattern: /\A#{PcieDomain::PROMPT}\{usb_written,/n, seconds: WRITTEN_SECONDS,
         verify: lambda do |text|
           stick_answer.call('usb_written').call(text)
           qmp(socket) { |client| client.eject("#{QemuPlan.usb_stick_id(0)}drive") }
         end, type: ended_line }.freeze,
       { name: 'usb-ended', pattern: /\A#{PcieDomain::PROMPT}\{usb_ended,/n, seconds: GONE_SECONDS,
         verify: lambda do |text|
           stick_answer.call('usb_ended').call(text)
           qmp(socket) { |client| client.device_del(QemuPlan.usb_stick_id(0)) }
         end, type: gone_line }.freeze,
       { name: 'usb-gone', pattern: /\A#{PcieDomain::PROMPT}\{usb_gone,/n, seconds: GONE_SECONDS,
         verify: stick_answer.call('usb_gone') }.freeze].freeze
    end

    # The restart boot's checkpoints: first_key's, then the restart line, after whose
    # answer the key is typed again through socket, and the retyped line. Each answer's
    # stages are reported through side as RESTART_SIDES names them, and its text through
    # note.
    def self.restart_checkpoints(points, socket:, side:, note:, **)
      [*first_key(points, socket: socket, sides: RESTART_SIDES.fetch(:first), side: side, note: note,
                          next_line: restart_line),
       { name: 'usb-restart', pattern: /\A#{PcieDomain::PROMPT}\{usb_restart,/n, seconds: RESTART_SECONDS,
         verify: lambda do |text|
           answer('usb_restart', sides: RESTART_SIDES.fetch(:restart), side: side, note: note).call(text)
           type_key(socket)
         end, type: retyped_line }.freeze,
       { name: 'usb-retyped', pattern: /\A#{PcieDomain::PROMPT}\{usb_retyped,/n, seconds: TYPED_SECONDS,
         verify: answer('usb_retyped', sides: RESTART_SIDES.fetch(:second), side: side, note: note) }.freeze].freeze
    end

    # The off boot's checkpoints: first_key's, then the off line, after whose answer the
    # system's shell's `halt` is typed, and the machine's end: its console line, within
    # SessionDomain's deadline for it, once the guest powers off. The off line's stages are
    # reported through side as OFF_SIDES names them, and its text through note.
    def self.off_checkpoints(points, socket:, side:, note:, **)
      [*first_key(points, socket: socket, sides: {}, side: side, note: note, next_line: off_line),
       { name: 'usb-off', pattern: /\A#{PcieDomain::PROMPT}\{usb_off,/n, seconds: OFF_SECONDS,
         verify: answer('usb_off', sides: OFF_SIDES, side: side, note: note), type: OFF_HALT }.freeze,
       SessionDomain.machine_end_point('halt')].freeze
    end

    # The devices boot (docs/design-usb.md, "QEMU suites"): no stick, and on the controller's
    # bus a keyboard, a tablet and a usb-hub, a full-speed hub with a second keyboard behind
    # it. Its first two lines are first_key's over DEVICE_COUNT devices, the tablet's
    # position sent before the key, and the typed answer holding pointed. Then each of its
    # lines answers what the harness did after the line before (device_checkpoints): the
    # hub line, that the keyboard behind the hub is described, binding its reference
    # DvRef, and the bus process DvBus, which every later USB stage requires unchanged
    # (DV_SAME_BUS), and the tracer armed again at the display (DV_ARM); after the root
    # keyboard is unplugged, the detached line, that the bus holds the other three; after a key
    # is pressed on the hub's keyboard, now the only one, the pressed line, that it went
    # down; after a second tablet is plugged in with it held, the held line, that the
    # tablet is described and the key still held; after the
    # key is released and another pressed, the up line, that the release arrived though a
    # device was added under it, and the second press too; after the hub's keyboard is
    # unplugged with that key held and another keyboard plugged into its port at once,
    # the back line, that the held key was released and the port's new device has a
    # reference other than DvRef; and after a key is typed on it, the retyped line, that
    # its records reached the display. One keyboard at a time is on the bus whenever a
    # key is sent after the first, so QEMU's routing of a key, which goes to one keyboard
    # of several, never decides a stage.
    DEVICE_KEYBOARD = QemuPlan::UsbDevice.new(model: 'usb-kbd', id: 'usbkbd0', port: '1')
    DEVICE_HUB_KEYBOARD = QemuPlan::UsbDevice.new(model: 'usb-kbd', id: 'usbkbd1', port: '3.1')
    DEVICE_PLUGS = [DEVICE_KEYBOARD, QemuPlan::UsbDevice.new(model: 'usb-tablet', id: 'usbtablet0', port: '2'),
                    QemuPlan::UsbDevice.new(model: 'usb-hub', id: 'usbhub0', port: '3'), DEVICE_HUB_KEYBOARD].freeze
    # The devices the enumeration waits for: the keyboards, the tablet and the hub.
    DEVICE_COUNT = DEVICE_PLUGS.size
    # What the harness plugs in at run time: a tablet while a key is held, and a keyboard
    # into the hub keyboard's port as soon as that one is unplugged.
    DEVICE_ADDED_TABLET = QemuPlan::UsbDevice.new(model: 'usb-tablet', id: 'usbtablet1', port: '4')
    DEVICE_REPLUGGED = QemuPlan::UsbDevice.new(model: 'usb-kbd', id: 'usbkbd2', port: DEVICE_HUB_KEYBOARD.port)
    # The keys the devices lines press after the first, as evdev names them and QEMU's
    # qcodes: KEY_B, held across the tablet's plugging; KEY_C, held across the hub
    # keyboard's unplugging; KEY_D, typed on the keyboard plugged in after it.
    KEYS = %w[b c d].to_h { |qcode| [qcode, ABI::Generated::CODEC.member('evdev', "key_#{qcode}")] }.freeze
    # The tablet's position, QEMU's absolute range's middle (InputEvent `abs`).
    TABLET_AT = 0x4000

    # The key qcode down or up, as one batch.
    def self.key_event(qcode, down:) = [{ 'type' => 'key', 'data' => { 'down' => down, 'key' => { 'type' => 'qcode', 'data' => qcode } } }]

    # The devices boot's first send: the tablet's position, both axes in one batch, then
    # the key a typed.
    def self.point_and_type(socket)
      qmp(socket) do |client|
        client.input_events(%w[x y].map { |axis| { 'type' => 'abs', 'data' => { 'axis' => axis, 'value' => TABLET_AT } } })
      end
      type_key(socket)
    end

    # The bus of the USB domain's controller 0 as the devices lines read it: DvBusPid() is
    # its process, DvAll() its devices map, DvDescribed() each described device's reference
    # and route, or the failure of the reading, and DvUntil(F, K) whether F() turns
    # true, polled every 200 ms at most K times.
    DV_DEVICES = 'DvChild=fun(DvSu,DvId)->hd([DvP||{DvI,DvP,_,_}<-supervisor:which_children(DvSu),DvI=:=DvId]) end,' \
                 'DvCore=fun(DvPid,DvK)->hd([DvM||DvM<-tuple_to_list(sys:get_state(DvPid)),is_map(DvM),is_map_key(DvK,DvM)]) end,' \
                 'DvBusPid=fun()->DvChild(DvChild(erx_usb,{controller,0}),bus) end,' \
                 'DvAll=fun()->maps:get(devices,DvCore(DvBusPid(),devices)) end,' \
                 'DvDescribed=fun()->try lists:sort([{DvR,DvRo}||DvR:=#{route:=DvRo,descriptor:=DvDe}<-DvAll(),DvDe=/=none]) ' \
                 'catch DvCl:DvRe->[{DvCl,DvRe}] end end,' \
                 'DvUntil=fun DvU(_,0)->false;DvU(DvF,DvK)->case DvF() of true->true;_->timer:sleep(200),DvU(DvF,DvK-1) end end'

    # After the hub line, DV_DEVICES and DvSame(): whether the bus is still the process
    # DvBus the hub line read. A reference is never reused within one bus process's life
    # (erx_usb_bus_core), and a bus that crashed and restarted gives every device a fresh
    # one, so every USB stage after the hub line holds only on the same bus, and a step
    # that crashed it, which would then show releases, new references and typing on the
    # new bus, fails.
    DV_SAME_BUS = "#{DV_DEVICES},DvSame=fun()->try DvBusPid()=:=DvBus catch _:_->false end end".freeze

    # The tracer at the display armed again, as follow_body arms it but keeping every
    # record, at most 256, and handing them to whoever asks, as often as asked; the one
    # follow_body started is ended first.
    DV_ARM = [
      'case whereis(ub_tracer) of undefined->ok;DvO->unregister(ub_tracer),exit(DvO,kill) end',
      'DvTr=spawn(fun()->(fun DvL(DvA)->receive ' \
      '{trace,_,call,{_,_,[<<"usb_input/",_/binary>>,DvR]}} when length(DvA)<256->DvL([DvR|DvA]);' \
      '{dv_get,DvP}->DvP!{dv_records,lists:reverse(DvA)},DvL(DvA);_->DvL(DvA) end end)([]) end)',
      'true=register(ub_tracer,DvTr)', 'erlang:trace_pattern({erx_winfs,input,2},true,[global])',
      'DvN=erlang:trace(all,true,[call,{tracer,DvTr}])'
    ].join(',').freeze

    # The records the armed tracer holds at the display: DvGet() is them, DvAfter(A, B, Rs)
    # whether B follows A in Rs, and DvSeen(F, K) whether F(DvGet()) turns true, polled
    # every 200 ms at most K times.
    DV_RECORDS = 'DvGet=fun()->ub_tracer!{dv_get,self()},receive {dv_records,DvRs}->DvRs after 5000->[] end end,' \
                 'DvAfter=fun(DvA,DvB,DvRs)->lists:member(DvB,lists:dropwhile(fun(DvX)->DvX=/=DvA end,DvRs)) end,' \
                 'DvSeen=fun DvS(DvF,0)->DvF(DvGet());DvS(DvF,DvK)->case DvF(DvGet()) of true->true;' \
                 '_->timer:sleep(200),DvS(DvF,DvK-1) end end'

    # The answer of a devices body: its stages, an Erlang list's elements, and what they
    # were read from, seen, as text of at most 1000 bytes.
    def self.dv_text(stages, seen) =
      "DvTx=iolist_to_binary(io_lib:format(\"~0kP\",[{[#{stages}],#{seen}},40])),binary:part(DvTx,0,min(byte_size(DvTx),1000))"

    # Whether qcode's release follows its press in the records DvRs, as a display body's
    # condition. Pure.
    def self.after(qcode) = "DvAfter(#{key(qcode, 'down')},#{key(qcode, 'up')},DvRs)"

    # Whether the record release, a function's end releasing every key it held, follows
    # qcode's press in the records DvRs, as a display body's condition. Pure.
    def self.released(qcode) = "DvAfter(#{key(qcode, 'down')},release,DvRs)"

    # Whether qcode is pressed in the records DvRs and nothing after its press, neither its
    # own release nor the record release of an ended function, let it go, as a display
    # body's condition. Pure.
    def self.still_held(qcode) =
      "case lists:dropwhile(fun(DvX)->DvX=/=#{key(qcode, 'down')} end,DvRs) of " \
      "[_|DvHa]->not lists:member(#{key(qcode, 'up')},DvHa) andalso not lists:member(release,DvHa);[]->false end"

    # Whether qcode's release follows its press in the records DvRs with no record release
    # between them, so the function that saw the press is the one that saw the release, as
    # a display body's condition. Pure.
    def self.held_through(qcode) =
      "case lists:dropwhile(fun(DvX)->DvX=/=#{key(qcode, 'down')} end,DvRs) of " \
      "[_|DvHa]->case lists:splitwith(fun(DvX)->DvX=/=#{key(qcode, 'up')} end,DvHa) of " \
      '{DvHb,[_|_]}->not lists:member(release,DvHb);_->false end;[]->false end'

    # A key's records as the display's readers route them. Pure.
    def self.key(qcode, edge) = "{key,#{edge},#{KEYS.fetch(qcode)}}"

    # The hub line: at the USB domain whether a device behind a hub, a route of two ports,
    # is described, within 20 s, and its reference, bound as DvRef from the tagged answer
    # alone, so a failed call binds none, and the bus process, bound as DvBus the same way
    # (DV_SAME_BUS); then the tracer armed again at the display.
    def self.hub_line = [
      "DvHub=UbAt(#{NODE},fun()->#{DV_DEVICES},DvHubs=fun()->[DvR||{DvR,[_,_]}<-DvDescribed()] end," \
      'DvB=DvUntil(fun()->DvHubs()=/=[] end,100),' \
      "{dv_hub_ok,begin #{dv_text('{behind_hub,DvB}', 'DvDescribed()')} end,case DvHubs() of [DvR0]->DvR0;_->none end," \
      'DvBusPid()} end)',
      'DvRef=case DvHub of {dv_hub_ok,_,DvR1,_}->DvR1;_->none end',
      'DvBus=case DvHub of {dv_hub_ok,_,_,DvB1}->DvB1;_->none end',
      "DvArmed=UbAt(#{DISPLAY_NODE},fun()->#{DV_ARM},DvN end)",
      'io:format("~0kp~n",[{dv_hub,case DvHub of {dv_hub_ok,DvT,_,_}->DvT;_->DvHub end,DvArmed}])'
    ].join(',').concat(".\r").freeze

    # A line that prints, tagged tag, the answers of bodies, each a node and the body of the
    # fun UbAt runs there.
    private_class_method def self.dv_line(tag, bodies) =
      "io:format(\"~0kp~n\",[{#{tag},#{bodies.map { |node, body| "UbAt(#{node},fun()->#{body} end)" }.join(',')}}]).\r".freeze

    # A USB domain's body: whether the bus the hub line read holds count described devices
    # within 20 s, as stage.
    private_class_method def self.counted(stage, count) =
      [NODE, "#{DV_SAME_BUS},DvC=DvUntil(fun()->length(DvDescribed())=:=#{count} end,100) andalso DvSame()," \
             "#{dv_text("{#{stage},DvC}", 'DvDescribed()')}"]

    # A display's body: whether the records turn to hold what condition, an expression of
    # DvRs, says within 20 s, as stage.
    def self.display_body(stage, condition) =
      [DISPLAY_NODE, "#{DV_RECORDS},DvOk=DvSeen(fun(DvRs)->#{condition} end,100),#{dv_text("{#{stage},DvOk=:=true}", 'DvGet()')}"]

    # The detached line: the root keyboard's three peers left on the bus.
    def self.detached_line = dv_line('dv_gone', [counted('root_detached', DEVICE_COUNT - 1)])

    # The pressed line: KEY_B down at the display from the hub's keyboard, now the only
    # one, so the tablet the harness plugs in next arrives while the key is held.
    def self.pressed_line = dv_line('dv_pressed', [display_body('pressed', "lists:member(#{key('b', 'down')},DvRs)")])

    # The held line: the tablet plugged in with KEY_B held described beside the hub, its
    # keyboard and the first tablet, on the same bus; then, at the display, KEY_B still
    # held, neither released nor dropped by an ended function's release, so an add that
    # ends the keyboard's function or drops its key fails hub_typed.
    def self.held_line = dv_line('dv_held', [counted('added_held', DEVICE_COUNT),
                                             display_body('hub_typed', still_held('b'))])

    # The up line: KEY_B's release after its press with no function's release between
    # them, and KEY_C's press.
    def self.up_line = dv_line('dv_up', [
      [DISPLAY_NODE, "#{DV_RECORDS},DvSeen(fun(DvRs)->#{after('b')} andalso " \
                     "lists:member(#{key('c', 'down')},DvRs) end,100),DvRs=DvGet()," \
                     "#{dv_text("{held_through_add,#{held_through('b')}}," \
                                "{held,lists:member(#{key('c', 'down')},DvRs)}", 'DvRs')}"]
    ])

    # The back line: KEY_C released by its keyboard's unplugging, the record `release`
    # that the ended function's input stream appends and the display's reader routes as
    # it is (docs/design-usb.md, "HID reaches the display"; erx_usb_input_stream), after
    # KEY_C's press; and, on the same bus, DvRef gone and a device behind the hub described
    # again under another reference, with a function running, so the key the harness
    # types next has a pipe to arrive on. A reading that fails mid-poll polls again.
    def self.back_line = dv_line('dv_back', [
      display_body('held_released', released('c')),
      [NODE, "#{DV_SAME_BUS},DvNew=fun()->[DvR||{DvR,[_,_]}<-DvDescribed(),DvR=/=DvRef] end," \
             'DvRun=fun()->try not is_map_key(DvRef,DvAll()) andalso ' \
             "[DvR||DvR<-DvNew(),_:=\#{state:=running}<-maps:get(runs,maps:get(DvR,DvAll()),\#{})]=/=[] " \
             'catch _:_->false end end,' \
             'DvNw=DvRef=/=none andalso DvUntil(DvRun,100) andalso DvSame(),' \
             "#{dv_text('{new_reference,DvNw}', '{DvRef,DvDescribed()}')}"]
    ])

    # The retyped line: KEY_D's press and release from the keyboard plugged in again.
    def self.reattached_line = dv_line('dv_retyped', [display_body('reattached_typed', after('d'))])

    # How long a devices line may take: each of its calls bounded by AT_SECONDS, and ten
    # seconds more.
    DV_SECONDS = (2 * AT_SECONDS) + 10

    # The devices boot's checkpoints: first_key's, over DEVICE_COUNT devices with the
    # tablet's position sent before the key, then each devices line, its answer's stages
    # reported through side as DEVICE_SIDES names them and its text through note, after
    # which the harness does through socket what the next line answers, plugging devices into
    # bus, the controller's as QEMU names it.
    def self.device_checkpoints(points, socket:, bus:, side:, note:)
      keys = ->(*presses) { qmp(socket) { |client| presses.each { |qcode, down| client.input_events(key_event(qcode, down: down)) } } }
      steps = [
        ['dv_hub', -> { qmp(socket) { |client| client.device_del(DEVICE_KEYBOARD.id, settled: true) } }, detached_line],
        ['dv_gone', -> { keys.call(['b', true]) }, pressed_line],
        ['dv_pressed', -> { qmp(socket) { |client| client.device_add(DEVICE_ADDED_TABLET.properties(bus)) } }, held_line],
        ['dv_held', -> { keys.call(['b', false], ['c', true]) }, up_line],
        ['dv_up', lambda do
          qmp(socket) do |client|
            client.device_del(DEVICE_HUB_KEYBOARD.id, settled: true)
            client.device_add(DEVICE_REPLUGGED.properties(bus))
          end
        end, back_line],
        ['dv_back', -> { keys.call(['d', true], ['d', false]) }, reattached_line]
      ]
      [*first_key(points, socket: socket, sides: DEVICE_SIDES, side: side, note: note, next_line: hub_line,
                          first: line(devices: DEVICE_COUNT), typed: typed_line(body: typed_body(pointed: true)),
                          sends: method(:point_and_type)),
       *steps.map do |tag, act, after|
         device_point(tag, side: side, note: note).merge(verify: lambda do |text|
           answer(tag, sides: DEVICE_SIDES, side: side, note: note).call(text)
           act.call
         end, type: after).freeze
       end,
       device_point('dv_retyped', side: side, note: note).freeze].freeze
    end

    # The checkpoint of the devices line tagged tag: its answer, its stages reported
    # through side and its text through note.
    private_class_method def self.device_point(tag, side:, note:) =
      { name: tag.tr('_', '-'), pattern: /\A#{PcieDomain::PROMPT}\{#{tag},/n, seconds: DV_SECONDS,
        verify: answer(tag, sides: DEVICE_SIDES, side: side, note: note) }

    # The four boots of each cell, the first three each on the one FAT32 stick: the stick's, whose USB
    # domain is never restarted; the restart cell's, which allows it one restart; and the
    # off boot's, the stick's manifest; and the devices boot's, the stick's manifest over
    # DEVICE_PLUGS and no stick. Each names its directories' suffix, its manifest from
    # manifest_source's text, its USB devices given the stick's image path, its checkpoints
    # and the host stages it reads back after the boot (host_passed, off_host_passed), or
    # nil for none.
    Boot = Data.define(:suffix, :manifest, :usb, :checkpoints, :host)
    STICK_PLUGS = ->(stick) { ['usb-kbd', QemuPlan::Disk.new(path: stick)] }
    BOOTS = [Boot.new(suffix: '', manifest: ->(source) { manifest(source) }, usb: STICK_PLUGS, checkpoints: method(:checkpoints),
                      host: method(:host_passed)),
             Boot.new(suffix: '-restart', manifest: ->(source) { manifest(source, restarts: 1) }, usb: STICK_PLUGS,
                      checkpoints: method(:restart_checkpoints), host: nil),
             Boot.new(suffix: '-off', manifest: ->(source) { manifest(source) }, usb: STICK_PLUGS,
                      checkpoints: method(:off_checkpoints), host: method(:off_host_passed)),
             Boot.new(suffix: '-devices', manifest: ->(source) { manifest(source) }, usb: ->(_stick) { DEVICE_PLUGS },
                      checkpoints: method(:device_checkpoints), host: nil)].freeze

    # Boots each of BOOTS under HVF at each CPU count. Returns { "<accel>-<n>cpu" =>
    # 'passed', and each side cell's "<accel>-<n>cpu-<side>" => 'passed' or 'failed' }.
    class Run
      def initialize(root:, runner: Runner.new(owner_root: root, log_dir: File.join(root, 'build/logs')),
                     compiler: ENV.fetch('ERX_CLANG', ''), linker: ENV.fetch('ERX_LLD', ''), qemu: 'qemu-system-aarch64',
                     platform: Platform.development(root), boots: BOOTS)
        @root = File.expand_path(root)
        @runner = runner
        @compiler = compiler
        @linker = linker
        @qemu = qemu
        @machine = MediumBoot.machine(platform)
        @xhci = PcieDomain.xhci(platform)
        source = UsbBoot.manifest_source(@root, platform: platform)
        @boots = boots
        @manifests = boots.to_h { |kind| [kind, kind.manifest.call(source)] }
        @notes = []
      end

      # What each boot's answers said.
      def notes = @notes.dup.freeze

      # Packs each manifest's image once, then boots each boot at each CPU count.
      def call(cpus:, jobs: 4, build: true, placement: QemuCells::HERE)
        fiasco = Fiasco.new(root: @root, runner: @runner, compiler: @compiler)
        fiasco.build(jobs: jobs) if build
        packed = {}
        images = @boots.to_h { |kind| [kind, packed[@manifests.fetch(kind)] ||= image(kind, fiasco)] }
        booted = placement.each(accels: [QemuCells::LOCAL_ACCELERATOR], cpus: cpus) do |accel, count, remote|
          passed = @boots.flat_map { |kind| boot(kind, images.fetch(kind), accel: accel, count: count, remote: remote) }
          ["#{accel}-#{count}cpu", SIDE_CELLS.to_h { |side| [side, passed.include?(side) ? 'passed' : 'failed'] }]
        end
        booted.flat_map { |cell, sides| [[cell, 'passed'], *sides.map { |side, status| ["#{cell}#{side}", status] }] }.to_h
      end

      private

      def image(kind, fiasco)
        directory = ProductionImage.clear_directory(root: @root, path: File.join(@root, "build/usb/image#{kind.suffix}"))
        built, = ProductionImage.new(root: @root, runner: @runner, compiler: @compiler, linker: @linker, machine: @machine,
                                     fiasco: fiasco)
                                .build_medium(directory: directory, machine: @machine, manifest_source: @manifests.fetch(kind))
        built
      end

      # Boots kind's image built; returns the side cells its answers, and the stick's bytes
      # and the console where kind reads them back, show passed.
      def boot(kind, built, accel:, count:, remote:)
        cell = "#{accel}-#{count}cpu#{kind.suffix}"
        path = ProductionImage.clear_directory(root: @root, path: File.join(@root, 'build/usb', cell))
        boot = OutputDirectory.prepare(root: @root, path: path, mode: 0o700)
        socket = File.join(boot, 'qmp.sock')
        stick = File.join(boot, 'stick.img')
        usb = kind.usb.call(stick)
        Stick.write(stick, root: @root, runner: @runner) if usb.any?(QemuPlan::Disk)
        pcie = QemuPlan::Pcie.new(qmp_socket: socket, functions: { @xhci.slot => 'qemu-xhci' }, usb: usb)
        passed = []
        points = ProductionImage::Run.checkpoints(built, root: @root, watchdog: MediumBoot::Run::WATCHDOG, cpus: count,
                                                         manifest_source: @manifests.fetch(kind),
                                                         memory_mib: @machine.memory_mib)
        Qemu.new(root: @root, runner: @runner, program: @qemu)
            .run(platform: @machine.platform, accel: accel, cpus: count, remote: remote, image: built.single,
                 memory_mib: @machine.memory_mib, directory: boot, pcie: pcie,
                 checkpoints: kind.checkpoints.call(points, socket: socket, bus: pcie.usb_bus, side: ->(side) { passed << side },
                                                            note: ->(text) { @notes << "#{cell}: #{text}" }))
        return passed unless kind.host

        checked = Stick.check(stick, root: @root, runner: @runner)
        @notes << "#{cell}: stick volume: #{checked.fetch(:second)&.summary || FatSecondOpinion::UNAVAILABLE}"
        passed + kind.host.call(image: BoundedFile.read(stick, maximum: Stick::SECTORS * Stick::SECTOR),
                                console: BoundedFile.read(Qemu.serial_log(boot), maximum: MAX_CONSOLE_BYTES),
                                checked: checked)
                       .map { |stage| "-#{stage}" }
      end
    end
  end
end
