# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require_relative '../../tools/lib/erx/raspi4b_shell'

# The command line a model tree carries for a board entry (Raspi4bShell.model_line). The
# model runs only under TCG, so the line is the harness's TCG words (docs/design-fiasco.md,
# "The watchdog") followed by the entry's own line, which is the board's cmdline.txt and
# stays without them: a system set's benchmark under TCG outlasts the release watchdog's
# defaults, and the board keeps those.
class Raspi4bModelLineTest < Minitest::Test
  SHELL = Erx::Raspi4bShell
  ENTRY = 'erx.hostlink=1 erx.trace=0 erx.arg=-erx_bench_boot erx.arg=0123456789abcdef0123456789abcdef'

  def test_the_model_line_carries_the_tcg_watchdog
    words = SHELL.model_line(ENTRY).split(' ')
    assert_includes words, "erx.watchdog=#{Erx::ProductionImage::Run::TCG_WATCHDOG}"
    assert_equal 1, words.count { |word| word.start_with?('erx.watchdog=') }
  end

  def test_the_model_line_ends_with_the_entry_line_unchanged
    assert SHELL.model_line(ENTRY).end_with?(" #{ENTRY}")
  end
end
