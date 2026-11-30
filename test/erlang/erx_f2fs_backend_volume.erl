%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_f2fs_backend_volume).
-moduledoc """
erXos's F2FS as an erx_f2fs_interp backend: a read-write volume, through
erx_f2fs's callbacks, over a fresh medium erXos formats at the cell's
geometry, behind erx_blk_window and the volume tests' recording device
(erx_f2fs_volume_tests). A workload's handle maps to the volume's; one the
volume never opened answers ebadf, so a backend that refused an open the
model allowed fails at that reply and not after it. Every request goes
through request/2, which forgets, once the request ends, every node the
volume records as walked or made by this grant, as a 9P client clunks the
fids it walked: the walks are read from the volume, not from the clauses,
so no clause can leave one behind, only a workload's open handles hold its
files, and an unlinked file none holds is freed. sync is an fsync of
the root, remount an unmount and a fresh mount of what the device holds.
The committed version is the checkpoint version a mount of the device's
medium reads, and the durable listing a read-only volume's of it.
journal/1 answers the medium the backend started on and every write and
flush its devices served since, across remounts, for the power-cut
harness (erx_f2fs_harness).
""".
-behaviour(erx_f2fs_interp).

-export([start/1, request/2, committed/1, current/1, durable/1, stop/1]).
-export([journal/1, listing/1]).

-include("generated/erx_abi.hrl").

%% A listing hashes every byte of a file: a bound past any file a workload
%% makes.
-define(WHOLE_FILE, (1 bsl 40)).

start(Geometry) ->
    Medium = erx_f2fs_volume_tests:fresh(erx_f2fs_workload:geometry_sectors(Geometry)),
    {Volume, Device} = erx_f2fs_volume_tests:start_on(Medium, read_write),
    {#{volume => Volume, device => Device, handles => #{}, origin => Medium, earlier => []},
     image_sha256(Medium)}.

-doc """
The medium the backend started on and the journal of every write and flush
served since, in order, through every device a remount started.
""".
-spec journal(map()) -> {term(), [term()]}.
journal(#{device := Device, origin := Origin, earlier := Earlier}) ->
    {_Medium, Journal} = gen_server:call(Device, journal),
    {Origin, Earlier ++ Journal}.

%% The SHA-256 of a medium's image: its size and its nonzero blocks in
%% address order.
image_sha256({Partition, Blocks}) ->
    crypto:hash(sha256, [<<Partition:64>> | [[<<A:64>>, B] || {A, B} <- lists:sort(maps:to_list(Blocks))]]).

committed(#{device := Device}) ->
    {Medium, _Journal} = gen_server:call(Device, journal),
    erx_f2fs_volume_tests:version(Medium).

current(#{volume := Volume}) -> listing(Volume).

durable(#{device := Device}) ->
    {Medium, _Journal} = gen_server:call(Device, journal),
    {Volume, Reader} = erx_f2fs_volume_tests:start_on(Medium, read_only),
    Listing = listing(Volume),
    erx_f2fs_volume_tests:stop(Volume),
    unlink(Reader),
    exit(Reader, kill),
    Listing.

stop(#{volume := Volume, device := Device}) ->
    erx_f2fs_volume_tests:stop(Volume),
    unlink(Device),
    exit(Device, kill),
    ok.

-doc """
Volume's tree as a listing comparable to the model's, read by a process of
its own: the reader's walks and directory opens are that grant's holds,
which its end releases, so a listing keeps no file of the workload's.
""".
-spec listing(pid()) -> erx_f2fs_listing:listing().
listing(Volume) ->
    Read = fun() -> erx_f2fs_listing:of_tree(erx_f2fs_volume_tests:volume_reader(Volume, ?WHOLE_FILE)) end,
    {Reader, Ref} = spawn_monitor(fun() -> exit({listed, Read()}) end),
    receive
        {'DOWN', Ref, process, Reader, {listed, Listing}} -> erx_f2fs_model:comparable(Listing);
        {'DOWN', Ref, process, Reader, Reason} -> error({listing, Reason})
    end.

%%% Requests

%% Request served, then every walk hold this grant has on the volume
%% released: what any clause walked or made, by whatever route. The forgets
%% are casts, which the volume handles before the grant's next call. The
%% backend holds no node between requests, so every walk hold is the request's.
request(Request, Side) ->
    {_Reply, #{volume := Volume}} = Answer = served(Request, Side),
    Core = maps:get(core, sys:get_state(Volume, infinity)),
    lists:foreach(fun(Node) -> ok = erx_f2fs:forget(Node, Volume) end, erx_f2fs_core:walked(Core, self())),
    Answer.

served({create, H, Path, Mode}, #{volume := Volume} = Side) ->
    What = {file, Mode, ?ERX_P9_O_RDWR bor ?ERX_P9_O_EXCL},
    opened(H, in_parent(Side, Path, fun(Dir, Name) -> made_in(Volume, Dir, Name, What) end), Side);
served({open, H, Path, Access}, #{volume := Volume} = Side) ->
    Flags = #{read => 0, write => ?ERX_P9_O_WRONLY, read_write => ?ERX_P9_O_RDWR,
              append => ?ERX_P9_O_WRONLY bor ?ERX_P9_O_APPEND},
    opened(H, at(Side, Path, fun(Node) -> erx_f2fs:open(Node, maps:get(Access, Flags), Volume) end), Side);
served({close, H}, #{volume := Volume, handles := Handles} = Side) ->
    {by_handle(H, Side, fun(Handle) -> erx_f2fs:clunk(Handle, Volume) end),
     Side#{handles := maps:remove(H, Handles)}};
served({read, H, Offset, Count}, #{volume := Volume} = Side) ->
    {by_handle(H, Side, fun(Handle) -> erx_f2fs:read(Handle, Offset, Count, Volume) end), Side};
served({write, H, Offset, Bytes}, #{volume := Volume} = Side) ->
    {by_handle(H, Side, fun(Handle) -> written(Handle, Offset, Bytes, 0, Volume) end), Side};
served({fsync, H}, #{volume := Volume} = Side) ->
    {by_handle(H, Side, fun(Handle) -> erx_f2fs:fsync(Handle, Volume) end), Side};
served({truncate, Path, Size}, Side) ->
    {setattr(Side, Path, #{size => Size}), Side};
served({chmod, Path, Mode}, Side) ->
    {setattr(Side, Path, #{mode => Mode}), Side};
served({mkdir, Path, Mode}, Side) ->
    {made(Side, Path, {directory, Mode, self()}), Side};
served({symlink, Target, Path}, Side) ->
    {made(Side, Path, {symlink, Target}), Side};
served({link, Existing, Path}, Side) ->
    {at(Side, Existing, fun(Node) -> made(Side, Path, {link, Node}) end), Side};
served({unlink, Path}, Side) ->
    {unlinked(Side, Path, file), Side};
served({rmdir, Path}, Side) ->
    {unlinked(Side, Path, directory), Side};
served({rename, From, To}, #{volume := Volume} = Side) ->
    {in_parent(Side, From,
               fun(Dir, Name) ->
                       in_parent(Side, To, fun(NewDir, NewName) ->
                                                   erx_f2fs:rename(Dir, Name, NewDir, NewName, Volume)
                                           end)
               end), Side};
served(sync, #{volume := Volume} = Side) ->
    {ok, Handle} = erx_f2fs:open(erx_f2fs_volume_tests:root_of(Volume), 0, Volume),
    Reply = erx_f2fs:fsync(Handle, Volume),
    ok = erx_f2fs:clunk(Handle, Volume),
    {Reply, Side};
served(remount, #{volume := Volume, device := Device, earlier := Earlier} = Side) ->
    Reply = erx_f2fs_volume:unmount(Volume),
    {Medium, Journal} = gen_server:call(Device, journal),
    erx_f2fs_volume_tests:stop(Volume),
    unlink(Device),
    exit(Device, kill),
    {Volume1, Device1} = erx_f2fs_volume_tests:start_on(Medium, read_write),
    {Reply, Side#{volume := Volume1, device := Device1, handles := #{}, earlier := Earlier ++ Journal}}.

%% Fun of the volume's handle for workload handle H, or ebadf for a handle
%% the volume does not hold.
by_handle(H, #{handles := Handles}, Fun) ->
    case Handles of
        #{H := Handle} -> Fun(Handle);
        #{} -> {error, ebadf}
    end.

%% Bytes written from Offset as a POSIX client writes them: the volume
%% answers a write past 64 blocks short ("Writes"), and the client writes
%% the rest as a write of its own, until every byte is written or a write
%% fails. Done counts the bytes written before; a failure after some is
%% their count, as write(2) answers it.
written(Handle, Offset, Bytes, Done, Volume) ->
    case erx_f2fs:write(Handle, Offset, Bytes, Volume) of
        {ok, Count, _At} when Count > 0, Count < byte_size(Bytes) ->
            written(Handle, Offset + Count, binary:part(Bytes, Count, byte_size(Bytes) - Count), Done + Count, Volume);
        {ok, Count, _At} ->
            {ok, Done + Count};
        _Error when Done > 0 ->
            {ok, Done};
        Error ->
            Error
    end.

%% Side with workload handle H for the volume's handle an open or a file
%% make answered, or Side and the request's error.
opened(H, {ok, Handle}, #{handles := Handles} = Side) -> {ok, Side#{handles := Handles#{H => Handle}}};
opened(_H, Error, Side) -> {Error, Side}.

%% Fun's answer for the node Path names, walked from the root, or the
%% walk's error.
at(#{volume := Volume}, Path, Fun) ->
    case reached(erx_f2fs_volume_tests:root_of(Volume), Path, Volume) of
        {ok, Node} -> Fun(Node);
        {error, _} = Error -> Error
    end.

%% {ok, Node} for the node Names walk to from Dir, or the first walk's
%% error.
reached(Dir, [], _Volume) ->
    {ok, Dir};
reached(Dir, [Name | Rest], Volume) ->
    case erx_f2fs:walk(Dir, Name, Volume) of
        {ok, Child, _Qid} -> reached(Child, Rest, Volume);
        {error, _} = Error -> Error
    end.

%% Fun's answer for Path's parent directory node and its last name.
in_parent(Side, Path, Fun) ->
    {Dirs, [Name]} = lists:split(length(Path) - 1, Path),
    at(Side, Dirs, fun(Dir) -> Fun(Dir, Name) end).

setattr(#{volume := Volume} = Side, Path, Changes) ->
    at(Side, Path, fun(Node) -> erx_f2fs_volume:call(Volume, {setattr, {{node, Node}, Changes}}) end).

%% Path made as What, a directory, symlink or link: ok, or its error.
made(#{volume := Volume} = Side, Path, What) ->
    in_parent(Side, Path, fun(Dir, Name) -> made_in(Volume, Dir, Name, What) end).

%% Name made in Dir as What: ok, or {ok, Handle} for a file make's handle,
%% which holds the file until its clunk, or the make's error.
made_in(Volume, Dir, Name, What) ->
    case erx_f2fs:make(Dir, Name, What, Volume) of
        {ok, _Node, _Qid} ->
            ok;
        {ok, _Node, _Qid, Handle} ->
            {ok, Handle};
        {error, _} = Error ->
            Error
    end.

unlinked(#{volume := Volume} = Side, Path, Kind) ->
    in_parent(Side, Path, fun(Dir, Name) -> erx_f2fs:unlink(Dir, Name, Kind, Volume) end).
