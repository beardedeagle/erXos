# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require_relative '../../tools/lib/erx/raspi4b_shell'

# The command line every raspi4b model boot carries in its tree (Raspi4bShell.model_line).
# The model runs only under TCG, so the line starts with the harness's TCG words
# (docs/design-fiasco.md, "The watchdog"). A boot of a board entry adds the entry's own
# line after them, less the host link's word: the model has no UART3, so its boots have no
# host link (QemuPlan::NO_HOSTLINK), and a system domain told erx.hostlink=1 there runs
# erx_hostlink over registers that read as zeros, a receive FIFO that never empties, until
# its heap ends the machine. The board boots the entry's line alone, with the release
# defaults.
class Raspi4bModelLineTest < Minitest::Test
  SHELL = Erx::Raspi4bShell
  ENTRY = 'erx.hostlink=1 erx.trace=0 erx.arg=-erx_bench_boot erx.arg=0123456789abcdef0123456789abcdef'
  WATCHDOG = "erx.watchdog=#{Erx::ProductionImage::Run::TCG_WATCHDOG}".freeze

  def test_an_entry_boot_carries_the_tcg_watchdog
    words = SHELL.model_line(ENTRY).split(' ')
    assert_includes words, WATCHDOG
    assert_equal 1, words.count { |word| word.start_with?('erx.watchdog=') }
  end

  def test_an_entry_boot_is_the_tcg_words_then_the_entry_line_less_the_host_link_word
    assert_equal "#{WATCHDOG} #{ENTRY.delete_prefix("#{Erx::QemuPlan::HOSTLINK_WORD} ")}", SHELL.model_line(ENTRY)
  end

  def test_a_boot_without_an_entry_carries_the_tcg_words_alone
    assert_equal WATCHDOG, SHELL.model_line(nil)
  end
end
