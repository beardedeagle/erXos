# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'open3'
require_relative '../../tools/lib/erx/generated'
require_relative '../../tools/lib/erx/host_os'

# The littlefs NIF (otp/erts/emulator/nifs/erxos/erx_littlefs_nif.c) built for the host,
# for the stock OTP 29.1.2 runtime of build/oracle: the one build of it the host tests
# that load erx_littlefs share. It runs uninstrumented: a loaded NIF under
# AddressSanitizer needs DYLD_INSERT_LIBRARIES, which the development host's sandbox
# strips (TODO.md, storage); the image fuzz target runs littlefs under both sanitizers.
module LittlefsNif
  ROOT = File.expand_path('../..', __dir__)
  NIFS = File.join(ROOT, 'otp/erts/emulator/nifs/erxos')
  LITTLEFS = File.join(ROOT, 'littlefs')
  OTP = File.join(ROOT, 'build/oracle/jit/install/lib/erlang')
  FLAGS = ['-std=c17', '-D_DARWIN_C_SOURCE', '-Wall', '-Wextra', '-Werror', '-O1', '-g',
           '-DERX_LITTLEFS_LOADABLE', '-DLFS_NO_DEBUG', '-DLFS_NO_WARN', '-DLFS_NO_ERROR'].freeze

  # Builds erx_littlefs.so into directory, where an emulator started there with
  # Erx::HostOs.nif_search_environment finds it; the compiler's output and whether it
  # succeeded.
  def self.build(directory, compiler: ENV.fetch('ERX_CLANG', 'clang'))
    Erx::Generated.ensure(root: ROOT)
    Open3.capture2e(
      compiler, *FLAGS, *Erx::HostOs::NIF_LINK_FLAGS,
      '-I', File.join(OTP, 'usr/include'), '-I', LITTLEFS, '-I', NIFS,
      File.join(NIFS, 'erx_littlefs_nif.c'), File.join(LITTLEFS, 'lfs.c'), File.join(LITTLEFS, 'lfs_util.c'),
      '-o', File.join(directory, 'erx_littlefs.so'), stdin_data: ''
    )
  end
end
