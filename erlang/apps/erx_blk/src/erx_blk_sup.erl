%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

%% The block driver's supervisor (docs/design-storage.md, "The block driver"): the device
%% process, registered as erx_blk and started by erx_blk:start_link/0 from the transport
%% table (erx_blk_virtio for virtio-mmio, erx_blk_sd for the SD host controller), after the
%% owners of the shared interrupt lines its record names, from erx_irq_line:owners/1 (the
%% Pi 4's EMMC2 shares its line with the legacy SD controller, docs/design-storage.md, "The
%% SD controller's line"), rest_for_one; then the partition process, erx_blk_service,
%% which admits the partition table and holds the windows. erx_blk is a library
%% application: the storage domain's supervisor, erx_storage_sup, starts this supervisor
%% as its first child, and /data on the data window after it. A machine without a disk
%% starts no device process: erx_blk:start_link/0 returns ignore, and the partition
%% process serves no window.
%%
%% It restarts nothing (docs/design-storage.md, "Read-write storage"): every
%% child that runs a process is permanent, under a restart intensity of 0. So the end of
%% the device or the partition process, by a crash or by the shutdown with which
%% erx_blk_virtio ends on a broken queue, ends this supervisor. erx_storage_sup restarts
%% nothing either, so the storage domain ends, and its restart gives the device again. A
%% stop, start or restart through the driver-control facet (erx_driver_ctl) is no such
%% end: the supervisor's terminate_child/2 and restart_child/2 count no restart.

-module(erx_blk_sup).
-behaviour(supervisor).

-export([start_link/0, init/1]).

-spec start_link() -> {ok, pid()} | {error, term()}.
start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

init([]) ->
    Owners = [#{id => {erx_irq_line, Line},
                start => {erx_irq_line, start_owner, [Spec, Line]},
                restart => permanent,
                shutdown => 2000,
                type => worker,
                modules => [erx_irq_line]}
              || {Spec, Line} <- line_owners(erx_blk:chosen())],
    Device = #{id => erx_blk,
               start => {erx_blk, start_link, []},
               restart => permanent,
               shutdown => 2000,
               type => worker,
               modules => [erx_blk, erx_blk_virtio, erx_blk_sd]},
    Service = #{id => erx_blk_service,
                start => {erx_blk_service, start_link, []},
                restart => permanent,
                shutdown => 2000,
                type => worker,
                modules => [erx_blk_service]},
    {ok, {#{strategy => rest_for_one, intensity => 0, period => 1}, Owners ++ [Device, Service]}}.

%% The shared lines of the chosen record, each with the record and its index there; none
%% when no record is chosen, so that erx_blk:start_link/0 alone reports why.
line_owners({ok, Module, Spec}) -> erx_irq_line:owners([{Module, [Spec]}]);
line_owners(_None) -> [].
