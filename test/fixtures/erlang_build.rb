# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'fileutils'
require 'open3'
require 'tmpdir'
require_relative '../../tools/lib/erx/erlang_apps'
require_relative '../../tools/lib/erx/oracle'
require_relative '../../tools/lib/erx/process_group'
# build/gen brought up to date at process entry (Erx::Generated, "Who calls ensure").
require_relative 'generated_tree'

# How a host test compiles erXos's Erlang for EUnit on stock's compiler (ERX_ERLC, which
# make check supplies): every module of each application it names, read as the build
# reads them (Erx::ErlangApps.read_sources: src/ and erxos/, in the tree and in
# build/gen, refused unless the .app.src lists them), with the build's flags and include
# directories, then its own test modules. A test names applications, not modules, so a
# module an application gains is compiled without the test changing, and one it loses
# fails the compile with the application's diagnostic instead of an `undef` at run time.
# erXos's preloaded modules, which no application holds and stock's emulator lacks, are
# compiled with every set of applications (PRELOADED), so no test lists one.
#
# The applications are compiled once per test process and set of applications, into a
# directory removed at exit; each compile copies their beams into the test's directory
# and compiles any application module given replacement text over them, then copies in
# the test modules, compiled once per process for each set of what their beams depend on
# (tests_beams), so a seeded fault recompiles one module, not the applications or the
# tests.
module ErlangBuild
  ROOT = File.expand_path('../..', __dir__)
  # Every application ErlangApps knows, in its dependency order, so an application's
  # behaviours are compiled before the modules of a later one that implement them.
  ORDER = [*Erx::ErlangApps::APPLICATIONS, *Erx::ErlangApps::TEST_ONLY].freeze
  # erXos's own preloaded modules, which stock's emulator lacks, root-relative: the
  # tree's and the generated ones (such as erx_9p_grammar, in build/gen, which
  # generated_tree brought up to date above). Every set of applications is compiled with
  # all of them, whichever its modules and its tests' call; a test's stand-in of one is
  # compiled over it, as for an application's module.
  PRELOADED = ['otp/erts/preloaded/src', File.join(Erx::Generated::OUTPUT, 'otp/erts/preloaded/src')]
              .flat_map { |directory| Dir.glob(File.join(directory, 'erx_*.erl'), base: ROOT).sort }.freeze
  # What the preloaded modules compile with beyond the build's flags: the include
  # directories of OTP's erts/preloaded/src/Makefile (ERL_COMPILE_FLAGS), whose file.hrl
  # erx_erofs and erx_file_remote include.
  PRELOADED_FLAGS = [*Erx::ErlangApps::FLAGS, *%w[-I otp/lib/kernel/src -I otp/lib/kernel/include]].freeze
  # Test modules are not held to the build's deprecation warnings; -Werror still holds.
  TEST_FLAGS = %w[-Werror +debug_info].freeze
  REPLACED_FLAGS = (Erx::ErlangApps::FLAGS - %w[-Werror]).freeze
  DEADLINE = 300

  class Error < Erx::Error; end

  # The 9P client, erx_file_remote. Its fids come from prim_file:erx_fid/0, which
  # stock's prim_file lacks, so a case on stock's emulator compiles it, through
  # stand_in_fid, with a fid draw that hands out fresh integers.
  FILE_REMOTE = 'otp/erts/preloaded/src/erx_file_remote.erl'
  FID = "fid() ->\n    prim_file:erx_fid().\n"
  STAND_IN_FID = "fid() ->\n    erlang:unique_integer([positive]).\n"

  # The client's text, the tree's or a seeded copy, with the stand-in fid draw.
  def self.stand_in_fid(text = File.read(File.join(ROOT, FILE_REMOTE)))
    raise Error, 'the client has no fid/0 to stand in for' unless text.include?(FID)

    text.sub(FID) { STAND_IN_FID }
  end

  @cache = {}
  @tests = {}
  @lock = Mutex.new

  # Compiles into work, an existing directory: each application's modules, then tests,
  # root-relative paths of test modules compiled in order (a test-only stub of an
  # application's module compiled here replaces that module's beam). replaced maps a
  # root-relative source path, of an application's module (as ErlangApps.modules spells
  # it), of a PRELOADED module or of a test module, to the text compiled in its place.
  # includes: further -I directories, root-relative or absolute, searched first by the
  # replaced modules and the test modules alike, so a replaced module can be compiled
  # against a header generated from a seeded ABI source. defines: macros erlc defines (-D) for the replaced modules
  # and the test modules, such as TEST for a module that exports a function to its host
  # tests alone. Raises Error with erlc's output on a failed compile.
  def self.compile(work, applications:, tests: [], replaced: {}, includes: [], defines: [])
    compiled = [*tests, *PRELOADED, *with_dependencies(applications).flat_map { |application| modules(application) }]
    unknown = replaced.keys - compiled
    raise Error, "replaced names no module compiled here: #{unknown.join(' ')}" unless unknown.empty?

    base = applications_beams(applications)
    FileUtils.cp(Dir.glob(File.join(base, '*.beam')), work)
    # A replaced application module is a seeded fault or a stand-in, which may leave a
    # variable or function unused: the build's flags less -Werror.
    own = replaced.keys - tests
    searched = includes.flat_map { |directory| ['-I', directory] }
    defined = defines.map { |name| "-D#{name}" }
    erlc(work, [*REPLACED_FLAGS, *defined, *searched, *beside(own)], own.map { |source| written(work, source, replaced) }) unless own.empty?
    FileUtils.cp(Dir.glob(File.join(tests_beams(base, tests, replaced: replaced, flags: [*defined, *searched],
                                                 includes: includes), '*')), work) unless tests.empty?
    work
  end

  # A replacement is written into the directory it is compiled in, so the directory of
  # the file it replaces is where its quoted includes are still found.
  def self.beside(sources) = sources.flat_map { |source| ['-I', File.dirname(source)] }

  # The directory holding tests compiled against base, the applications' beams, with
  # flags (the caller's -D and -I), compiled once per process for each set of what their
  # beams depend on. The tests are compiled against the tree's applications, never a
  # replaced module, so a seeded fault in an application changes no test beam and every
  # fault of a file reuses the tests its first run compiled. A test module's beam then
  # depends only on its own text and whether it was replaced (a replaced test is
  # compiled from out, its tree directory on the -I path), on flags, and on the headers
  # it includes: the tree's, which do not change while a process runs, and those under
  # the caller's include directories, which a caller may generate per fault. The only
  # parse transform test modules run is eunit.hrl's eunit_autoexport, stock OTP's,
  # which reads only the module's own forms.
  def self.tests_beams(base, tests, replaced:, flags:, includes:)
    texts = tests.map { |source| [source, replaced.key?(source), replaced.fetch(source) { File.read(File.expand_path(source, ROOT)) }] }
    headers = includes.flat_map { |directory| Dir.glob(File.join(File.expand_path(directory, ROOT), '**/*.hrl')).sort }
                      .map { |path| [path, File.read(path)] }
    @lock.synchronize { @tests[[base, flags, texts, headers]] ||= compile_tests(base, tests, replaced: replaced, flags: flags) }
  end

  def self.compile_tests(base, tests, replaced:, flags:)
    Dir.mktmpdir('erx-erlang-tests').tap do |out|
      at_exit { FileUtils.rm_rf(out) }
      sources = tests.map { |source| written(out, source, replaced) }
      erlc(out, [*TEST_FLAGS, *flags, *beside(tests & replaced.keys)], sources, path: base)
    end
  end

  # What eunit:test/2 is given for tests, root-relative paths of test modules: every
  # module named *_tests, or with only the one case of that name, from the one module
  # that defines it. A case is a function ending in _test, or a generator ending in
  # _test_, and a seeded fault runs the one case that guards it, not every module
  # (the exploring cases take minutes). Raises Error unless the named case is defined
  # exactly once across the *_tests modules, or unless only is not a case's name: eunit
  # would run any other function as a plain test, and fail it when it is not exported,
  # which a seeded run would take for the fault's catch.
  def self.eunit_spec(tests, only = nil)
    suites = tests.select { |path| path.end_with?('_tests.erl') }
    return "[#{suites.map { |path| File.basename(path, '.erl') }.join(', ')}]" if only.nil?

    raise Error, "#{only} is not a case: a case's name ends in _test or _test_" unless only.match?(/_test_?\z/)

    pattern = /^#{Regexp.escape(only)}\(\)/
    owners = suites.flat_map { |path| File.read(File.join(ROOT, path)).scan(pattern).map { path } }
    raise Error, "#{only} is defined #{owners.size} times in the test modules, not once" unless owners.size == 1

    owner = File.basename(owners.first, '.erl')
    # eunit runs {Module, Name} as a plain test, which would take a generator's
    # returned tests for the result, so a generator (a name ending in _) is named as one.
    only.end_with?('_') ? "{generator, fun #{owner}:#{only}/0}" : "{#{owner}, #{only}}"
  end

  # The -eval argument that runs spec (eunit_spec's text) verbosely and halts 0 when it all
  # passed: the one text every host test's erl run is given, so a test never spells out
  # the halt itself. Judge its run with capture_eunit. The default log handler is silenced
  # (keep_log: true keeps it, for a test that reads what the cases log), so a case's report
  # line, which eunit prints on the line of its name, is not split by a notice the case
  # logs. scale_timeouts stretches every case's timeout, for a run under load; before is
  # Erlang text, ending in a comma, that runs first. verbose: false prints a case's line
  # only when it fails, for a test that matches a bare case name in the output of a
  # run it expects to fail.
  def self.eunit_eval(spec, scale_timeouts: nil, keep_log: false, before: '', verbose: true)
    options = [*('verbose' if verbose), *("{scale_timeouts, #{scale_timeouts}}" if scale_timeouts)].join(', ')
    silence = keep_log ? '' : 'logger:set_handler_config(default, level, none), '
    "#{silence}#{before}halt(case eunit:test(#{spec}, [#{options}]) of ok -> 0; _ -> 1 end)."
  end

  # eunit_eval's before: text that loads erXos's version of each module, compiled into the
  # run's directory, over stock's, which the boot loaded already (supervisor), so -pa alone
  # does not reach it. Each is unstuck alone, since stock's are in sticky directories.
  def self.load_ours(*modules)
    modules.map { |name| "true = code:unstick_mod(#{name}), {module, #{name}} = code:load_abs(\"#{name}\"), " }.join
  end

  # The line EUnit prints when every case passed and none was cancelled; a run with no
  # cases prints another, so it fails.
  EUNIT_SUMMARY = /^\s*(?:Test passed|2 tests passed|All \d+ tests passed)\.\r?$/

  # The one EUnit judge: whether an erl run of eunit_eval's text, whose combined output and
  # process status are given, passed. It passed only when the VM exited 0 and EUnit
  # printed its summary line, so a case that halts the VM itself, which exits 0 with no
  # summary, fails like one that crashes it.
  def self.eunit_passed?(output, status) = status.success? && output.match?(EUNIT_SUMMARY)

  # A process status whose success? is eunit_passed? of the output it came with, so a
  # test that asks capture_eunit's status whether the run succeeded gets the judge.
  EunitStatus = Data.define(:process, :output) do
    def success? = ErlangBuild.eunit_passed?(output, process)
    def exitstatus = process.exitstatus
  end

  # Open3.capture2e for an erl run of eunit_eval's text: the [output, status] it returns
  # has an EunitStatus for its status. The command leads a process group of its own, as
  # the gtimeout every caller runs it under does anyway, and a capture that does not
  # finish (the test process stopped at the gate's per-file deadline) ends that whole
  # group, which the signal that stopped the test process does not reach: otherwise
  # Open3 would wait out the command, the erl beneath it would outlive the test file,
  # and its reader thread would report the pipe Open3 closes under it.
  def self.capture_eunit(*command, stdin_data: '', **options)
    finished = false
    Open3.popen2e(*command, pgroup: true, **options) do |input, merged, waiter|
      reader = Thread.new { merged.read }
      reader.report_on_exception = false
      begin
        input.write(stdin_data)
      rescue Errno::EPIPE
        # A command that reads no input may have closed it already, as with capture2e.
      end
      input.close
      output = reader.value
      status = waiter.value
      finished = true
      [output, EunitStatus.new(status, output)]
    ensure
      Erx::ProcessGroup.terminate(waiter.pid) unless finished
    end
  end

  # An application's modules, root-relative, as the build compiles them.
  def self.modules(application) = Erx::ErlangApps.read_sources(root: ROOT, application: application).paths

  # applications and every application of ORDER their .app.src files declare, directly or
  # through another: a test names what it exercises, and what that calls comes with it.
  def self.with_dependencies(applications)
    grown = applications | applications.flat_map { |application| dependencies(application) }
    grown.sort == applications.sort ? applications : with_dependencies(grown)
  end
  
  def self.dependencies(application)
    text = Erx::ErlangApps.read_sources(root: ROOT, application: application).resource
    list = text[/\{applications,\s*\[([^\]]*)\]\}/m, 1] or raise Error, "#{application}.app.src lists no applications"
    list.split(',').map(&:strip) & ORDER
  end

  # The directory holding the beams of applications and of PRELOADED, compiled on first use.
  def self.applications_beams(applications)
    unknown = applications - ORDER
    raise Error, "ErlangApps lists no application #{unknown.join(' ')}" unless unknown.empty?

    ordered = ORDER & with_dependencies(applications)
    @lock.synchronize { @cache[ordered] ||= compile_applications(ordered) }
  end

  def self.compile_applications(applications)
    Dir.mktmpdir('erx-erlang-build').tap do |beams|
      at_exit { FileUtils.rm_rf(beams) }
      erlc(beams, PRELOADED_FLAGS, PRELOADED)
      applications.each { |application| erlc(beams, Erx::ErlangApps::FLAGS, modules(application)) }
    end
  end

  # A source as erlc reads it: the tree's or build/gen's file, or its replacement text
  # written into work under its own name.
  def self.written(work, source, replaced)
    return source unless replaced.key?(source)

    File.join(work, File.basename(source)).tap { |path| File.write(path, replaced.fetch(source)) }
  end

  # The code path erlc searches for behaviours: out, then path when given. A module may
  # name a behaviour compiled ahead of it into out; path holds the beams it is compiled
  # against (the applications', for tests).
  def self.erlc(out, flags, sources, path: nil)
    command = ['gtimeout', '-k', '10', DEADLINE.to_s, ENV.fetch('ERX_ERLC'), *flags,
               *Erx::ErlangApps.include_flags(root: ROOT), *(['-pa', path] if path), '-pa', out, '-o', out, *sources]
    output, status = Open3.capture2e(Erx::Oracle::CLEAN_ERLANG_ENV, *command, chdir: ROOT, stdin_data: '')
    raise Error, "erlc failed (#{status}):\n#{output}" unless status.success?
  end
  private_class_method :modules, :dependencies, :applications_beams, :compile_applications, :beside,
                       :tests_beams, :compile_tests, :written, :erlc
end
