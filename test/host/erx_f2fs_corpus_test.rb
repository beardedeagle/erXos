# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require 'open3'
require 'tmpdir'
require_relative '../fixtures/erlang_build'
require_relative '../../tools/lib/erx/dependencies'

# F2FS's fixed corpora (docs/design-f2fs.md, "Corpora"): erx_f2fs_corpus decodes each image
# the fetch step provides and checks it against the decoded image's pin in deps.lock, and
# erx_f2fs_codec reads its superblock and a checkpoint pack; then the reader against damaged
# and hostile files. The EUnit cases run on stock's emulator (ERX_ERL and ERX_ERLC). A
# corpus the fetch step has not provided, or whose fetched record is not deps.lock's pin,
# fails the test, naming its source. Then the verdict table's comparison with a seeded fault:
# an erXos error on one entry allowed to excuse a difference on another.
class ErxF2fsCorpusTest < Minitest::Test
  ROOT = File.expand_path('../..', __dir__)
  TESTS = %w[test/erlang/erx_f2fs_corpus.erl test/erlang/erx_f2fs_corpus_tests.erl test/erlang/erx_f2fs_listing.erl].freeze
  CORPUS = File.join(ROOT, 'build/third_party')
  LOCK = File.join(ROOT, 'deps.lock')
  CORPUS_MODULE = 'test/erlang/erx_f2fs_corpus.erl'
  # The excuse widened from an error's own entry and what lies beneath it to every
  # difference of an image with any excusing error.
  EXCUSE = 'Beneath = fun({Path, _, _}) -> lists:any(fun(Root) -> lists:prefix(Root, Path) end, Excusing) end,'
  WIDENED = 'Beneath = fun(_Difference) -> Excusing =/= [] end,'
  EXCUSE_CASE = 'an_error_excuses_only_its_entry_and_what_lies_beneath_test'

  def test_eunit_cases_pass
    dependencies = Erx::Dependencies.new(root: ROOT, runner: nil)
    unfetched = dependencies.sources
                            .select { |source| source.key?('decoded_sha256') && source.fetch('id').start_with?('f2fs-') }
                            .map { |source| source.fetch('id') }.reject { |id| dependencies.fetched?(id) }
    assert_empty unfetched, 'corpora not fetched, or fetched for another pin: remove build/third_party/ID ' \
                            'and run `ruby tools/erx fetch --source ID` for each'
    Dir.mktmpdir('erx-f2fs-corpus-test') do |work|
      ErlangBuild.compile(work, applications: %w[erx erx_blk erx_f2fs], tests: TESTS)
      output, status =
        ErlangBuild.capture_eunit({ 'ERX_F2FS_CORPUS' => CORPUS, 'ERX_DEPS_LOCK' => LOCK }, 'gtimeout', '-k', '10', '900', ENV.fetch('ERX_ERL'),
                                  '-noshell', '-pa', work, '-eval',
                                  ErlangBuild.eunit_eval('erx_f2fs_corpus_tests'),
                                  chdir: work, stdin_data: '')
      assert status.success?, output
    end
  end

  def test_an_error_excusing_another_entry_fails_its_case
    text = File.read(File.join(ROOT, CORPUS_MODULE))
    assert_equal 1, text.scan(EXCUSE).size, 'the seed no longer applies: the excuse is not where it was'
    Dir.mktmpdir('erx-f2fs-corpus-seed') do |work|
      ErlangBuild.compile(work, applications: %w[erx erx_blk erx_f2fs], tests: TESTS, replaced: { CORPUS_MODULE => text.sub(EXCUSE, WIDENED) })
      output, status =
        ErlangBuild.capture_eunit('gtimeout', '-k', '10', '120', ENV.fetch('ERX_ERL'), '-noshell', '-pa', work, '-eval',
                                  ErlangBuild.eunit_eval(ErlangBuild.eunit_spec(TESTS, EXCUSE_CASE)),
                                  chdir: work, stdin_data: '')
      refute status.success?, "the widened excuse passed:\n#{output}"
      assert_match(/#{EXCUSE_CASE}[^\n]*failed/, output)
    end
  end
end
