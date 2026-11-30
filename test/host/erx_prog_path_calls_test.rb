# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require 'open3'
require 'tmpdir'
require_relative '../fixtures/erlang_build'

# Runs test/erlang/erx_prog_path_calls_tests.erl, the cases of a native program's path
# calls (docs/design-programs.md, "Descriptors and files"), on stock's emulator (ERX_ERL
# and ERX_ERLC, which make check supplies). Stock's prim_file is preloaded and cannot be
# replaced under a running emulator, so erXos's is compiled as erx_prim_file_under_test,
# and erx_file_description, whose path call runs it, calls it by that name; erx_file_remote
# draws its fids from ErlangBuild's stand-in. The seeded fault resolves a program's
# paths over the runtime's own table, where the cases CAUGHT_BY names must fail.
class ErxProgPathCallsTest < Minitest::Test
  ROOT = File.expand_path('../..', __dir__)
  PRIM_FILE = 'otp/erts/preloaded/src/prim_file.erl'
  DESCRIPTION = 'erlang/apps/erx/src/erx_file_description.erl'
  UNDER_TEST = 'erx_prim_file_under_test'
  TESTS = %w[test/erlang/erx_prog_path_calls_tests.erl].freeze
  INCLUDES = %w[otp/lib/kernel/src otp/lib/kernel/include build/gen/erlang/apps/erx/include]
             .flat_map { |dir| ['-I', File.join(ROOT, dir)] }.freeze
  # Stock prim_file's own catch expressions, which OTP's preloaded build compiles.
  INHERITED_FLAGS = %w[+nowarn_deprecated_catch].freeze
  RUN_DEADLINE = 300
  # The one resolver of a program's paths, erx_resolver/2, which every path call takes,
  # and the fault that resolves them over the runtime's own table instead: the link case,
  # an operation's, and the rename case must each fail.
  RESOLVER = 'fun(Text, Op, Flags) -> erx_resolve_from(Text, Op, Flags, Table, Cwd) end.'
  OVER_THE_RUNTIMES = 'fun(Text, Op, Flags) -> _ = Table, erx_resolve_from(Text, Op, Flags, erx_table(), Cwd) end.'
  CAUGHT_BY = %w[absolute_link_resolves_over_the_programs_table_test rename_across_two_grants_is_exdev_test].freeze

  def test_the_cases_pass
    output, status = eunit(File.read(File.join(ROOT, PRIM_FILE)))
    assert status.success?, output
  end

  def test_a_path_resolved_over_the_runtimes_table_is_caught
    source = File.read(File.join(ROOT, PRIM_FILE))
    assert_equal 1, source.scan(RESOLVER).size, 'the resolver not found once'
    output, status = eunit(source.sub(RESOLVER) { OVER_THE_RUNTIMES })
    refute status.success?, "the cases passed\n#{output}"
    # Each case must fail on an assertion, a wrong answer, not on a crash.
    CAUGHT_BY.each { |name| assert_match(/#{Regexp.escape(name)}[^\n]*\*failed\*\n(?:(?!\*failed\*).)*?\*\*error:\{assert/m, output, name) }
  end

  private

  def eunit(prim_file)
    Dir.mktmpdir('erx-prog-path-calls-test') do |work|
      description = File.read(File.join(ROOT, DESCRIPTION)).gsub('prim_file:', "#{UNDER_TEST}:")
      ErlangBuild.compile(work, applications: %w[erx erx_files], tests: TESTS,
                                replaced: { ErlangBuild::FILE_REMOTE => ErlangBuild.stand_in_fid, DESCRIPTION => description },
                                includes: %w[otp/lib/kernel/include])
      compile_under_test(work, prim_file)
      ErlangBuild.capture_eunit('gtimeout', '-k', '10', RUN_DEADLINE.to_s, ENV.fetch('ERX_ERL'), '-noshell', '-pa', work,
                                '-eval', ErlangBuild.eunit_eval('erx_prog_path_calls_tests'), chdir: work, stdin_data: '')
    end
  end

  # erXos's prim_file, as text, compiled into work under the module name UNDER_TEST.
  def compile_under_test(work, text)
    source = File.join(work, "#{UNDER_TEST}.erl")
    File.write(source, text.sub('-module(prim_file).', "-module(#{UNDER_TEST})."))
    output, status = Open3.capture2e('gtimeout', '-k', '10', '300', ENV.fetch('ERX_ERLC'), *ErlangBuild::PRELOADED_FLAGS, *INHERITED_FLAGS,
                                     *INCLUDES, '-o', work, source, chdir: ROOT, stdin_data: '')
    raise ErlangBuild::Error, "erlc failed (#{status}):\n#{output}" unless status.success?
  end
end
