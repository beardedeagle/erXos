# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require 'open3'
require 'tmpdir'
require_relative '../../tools/fuzz/run_pack'
require_relative '../fixtures/generated_tree'

# Every native fuzz target (tools/fuzz/KIND_fuzz.c) still compiles against the
# interfaces it calls. check-fuzz builds and runs them only at the milestone
# gate, so without this a changed signature lands with a target broken and
# check-fuzz stops there. Each target goes through check-fuzz's own compile
# command, stopped after the compiler's checks (PackFuzz.syntax_command).
class FuzzTargetsCompileTest < Minitest::Test
  ROOT = File.expand_path('../..', __dir__)
  COMPILER = ENV.fetch('ERX_CLANG', 'clang')
  # The compiles run this many at a time: a few seconds for every target,
  # without crowding out the rest of the test pool.
  JOBS = 4
  # A call with the wrong argument count, the break a changed interface leaves.
  PLANTED_CALL = "\nint erx_seeded_call(void);\nint erx_seeded_call(void) { return LLVMFuzzerTestOneInput(0); }\n"

  def test_every_native_fuzz_target_compiles
    commands = Erx::PackFuzz.targets.to_h { |target| [target.kind, syntax_command(target)] }
    broken = compile_failures(commands)
    assert_empty broken.keys, broken.map { |kind, output| "tools/fuzz/#{kind}_fuzz.c does not compile:\n#{output}" }
                                    .join("\n")
  end

  def test_a_wrong_argument_count_names_its_target
    seeded, clean = Erx::PackFuzz.targets.first(2)
    entry = File.join(ROOT, "tools/fuzz/#{seeded.kind}_fuzz.c")
    Dir.mktmpdir do |directory|
      planted = File.join(directory, File.basename(entry))
      File.write(planted, File.read(entry) + PLANTED_CALL)
      command = syntax_command(seeded)
      assert_includes command, entry, 'the compile command no longer names the target\'s entry'
      # The copy still finds the headers beside its entry (#include "x.h").
      planted_command = [*command.map { |argument| argument == entry ? planted : argument },
                         '-iquote', File.dirname(entry)]
      commands = { seeded.kind => planted_command,
                   clean.kind => syntax_command(clean) }
      broken = compile_failures(commands)
      assert_equal [seeded.kind], broken.keys
      assert_match(/too few arguments/, broken.fetch(seeded.kind))
    end
  end

  private

  def syntax_command(target) = Erx::PackFuzz.syntax_command(target, root: ROOT, compiler: COMPILER)

  # The compiler's output for each kind whose command fails, JOBS at a time.
  def compile_failures(commands)
    queue = Queue.new
    commands.each { |entry| queue << entry }
    queue.close
    Array.new(JOBS) do
      Thread.new do
        broken = {}
        while (entry = queue.pop)
          kind, command = entry
          output, status = Open3.capture2e(*command, stdin_data: '')
          broken[kind] = output unless status.success?
        end
        broken
      end
    end.map(&:value).reduce({}, :merge).sort.to_h
  end
end
