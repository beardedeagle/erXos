# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require_relative '../kiosk'
require_relative '../qemu_gate'

# The offline kiosk as an image package on its release medium (tools/lib/erx/kiosk.rb):
# the production image carries examples/dashboard at apps/dashboard.app of its system
# partition, the harness plays the firmware and boots it with a display under HVF, and
# the dashboard's screen equals the host's drawing of it at the minute it logged; the
# altered cell's package, its root hash flipped, is refused at its mount; the quotes cell
# shows every live quote fresh from an offline HTTPS fixture; the front cell's program,
# started from rc on root's front grant, is shown over the dashboard while it lives and
# the dashboard again once it is killed. HVF at one CPU
# is its one boot. Its boots carry a display, which no remote host serves, so it does not
# declare offload. check_qemu builds the kernel before any suite runs, so this suite does
# not.
Erx::QemuGate.declare_suite(
  cells: ['', Erx::Kiosk::ALTERED, Erx::Kiosk::QUOTES, Erx::Kiosk::FRONT].map { |suffix| "#{Erx::QemuGate.suite_cells([Erx::Kiosk::CPUS]).first}#{suffix}" },
  run: lambda do |context|
    run = Erx::Kiosk::Run.new(root: context.root)
    Erx::QemuGate.result(run.call(jobs: context.jobs, build: false), notes: run.notes)
  end
)
