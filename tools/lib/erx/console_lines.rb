# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

module Erx
  # The lines of erXos's console that host tools act on, each a whole line or a mark in
  # one: the QEMU suites' checkpoints and the board walk's typed entries read the same
  # text (docs/design-bench.md, "The program rows on the board").
  module ConsoleLines
    # The banner a session's command shell prints (erx_shell.erl's BANNER), which the
    # console shows only once that session has the line; the system domain's own shell
    # prints another.
    SESSION_BANNER = 'rc: the command shell; exit ends it'
    # The start of the Erlang shell's banner.
    ERLANG_BANNER = /\AEshell V/n
    # The console's close, which every move of the console line writes before a line end
    # (erx_console's new_line/2): ESC \ and ESC [0m. A console notice and a log line are
    # escaped, so neither holds it.
    CLOSE = /\e\\\e\[0m/n
  end
end
