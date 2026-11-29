%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_f2fs_backend_littlefs).
-moduledoc """
littlefs as an erx_f2fs_interp backend, for the file-semantics corpus
(docs/design-f2fs.md, "Testing on the host"): erx_lfs, through its erx_fs
callbacks, over the littlefs NIF built for the host
(test/host/erx_f2fs_littlefs_test.rb), on a RAM window of the cell's
geometry that starts from lfs-format's volume for it, `lfs-GEOMETRY/data.lfs`
in the working directory, as installation writes it. A workload's handle
maps to erx_lfs's; one it never opened answers ebadf.

sync is sync(2): an fsync of every handle the client holds, since littlefs
commits every change to the tree as it makes it and a file's bytes at the
file's sync or close. remount closes every handle, which syncs it, and
mounts what the window holds afresh. The committed version is the count of
flushes the window served, where littlefs asked for its writes to be
durable, and the durable listing a fresh mount's of a copy of the window's
blocks.

littlefs's documented differences from the model are the corpus's own
(workload/1, trace/1 and view/1), so each is stated once, here.
""".
-behaviour(erx_f2fs_interp).

-export([start/1, request/2, committed/1, current/1, durable/1, stop/1]).
-export([workload/1, trace/1, view/1, window/2]).

-include("generated/erx_abi.hrl").

-define(SECTOR, 512).
%% A listing's reads, and a readdir's entries at a time.
-define(CHUNK, 65536).
-define(ENTRIES, 7).

%%% littlefs's documented differences

-doc """
Workload as littlefs can serve it: without its links and symlinks, which
littlefs does not keep and erx_lfs refuses with eperm (erx_lfs, and
docs/design-f2fs.md, "The interface"), so the rest of the workload is
judged.
""".
%%
%% A write is followed by an fsync of its handle: littlefs keeps a file's
%% unsynced bytes in the handle that wrote them, so another handle, and a
%% listing, reads the file as its last sync left it.
-spec workload([erx_f2fs_model:op()]) -> [erx_f2fs_model:op()].
workload(Ops) ->
    lists:flatmap(fun({link, _, _}) -> [];
                     ({symlink, _, _}) -> [];
                     ({write, H, _, _} = Op) -> [Op, {fsync, H}];
                     (Op) -> [Op]
                  end, Ops).

-doc """
Trace as the model judges littlefs: the durable listings only where every
file is synced, at sync and at remount, since littlefs commits a file's
bytes at that file's own sync where the model commits the whole tree at
every fsync.
""".
-spec trace(erx_f2fs_interp:trace()) -> erx_f2fs_interp:trace().
trace(#{events := Events} = Trace) ->
    Trace#{events := [case Op =:= sync orelse Op =:= remount of
                          true -> Event;
                          false -> maps:remove(durable, Event)
                      end || #{op := Op} = Event <- Events]}.

-doc """
Listing as littlefs keeps it, the view erx_f2fs_interp:check/2 compares
the model's and littlefs's listings through: no modes, since littlefs keeps
none and erx_lfs shows files as 0644 and directories as 0755, and no
directory's link count, which erx_lfs shows as 2.
""".
-spec view(erx_f2fs_listing:listing()) -> erx_f2fs_listing:listing().
view(Listing) ->
    [case Attributes of
         #{kind := directory} -> {Path, maps:without([mode, links], Attributes)};
         #{} -> {Path, maps:remove(mode, Attributes)};
         _ -> Entry
     end || {Path, Attributes} = Entry <- Listing].

%%% The backend

start(Geometry) ->
    Sectors = erx_f2fs_workload:geometry_sectors(Geometry),
    {ok, Image} = file:read_file(filename:join("lfs-" ++ atom_to_list(Geometry), "data.lfs")),
    Window = spawn_link(fun() -> window(Sectors, {sectors(Image), 0}) end),
    {mounted(#{window => Window, handles => #{}}),
     crypto:hash(sha256, <<Sectors:64, Image/binary>>)}.

committed(#{window := Window}) ->
    {_Sectors, _Disk, Flushes} = window_state(Window),
    Flushes.

current(#{fs := Fs}) -> listing(Fs).

durable(#{window := Window}) ->
    {Sectors, Disk, _Flushes} = window_state(Window),
    Copy = spawn_link(fun() -> window(Sectors, {Disk, 0}) end),
    #{owner := Owner, fs := Fs} = mounted(#{window => Copy}),
    Listing = listing(Fs),
    ended(Owner),
    ended(Copy),
    Listing.

stop(#{owner := Owner, window := Window}) ->
    ended(Owner),
    ended(Window),
    ok.

%% State with an owner of its own over its window, mounted: each owner is
%% registered under a name no earlier one took.
mounted(#{window := Window} = State) ->
    ok = erx_fs_version:init(),
    Name = list_to_atom("erx_f2fs_lfs_" ++ integer_to_list(erlang:unique_integer([positive]))),
    {ok, Owner} = erx_lfs:start_link({window, Window}, Name),
    {ok, Fs} = erx_lfs:init({Name, <<"/">>, #{}}),
    State#{owner => Owner, fs => Fs}.

ended(Pid) ->
    unlink(Pid),
    exit(Pid, kill).

%%% Requests

request({create, H, Path, Mode}, #{fs := Fs, handles := Handles} = State) ->
    maybe
        {ok, Dir, Name} ?= parent(Fs, Path),
        {ok, _Node, _Qid, Handle} ?= erx_lfs:make(Dir, Name, {file, Mode, ?ERX_P9_O_RDWR bor ?ERX_P9_O_EXCL}, Fs),
        {ok, State#{handles := Handles#{H => Handle}}}
    else
        Error -> {Error, State}
    end;
request({open, H, Path, Access}, #{fs := Fs, handles := Handles} = State) ->
    Flags = #{read => 0, write => ?ERX_P9_O_WRONLY, read_write => ?ERX_P9_O_RDWR,
              append => ?ERX_P9_O_WRONLY bor ?ERX_P9_O_APPEND},
    maybe
        {ok, Node} ?= walked(Fs, Path),
        {ok, Handle} ?= erx_lfs:open(Node, maps:get(Access, Flags), Fs),
        {ok, State#{handles := Handles#{H => Handle}}}
    else
        Error -> {Error, State}
    end;
request({close, H}, #{fs := Fs, handles := Handles} = State) ->
    {by_handle(H, State, fun(Handle) -> erx_lfs:clunk(Handle, Fs) end), State#{handles := maps:remove(H, Handles)}};
request({read, H, Offset, Count}, #{fs := Fs} = State) ->
    {by_handle(H, State, fun(Handle) -> read(Handle, Offset, Count, <<>>, Fs) end), State};
request({write, H, Offset, Bytes}, #{fs := Fs} = State) ->
    {by_handle(H, State, fun(Handle) -> written(Handle, Offset, Bytes, 0, Fs) end), State};
request({fsync, H}, #{fs := Fs} = State) ->
    {by_handle(H, State, fun(Handle) -> erx_lfs:fsync(Handle, Fs) end), State};
request({truncate, Path, Size}, State) ->
    {setattr(State, Path, #{valid => ?ERX_P9_SETATTR_VALID_SIZE, size => Size}), State};
request({chmod, Path, Mode}, State) ->
    {setattr(State, Path, #{valid => ?ERX_P9_SETATTR_VALID_MODE, mode => Mode}), State};
request({mkdir, Path, Mode}, State) ->
    {made(State, Path, {directory, Mode, self()}), State};
request({symlink, Target, Path}, State) ->
    {made(State, Path, {symlink, Target}), State};
request({link, Existing, Path}, #{fs := Fs} = State) ->
    case walked(Fs, Existing) of
        {ok, Node} -> {made(State, Path, {link, Node}), State};
        Error -> {Error, State}
    end;
request({unlink, Path}, State) ->
    {unlinked(State, Path, file), State};
request({rmdir, Path}, State) ->
    {unlinked(State, Path, directory), State};
request({rename, From, To}, #{fs := Fs} = State) ->
    maybe
        {ok, Dir, Name} ?= parent(Fs, From),
        {ok, NewDir, NewName} ?= parent(Fs, To),
        {erx_lfs:rename(Dir, Name, NewDir, NewName, Fs), State}
    else
        Error -> {Error, State}
    end;
request(sync, #{fs := Fs, handles := Handles} = State) ->
    {lists:foldl(fun(Handle, ok) -> erx_lfs:fsync(Handle, Fs);
                    (_Handle, Error) -> Error
                 end, ok, maps:values(Handles)), State};
request(remount, #{fs := Fs, handles := Handles, owner := Owner} = State) ->
    Reply = lists:foldl(fun(Handle, ok) -> erx_lfs:clunk(Handle, Fs);
                           (Handle, Error) -> erx_lfs:clunk(Handle, Fs), Error
                        end, ok, maps:values(Handles)),
    ended(Owner),
    {Reply, mounted(State#{handles := #{}})}.

by_handle(H, #{handles := Handles}, Fun) ->
    case Handles of
        #{H := Handle} -> Fun(Handle);
        #{} -> {error, ebadf}
    end.

%% Bytes written from Offset as a POSIX client writes them through a grant:
%% a 9P write carries at most a message's bytes, so at most the NIF's
%% ERX_LFS_IO_MAX go in one write, a short answer is followed by a write of
%% the rest, and a failure after some bytes is their count, as write(2)
%% answers it.
written(Handle, Offset, Bytes, Done, Fs) ->
    case erx_lfs:write(Handle, Offset, binary:part(Bytes, 0, min(byte_size(Bytes), ?CHUNK)), Fs) of
        {ok, Count, _At} when Count > 0, Count < byte_size(Bytes) ->
            written(Handle, Offset + Count, binary:part(Bytes, Count, byte_size(Bytes) - Count), Done + Count, Fs);
        {ok, Count, _At} -> {ok, Done + Count};
        _Error when Done > 0 -> {ok, Done};
        Error -> Error
    end.

%% Count bytes read from Offset as a grant reaches erx_lfs: a 9P read carries
%% at most a message's bytes, so a longer one is read as reads of at most
%% the NIF's ERX_LFS_IO_MAX, until one answers short or fails.
read(_Handle, _Offset, 0, Read, _Fs) when Read =/= <<>> ->
    {ok, Read};
read(Handle, Offset, Count, Read, Fs) ->
    case erx_lfs:read(Handle, Offset, min(Count, ?CHUNK), Fs) of
        {ok, Bytes} when byte_size(Bytes) =:= min(Count, ?CHUNK) ->
            read(Handle, Offset + byte_size(Bytes), Count - byte_size(Bytes), <<Read/binary, Bytes/binary>>, Fs);
        {ok, Bytes} -> {ok, <<Read/binary, Bytes/binary>>};
        Error when Read =:= <<>> -> Error;
        _Error -> {ok, Read}
    end.

%% The node Path names, walked from the root.
walked(Fs, Path) ->
    {ok, _Tree, Root, _Qid} = erx_lfs:root(Fs),
    lists:foldl(fun(Name, {ok, Node}) ->
                        case erx_lfs:walk(Node, Name, Fs) of
                            {ok, Child, _Qid1} -> {ok, Child};
                            {error, _} = Error -> Error
                        end;
                   (_Name, Error) ->
                        Error
                end, {ok, Root}, Path).

parent(Fs, Path) ->
    {Dirs, [Name]} = lists:split(length(Path) - 1, Path),
    case walked(Fs, Dirs) of
        {ok, Dir} -> {ok, Dir, Name};
        Error -> Error
    end.

setattr(#{fs := Fs}, Path, Changes) ->
    case walked(Fs, Path) of
        {ok, Node} -> erx_lfs:setattr({node, Node}, Changes, Fs);
        Error -> Error
    end.

made(#{fs := Fs}, Path, What) ->
    maybe
        {ok, Dir, Name} ?= parent(Fs, Path),
        {ok, _Node, _Qid} ?= erx_lfs:make(Dir, Name, What, Fs),
        ok
    end.

unlinked(#{fs := Fs}, Path, Kind) ->
    case parent(Fs, Path) of
        {ok, Dir, Name} -> erx_lfs:unlink(Dir, Name, Kind, Fs);
        Error -> Error
    end.

%%% Listings

%% The tree Fs serves as a listing comparable to the model's.
listing(Fs) ->
    Walked = fun(Path, Then) ->
                     maybe
                         {ok, Node} ?= walked(Fs, Path),
                         Then(Node)
                     end
             end,
    Reader = #{list => fun(Path) -> Walked(Path, fun(Node) -> names(Fs, Node) end) end,
               stat => fun(Path) -> Walked(Path, fun(Node) -> stat(Fs, Node) end) end,
               sha256 => fun(Path) ->
                                 Walked(Path, fun(Node) ->
                                                      erx_f2fs_listing:sha256_of(fun(Fun, Acc) -> folded(Fs, Node, Fun, Acc) end)
                                              end)
                         end,
               read_link => fun(_Path) -> {error, einval} end},
    erx_f2fs_model:comparable(erx_f2fs_listing:of_tree(Reader)).

stat(Fs, Node) ->
    case erx_lfs:getattr(Node, Fs) of
        {ok, #{mode := Mode, nlink := Links, size := Size, qid := {_, _, QidPath}}} ->
            Kind = case Mode band ?ERX_P9_S_IFMT of
                       ?ERX_P9_S_IFDIR -> directory;
                       ?ERX_P9_S_IFREG -> regular
                   end,
            {ok, #{kind => Kind, mode => Mode band 8#7777, links => Links, inode => QidPath, size => Size}};
        Error ->
            Error
    end.

%% Every name of directory Node, "." and ".." left out.
names(Fs, Node) ->
    {ok, Handle} = erx_lfs:open(Node, 0, Fs),
    Names = names(Fs, Handle, 0, []),
    ok = erx_lfs:clunk(Handle, Fs),
    Names.

names(Fs, Handle, Offset, Names) ->
    case erx_lfs:readdir(Handle, Offset, ?ENTRIES, Fs) of
        {ok, []} -> {ok, [Name || Name <- lists:reverse(Names), Name =/= <<".">>, Name =/= <<"..">>]};
        {ok, Entries} -> names(Fs, Handle, element(2, lists:last(Entries)), lists:reverse([N || {_, _, _, N} <- Entries], Names));
        Error -> Error
    end.

%% Fun folded over a file's bytes, read until littlefs answers none.
folded(Fs, Node, Fun, Acc) ->
    maybe
        {ok, Handle} ?= erx_lfs:open(Node, 0, Fs),
        Folded = folded(Fs, Handle, 0, Fun, Acc),
        ok = erx_lfs:clunk(Handle, Fs),
        Folded
    end.

folded(Fs, Handle, Offset, Fun, Acc) ->
    case erx_lfs:read(Handle, Offset, ?CHUNK, Fs) of
        {ok, <<>>} -> {ok, Acc};
        {ok, Bytes} -> folded(Fs, Handle, Offset + byte_size(Bytes), Fun, Fun(Bytes, Acc));
        Error -> Error
    end.

%%% The window

%% A RAM window over Sectors sectors, as erx_blk_window answers erx_lfs:
%% Disk maps each sector written to its bytes, every other reads as zeros,
%% and every flush is counted.
-doc false.
window(Sectors, {Disk, Flushes}) ->
    receive
        {'$gen_call', From, Request} ->
            {Reply, Disk1, Flushes1} = served(Request, Sectors, Disk, Flushes),
            gen_server:reply(From, Reply),
            window(Sectors, {Disk1, Flushes1});
        {state, Pid} ->
            Pid ! {self(), Sectors, Disk, Flushes},
            window(Sectors, {Disk, Flushes})
    end.

served(info, Sectors, Disk, Flushes) ->
    {{ok, #{role => data, sectors => Sectors}}, Disk, Flushes};
served(flush, _Sectors, Disk, Flushes) ->
    {ok, Disk, Flushes + 1};
served({read, Sector, Count}, _Sectors, Disk, Flushes) ->
    {{ok, << <<(maps:get(S, Disk, <<0:(?SECTOR * 8)>>))/binary>> || S <- lists:seq(Sector, Sector + Count - 1) >>},
     Disk, Flushes};
served({write, Sector, Bytes}, _Sectors, Disk, Flushes) ->
    {ok, maps:merge(Disk, sectors(Bytes, Sector)), Flushes}.

sectors(Bytes) -> sectors(Bytes, 0).

sectors(Bytes, First) ->
    maps:from_list([{First + I, binary:part(Bytes, I * ?SECTOR, ?SECTOR)} || I <- lists:seq(0, byte_size(Bytes) div ?SECTOR - 1)]).

%% The window's sectors, blocks and flushes.
window_state(Window) ->
    Window ! {state, self()},
    receive {Window, Sectors, Disk, Flushes} -> {Sectors, Disk, Flushes} end.
