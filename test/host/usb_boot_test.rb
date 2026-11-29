# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require 'digest'
require 'open3'
require 'tmpdir'
require_relative '../../tools/lib/erx/usb_boot'

# The usb suite's stick (tools/lib/erx/usb_boot.rb): how QEMU is told to attach it, the
# image the harness writes, and the stages the harness judges itself after the boot.
class UsbBootTest < Minitest::Test
  ROOT = File.expand_path('../..', __dir__)
  PLATFORM = Erx::Platform.development(ROOT)
  STICK = Erx::UsbBoot::Stick
  SERVED = "1.2 notice domain 7 principal 1 usb: erx_usb_bot: medium LUN 0 ready: " \
           "#{Erx::UsbBoot::Stick::SECTORS} blocks of 512 bytes\r\n"
  ENDED = "1.9 notice domain 7 principal 1 usb: erx_usb_bot: medium LUN 0 ended: device\r\n"
  UNCHECKED = { verified: false, tree: nil }.freeze
  BUS = 'pcie1.0'

  def setup
    @directory = Dir.mktmpdir('erx-usb-')
    File.chmod(0o700, @directory)
    @socket = File.join(@directory, 'q.sock')
  end

  def teardown
    FileUtils.remove_entry(@directory)
  end

  def plan(**options) = Erx::QemuPlan.argv(platform: PLATFORM, accel: 'hvf', image: 'image', serial: 'serial', **options)

  # A disk on the controller's bus is a removable usb-storage stick over its raw image, its
  # drive with no front end, named usbstick0 for device_del; the keyboard keeps its line.
  def test_a_stick_is_a_removable_usb_storage_over_its_raw_image
    stick = File.join(@directory, 'stick.img')
    pcie = Erx::QemuPlan::Pcie.new(qmp_socket: @socket, functions: { 2 => 'qemu-xhci' },
                                   usb: ['usb-kbd', Erx::QemuPlan::Disk.new(path: stick)])
    pairs = plan(pcie: pcie).each_cons(2).to_a
    assert_includes pairs, ['-device', 'usb-kbd,bus=pcie2.0']
    assert_includes pairs, ['-drive', "if=none,id=usbstick0drive,file=#{stick},format=raw"]
    assert_includes pairs, ['-device', 'usb-storage,bus=pcie2.0,drive=usbstick0drive,removable=on,id=usbstick0']
    second = Erx::QemuPlan::Pcie.new(qmp_socket: @socket, functions: { 2 => 'qemu-xhci' },
                                     usb: [Erx::QemuPlan::Disk.new(path: stick), 'usb-kbd', Erx::QemuPlan::Disk.new(path: stick)])
    assert_includes plan(pcie: second).each_cons(2).to_a,
                    ['-device', 'usb-storage,bus=pcie2.0,drive=usbstick1drive,removable=on,id=usbstick1']
    assert_raises(Erx::Error) { Erx::QemuPlan::Pcie.new(qmp_socket: @socket, functions: { 2 => 'qemu-xhci' }, usb: ['usb-storage']) }
  end

  # A volume's bytes as the image takes them: VOLUME_SECTORS sectors, each its number.
  def volume_bytes = (0...STICK::VOLUME_SECTORS).map { |number| [number].pack('N').ljust(512, "\0") }.join.b

  # The image is an MBR whose one entry places the volume, then a line a sector up to
  # READ, zeros in the gap and the volume's bytes from VOLUME_START; the MD5 the guest
  # compares against is of the first READ sectors alone, and the written sectors lie
  # in the gap. A volume of any other length is refused.
  def test_the_image_holds_the_mbr_the_lines_and_the_volume
    image = STICK.image(volume_bytes)
    assert_equal STICK::SECTORS * 512, image.bytesize
    assert_equal [0x0c, STICK::VOLUME_START, STICK::VOLUME_SECTORS], image.byteslice(446 + 4, 12).unpack('Cx3V2')
    assert_equal "\x55\xAA".b, image.byteslice(510, 2)
    assert image.byteslice(3 * 512, 512).start_with?("erxos usb-storage sector 0003\n")
    assert_equal "\0" * 512, image.byteslice(STICK::READ * 512, 512)
    assert_equal volume_bytes, image.byteslice(STICK::VOLUME_START * 512..)
    assert_equal Digest::MD5.hexdigest(image.byteslice(0, STICK::READ * 512)).upcase, STICK.read_md5
    assert_operator STICK::WRITE_SECTOR + STICK::WRITE_SECTORS, :<=, STICK::VOLUME_START
    assert_equal STICK::WRITE_SECTORS * 512, STICK.written.bytesize
    assert_raises(Erx::Error) { STICK.image(volume_bytes.byteslice(512..)) }
  end

  # Seeded: root's session's body, run on the host's emulator over a directory of its
  # own, passes listed and file_read with FILE_TEXT in FILE, and file_read alone fails
  # when the file's bytes read wrong.
  def test_root_s_body_passes_only_the_file_s_own_bytes
    volume = File.join(@directory, 's1')
    FileUtils.mkdir_p(volume)
    File.binwrite(File.join(volume, STICK::FILE), STICK::FILE_TEXT)
    assert_equal %w[listed file_read], root_stages(volume)
    File.binwrite(File.join(volume, STICK::FILE), STICK::FILE_TEXT.sub('file', 'fil3'))
    assert_equal %w[listed], root_stages(volume)
    File.delete(File.join(volume, STICK::FILE))
    assert_equal [], root_stages(volume)
  end

  # The stages root_body passes over volume, its text as the stick line's answer holds it.
  def root_stages(volume)
    program = "io:format(\"~p\", [begin #{Erx::UsbBoot.root_body(volume: volume)} end]), halt()."
    output, status = Open3.capture2e('gtimeout', '-k', '10', '60', ENV.fetch('ERX_ERL'), '-noshell', '-eval', program,
                                     stdin_data: '')
    assert status.success?, output
    Erx::UsbBoot.passed("{usb_stick,#{output}}", tag: 'usb_stick')
  end

  # Seeded: eject_body, run on the host's emulator over a stand-in drive directory whose
  # status shows the medium ejected, passes all three stages; a status still ready fails
  # status_ejected, and a volume left in the directory fails mounts_ended.
  def test_eject_body_passes_only_an_ejected_drive
    drive = File.join(@directory, 'disk0')
    FileUtils.mkdir_p(drive)
    File.binwrite(File.join(drive, 'status'), "medium\tidle ejected\nsectors\t#{STICK::SECTORS}\n")
    assert_equal %w[ejected status_ejected mounts_ended], eject_stages(drive)
    assert_equal "eject\n", File.binread(File.join(drive, 'ctl'))
    File.binwrite(File.join(drive, 'status'), "medium\tready\n")
    assert_equal %w[ejected mounts_ended], eject_stages(drive)
    FileUtils.mkdir_p(File.join(drive, 's1'))
    assert_equal %w[ejected], eject_stages(drive)
  end

  def eject_stages(drive)
    program = "io:format(\"~p\", [begin #{Erx::UsbBoot.eject_body(drive: drive)} end]), halt()."
    output, status = Open3.capture2e('gtimeout', '-k', '10', '60', ENV.fetch('ERX_ERL'), '-noshell', '-eval', program,
                                     stdin_data: '')
    assert status.success?, output
    Erx::UsbBoot.passed("{usb_stick,#{output}}", tag: 'usb_stick')
  end

  # Seeded: the image after the boot passes persisted only with the written pattern in
  # place, and a console passes each logged stage only with its own line, the served
  # one at the image's capacity.
  def test_host_stages_need_the_pattern_on_the_image_and_each_line_on_the_console
    written = STICK.image(volume_bytes)
    written[STICK::WRITE_SECTOR * 512, STICK.written.bytesize] = STICK.written
    assert_equal %w[persisted logged_served logged_ended],
                 Erx::UsbBoot.host_passed(image: written, console: SERVED + ENDED, checked: UNCHECKED)
    off_by_one = written.dup
    off_by_one[(STICK::WRITE_SECTOR * 512) + 7] = 'X'
    assert_equal [], Erx::UsbBoot.host_passed(image: off_by_one, console: '', checked: UNCHECKED)
    assert_equal [], Erx::UsbBoot.host_passed(image: STICK.image(volume_bytes), console: ENDED, checked: UNCHECKED)
    short = SERVED.sub("#{STICK::SECTORS} blocks", "#{STICK::SECTORS - 1} blocks")
    assert_equal [], Erx::UsbBoot.host_passed(image: STICK.image(volume_bytes), console: short, checked: UNCHECKED)
    assert_equal ['logged_served'], Erx::UsbBoot.host_passed(image: STICK.image(volume_bytes), console: SERVED, checked: UNCHECKED)
    assert_equal ['logged_served'], Erx::UsbBoot.host_passed(image: STICK.image(volume_bytes), console: ENDED + SERVED, checked: UNCHECKED)
  end

  # A volume as Stick.write makes it, holding files, each path with its bytes.
  def fat_volume(files)
    tree = File.join(@directory, 'tree')
    files.each do |name, bytes|
      FileUtils.mkdir_p(File.dirname(File.join(tree, name)))
      File.binwrite(File.join(tree, name), bytes)
    end
    volume = File.join(@directory, 'volume.img')
    runner = Erx::Runner.new(owner_root: @directory, log_dir: File.join(@directory, 'logs'))
    runner.run([Erx::Fsimg.checked(root: ROOT, runner: runner), *STICK.format_arguments(volume), '-C', tree, '.'],
               name: 'usb-test-volume', deadline: 60)
    File.binread(volume)
  end

  # image with the clean bit of the volume's FAT copy cleared: the bit is in the last byte
  # of FAT entry 1, whose FAT's size is the FAT32 BPB's 32-bit count.
  def dirtied(image, copy:)
    start = STICK::VOLUME_START * 512
    reserved, fat_sectors = image.unpack("@#{start + 14}v @#{start + 36}V")
    entry = start + ((reserved + (copy * fat_sectors)) * 512) + 7
    image.dup.tap { |bytes| bytes.setbyte(entry, bytes.getbyte(entry) & ~(STICK::CLEAN_BIT >> 24)) }
  end

  # Seeded: the off boot's host stages over the stick holding OFF_TREE: each passes only
  # with its own evidence, the end logged as root's power-off with no crash frame, the
  # durability facet's freeze logged, the clean bit, bit 27, in every FAT copy, fsimg's
  # word and OFF_TREE exactly.
  def test_the_off_stages_need_the_end_the_freeze_and_a_clean_fat32_volume
    image = STICK.image(fat_volume(Erx::UsbBoot::OFF_TREE))
    console = "1.0 notice domain 4 principal 1 system: durability froze\r\n2.0 critical powered off by root\r\nerx: end off\r\n"
    after = { verified: true, tree: Erx::UsbBoot::OFF_TREE }
    passed = ->(bytes, text, checked) { Erx::UsbBoot.off_host_passed(image: bytes, console: text, checked: checked) }
    assert_equal %w[off_ended off_froze off_clean off_verified off_extracted], passed.call(image, console, after)
    assert_equal %w[off_froze off_clean off_verified off_extracted],
                 passed.call(image, console.sub('powered off', 'rebooted'), after)
    assert_equal %w[off_ended off_clean off_verified off_extracted],
                 passed.call(image, console.sub('durability froze', 'durability did not freeze: eio'), after)
    assert_equal %w[off_ended off_froze off_verified off_extracted], passed.call(dirtied(image, copy: 1), console, after)
    assert_equal %w[off_ended off_froze off_clean off_verified],
                 passed.call(image, console, after.merge(tree: { STICK::FILE => STICK::FILE_TEXT.b }))
    assert_equal %w[off_ended off_froze off_clean], passed.call(image, console, UNCHECKED)
  end

  # The volume fsimg makes from Stick's arguments is FAT32 as a real stick's is: the clusters
  # the boot sector's sizes leave are at least FAT32's minimum and the FAT16 size field
  # is zero.
  def test_the_stick_volume_is_fat32
    volume = fat_volume({ 'hello.txt' => "hello\n" })
    reserved, copies, fat16, fat32 = volume.unpack('@14v C @22v @36V')
    clusters = (STICK::VOLUME_SECTORS - reserved - (copies * fat32)) / volume.unpack1('@13C')
    assert_equal 0, fat16
    assert_operator clusters, :>=, Erx::FatVolume::FAT32_MIN
  end

  # save_sparse writes the bytes the string holds and leaves holes for its empty runs, so
  # the 40 MiB image costs the disk its data alone.
  def test_save_sparse_keeps_the_bytes_and_leaves_holes
    bytes = ('a' * 100).b + ("\0" * (40 << 20)).b + 'end'.b
    path = File.join(@directory, 'sparse.img')
    STICK.save_sparse(path, bytes)
    assert_equal bytes, File.binread(path)
    assert_operator File.stat(path).blocks * 512, :<, bytes.bytesize / 2
  end

  # Seeded: clean passes only when every FAT copy holds the clean bit, verified only on
  # fsimg's word, and extracted only for TREE_AFTER exactly.
  def test_the_finish_stages_need_every_clean_bit_fsimg_s_word_and_the_tree_after
    image = STICK.image(fat_volume({ 'hello.txt' => "hello\n" }))
    after = { verified: true, tree: Erx::UsbBoot::TREE_AFTER }
    assert_equal %w[clean verified extracted], Erx::UsbBoot.host_passed(image: image, console: '', checked: after)
    second_copy = dirtied(image, copy: 1)
    assert_equal %w[verified extracted], Erx::UsbBoot.host_passed(image: second_copy, console: '', checked: after)
    moved_back = after.merge(tree: Erx::UsbBoot::TREE_AFTER.merge('hello.txt' => "hello\nagain\n"))
    assert_equal %w[clean verified], Erx::UsbBoot.host_passed(image: image, console: '', checked: moved_back)
    assert_equal %w[clean], Erx::UsbBoot.host_passed(image: image, console: '', checked: UNCHECKED)
  end

  # The stick's FAT32 boot record as FreeBSD's fsck_msdosfs reads it, on any host: FSInfo
  # at sector 1 carries the lead and structure signatures, and is read as two sectors,
  # so sectors 1 and 2 each end 00 00 55 AA (sbin/fsck_msdosfs/boot.c:206-215 at FreeBSD
  # release/15.1.0); the backup boot record at 6 copies sectors 0 to 2, so 7 and 8 do too.
  # The free count is the volume's free clusters: the clusters after the FATs less the
  # root's and the file's.
  def test_the_stick_volume_s_fsinfo_reads_as_freebsd_s_checker_wants_it
    volume = fat_volume({ 'hello.txt' => "hello\n" })
    sector = ->(number) { volume.byteslice(number * STICK::SECTOR, STICK::SECTOR) }
    reserved, copies, fat_sectors, info, backup = volume.unpack('@14v C @36V @48v v')
    assert_equal [1, 6], [info, backup]
    clusters = STICK::VOLUME_SECTORS - reserved - (copies * fat_sectors)
    [info, info + 1, backup + info, backup + info + 1].each do |number|
      assert_equal "\0\0\x55\xAA".b, sector.call(number).byteslice(508, 4), "sector #{number}'s last four bytes"
    end
    [info, backup + info].each do |number|
      lead, struct, free = sector.call(number).unpack('a4 @484a4 V')
      assert_equal %w[RRaA rrAa], [lead, struct], "sector #{number}'s signatures"
      assert_equal clusters - 2, free, "sector #{number}'s free count"
    end
  end

  # Stick.check runs fsimg over the volume inside the image: a volume holding TREE_AFTER
  # verifies and extracts as it; one whose FAT copies disagree does not verify. The host's
  # BSD checker, where it has one, finds nothing in the first and fault with the second.
  def test_check_verifies_and_extracts_the_volume_inside_the_image
    runner = Erx::Runner.new(owner_root: @directory, log_dir: File.join(@directory, 'logs'))
    stick = File.join(@directory, 'stick.img')
    File.binwrite(stick, STICK.image(fat_volume({ 'docs/hello.txt' => "hello\nagain\n" })))
    checked = STICK.check(stick, root: ROOT, runner: runner)
    assert_equal({ verified: true, tree: Erx::UsbBoot::TREE_AFTER }, checked.slice(:verified, :tree))
    assert checked.fetch(:second).clean?, checked.fetch(:second).summary if Erx::FatSecondOpinion.checker
    File.binwrite(stick, dirtied(File.binread(stick), copy: 0))
    damaged = STICK.check(stick, root: ROOT, runner: runner)
    refute damaged.fetch(:verified)
    refute damaged.fetch(:second).clean? if Erx::FatSecondOpinion.checker
  end

  # The fourth line's rc steps write each line as its bytes, so the shell's line needs no
  # quoting, and the line stays inside the terminal's input bound.
  def test_the_rc_steps_are_written_as_bytes_inside_the_input_bound
    body = Erx::UsbBoot.rc_body(volume: 'a"b')
    refute_includes body, 'a"b'
    assert_includes body, "<<#{'echo hello > a"b/hello.txt && cat a"b/hello.txt'.bytes.join(',')}>>"
    assert_operator Erx::UsbBoot.written_line.bytesize, :<, Erx::ABI::Generated.constant('tty_max_input')
    assert_operator Erx::UsbBoot.stick_line.bytesize, :<, Erx::ABI::Generated.constant('tty_max_input')
    assert_operator Erx::UsbBoot.off_line.bytesize, :<, Erx::ABI::Generated.constant('tty_max_input')
  end

  # The stick's answer, the USB domain's text and then the media domain's, names its stages
  # as the keyboard's do; only those true pass, from either text.
  def test_only_the_true_stages_of_a_stick_answer_pass
    line = '(system@erxos)5> {usb_stick,<<"{[{reported,true},{sized,true}],{#{units => #{0 => serving}},2048}}">>,' \
           '<<"{[{read,false},{written,true},{read_back,true},{flushed,true}],{ok,ok,ok,ok}}">>}'
    assert_equal %w[reported sized written read_back flushed], Erx::UsbBoot.passed(line, tag: 'usb_stick')
    assert_equal ['unplugged'], Erx::UsbBoot.passed('{usb_gone,<<"{[{unplugged,true}],[]}">>}', tag: 'usb_gone')
  end

  # Only the restart cell's boot allows the USB domain a restart; the stick's and the off
  # boot's and the devices boot's keep none and are one manifest, so one image serves them.
  def test_only_the_restart_boot_allows_the_usb_domain_a_restart
    source = Erx::UsbBoot.manifest_source(ROOT, platform: PLATFORM)
    stick, restart, off, devices = Erx::UsbBoot::BOOTS.map { |boot| boot.manifest.call(source) }
    assert_equal %w[-restart -off -devices], Erx::UsbBoot::BOOTS.drop(1).map(&:suffix)
    assert_equal ["  restarts 0\n"], stick.lines - restart.lines
    assert_equal ["  restarts 1\n"], restart.lines - stick.lines
    assert_equal stick, off
    assert_equal stick, devices
  end

  # Every boot keeps the development manifest's session template and the media facet it
  # is granted, so the console's login starts root's session with /media mounted, and the
  # media service's durability facet, granted the system domain, which the off boot's end
  # freezes.
  def test_every_boot_keeps_root_s_session_its_media_facet_and_the_durability_facet
    source = Erx::UsbBoot.manifest_source(ROOT, platform: PLATFORM)
    Erx::UsbBoot::BOOTS.map { |boot| boot.manifest.call(source) }.each do |manifest|
      assert_includes manifest, "facet durability\n  grantee system\n  service @service.durability\n"
      assert_equal 1, manifest.scan(/^session system$/).size
      assert_includes manifest, "facet media\n  grantee @session.system\n  service @service.media\n"
    end
  end

  # Each boot starts at root's session's command shell, which the console's login gives
  # the line, and goes through the Ctrl-G menu to the system's shell, where erl starts
  # the Erlang shell the lines are typed at.
  def test_each_boot_goes_from_root_s_session_to_the_system_s_erlang_shell
    shell = { name: 'release-shell', pattern: /y/n, seconds: 30 }.freeze
    Erx::UsbBoot::BOOTS.each do |boot|
      checkpoints = boot.checkpoints
      first = boot.suffix == '-devices' ? Erx::UsbBoot.line(devices: Erx::UsbBoot::DEVICE_COUNT) : Erx::UsbBoot.line
      points = checkpoints.call([shell], socket: @socket, bus: BUS, side: ->(_) {}, note: ->(_) {})
      assert_equal %w[release-shell root_1-shell menu system-shell erlang-shell usb-enum],
                   points.first(6).map { |point| point.fetch(:name) }
      assert_equal [nil, "\a", 's', "erl\r", first], points.first(5).map { |point| point[:type] }
      assert_raises(Erx::Error) { checkpoints.call([shell.merge(type: "x\r")], socket: @socket, bus: BUS, side: ->(_) {}, note: ->(_) {}) }
    end
  end

  # root_body writes the volume's path as its characters, so a quote or backslash in it
  # cannot end the string the shell's line holds.
  def test_root_s_body_writes_the_path_as_its_characters
    body = Erx::UsbBoot.root_body(volume: 'a"b\\c')
    assert_includes body, 'file:list_dir([97,34,98,92,99])'
    refute_includes body, 'a"b'
  end

  # The restart line's answer holds three texts, each starting with its stages, and each
  # true stage the restart boot names passes its cell; a stage inside a text's data, its
  # quotes escaped, is not read, nor one the boot does not name.
  def test_the_restart_answer_reports_the_stages_of_each_text
    line = '(system@erxos)6> {usb_restart,<<"{[{restarted,true}],#{name => <<\"usb\">>}}">>,' \
           '<<"{[{followed,false}],#{phase => ended}}">>,' \
           '<<"{[{started,true},{described,true}],{running,#{},[<<\"{[{typed,true}]\">>]}}">>}'
    assert_equal %w[restarted started described], Erx::UsbBoot.passed(line, tag: 'usb_restart')
    assert_equal [], Erx::UsbBoot.passed(line, tag: 'usb_retyped')
    cells = []
    notes = []
    Erx::UsbBoot.answer('usb_restart', sides: Erx::UsbBoot::RESTART_SIDES.fetch(:restart), side: ->(cell) { cells << cell },
                                       note: ->(text) { notes << text }).call(line)
    assert_equal %w[-restart-domain -restart-described], cells
    assert_equal 1, notes.length
  end

  # The off boot types the off line after the key's answer, the system shell's halt after
  # the off line's, whose stages are its cells, and ends at the machine's power-off line.
  def test_the_off_boot_ends_at_the_machine_s_power_off
    cells = []
    points = Erx::UsbBoot.off_checkpoints([{ name: 'release-shell' }], socket: @socket, side: ->(cell) { cells << cell },
                                                                       note: ->(_) {})
    assert_equal %w[usb-typed usb-off end-halt], points.map { |point| point[:name] }.last(3)
    assert_equal [Erx::UsbBoot.off_line, Erx::UsbBoot::OFF_HALT], points.last(3).first(2).map { |point| point.fetch(:type) }
    assert_match points.last.fetch(:pattern), "erx: end off\r\n"
    points[-2].fetch(:verify).call('{usb_off,<<"{[{off_mounted,true}],[]}">>,<<"{[{off_written,false}],[]}">>}')
    assert_equal ['-off_mounted'], cells
  end

  # The restart boot ends at the second key's answer, whose typed stage is the second key's
  # cell, not the first's.
  def test_the_restart_boot_ends_at_the_second_key
    points = Erx::UsbBoot.restart_checkpoints([{ name: 'release-shell' }], socket: @socket, side: ->(_) {}, note: ->(_) {})
    assert_equal %w[usb-enum usb-typed usb-restart usb-retyped], points.filter_map { |point| point[:name] }.last(4)
    assert_equal Erx::UsbBoot.retyped_line, points[-2].fetch(:type)
    cells = []
    Erx::UsbBoot.restart_checkpoints([{ name: 'release-shell' }], socket: @socket, side: ->(cell) { cells << cell },
                                                                  note: ->(_) {})
                .last.fetch(:verify).call('{usb_retyped,<<"{[{typed,true}],[]}">>}')
    assert_equal ['-restart-second-key'], cells
  end

  # The devices boot's plan puts each device at its port, the second keyboard behind the
  # hub's port 1, and a USB device of another model or at a port QEMU's addressing does not
  # name is refused.
  def test_the_devices_plan_puts_the_second_keyboard_behind_the_hub
    plan = Erx::QemuPlan::Pcie.new(qmp_socket: @socket, functions: { 1 => 'qemu-xhci' }, usb: Erx::UsbBoot::DEVICE_PLUGS)
    devices = plan.arguments.each_slice(2).filter_map { |flag, value| value if flag == '-device' }
    assert_equal ['qemu-xhci,addr=1,id=pcie1', 'usb-kbd,bus=pcie1.0,port=1,id=usbkbd0', 'usb-tablet,bus=pcie1.0,port=2,id=usbtablet0',
                  'usb-hub,bus=pcie1.0,port=3,id=usbhub0', 'usb-kbd,bus=pcie1.0,port=3.1,id=usbkbd1'], devices
    assert_equal({ 'driver' => 'usb-kbd', 'bus' => BUS, 'port' => '3.1', 'id' => 'usbkbd2' }, Erx::UsbBoot::DEVICE_REPLUGGED.properties(BUS))
    assert_raises(Erx::Error) { Erx::QemuPlan::UsbDevice.new(model: 'usb-mouse', id: 'm', port: '1') }
    assert_raises(Erx::Error) { Erx::QemuPlan::UsbDevice.new(model: 'usb-kbd', id: 'k', port: '5') }
    assert_raises(Erx::Error) { Erx::QemuPlan::UsbDevice.new(model: 'usb-kbd', id: 'k,x', port: '1') }
  end

  # Every line the devices boot types is an Erlang expression sequence the shell parses,
  # inside the terminal's input bound.
  def test_the_devices_lines_parse_inside_the_input_bound
    lines = [Erx::UsbBoot.line(devices: Erx::UsbBoot::DEVICE_COUNT), Erx::UsbBoot.typed_line(body: Erx::UsbBoot.typed_body(pointed: true)),
             Erx::UsbBoot.hub_line, Erx::UsbBoot.detached_line, Erx::UsbBoot.pressed_line, Erx::UsbBoot.held_line, Erx::UsbBoot.up_line,
             Erx::UsbBoot.back_line, Erx::UsbBoot.reattached_line]
    lines.each_with_index do |line, index|
      assert_operator line.bytesize, :<, Erx::ABI::Generated.constant('tty_max_input')
      File.binwrite(File.join(@directory, "line#{index}"), line.chomp("\r"))
    end
    program = "[begin {ok,B}=file:read_file(F),{ok,T,_}=erl_scan:string(binary_to_list(B)),{ok,_}=erl_parse:parse_exprs(T) end " \
              "|| F<-filelib:wildcard(\"#{@directory}/line*\")],io:format(\"parsed\"),halt()."
    output, status = Open3.capture2e('gtimeout', '-k', '10', '60', ENV.fetch('ERX_ERL'), '-noshell', '-eval', program, stdin_data: '')
    assert status.success?, output
    assert_equal 'parsed', output
  end

  # Seeded: a held key passes held_released only when the record release, its function's
  # end, follows its press in the records the display's tracer hands out; a keyboard
  # unplugged with no release, or a release before the press, fails it.
  def test_a_held_key_passes_only_once_its_release_follows_its_press
    assert_equal ['held_released'], released_stages(['{key,down,46}', '{pointer,abs,1,2}', 'release'])
    assert_equal [], released_stages(['{key,down,46}'])
    assert_equal [], released_stages(['release', '{key,down,46}'])
  end

  def released_stages(records)
    tracer = "register(ub_tracer,spawn(fun F()->receive {dv_get,P}->P!{dv_records,[#{records.join(',')}]},F() end end))"
    body = Erx::UsbBoot.display_body('held_released', Erx::UsbBoot.released('c')).last.sub(',100),', ',2),')
    program = "#{tracer},io:format(\"~p\", [begin #{body} end]), halt()."
    output, status = Open3.capture2e('gtimeout', '-k', '10', '60', ENV.fetch('ERX_ERL'), '-noshell', '-eval', program,
                                     stdin_data: '')
    assert status.success?, output
    Erx::UsbBoot.passed("{dv_back,#{output}}", tag: 'dv_back')
  end

  # Each boot's lines are methods of one module, so a line of one boot named as another's
  # replaces it and the other boot types the wrong line: Ruby's warnings name none
  # defined twice.
  def test_no_line_of_one_boot_replaces_another_boots
    output, status = Open3.capture2e(RbConfig.ruby, '-w', '-e', "require #{File.expand_path('../../tools/lib/erx/usb_boot', __dir__).dump}",
                                     stdin_data: '')
    assert status.success?, output
    refute_match(/usb_boot\.rb:\d+: warning: method redefined/, output)
    assert_includes Erx::UsbBoot.gone_line, '{usb_gone,'
  end

  # The devices boot types the hub line after the first key's answer and each devices line
  # after the one before, and ends at the retyped answer, whose stage is its cell.
  def test_the_devices_boot_ends_at_the_retyped_answer
    cells = []
    points = Erx::UsbBoot.device_checkpoints([{ name: 'release-shell' }], socket: @socket, bus: BUS,
                                                                          side: ->(cell) { cells << cell }, note: ->(_) {})
    assert_equal %w[usb-typed dv-hub dv-gone dv-pressed dv-held dv-up dv-back dv-retyped], points.map { |point| point[:name] }.last(8)
    assert_equal [Erx::UsbBoot.hub_line, Erx::UsbBoot.detached_line, Erx::UsbBoot.pressed_line, Erx::UsbBoot.held_line, Erx::UsbBoot.up_line,
                  Erx::UsbBoot.back_line, Erx::UsbBoot.reattached_line], points.last(8).first(7).map { |point| point.fetch(:type) }
    refute points.last.key?(:type)
    points.last.fetch(:verify).call('{dv_retyped,<<"{[{reattached_typed,true}],[]}">>}')
    assert_equal ['-devices-reattached_typed'], cells
  end
end
