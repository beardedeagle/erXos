# Build and host tooling

`tools/erx` is the host entry point. The top-level Makefile supplies short
names for its commands. Ruby implements orchestration; inherited build
systems run as subprocesses in private directories below `build/`.

The orchestration core constructs immutable plans from checked inputs:
source identities, import selections, commands, output paths and expected
evidence. Planning reads no network and executes no imported code. The
effect layer validates the complete plan, creates private work directories
and applies it through the command runner. A failed step publishes no
successful build record or partially usable output. Completed reports keep
the inputs and tool identities needed to judge and reproduce their result.

## Processes and evidence

One runner starts every external command by argument vector, with closed
standard input, a private process group, a log, and a GNU timeout deadline.
Cancellation and completion terminate the entire group, including children
that outlive their parent. This contains trusted build tools that retain
their process group; it is not a sandbox for programs that create sessions.
A failed or expired command fails its caller.
The runner reports progress after thirty seconds and records the command,
start time, elapsed time, deadline and exit status alongside its log.

Every entry point uses this runner, including fetch tools, inherited
configure and make invocations, the oracle, benchmarks, compiler probes
and TLC. Commands select explicit working directories and environment
values; arguments never pass through a shell. Diagnostics pass through the
host terminal escaper, while raw subprocess bytes remain in logs. The
status command reports every running command's age and deadline. Missing
tools, cancellation, timeouts and nonzero exits remain distinct outcomes.

### Reusing build steps

A build step whose inputs are unchanged since it last finished is not run
again: the build memo (`tools/lib/erx/build_memo.rb`, under `build/memo`)
keeps what the step made under a key, the SHA-256 of everything the step
reads, named part by part. The key alone decides reuse, so it must name
every input; an input left out reuses a stale output, which is worse than
a slow build. Each step's key therefore names sources by content, the
programs that run by real path and content, their argument vectors and
the environment they see, and its test changes each input in turn and
expects the step to run again. Where it can, the memo makes a step read
only what its key names rather than enumerating what it might read: a
step runs in an environment the memo constructs, with every other
variable unset, and finds programs only in directories whose every
program the key names.

A program is named by its real path, its content, the content of the
shared libraries in its install's `lib` directory (clang's driver is a
small program over `libclang-cpp` and `libLLVM`) and the operating
system's release, which names the system's own programs and libraries
(`/usr/bin`, `/bin`, `/usr/sbin`, `/sbin`). Homebrew installs each
version and revision of a package in a directory of its own, so the real
path also names the helpers a driver runs from its install by path
(clang's resource directory with its freestanding headers).

* **Native compiles** (`CompileMemo`, for every compile of `NativeRoot`)
  are stored: the object and dependency file are copied out of the memo
  into the directory an image build cleared, so an image rebuilt from
  unchanged sources compiles nothing and an edit compiles only the sources
  that read the edited file. The memo runs each compile with
  `--no-default-config`, so clang reads no configuration file, in a fixed
  environment. The key covers the command and directory, the compiler,
  the headers the dependency file names by content, every system header
  directory clang searches (whole, since `-MMD` leaves them out, with a
  link counted as the content it reaches), and the absence of any file
  that would shadow a header the compile found: under the name a search
  found it by, in each `-I` directory and beside each file the compile
  read. A compile that asks whether a file exists (`__has_include`,
  `#include_next`) is never stored, since no dependency list names a file
  the search did not find.
* **Fiasco build** is recorded in place: its key is the
  captured inputs' record (FiascoInputs), the build tools' own Ruby, the
  compiler and the environment the build runs in. Its `PATH` holds the
  directory each package it uses really lives in (GNU make, the host compilers for its Kconfig and L4Re host tools (`gcc` and `g++` on macOS, `cc`
  and `c++` elsewhere; passed as `HOSTCC`, `HOST_CC` and `HOST_CXX`), gawk, dtc and perl) and, after them, the operating system's directories, whose cp,
  find, ln and sed the build runs in their POSIX forms, and the key names every
  program in the former that is not a system directory. The LLVM toolchain
  is not on it: the build names clang, `ld.lld` and LLVM's binary tools by
  absolute path in its `Makeconf.local` files. A directory the caller's `PATH` also names (the
  FreeBSD `/usr/local/bin`, shared by every package) is on the build's `PATH`
  only as such a home, so every program in it is in the key. A
  hit also needs the image, the kernel, sigma0, the libraries, the user
  header trees the native compiles include and the receipt to hold the
  content the finished build left.

A record is written by rename after its step finishes, so an interrupted
step leaves no record, and a record of another shape is refused with a
diagnostic. Removing `build/memo` makes every step run again.

### Reusing passing boots

The QEMU gate (`tools/erx check-qemu`) does not boot again a guest that
already passed on the same inputs: the boot's serial log is kept in a
store and the suite judges that log instead (`tools/lib/erx/qemu_reuse.rb`).
A suite's boots that go through `Qemu#run` are keyed there, by the SHA-256
of what the guest's output depends on; a boot a suite starts some other
way, such as the conformance roster's, always runs:

* QEMU's arguments as `QemuPlan.argv` makes them, with the image, initrd
  and device tree replaced by their SHA-256 and the run's own paths by
  fixed names, so the accelerator, the CPU count, the memory and the
  kernel command line are in it and no input's path is;
* the transcript the harness watches and types from, and whether the guest
  must end the machine;
* QEMU itself, named as the build memo names a program (its real path,
  its content, its install's libraries and the operating system's release);
* the build tools' own code, tools/erx and every file below tools/lib, which
  holds the suite files and the harness.

Only a boot those inputs decide is reusable. One with a disk, a network
device, a host link socket or a host link session talks to the host or
leaves state its caller reads afterwards, and always runs. Reuse saves the
boot, not the build: a suite builds its images first, since the key needs
their content.

On a hit QEMU does not start. The stored log is copied into the run's
directory and replayed through the transcript, verifiers included; the
report carries the stored run's checkpoint times and elapsed time and
names the stored log under `reused_from`. The suite then judges the log
with the code of the tree it runs in, as it would a fresh one, so a cell
over a reused boot is passed or failed by today's judgement; reuse is not a
cell status. The table marks each suite that reused a boot with how many,
lists every reused log, and the gate's last line counts the boots reused.
A log that no longer completes the transcript is a miss with a diagnostic.

A fresh boot that completed its transcript is held, its log read at once,
until its suite's verdict, and only a suite that passed records its boots;
a suite that failed, timed out or went incomplete records nothing and
forgets the records it reused, so its next run boots them again. The
store is the directory `ERX_QEMU_RESULTS` names, by default
`build/qemu-results`; worktrees on one host may share one, since no
input's path is in the key. A store belongs to one host: the host's CPU
model, which HVF hands the guest, is not in the key. Each record,
`KEY.json` beside its log `KEY.log`, both owner-only, holds the key, the
suite, the time, the log's SHA-256, the checkpoint times and the path of
the run it came from, and is written by rename after its log. A record
that does not parse, names another key, holds an impossible time, or whose
log is missing, unreadable, over 64 MiB or changed is a miss with a
diagnostic, never a hit and never a crash. The store is local developer
state: a record lets the gate skip a boot and nothing more, and no build
reads it. Those checks guard against damage; whoever can write the store
can forge a pass, as whoever can write the tree can.

`--fresh` runs every boot, for hunting a flaky test, and still records the
passes. `make check-qemu`, the milestone gate's full QEMU suite, runs fresh;
the landing gate's `tools/erx check-qemu --suite NAME` reuses. Removing the
store makes every boot run again.

### Placing cells

A suite's cells boot where the gate places them (`tools/lib/erx/qemu_cells.rb`).
Outside the gate, and on a host with no cores to spare, every cell boots
here under HVF, one after another. Before each suite the gate reads this
host's one-minute load average and decides two things:

* **Side by side.** The suite's cells that stay here boot at once, one
  thread each, when their guest CPUs fit in the cores the load leaves
  idle (load plus guest CPUs at most the CPU count). A load the gate
  cannot read places every cell here, one after another.
* **Moved to a second host.** At the landing gate, `tools/erx check-qemu
  --remote DEST` names a second development host reached by ssh. A
  suite's cells at more than one CPU move there, under TCG, only when the
  suite declares `offload` and this host is busy: its one-minute load is at
  least `--busy-load` (by default its CPU count; `--busy-load 0` moves them
  always). A suite declares `offload` when its harness places its cells and
  its multi-CPU cells pass under TCG on the other host in a gate's time; a
  suite whose harness boots every cell here, or whose cells need what a
  remote boot does not carry (below), does not. The 1-CPU cell stays here
  under HVF, and the two hosts' boots run at once. A TCG cell on the other
  host is slower than the HVF cell it replaces; what moving buys is load
  taken off this host while its 1-CPU cells boot.

`make check-qemu`, the milestone gate, passes `--one-at-a-time`: it never
moves a cell and never boots two side by side, so every cell runs here
under HVF, one after another, and a timing-sensitive suite meets no other
boot of its own.

A moved cell is named for the accelerator it ran under (`tcg-4cpu`), so a
report never names HVF for a TCG boot; the gate holds the suite to its
declared cells as placed, so a suite that reports `hvf-4cpu` where the gate
moved the cell, or the reverse, is incomplete. A failure seen only under
TCG is a bug until it is explained, as any other.

Only QEMU runs on the other host (`tools/lib/erx/qemu_remote.rb`). The
harness here builds the image, makes an owner-only run directory with a
random name under the remote work directory, copies the image, initrd and
device tree into it over ssh, with a start script
(`tools/lib/erx/qemu_remote_start.sh`), and runs that script there under
`nohup`, detached from ssh. The script runs QEMU with its serial line in a
file of the run directory, and a sampler beside it records that file's size
once a second on the remote host's clock. Short polls copy the new bytes
here one sample at a time, and the tree's own checkpoints and verifiers
judge each byte here by the second the remote host wrote it. The
transcript types into a file of the run directory, each piece written at
its own offset, which a feeder beside QEMU passes to QEMU's serial input
through a FIFO.

The connection to the other host drops now and then, so no ssh session
outlives one short step and every step is safe to repeat. A step whose
connection is lost (ssh exits 255, or the step outlives its deadline) runs
again, up to five times with growing waits; an input file goes up in 4 MiB
pieces, each written at its offset and retried alone, and is then checked
whole by its SHA-256; the start runs QEMU only once, however often it is
repeated. A poll that loses the connection is followed by the next. Since
the transcript judges by the remote clock, a lost connection delays a
checkpoint's verdict but never changes it, and the boot's deadline, too,
is read on the remote clock. Only a boot whose
QEMU inputs alone decide its result moves, the same boots reuse keys: one
with no disk, network device or host link (`Qemu#run` refuses a remote
boot with any of them); a suite whose cells need those keeps them here. Reuse keys a
remote boot by the host, the remote QEMU's path and its SHA-256, so no
record is shared between hosts.

ssh hands its command to the remote user's shell, which must be of the
Bourne family (sh, bash, zsh) and print nothing for a command it runs.
ssh forwards nothing (no agent, X11 or ports, whatever the user's ssh
configuration says) and shares no connection. Every remote command is
built from words each quoted with `Shellwords.escape`, joined by fixed
operators, and every configured word (the destination, the work directory,
the remote QEMU and GNU timeout) must be plain characters first, with no
leading dash and no `..` component. Guest output reaches this terminal only
through the gate's escaping, as a local boot's does. The gate opens no
connection but ssh to the configured host.

Nothing of a remote boot outlives it. The remote QEMU and the keyboard
feeder run under the remote host's GNU timeout, set 30 s past the local
deadline, the sampler for a bounded count of seconds, and QEMU's exit
status lands in a file the polls read. Every lasting process of the boot
has the run directory's random name in its arguments, and no other process
does; after every boot, passed, failed, timed out or interrupted, the
harness kills each process whose arguments carry that name and removes the
run directory, retrying while QEMU could still run. The cleanup command's
own shell carries the name too and survives only because BSD `pkill` never
signals its ancestors, so the remote host is macOS or FreeBSD. Polls go on until the
remote timeout has surely ended QEMU and a minute more, so a cell that
gives up on its host never leaves a QEMU running there. A harness killed
outright leaves the remote QEMU to that timeout and its directory behind.
A host that cannot be reached, cannot set the boot up or run QEMU, or is
lost until then leaves its cell not run, with a line naming why, and the
suite incomplete; a remote boot that starts and fails fails the suite. The gate starts at most one
remote boot per suite at a time.

The remote host, the work directory (`erxos-qemu` under the remote home),
the remote QEMU (`/usr/local/bin/qemu-system-aarch64`) and its GNU timeout
(`/usr/local/bin/gtimeout`) are set by `--remote` and by
`ERX_QEMU_REMOTE_DIR`, `ERX_QEMU_REMOTE_QEMU` and `ERX_QEMU_REMOTE_TIMEOUT`.

## Sources and imports

`deps.lock` is a checked data file, with unique source identifiers, exact
source URLs, versions or full commit identities, SHA-256 digests, archive
root names, licenses and dependency status. Unknown fields and malformed
identities fail before fetching. Fetch is the only network operation. A
local archive can seed the cache only after the same hash verification as
a downloaded archive; a local path never changes the accepted identity.
Extraction uses a private archive snapshot verified against that digest.
The system `tar` runs through the deadline runner into an empty private
staging directory, with its path protections intact and `TAR_OPTIONS` and
`TAR_READER_OPTIONS` cleared. After extraction, validation checks the
expected root, filesystem types, link destinations, file count and total
file size before publishing the tree beneath `build/third_party/`.
File-count and expanded-size limits are acceptance checks on the extracted
tree; they are not a disk quota during extraction. The process deadline
bounds extraction time. An interrupted or failed extraction publishes no
source tree. Builds and checks require verified sources already present
and never fetch them implicitly.

The import plan names the pinned archive and the selected files, retaining
their relative paths and license texts. OTP enters `otp/`, musl enters
`musl/`, and the frozen Fiasco set enters `fiasco/`. Each imported part's
`ORIGIN.md` contains its repository, release or full commit, archive digest,
import selection and a machine-readable inventory of the imported payload.
Each file entry records its original hash, SPDX expression and attribution
source: its own header, its package's license declaration or an explicitly
reviewed attribution. A missing header is not evidence of a permissive
license. The origin document itself is erXos's metadata and is not included
in its own digest inventory.

The change-notice check compares the current path set and bytes with this
inventory. A modified text file carries erXos's change notice in its header;
an added file carries erXos's own notice and copyright line, mentions no
other license declaration or copyright holder, does not restore a path the
import excluded, and is attributed from that header as erXos's code rather
than the import's. A copy of an imported file is upstream text and keeps its
notices, so it is not an addition: it has its own inventory row, which repeats
the source file's row and adds `copied_from`, and the check treats it as an
imported file, so a changed copy carries the change notice. It may not sit at an
excluded path. Nothing relates a changed copy's bytes to its source, which is a
matter for code review, and a copy that erXos deletes loses its row. The check refuses a third-party file as it arrives; it
cannot detect one whose notices someone rewrote, which is a matter for code
review. A changed binary or another file that cannot hold a comment has an explicit
change entry in its origin document. Every recorded file must remain present with its recorded file
type; deleting one fails the check, unless the origin document lists it under `removed`, each
entry a path the inventory records and a one-line reason, such as a generated header that
replaces it. A listed file whose path comes back fails the check, so a removal never hides a
file, and the inventory keeps its row, so the record of what was imported stays whole.
Import selection removes excluded files
before creating the inventory.
The check discovers changed files from the comparison rather than a
separate list of expected modifications. The ASCII check covers
erXos-authored source, generated output and erXos-authored additions to
imports. Upstream copyright names, notices and comments retain their
original text. The origin inventory supplies the imported baseline;
an imported directory is not a blanket exemption for additions.

The list of inputs LLD prints under `--trace` identifies the object files
and archive members a link loads, including one whose only bytes LLD
merges into a section of its own, which a link map shows only as
`<internal>`; compiler dependency files identify their source/header
closure. Build records bind generated objects to those inputs and their
tool identities. Recording an archive's name alone cannot establish the
licenses of its selected members. Every closure member resolves to an
origin inventory, a pinned fetched artifact or an erXos source notice;
unknown provenance fails. The packer combines that closure with the files
it packs, checks the appropriate license allowlist and emits `NOTICES`.
It refuses a release image containing non-permissive code of a stopgap
or of a release component, as
[Licenses and notices](design.md#licenses-and-notices) requires.
Permissive stopgaps and release components pass the same license allowlist
as permanent dependencies.

The trusted builder supplies an immutable input catalog alongside its build
record. The catalog names the exact source files, notice documents, dependency
files, maps and outputs that the builder consumed or produced, with their
canonical paths, sizes and hashes. A record may reference those entries; it
cannot register another file or change an expected hash. Project and build
directories locate and label files, but grant no general permission to read
their contents. A record naming an unrelated project configuration file is
refused before any content read or hash calculation.

An explicitly registered import grants its validated `ORIGIN.md` and the
finite files named by that inventory and its reviewed change entries. The
existing change-notice and imported-byte checks still apply. Reviewed notice
profiles register exact, hash-bound documents, including nested packages;
license filenames carry no inferred meaning. External files and their notices
require exact registrations. These catalogs are constructed by build/import
owners, not decoded from an artifact-supplied record.

Host parser executables follow the same ownership rule. `PackTools.build`
returns an opaque helper handle containing the complete compiler-observed
project inputs, compiler metadata and executable identity. `ElfPlanner`
accepts that handle and checks its retained input hashes before execution.
The JSON build record is audit output and cannot create a helper handle or
replace its expected inputs. A bare executable path and a matching sidecar
file do not establish that the executable came from the trusted builder.

## The frozen Fiasco build

Output directories have an explicit owner root. The shared directory guard
resolves that trusted root, checks every existing child component for links
or non-directories, and only then creates missing directories. A system
alias used to spell the trusted root is accepted; a linked descendant never
grants authority. Process logs require the same explicit owner root. An
invalid output branch leaves outside directories untouched.

The imported set and exclusions are owned by
[the kernel design](design-kernel.md#the-current-implementation-the-modified-fiasco).
The build uses the inherited Fiasco and `mk` machinery behind
`tools/erx build fiasco`; no L4Re application stack is a host-facing build
interface. Imported source trees stay unchanged by builds. Kernel objects,
user objects, configuration, generated build files and final images have
separate directories below `build/fiasco/`.

One private input tree under `build/fiasco/inputs/` owns the source bytes
and platform configuration consumed by this build. Its file table and
identity are recorded before compilation. The kernel builds directly from
that tree of read-only files; the inherited user-source layout is a derived copy of
the same inputs. Source checking verifies this recorded tree, including its
path set, and uses it for generated-source ancestry and recipe execution.
Repository changes after capture invalidate the build record instead of
being attributed to existing objects. Copied code and notice documents are
read from the recorded tree when the image is packed.

The kernel configuration runs in kernel mode, with `CONFIG_CPU_VIRT`
disabled, device-tree discovery and the interrupt controllers required by
QEMU `virt` enabled. Configuration inputs are checked in; the resolved
configuration is recorded with the executable. Fiasco is built
with the same LLVM clang, `ld.lld` and binary tools as erXos's own C17
code, as subprocesses, through `Makeconf.local` files that name them
([design-fiasco.md](design-fiasco.md#the-releases-fiasco-build)). Both
record compiler identity, effective flags, each link's input list and
dependency files.

`bootstrap`'s direct library requirements are `drivers_uart`, `libfdt`,
`libc_minimal`, `cxx_base` and `cxx_io`. Only the pinned `drivers-frst`
PL011 UART and its required headers and build support enter the tree.
Its configuration disables the all-drivers selection and enables the
PL011 driver. Other drivers cannot re-enter through an inherited default.

`sigma0` requires `libc_minimal`, `cxx_util`, `cxx_io`, `cxx_base` and
`libc_minimal_l4re`. The last library collects `l4sys`, `l4util`, `l4re`,
`l4re-util`, `l4re_c`, `l4re_c-util` and `libc_be_minimal_log_io`;
the relevant headers, startup objects, linker scripts, compiler-runtime
support and minimal-libc source selection belong to the same recorded
build closure. These libraries serve the two boot executables only. They
are not a runtime or application interface above `liberx`. The imported
package selection and final linker evidence must agree, with no `moe`,
`ned`, application loader or unrelated driver in either one.

Neither boot executable links a compiler runtime library, and the build
compiles none: the compiler runtime packages of the import name no library, and
the link takes no start or end object from a compiler runtime (`sigma0` defines
its own `__dso_handle`, in `dso_handle.c`). `sigma0` and `bootstrap` take
the compiler's freestanding headers (`stdarg.h`, `stdbool.h`, `stddef.h`)
from clang's resource directory, which the build records by
release and hash. erXos's own links take LLVM compiler-rt's builtins
(`tools/lib/erx/compiler_rt.rb`). The minimal
libc uses the pinned `l4re-core` source selection and its bundled libc
inputs; erXos's `musl/` is not silently substituted into that boot build.
The import records the effective licenses of these support files along
with the two executables' linker evidence.

erXos's bootable file is `bootstrap` alone, built as a flat image, with the
archive that erXos's packer appends
([design-fiasco.md](design-fiasco.md#boot-handoff)); `bootstrap` carries no
Fiasco modules. Starting `liberx`'s root-task entry is the root startup's;
for a guest test, `tools/lib/erx/boot_image.rb` packs the kernel and
`sigma0`, and the test's root task, as files bootstrap places, over the
test fixtures' empty manifest, which passes the same manifest check. The banner image has no root to place, so
Fiasco starts `sigma0` and returns without creating a root task when its root
entry is zero, and the harness ends this guest at its named banner checkpoint.

## Generation

The ABI generator reads the complete declaration closure before emitting
anything. Names and numeric identifiers are unique in their namespaces;
layouts have explicit typed fields, sizes and alignment. References and
all bounds are validated before output construction. Generated output is
ASCII and deterministic. Parsers have production-entry fuzz targets and independent
negative fixtures.

The source inventory includes the neutral ABI root, explicit fragments,
the architecture binding, hardware register sources and escape rules.
Each generator's plan declares its output paths. Generation stages all
outputs before publication. An unknown declaration, output path collision
or unsupported layout fails before an output changes. Service schemas follow
[Generated interfaces and representations](design-generation.md).

Generated files live in the build tree, not the repository.
`Erx::Generated.ensure` (`tools/lib/erx/generated.rb`, exposed as
`tools/erx generate` and `make generate`) publishes every generator's plan
into one output root, `build/gen/`, which mirrors repository-relative
paths, so `-I build/gen -I build/gen/include` resolves the same include
lines an in-tree file would; `Erx::Generated.path` names one file in it.
Each generator returns an `Erx::GenerationPlan`: its outputs, the digest of
every input file it read and the expansion of every glob it discovered
inputs with, so a new output or input needs no change outside the
generator. The tree's stamp, `build/gen/.stamp.json`, records those reads
and globs, the digest of every Ruby file beneath the running code's
`tools/lib` with the Ruby, `json` and `rexml` versions it runs on, and the
digest of every output. The tree is fresh exactly when all of these still
hold and it holds nothing else; otherwise `ensure` regenerates all of it,
and files whose bytes are unchanged keep their modification time. An
edited or missing output fails the stamp and is regenerated. `ensure`
holds an exclusive lock on `build/gen.lock` for its check and publish,
writes a new tree into a staging directory beside `build/gen/` and moves
it into place by rename, so a caller of `ensure`, and a block it runs
while the lock is held, finds one complete tree; it replaces only a
directory that is empty or carries a stamp, and refuses an output that
contains its source root. It replaces a tree only when the stamp fails,
since no caller can ask for a fresh tree to be replaced. A reader that
does not hold the lock, such as a compiler a build starts after its
`ensure` returned, is protected only by that: when another process
regenerates the tree because an input changed meanwhile, such a reader
can find `build/gen/` missing between the two renames, or read files of
the old tree and of the new one in one pass. Every output, and the
stamp, is ASCII-only, checked by its generator and again by `ensure`. The generator
libraries load no generated file, so a tree without `build/gen/` can
always build it; `test/host/generated_test.rb` checks that, the stamp,
the lock and that two runs into different roots at different times give
byte-identical trees. The host tools' Ruby loads a generated Ruby file
(`tools/generated/*.rb` beneath `build/gen/`) only through a loader
beside `generated.rb`, such as `generated_abi.rb`: it loads what the
generated file uses, which itself loads nothing, then calls
`Erx::Generated.require_ruby`, which makes the tree fresh and requires
the file while holding the lock; a second `ensure` of the same tree
inside the first is refused, since it would wait on its own lock.
`tools/erx` loads such files as it starts, so an input a generator
refuses stops every command with that generator's diagnostic.
`test/host/generated_loading_test.rb`
checks from the sources that no generator reaches a loader or a
generated file and that nothing else loads one except through a loader.

No generated file is checked in or edited. Its properties hold as follows:

* The tree is a function of its recorded inputs.
  `test_generation_depends_only_on_its_recorded_inputs` copies the files the
  stamp records into two source roots at different paths and modification
  times, generates each from a different working directory and time zone into
  differently named output roots, and requires both trees to be
  byte-identical to each other and to the build's own. A generator that
  reads an unrecorded input fails it. `make check-reproducible` generates a
  tree of its own into its output directory and requires it byte-identical
  to `build/gen/`, read under the lock (`Erx::Generated.regeneration_differences`),
  and both its builds read `build/gen/`, which it never replaces while the
  inputs are unchanged.
* `Erx::Generated` refuses any output that is not ASCII before anything is
  written.
* `Erx::Generated.ensure` refuses the repository's own tree while any file of
  the repository sits at the path of one of its outputs, fresh or not, so no
  include path, glob or copy of any consumer can take a stale copy in the
  generated file's place. An edit to a file in `build/gen/` fails the stamp
  and is regenerated over.

`ruby tools/gen_abi.rb --output DIR [--root PATH]` (likewise
`tools/gen_hw.rb` and `tools/gen_terminal.rb`) writes that one generator's
files alone into `DIR`, which is empty or an earlier output of the script,
for reading them outside a build; it refuses the build's own `build/gen/`.

## Images and guests

The packer constructs ERXPACK from a validated whole-image plan. Paths,
release marks, executable manifests and provenance are checked before any
image is published, and every executable's load segments pass the ELF
planner, which refuses a segment whose address or file offset is not
page-aligned. Sorted paths, page padding and a content-derived build
identifier make equal inputs produce identical bytes. The packer computes
each file's BLAKE3 hash and then the index's through one host program
built from erXos's copy of BLAKE3's C implementation, with its SIMD paths,
run as a subprocess, since Ruby's standard library has no BLAKE3; the
same sources, built portable, are the kernel's. It then writes the
bootable file
([design-kernel.md](design-kernel.md#the-bootable-file)): by default the
single file, the first stage with its locator and declared size written
and the archive appended; with `--two-file`, the first stage unchanged
and the archive beside it, for the QEMU harness alone. The single file
is a pure function of the first stage's bytes and the archive's, so both
forms are as reproducible as the archive. The freestanding C17
validator checks the same format independently and runs on the host under
sanitizers and a fuzzer.

The manifest's child-feasibility check invokes the production domain
planner only for child specifications actually present. An empty
partial boot, the test fixtures', has none, but initial-root feasibility still requires its
production bootstrap plan and backend/ABI-bound charge evidence. A
source-declared baseline is not that evidence. Unavailable required
planning fails as unsupported. Test fixtures go through the same check,
and the production publisher packs only the bytes its own call of the
check returns. Until
[track K](plan.md#track-k-erxoss-kernel) brings `erx_root_plan` with its
charge evidence, the Phase 1 manifest check's root startup rule stands in
for the initial root's feasibility and charge plan; child planning is
unchanged, and neither changes the complete target manifest or its
admission rules.

`tools/erx pack` (`make pack`) is the entry point for a platform's
production image and its medium: it builds Fiasco and packs the production image of a platform's
development machine (`--platform`, QEMU virt by default) into
`build/production-image/PLATFORM/`, replaced whole each time, and with
`--medium` the medium that holds it, chosen by the platform: QEMU's
release medium (`medium.img`), or for a board the firmware boots from a
boot partition, the Raspberry Pi 4, that partition's files in `boot/`
and the SD card, `sdcard.img`, the ABI's medium whose slot A's FAT32
holds them and whose volumes fsimg writes and verifies
([design-fiasco.md](design-fiasco.md#the-raspberry-pi-4)).
The Pi's boot ROM reads only 8.3 names, so every name in the
partition's root that fits 8.3 is stored as its own short entry, with
the case flags that restore its lowercase spelling, not as a numbered
alias beside a long name; the build reads the card's root directory back
with its own reader (`tools/lib/erx/fat_short_names.rb`) and refuses a
card that breaks this.
The card's build record, `sdcard.img.receipt.json`, names the full erXos
commit the card was built from and whether the tree had changes (a
modified tracked file, or an untracked file that git does not ignore, the
same flag as `uname`'s `-dirty`), and
every input by its pin or digest: the firmware's `deps.lock` entries,
verified against their hashes before use; BL31's build record (TF-A's
pin, the recipe and its options) and its license; the board tree's
pinned Linux source, recipe and overlay sources; fsimg's version, source
and arguments; and each file's and the card's SHA-256, in the shape of
the image's own assembled receipts. The website offers the card and
publishes this record beside it ([site/README.md](../site/README.md)),
so it names each host tool (the compiler and linker of BL31, the board
tree's preprocessor and `dtc`) by the first line of its `--version`
alone, never by the path or digest of its binary, which could carry the
build host's directories and a user's name. Packing writes the record as
it is; the website's build refuses one that is not of the card's
SHA-256, names another commit than the source the page links, a tree
with changes or none (a tree that was no git checkout), or holds an
absolute path or a string that is not printable ASCII. The board's device tree carries a notice of erXos's one edit,
dated by the commit's date, which a tree that is no git checkout leaves
unrecorded. The bootable file's own record is the image's, in the same
directory.
`make check-reproducible` builds the Pi's image, BL31 and board tree
twice and compares the card's bytes, as it does QEMU's medium.

The QEMU harness uses the pinned `virt-11.1` machine, an explicit accelerator,
serial logs, `-no-reboot` and named transcript deadlines. It terminates the
guest once its expected transcript is complete. Unsupported acceleration,
timeouts and incomplete transcripts are failures with retained evidence.

The invocation fixes the machine and interrupt-controller configuration,
memory, CPU count and accelerator; the CPU model is the platform's
declared TCG model or `host` for HVF. No guest network device is present
unless the test requests one. A transcript plan gives ordered expected
lines and deadlines by checkpoint name; a checkpoint may also verify the
content of its line. The boot transcript first checks bootstrap's memory
summary against the guest's RAM: bootstrap gets neither `-mem=` nor
`-sysalloc=`, so both its total and the memory it reports available for
itself, the kernel and `sigma0` must be exactly the RAM given to QEMU. A
missing, malformed or different summary fails the boot, and the
diagnostic quotes the guest's line only escaped and truncated. The
matcher consumes complete serial lines and preserves raw bytes in the log; it does not render guest
output directly to the host terminal. A matched prefix is insufficient
when a later checkpoint is missing. Reports include the guest image hash,
QEMU identity, resolved invocation and observed checkpoints.

The conformance harness (`tools/erx conformance`,
`tools/lib/erx/conformance.rb`) runs the roster `test/conformance/roster.txt`
over a matrix of configurations, HVF with one and four CPUs, one
guest boot per configuration. A roster line declares a case the guest runs,
with its share of the guest's deadline, or a pending case whose call does
not exist yet. The guest reports each case on the serial console as
`erx-test: case NAME passed|failed|skipped`, closes its report with
`erx-test: end COUNT`, and ends the machine, so that under `-no-reboot`
QEMU exits by itself. The harness separates that natural exit from a QEMU
that exits with an error and from a guest it kills at its deadline (the
boot allowance plus every running case's share), and kills the guest's
whole process group in every case. A case's status in a configuration is
the result the guest reported; `omitted` when the guest ended its report
without it, which fails the configuration; `unknown` when the report never
ended; `pending` as the roster says; and `unsupported` when the host's QEMU
lacks the accelerator. A configuration is `passed`, `failed`, `partial` (a
natural exit without an end line, or with a skipped case, since a skip did
not run), `timed_out` or `unsupported`, and the
matrix passes only when every configuration passed. Protocol lines are
bounded, a malformed, repeated, late or miscounted line fails its
configuration, and diagnostics quote guest bytes only escaped and
truncated. Each configuration's serial log and report and the whole
matrix stay under `build/conformance/`.

## Oracle and protocol models

Stock host OTP builds are separate from the imported target source. Both
interpreter and BeamAsm builds use the pinned release; suite reports retain
case identities, failures, skips and incomplete outcomes. Benchmarks carry
their host, tool, flavour, workload and baseline conditions.

Full stock builds and suites run in the
[offline host oracle context](design-host-oracle.md): a task-owned Linux
container with no external network interface, private startup configuration
and a lifetime that contains all stock child processes. Native macOS builds
remain separate bootstrap/compiler and performance inputs. Reports identify
which environment supplied each result; offline failures and skips retain
their actual case outcomes.

`tools/erx oracle build` creates a private writable source copy from the
verified OTP archive for each flavour in an owned native Linux volume.
Host reports and bounded exported artifacts live below `build/oracle/linux/`;
the stock build and its filesystem tests never execute on a macOS share. It invokes
OTP's supplied configure script with `--disable-jit` for `emu` and
`--enable-jit` for `jit`; optional application choices and every other
configure argument are explicit and recorded. The oracle never builds
from `otp/`. A build is accepted only after the resulting `erl` reports
OTP 29.1.2 and the requested `erlang:system_info(emu_flavor)`.

`tools/erx oracle run emulator`, `kernel` or `stdlib` invokes the pinned
tree's corresponding make test target. The ERTS target accepts its build
flavour; application targets use the verified configured primary runtime,
without the launcher's executable-suffix override. An interpreter reports
`emu` even when its installed primary executable is named `beam.smp`.
Each suite starts from a fresh verified source build, because test make
targets can rebuild emulator objects and must not consume a mutated tree
behind an otherwise valid installed-runtime receipt.
These targets perform OTP's test-environment installation and native
fixture preparation. Calling Common Test directly over a directory does
not replace those steps. Runs have private test/log directories and a
hard deadline inside the container as well as on its host client; no
simultaneous run shares OTP's writable test variables. The container owns
its `epmd`, test sockets and daemonized children. The adapter force-removes
its exact owned workload container before a short-lived exporter reads the
volume through a read-only mount. The exporter copies bounded reporting
evidence into an owned host directory. Completion requires verified cleanup
of both containers and their exact owned volume. The operator's Erlang name daemon is outside that
container's process and network namespaces.

The reporting copy of Common Test observes each case in
`test_server_ctrl:run_test_case1/10`, after its logfile is allocated and
after Common Test decides its final status. `skip_case/7` observes cases
skipped before execution. A fresh local reference joins each start to its
one immutable final record; full group names and group-instance references
come from the controller's actual `Mode`, including repeated and parallel
groups. Neither testcase configuration nor a shared current-case variable
owns this identity. The existing Common Test event manager serializes these
records alongside independent run-completion events and totals. Reports distinguish
passed, failed, user-skipped, automatically skipped and incomplete cases,
and preserve setup/teardown failures. A case that started without an end
event remains incomplete. Completion requires Common Test's completed-run
event, reconciled totals and the command outcome; missing evidence never
becomes an empty successful suite. Raw Common Test logs stay beside the
structured case report. XML is optional metadata, attached only when its
case identity is unambiguous; it never creates an execution. Missing or
contradictory starts, final records, group identities or completion events
remain incomplete, including aborted runs. Configuration callbacks remain
separate records; their failures still fail the suite, while independent
totals count testcases and Common Test's synthetic whole-suite skip markers.
The controller's existing totals pass declares and seals the selected job
roster before setup or execution. Actual admission consumes those exact
requests, retaining distinct IDs for duplicates. The worker records its ID
before setup, and successful return of its testcase-list traversal is
separate from its process exit. The controller records normal or aborted
selection closure. Completeness requires every selected job to be admitted,
traversed and normally exited, with normal closure and no abort. A completed
prefix cannot certify later queued jobs, and a setup failure cannot disappear
because no testcase started. Raw controller entrypoints without a sealed
roster remain incomplete.

Only reporting code and three guards differ from the pinned oracle. On a node
without distribution, as erXos's are in Phase 1, the controller answers a
node start (`start_node`) with `{error, not_alive}` to the case that asked,
where stock's `slave:start/5` would exit inside the controller and end the
whole run; it answers `is_release_available` with `false` and `find_release`
with `not_available`, because an old release runs only as a node this one
starts, and the search for one would also fail inside the controller on a
system with no PATH. A distributed node never reaches a guard. A checked-in copy of
the controller retains its upstream license and change notice, with original
and modified hashes in its source record. The original archive remains
unchanged. The guest checks those hashes before replacing that one file;
runtime, library and testcase sources remain the archive's exact bytes.
Observer failures cannot change a testcase's return or Common Test's result;
missing observer evidence makes the report incomplete. The reporter's tests
compare outcomes with the reporter enabled and disabled.

The reporter streams each event as it is recorded, as raw bytes on standard
output, in one call that bypasses the io server so no device encoding can
refuse it. The frame is a newline, the prefix `erx-oracle-event `, the
JSON's length in bytes, its CRC-32 as eight lower-case hex digits, the
JSON, and a closing newline, with one space between the fields. The
leading newline makes the frame start a line even after a suite's own
unterminated print. The host takes the complete lines that start with the
prefix from output that may also carry a suite's prints or a console's boot
lines, and accepts a closing `\r\n`. A last line the run was cut off in is
ignored. A closed line whose length or checksum is wrong is skipped and
counted; a side with skipped lines is reported incomplete with that count,
never complete and never unreadable, and its open cases show as unknown.
A run killed at its deadline keeps every finished case with its result,
and only the cases that were open show as timed out.

`tools/erx oracle hosted` and `tools/erx oracle qemu` run OTP's
`emulator`, `kernel`, `stdlib` and `compiler` suites on erXos, as a macOS
process or in the system domain under QEMU, and on stock OTP 29.1.2 on
the development host, and compare them case by case. Each group runs on
its own, with its own compiled suites and helper modules, its two runs,
its report and its table of known differences
(`test/oracle/hosted_known_differences/<group>.txt`), because suite names
repeat across groups; both erXos sides read the same tables, so a case
that differs on one and not the other is a bug. `--suites` names groups,
`group/SUITE`s or `fast`, the subset `make check-oracle-hosted` runs on
every change; `make check-oracle` runs the four groups whole, and
fails on any difference its tables do not explain. A table row
names a suite, a group path, `-` or `*`, a case or `*`, the status erXos
shows and the reason; a row naming a case wins over one naming only its
group path. Each reason is an explained difference, a "cannot run" cause
named as the plan's M3 names them, or a bug's `TODO.md` item. A `*` row
claims only the cases that differ, so a case it covers that agrees with
stock is the same; an exact row whose case agrees, and any row that
accounts for no difference in two finished runs, is stale and fails the
comparison, as does every unlisted difference and every unresolved case.

Stock's results depend on the stock build and the suites it runs, not on
erXos's tree, so each suite's are cached between runs, and stock runs
only the suites the cache lacks. A suite's key is the SHA-256 of the
stock build's identity from its receipt (OTP version, source hash,
flavour, configure flags without the install prefix, compilers, build
flags), the host's CPU and OS, the scheduler count stock runs (the
host's CPU count where ERTS's default applies), the group and suite
names, and a digest of the group's whole test directory, the reporter's
sources and the host code that starts stock and reads its events
(`tools/lib/erx/oracle_suites.rb`, `oracle.rb`, `oracle_results.rb`,
`oracle_comparison.rb`); a change to any of them is a new key, and the
old entry is never read again. The key does not name which other suites
shared the stock node, so a cached result may come from a run beside
other suites. The cache is one JSON file per key in one directory on the
host, shared by every worktree (`ERX_ORACLE_STOCK_CACHE`, by default
`~/.cache/erxos/oracle-stock`); each file is written under a temporary
name and renamed, and only the suites of a complete stock run are
stored. The report says how many suites came from the cache and the time
of the stock run they came from, and lists their keys in
`stock-cached.txt` beside it. `ERX_ORACLE_FRESH_STOCK=1` runs every
suite on stock again and replaces its entry.

Each controller observation receives a bounded acknowledgement from the
writer before the controller announces completion, so the completed-run
event cannot overtake an accepted case record. Detailed arbitrary testcase
terms stay in raw Common Test logs; the structured report never copies or
pretty-prints an unbounded return value or skip reason.

The separate TLC gate verifies the pinned jar and checks the complete roster
before filtering. Each configuration runs in a private snapshot with a hard
deadline. Expected counterexamples require the exact named property and
exit status; parser errors and incomplete runs fail. Cached evidence binds
all model inputs, tools, options and expectations, and never caches failure.

`tools/erx check-tla` implements
[the model runner contract](design-verification.md#model-suite-and-runner).
It validates the entire roster before applying a requested filter,
including entries outside that filter. A jar-path override still requires
the pinned bytes. Private input snapshots, Java temporary directories and
TLC metadata isolate concurrent checks; the effective worker, heap and
deadline limits form part of the report and cache key. A deliberately
broken configuration succeeds only as an exact expected counterexample,
with the named property and pinned tool exit status. The runner's smoke
fixtures test this classification; they claim no protocol property of
erXos.

## Verification

Host tests cover pure plan validation separately from effects. Seeded
violations exercise duplicate and unknown lock entries, archive hash and
path failures, missing provenance, changed imported files without notices,
excluded licenses, stale/missing/orphaned generated outputs and unsupported
tools. Oracle, harness and TLC fixtures plant failures each parser and
verdict must classify, among them interrupted runs, inconsistent totals, early guest
exit, a bootstrap memory summary that disagrees with the guest's RAM, wrong
properties and incomplete searches.

Acceptance also uses the real tools: both stock OTP flavours and their
required suites, the frozen Fiasco banner under HVF, clean
rebuilds with identical bytes for the archive, the single bootable file
and the two-file form, the single file's archive equal to the two-file
archive, both forms booting under the harness, and the boot validator's configured sanitizer and fuzz budgets. `make check` is offline and runs
ordinary host checks, which include the generated-tree tests. `make check-tla` remains a
separate gate; a missing requested tool is an error rather than a skip.

### What the gates run

The gates run what the tree declares, so that adding a core, a test or a
fuzz target is adding files and parallel work never edits a shared list.
Each declaration lives with what it declares:

| Gate | Declared by | Fails when |
| --- | --- | --- |
| Chokepoint checks | `tools/lib/erx/chokepoint_rules/NAME.rb`, one group of rules; a core's group is named after its source and states its rules or why it has none | a `kernel/core` or `kernel/sched` source has no group, or a group file declares nothing, twice, or an empty group |
| `check-sanitizers` | the line `# erx-gate: sanitizers` in a test under `test/host` or `test/integration` | a comment resembles it but is not it, a test reads the sanitizer switch directly or through a helper without declaring, a core or `liberx` source is named by no declaring test, or nothing declares |
| Test pool (`check`, `check-sanitizers`) | every `*_test.rb` under `test/host` (and the declaring or non-excused integration tests); `# erx-gate: serial` on a file that cannot share the machine | a file's log has no Minitest summary or zero runs, a file fails or times out, a file is listed twice, or the verdicts differ from the file list |
| `check-qemu` | `tools/lib/erx/qemu_suites/NAME.rb`, one suite that boots the kernel under QEMU; a suite declares the cells it expects and a callable returning each cell (a configuration or a declared case) as `passed`, `failed`, `timed_out`, `partial`, `not_run` or `pending` | a suite is failed when a cell failed or timed out, or its file raised; it is incomplete when a cell was not run (an expected cell the suite did not report, which the gate marks `not_run`, or a configuration its harness could not run) or partial; a suite with no cell fails; only a pending suite, whose cases await their calls, does not fail the gate. Every suite runs under HVF here; at the landing gate, `--remote DEST` may move an offload suite's multi-CPU cells to a second host under TCG while this host is busy ("Placing cells"), and `make check-qemu` never does. TCG also runs the production image's deterministic-mode transcript (`erx.det=1`, which needs TCG with instruction counting) and one boot of it to the shell at one CPU, and the `raspi4b` suite, whose board model HVF cannot run ([design-platforms.md](design-platforms.md#bring-up-under-qemu)). A host whose QEMU lacks HVF or TCG fails the gate before anything is built, and the gate never falls back from one to the other. Linux hosts are not tested |
| `check-fuzz`, native targets | `tools/fuzz/KIND_target.rb` beside `tools/fuzz/KIND_fuzz.c`, naming sources, include paths and seeds | either file lacks the other, a declaration is empty or malformed, or a target does not compile, which `make check` also checks with the gate's own compile command (`test/host/fuzz_targets_compile_test.rb`) |
| `check-fuzz`, Ruby drivers | the line `# erx-gate: fuzz KIND` in every other `*.rb` under `tools/fuzz` and `test/fuzz`: `seeded deadline=SECONDS`, run with the gate's seed under its own deadline; `timed`, run with the gate's budget and seed; or `fixed`, run with its own; a seeded or timed driver may add `targets=CONSTANT`, its own table of targets, and is run once per target; or `helper`, a file the drivers or `tools/erx` load (`tools/lib/erx/fuzz_drivers.rb`) | a file has no such line or two, an unknown kind or key, a key twice, a malformed value, a `targets` constant it does not define or that is not a list of plain names, a file name outside lower case, digits and underscores, or two runs with one name |

Discovery could otherwise make a security gate quietly run less, so
`test/host/gate_baseline_test.rb` holds a floor: a table of what must stay
in each gate, with each rule's and target's least seed count. Adding to a
gate does not touch that file; taking something away does, which makes the
removal a visible edit. `tools/erx gates` lists what each gate runs, one
line each, for a reader or a diff. An integration test runs in `make check`
unless `tools/erx` excuses it by name.

The test pool runs each test file as its own process, with its own log and
deadline, about half the CPUs at a time (`ERX_TEST_JOBS=N` overrides). A
file keeps its temporary directories and global state to itself, so a
failure names the file and its log, and a hang costs one file's deadline.
The pool refuses to pass a file that printed no Minitest summary, so a test
that forgets `require 'minitest/autorun'` cannot silently run nothing.

`TODO.md` and the `docs/todo-*.md` files merge normally; a conflict is
resolved by hunk, keeping what each side changed. No list merges by line
union: a union merge silently brings back an entry one side closed.
