# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require_relative '../fixtures/erlang_build'

# The reference model of file semantics, erx_f2fs_model (docs/design-f2fs.md, "The
# reference model"): its EUnit cases on stock's emulator (ERX_ERL and ERX_ERLC), the
# hand-checked semantics and the agreement with erXos's F2FS volume over a fresh medium,
# then each seeded fault, a bug planted in the model or in the volume, running only the
# case that guards it, which must fail.
class ErxF2fsModelTest < Minitest::Test
  ROOT = File.expand_path('../..', __dir__)
  MODEL = 'test/erlang/erx_f2fs_model.erl'
  MODEL_TESTS = 'test/erlang/erx_f2fs_model_tests.erl'
  REQUEST = 'erlang/apps/erx_f2fs/src/erx_f2fs_request.erl'
  CORE = 'erlang/apps/erx_f2fs/src/erx_f2fs_core.erl'
  TESTS = [*%w[test/erlang/erx_f2fs_codec_tests.erl test/erlang/erx_f2fs_corpus.erl
               test/erlang/erx_f2fs_cached.erl test/erlang/erx_f2fs_mount_tests.erl test/erlang/erx_f2fs_core_tests.erl
               test/erlang/erx_f2fs_listing.erl test/erlang/erx_f2fs_volume_tests.erl
               test/erlang/erx_f2fs_workload.erl test/erlang/erx_f2fs_interp.erl
               test/erlang/erx_f2fs_backend_model.erl test/erlang/erx_f2fs_backend_volume.erl],
           MODEL, MODEL_TESTS].freeze

  # Each fault replaces one passage of a module; the case named in caught_by, run alone,
  # must fail.
  Seed = Data.define(:fault, :source, :anchor, :replacement, :caught_by)

  SEEDS = [
    Seed.new(fault: 'the model allowing a rename onto a non-empty directory', source: MODEL,
             anchor: '{true, #{kind := directory, entries := E}} when map_size(E) > 0 -> refuse([enotempty, eexist]);',
             replacement: '',
             caught_by: 'fixed_workloads_agree_with_the_volume_test_'),
    Seed.new(fault: 'the model reading a gap before a write as ones', source: MODEL,
             anchor: 'true -> <<Old/binary, 0:((At - byte_size(Old)) * 8)>>;',
             replacement: 'true -> <<Old/binary, (binary:copy(<<1>>, At - byte_size(Old)))/binary>>;',
             caught_by: 'random_workloads_agree_with_the_volume_test_'),
    Seed.new(fault: 'the volume reading a hole as ones', source: CORE,
             anchor: 'zeros_for_hole(hole) -> <<0:(?BLOCK_SIZE * 8)>>;',
             replacement: 'zeros_for_hole(hole) -> binary:copy(<<1>>, ?BLOCK_SIZE);',
             caught_by: 'random_workloads_agree_with_the_volume_test_'),
    Seed.new(fault: 'the volume answering an fsync without a checkpoint', source: REQUEST,
             anchor: '        true -> checkpoint;',
             replacement: '        true -> {reply, ok};',
             caught_by: 'fixed_workloads_agree_with_the_volume_test_')
  ].freeze

  def test_eunit_cases_pass
    output, status = eunit({})
    assert status.success?, output
  end

  SEEDS.each_with_index do |seed, index|
    define_method(:"test_seeded_fault_#{index}_fails_its_case") do
      text = File.read(File.join(ROOT, seed.source))
      assert_equal 1, text.scan(seed.anchor).size, "the seed no longer applies: #{seed.fault}"
      output, status = eunit({ seed.source => text.sub(seed.anchor, seed.replacement) }, only: seed.caught_by)
      refute status.success?, "#{seed.fault} passed:\n#{output}"
      assert_match(/#{Regexp.escape(seed.caught_by)}.*?\*failed\*/m, output, seed.fault)
    end
  end

  private

  # Runs the model's tests module, or only its case named only, against erx, erx_files,
  # erx_blk and erx_f2fs with the given sources replaced; the output and status.
  def eunit(replaced, only: nil)
    Dir.mktmpdir('erx-f2fs-model-test') do |work|
      ErlangBuild.compile(work, applications: %w[erx erx_files erx_blk erx_f2fs], tests: TESTS,
                                replaced: replaced)
      ErlangBuild.capture_eunit('gtimeout', '-k', '10', '900', ENV.fetch('ERX_ERL'), '-noshell', '-pa', work,
                                '-eval', ErlangBuild.eunit_eval(ErlangBuild.eunit_spec([MODEL_TESTS], only)),
                                chdir: work, stdin_data: '')
    end
  end
end
