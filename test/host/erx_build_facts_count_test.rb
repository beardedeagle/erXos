# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require 'open3'
require 'tmpdir'
require_relative '../../tools/lib/erx/generated'
require_relative '../../tools/lib/erx/manifest'
require_relative '../fixtures/manifest_context'
require_relative '../fixtures/erlang_build'

# The domain service starts from the system manifest's principals, system-shell principals
# and development flag (erx_domain_srv:init/1), which one read and one parse of the manifest
# give (erx_build:system_facts/0, docs/design-domains.md, "Principals, sessions and
# quotas"). The emulator's call counters count file:read_file/1 and erx_manifest:open/1
# over the calls the service makes; a seeded fault that parses the manifest once per fact
# must fail.
class ErxBuildFactsCountTest < Minitest::Test
  ROOT = File.expand_path('../..', __dir__)
  FIXTURE = File.join(ROOT, 'test/fixtures/manifest_empty.txt')
  APPLICATIONS = %w[erx].freeze
  SOURCE = 'erlang/apps/erx/src/erx_build.erl'
  # What the domain service calls, as erx_domain_srv:init/1 calls it: the read from the
  # system domain's namespace, and the facts of the bytes it read.
  READ = 'erx_build:system_facts()'
  PARSE = 'erx_build:system_facts(file:read_file("manifest"))'

  def setup
    Erx::Generated.ensure(root: ROOT)
    schema = Erx::ABI::Model.validate(Erx::ABI::Sources.read(root: ROOT))
    @codec = Erx::ABI::Codec.new(schema)
    @context = Erx::Manifest::Context.new(**ManifestContextFixture.arguments(@codec))
  end

  def test_the_service_reads_the_manifest_once
    assert_equal({ reads: 1 }, counts(READ).slice(:reads))
  end

  def test_the_service_parses_the_manifest_once_for_all_three_facts
    assert_equal({ reads: 1, opens: 1 }, counts(PARSE).slice(:reads, :opens))
    assert_equal '#{principals => {ok,#{system => 1,names => #{1 => <<"root">>}}},development => true,roots => []}',
                 counts(PARSE).fetch(:facts)
  end

  def test_a_manifest_that_does_not_parse_gives_no_principal_no_root_and_a_release_build
    assert_equal '#{principals => {error,malformed},development => false,roots => []}',
                 counts(PARSE, manifest: 'junk'.b).fetch(:facts)
  end

  # A seed that opens the manifest once per fact, as three separate readers would.
  def test_a_parse_per_fact_fails
    from = 'case erx_manifest:open(Manifest) of'
    to = 'erx_manifest:open(Manifest), erx_manifest:open(Manifest), case erx_manifest:open(Manifest) of'
    refute_equal 1, counts(PARSE, replace: [from, to]).fetch(:opens)
  end

  private

  def packed(source) = Erx::Manifest.admit(source: source, codec: @codec, context: @context).bytes

  # The counts of reads and opens over Expression, and what it answered, as the oracle's
  # emulator prints them. replace: one edit of erx_build.erl, made once before it compiles.
  def counts(expression, manifest: packed(File.binread(FIXTURE)), replace: nil)
    Dir.mktmpdir('erx-build-facts') do |work|
      ErlangBuild.compile(work, applications: APPLICATIONS, replaced: seeded(replace))
      File.binwrite(File.join(work, 'manifest'), manifest)
      output, status = Open3.capture2e('gtimeout', '-k', '10', '60', ENV.fetch('ERX_ERL'), '-noshell', '-pa', work,
                                       '-eval', program(expression), chdir: work, stdin_data: '')
      assert status.success?, output
      reads, opens, facts = output.split("\n", 3)
      { reads: Integer(reads), opens: Integer(opens), facts: facts }
    end
  end

  def program(expression)
    <<~ERLANG.tr("\n", ' ')
      {module, _} = code:ensure_loaded(erx_manifest),
      {module, _} = code:ensure_loaded(file),
      Count = fun(MFA) -> {call_count, N} = erlang:trace_info(MFA, call_count), N end,
      1 = erlang:trace_pattern({file, read_file, 1}, true, [call_count]),
      1 = erlang:trace_pattern({erx_manifest, open, 1}, true, [call_count]),
      Facts = #{expression},
      io:format("~b~n~b~n~0p", [Count({file, read_file, 1}), Count({erx_manifest, open, 1}), Facts]),
      halt().
    ERLANG
  end

  def seeded(replace)
    return {} if replace.nil?

    text = File.read(File.join(ROOT, SOURCE))
    from, to = replace
    assert_equal 1, text.scan(from).size, 'the seed is not in erx_build.erl once'
    { SOURCE => text.sub(from, to) }
  end
end
