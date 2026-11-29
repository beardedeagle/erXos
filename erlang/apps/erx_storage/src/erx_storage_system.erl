%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_storage_system).
-moduledoc """
The `system` tree (docs/design-storage.md, "The `system` tree"): the read-only
`erx_fs` tree over the EROFS reader, `erx_erofs_tree` over `erx_erofs`, with
which the storage domain that serves `system` serves the booted slot's system
partition.

* **Mounting.** mount/1 mounts the image the `system` window holds, read-only
  on the booted slot's system partition (erx_blk_service), with the layout
  of this domain's `-erx_record system_image` record: the image from the
  partition's byte 0 and its dm-verity tree's offset, length, salt and root
  hash, which the domain library wrote from the manifest the booted boot
  image holds (docs/design-fiasco.md, "The booted slot"). mount/1 reads
  the record itself, through erx_device_record:system_image/0, and only
  the mint calls it; the module exports no mount, but mount/3, which
  takes the record's answer from its caller, to the EUnit cases compiled
  with `TEST`, so a call of either from any other module of the release
  fails with `undef`. So no caller can hand the mount a layout or a root
  hash, and only the mint mounts the tree: every block the
  reader parses, the directories included, matched the root hash the boot
  image pins before it is parsed (E1), and a partition changed under a
  rebuilt tree answers `eio`. A mount that serves its tree logs `serving the system
  tree`, so a boot shows it served one. A record that is absent or refused, an image the reader refuses,
  and an image whose `apps/` is not a directory leave a tree with no image
  (erx_erofs_tree:none/1); the reason goes to the log once.
* **Serving.** start_mint/0 starts the service's mint, erx_fs_mint, which
  mounts the tree once, in its own process, and starts each grant,
  `erx_fs:start_link(erx_erofs_tree, Tree, Rights)` with its facet row's
  rights, on the one tree mount/1 answers, which never changes, so a grant
  reads the image in its own processes and grants share nothing but the
  window. The tree roots at the partition's `apps/`: a node is an inode a
  walk below it answered, so no request reaches a file outside it (no walk
  names `..`). It serves directories and regular files, all the packer
  writes there; any other kind answers `enotsup`. There is no writing
  callback, so every grant of the tree, an `rw` one included, refuses each
  writing operation with `erofs` before any callback (F5).

Every answer is the reader's: an error it gives reaches the client as it
is, a block that did not match its tree as `eio`. A grant of a tree with no
image attaches, answers statfs and clunks, and answers every walk, getattr
and open `eio`, so it reaches no file.
""".

-export([start_mint/0, log/1]).

-ifdef(TEST).
-export([mount/3]).
-endif.

%% The tree's name, which attach's Aname names, and the directory of the partition
%% it roots at.
-define(TREE, <<"system">>).
-define(APPS, <<"apps">>).
%% What the packer writes under apps/, and so what the tree serves.
-define(KINDS, [directory, regular]).

-doc """
Starts the mint of `system_service`, `system`, linked to the caller
(erx_storage_sup). The mint mounts the tree once on the block service's
`system` window, in its own process once it has started, and hands each grantee an
erx_fs grant of that tree with its facet row's rights (erx_fs_mint). A
boot whose block service names no `system` window starts no mint.
""".
-spec start_mint() -> {ok, pid()} | ignore.
start_mint() ->
    case erx_blk_service:window(system) of
        {ok, Window} -> erx_fs_mint:start_link(system, erx_erofs_tree, fun() -> mount(Window) end);
        {error, _} -> ignore
    end.

-doc """
Mounts the image of the `system` window `Window` with the layout of this
domain's `system_image` record, logging to the kernel log.
""".
-spec mount(pid()) -> erx_erofs_tree:tree().
mount(Window) ->
    mount(Window, erx_device_record:system_image(), fun ?MODULE:log/1).

-doc """
Mounts the image of `Window` with `Record`, the layout of the `system_image`
record as erx_device_record:system_image/0 answers it, or answers a tree with
no image for a refused record, an image the reader refuses or one whose
`apps/` is not a directory, the reason handed to `Log`.
""".
-spec mount(pid(), erx_device_record:system_image(), fun((binary()) -> term())) -> erx_erofs_tree:tree().
mount(Window, Record, Log) ->
    case Record of
        {ok, Layout} ->
            mounted(mount_window(Window, Layout, Log), Log);
        {error, {bad_device_record, Reason}} ->
            _ = Log(iolist_to_binary(["no system tree: ", Reason])),
            erx_erofs_tree:none(?TREE)
    end.

%% The mount of the window's image, opened against Layout, its later diagnostics handed
%% to Log, or the error and its diagnostic.
mount_window(Window, Layout, Log) ->
    case erx_verity:open(Window, Layout) of
        {ok, Image} -> erx_erofs:mount(Image, Log);
        {error, eio} -> {error, eio, <<"no system tree: the image did not open">>}
    end.

mounted({ok, Fs}, Log) ->
    case erx_erofs_tree:new(?TREE, Fs, #{at => [?APPS], base => 0, kinds => ?KINDS}) of
        {ok, Tree} ->
            _ = Log(<<"serving the system tree">>),
            Tree;
        {error, _} ->
            _ = Log(<<"no system tree: the image has no apps directory">>),
            erx_erofs_tree:none(?TREE)
    end;
mounted({error, _Posix, Diagnostic}, Log) ->
    _ = Log(Diagnostic),
    erx_erofs_tree:none(?TREE).

%% The kernel log line of a refused mount or a failed operation, which runs in the
%% process that read the image: a fun of an exported function, so a reload of this
%% module leaves the tree's log working.
-doc false.
-spec log(binary()) -> term().
log(Diagnostic) ->
    erx_log:debug(["erx_storage_system: ", Diagnostic]).
