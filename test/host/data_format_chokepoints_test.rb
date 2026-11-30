# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require_relative 'chokepoints_helper'

# The recovery option's chokepoint (docs/design-storage.md, "The recovery option"):
# only erx_storage_data, the data partition's mount step, calls
# erx_dist:data_format/0, so no other mount step, the vault's above all, has the
# option to format a partition with.
class DataFormatChokepointsTest < Minitest::Test
  include ChokepointsHelper

  RULES = %w[data-format-reader].freeze
  STEP = 'erlang/apps/erx_storage/src/erx_storage_data.erl'
  OTHER = 'erlang/apps/erx_storage/src/erx_storage_login_keys.erl'

  def found(files) = erlang_found(RULES, files)

  def test_the_tree_passes
    assert_empty evaluate(RULES.map { |name| rule(name) }, erlang_tree).map(&:to_s)
  end

  def test_every_spelling_of_the_call_outside_the_mount_step_is_refused
    ErlangCallSpellings.all('erx_dist', 'data_format').each do |spelling|
      assert_equal [['data-format-reader', OTHER, spelling.line]], found(OTHER => spelling.source), spelling.form
    end
    ErlangCallSpellings.unrelated('erx_dist', 'data_format').each { |source| assert_empty found(OTHER => source), source }
  end

  def test_the_mount_step_and_the_other_calls_pass
    assert_empty found(STEP => "f() -> erx_dist:data_format().\n")
    assert_empty found(OTHER => "%% erx_dist:data_format() in a comment is not code\n" \
                                "r() -> erx_dist:supervised(), \"erx_dist:data_format\".\n")
  end
end
