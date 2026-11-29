# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'fileutils'
require 'open3'
require_relative 'error'

module Erx
  # erx_net laid out for a run on the development host's stock OTP, as a user's build
  # lays it out (docs/design-network-stack.md, "Two places, four seams"): its modules go
  # to erx_net/ebin under a work directory, and c_src/Makefile builds its native parts
  # into erx_net/priv beside it, where code:priv_dir(erx_net) finds them. The portable
  # erx_bytes loads priv/erx_bytes_nif.so and fails to load without it, so every host
  # run of the stack builds the library; tap: true adds the tap transport's NIF
  # library, priv/erx_tap_nif.so.
  module ErxNetHost
    ROOT = File.expand_path('../../..', __dir__)
    C_SRC = File.join(ROOT, 'erlang/apps/erx_net/c_src')
    INCLUDE = File.join(ROOT, 'erlang/apps/erx_net/include')
    # The modules of erx, the application erx_net runs on, that the stack calls on the
    # host: the driver's hold (docs/design-recovery.md, "Restarts are paced") and the
    # status view the client's sockets give sys:get_status and crash reports. erx's
    # erx_bytes, the other it calls, is replaced off erXos by the portable seam's.
    ERX_MODULES = %w[erx_driver_hold erx_report].freeze

    # c_src/Makefile failed; the message is make's output.
    class BuildError < Erx::Error; end

    module_function

    # The stack's modules on the host by the application whose ebin takes them, each in
    # erlc's order: erx_net's own, then its portable seam's, which implement src/'s
    # behaviours, then ERX_MODULES, which a host run loads from erx_net's ebin; and
    # erx_net_client's, the sockets the stack serves and the host-name rule it applies.
    # Paths are under root, the tree's own unless a caller names another.
    def applications(root: ROOT)
      {
        'erx_net' => [*modules(root, 'erx_net/src'), *modules(root, 'erx_net/portable'),
                      *ERX_MODULES.map { |name| File.join(root, 'erlang/apps/erx/src', "#{name}.erl") }],
        'erx_net_client' => modules(root, 'erx_net_client/src')
      }
    end

    # Every module a host run of the stack compiles, in erlc's order, for a caller that
    # compiles them into one ebin, such as lay_out's. A caller that replaces one with a
    # fuzzed or a faulty copy maps this list.
    def sources(root: ROOT) = applications(root: root).values.flatten

    def modules(root, dir) = Dir[File.join(root, 'erlang/apps', dir, '*.erl')].sort
    private_class_method :modules

    # Creates work/erx_net/ebin and builds the native parts into work/erx_net/priv with
    # the host's C compiler, warnings as errors, against the headers of erl, the emulator
    # that will load the library. c_src names another copy of c_src/, such as one with a
    # seeded fault. Returns the ebin directory.
    def lay_out(work, erl:, tap: false, c_src: C_SRC)
      ebin = File.join(work, 'erx_net', 'ebin')
      FileUtils.mkdir_p(ebin)
      build(File.join(work, 'erx_net', 'priv'), erl: erl, targets: tap ? %w[nif tap] : %w[nif], c_src: c_src)
      ebin
    end

    def build(priv, erl:, targets:, c_src:)
      output, status = Open3.capture2e('make', '-C', c_src, "PRIV=#{priv}", "ERL=#{erl}", 'CFLAGS=-Werror',
                                       *targets, stdin_data: '')
      raise BuildError, output unless status.success?
    end
    private_class_method :build
  end
end
