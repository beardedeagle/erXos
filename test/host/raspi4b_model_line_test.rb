# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require_relative '../../tools/lib/erx/raspi4b_shell'

# The command line every raspi4b model boot carries in its tree (Raspi4bShell.model_line).
# The model runs only under TCG, so the line starts with the harness's TCG words
# (docs/design-fiasco.md, "The watchdog"). A boot of a board entry adds the entry's own
# line after them, unchanged; the board boots that line alone, with the release defaults.
class Raspi4bModelLineTest < Minitest::Test
  SHELL = Erx::Raspi4bShell
  ENTRY = 'erx.hostlink=1 erx.trace=0 erx.arg=-erx_bench_boot erx.arg=0123456789abcdef0123456789abcdef'
  WATCHDOG = "erx.watchdog=#{Erx::ProductionImage::Run::TCG_WATCHDOG}".freeze

  def test_an_entry_boot_carries_the_tcg_watchdog
    words = SHELL.model_line(ENTRY).split(' ')
    assert_includes words, WATCHDOG
    assert_equal 1, words.count { |word| word.start_with?('erx.watchdog=') }
  end

  def test_an_entry_boot_ends_with_the_entry_line_unchanged
    assert SHELL.model_line(ENTRY).end_with?(" #{ENTRY}")
  end

  def test_a_boot_without_an_entry_carries_the_tcg_words_alone
    assert_equal WATCHDOG, SHELL.model_line(nil)
  end
end
