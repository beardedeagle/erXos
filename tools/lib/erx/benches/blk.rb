# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require_relative '../bench_suite'

# The block driver's throughput and request rate (docs/design-storage.md, "Performance";
# docs/todo-performance.md, the SD controller's programmed I/O): sequential reads and
# writes and random reads and writes through the data partition's window, one request
# outstanding, at 1, 8, 16 and 32 sectors a request, on the last SCRATCH sectors of the
# partition: 16 is the SD controller's largest request (erx_blk_sd_host:max_sectors/0),
# where the guest reports the 32-sector cells unsupported, as it does any size above the
# transport's max_sectors. bench/erx_blk_bench.erl is the guest and Erx::BlkBench the
# harness. A sequential sample is REQUESTS requests in order, so its throughput is the sample's
# bytes over its ticks; a random sample is one request, so its rate is one over its
# ticks. Every write puts back what an untimed read of its sectors took, so the run
# leaves the partition as it found it.
operation = Erx::BenchSuite::Operation
cell = Erx::BenchSuite::LandingCell
requests = 64
scratch = 32_768
read = 'every read answers the bytes of the sectors asked'
write = 'every write is accepted and the flush after the cell completes; each writes back the bytes an untimed read took'
Erx::BenchSuite.declare_benchmark(
  operations: [
    operation.new(name: 'seq-read', profile: 'expensive', result: "#{read}; #{requests} consecutive requests a sample"),
    operation.new(name: 'seq-write', profile: 'expensive', result: "#{write}; #{requests} consecutive requests a sample"),
    operation.new(name: 'rand-read', profile: 'expensive', result: "#{read}; one request at a seeded random sector a sample"),
    operation.new(name: 'rand-write', profile: 'expensive', result: "#{write}; one request at a seeded random sector a sample")
  ],
  landing: {
    'blk' => %w[seq-read seq-write rand-read rand-write].product([1, 8, 16, 32]).map do |name, sectors|
      per_sample = name.start_with?('seq-') ? requests : 1
      cell.new(operation: name, load: 'idle', placement: 'runtime',
               parameters: { 'sectors' => sectors, 'requests' => per_sample, 'scratch' => scratch })
    end
  }
)
