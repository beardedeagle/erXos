%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_storage_sup).
-moduledoc """
The storage domain's supervisor (docs/design-stopgap.md, "littlefs in the storage domain").
Its children, all permanent under a restart intensity of 0, so the end of
any ends this supervisor and erx_storage, a permanent application, and so
the node and the storage domain:

* the block driver's supervisor, erx_blk_sup, first, so the block service
  holds the boot medium's windows before any child below starts; erx_blk is
  a library application, and this is where the storage domain starts the
  block driver;
* the mint of storage_ctl, the driver-control facet through which the system
  domain stops, starts or restarts the block driver under that supervisor
  (erx_driver_ctl). The domain service holds the mint until the domain ends;
* `/data`, littlefs on the block driver's data window (erx_storage_data). The
  domain service's restart mounts `/data` afresh;
* the `system` tree, the booted slot's system partition, served as
  `system_service` by its mint, which mounts it once on the block service's
  `system` window in its own process, so this supervisor's start waits for
  no mount (erx_storage_system:start_mint/0; docs/design-storage.md, "The
  `system` tree"). A boot whose block service names no `system` window
  starts no mint. The domain service's restart mounts the tree afresh;
* the `login_keys` tree, root's login keys from the record volume, served as
  `login_keys_service` by its mint, whose mount only starts the tree's holder,
  which reads the volume in a reader of its own, so neither this supervisor's
  start nor the mint waits for the medium (erx_storage_login_keys:start_mint/0;
  docs/design-ssh.md, "Root's login keys on the medium"). A boot whose block
  service names no `record_volume` window starts no mint, and a restart reads
  the medium again when `root` is next asked for.
""".
-behaviour(supervisor).

-export([start_link/0]).
-export([init/1]).

-spec start_link() -> supervisor:startlink_ret().
start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

-doc false.
init([]) ->
    %% The units this domain holds, by their manifest names, and their driver processes.
    Units = #{block => {erx_blk_sup, erx_blk}},
    Block = #{id => erx_blk_sup,
              start => {erx_blk_sup, start_link, []},
              restart => permanent,
              shutdown => infinity,
              type => supervisor,
              modules => [erx_blk_sup]},
    Control = #{id => storage_ctl,
                start => {erx_driver_ctl, start_mint, [storage_ctl, Units]},
                restart => permanent,
                shutdown => brutal_kill,
                type => worker,
                modules => [erx_driver_ctl]},
    Data = #{id => erx_storage_data,
             start => {erx_storage_data, start_link, []},
             restart => permanent,
             shutdown => infinity,
             type => supervisor,
             modules => [erx_storage_data]},
    System = #{id => system,
               start => {erx_storage_system, start_mint, []},
               restart => permanent,
               shutdown => brutal_kill,
               type => worker,
               modules => [erx_fs_mint, erx_storage_system]},
    LoginKeys = #{id => login_keys,
                  start => {erx_storage_login_keys, start_mint, []},
                  restart => permanent,
                  shutdown => brutal_kill,
                  type => worker,
                  modules => [erx_fs_mint, erx_storage_login_keys]},
    {ok, {#{strategy => one_for_one, intensity => 0, period => 1}, [Block, Control, Data, System, LoginKeys]}}.
