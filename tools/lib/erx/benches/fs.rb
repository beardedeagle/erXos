# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require_relative '../bench_suite'

# The data file system as a program of the system domain sees it (docs/design-f2fs.md,
# "Performance"): throughput, the commit latency of one fsync, short appends, small-file
# creation and lookups and listings of a large directory, through `file` in a
# scratch directory of /data, so the cells measure whichever file system /data has. bench/erx_fs_bench.erl
# is the guest and Erx::FsBench the harness. A sample is one such operation, and every
# cell is judged on the operation's own answers.
operation = Erx::BenchSuite::Operation
cell = Erx::BenchSuite::LandingCell
mib = 1 << 20
chunk = 64 * 1024
entries = 2001
append = 4096
small_append = 100
small_file = 1024
Erx::BenchSuite.declare_benchmark(
  operations: [
    operation.new(name: 'seq-write', profile: 'expensive',
                  result: "the file is created, written in chunks, synced and closed without an error; #{mib} bytes a sample"),
    operation.new(name: 'seq-read', profile: 'expensive',
                  result: "the chunks read add up to the file's bytes; #{mib} bytes a sample"),
    operation.new(name: 'append-sync', profile: 'expensive',
                  result: "an append to an open file and its sync are accepted; #{append} bytes a sample"),
    operation.new(name: 'append-small', profile: 'expensive',
                  result: "an append to an open file is accepted without a sync; #{small_append} bytes a sample"),
    operation.new(name: 'create-small', profile: 'expensive',
                  result: "a file of #{small_file} bytes is created and closed without an error"),
    operation.new(name: 'dir-lookup', profile: 'expensive',
                  result: "the stat of a name of a directory of #{entries} entries answers its file information"),
    operation.new(name: 'dir-list', profile: 'expensive',
                  result: "the listing of a directory of #{entries} entries holds #{entries} names")
  ],
  landing: {
    'fs' => [
      cell.new(operation: 'seq-write', load: 'idle', placement: 'runtime', parameters: { 'bytes' => mib, 'chunk' => chunk }),
      cell.new(operation: 'seq-read', load: 'idle', placement: 'runtime', parameters: { 'bytes' => mib, 'chunk' => chunk }),
      cell.new(operation: 'append-sync', load: 'idle', placement: 'runtime', parameters: { 'bytes' => append }),
      cell.new(operation: 'append-small', load: 'idle', placement: 'runtime', parameters: { 'bytes' => small_append }),
      cell.new(operation: 'create-small', load: 'idle', placement: 'runtime', parameters: { 'bytes' => small_file }),
      cell.new(operation: 'dir-lookup', load: 'idle', placement: 'runtime', parameters: { 'entries' => entries }),
      cell.new(operation: 'dir-list', load: 'idle', placement: 'runtime', parameters: { 'entries' => entries })
    ]
  }
)
