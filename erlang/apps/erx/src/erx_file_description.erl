%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_file_description).
-moduledoc """
An open-file description of a native program's file
(docs/design-programs.md, "Descriptors and files"): a session process
that opens one file for the program's handler and owns it, the file's
offset and status flags with it, and serves the handler's reads, writes,
seeks, getattrs, fsyncs, ftruncates, fchmods and clunk on it one at a
time, in the order sent, so a seek's reading of the offset and its move
are one step, as FreeBSD's foffset_lock makes them.

The open resolves the program's path over the program's narrowed
namespace from its working directory, with 9P2000.L's open flags and
create mode as the program gave them (prim_file:erx_open_at/5). Every
answer goes to the handler as a message naming the request's reply slot:
`{erx_file_opened, Slot, {ok, Description} | {error, Errno}}` for the
open, and `{erx_file_done, Slot, Answer}` for a read (`{ok, Bytes}`,
`eof` or `{error, Errno}`), a write (`ok` or `{error, Errno}`), each
also at an offset of its own (pread and pwrite), which moves none, a
seek (`{ok, Offset}` or `{error, Errno}`), a getattr (`{ok, #file_info{}}`
with posix times, or `{error, Errno}`), an fsync, an ftruncate or an fchmod
(`ok` or `{error, Errno}`, prim_file:erx_open_call/2) and the clunk (`ok` or
`{error, Errno}`), after which the description ends.

A path call (mkdir, unlinkat, renameat, stat, access, chmod or truncate)
holds no file: a process of the same kind runs it once over the program's namespace from its
working directory (prim_file:erx_call_at/3), answers
`{erx_file_done, Slot, Answer}` (`ok`, a stat's `{ok, #file_info{}}` with
posix times, or `{error, Errno}`) and ends, so the handler goes on serving
the program's other slots while the server answers.

The handler starts it linked, so a crash of the description, a fault of
the session's own code, ends the handler and with it the program. The
description traps exits, so the handler's end, however it comes, closes
the file.
""".

-export([table/0, open/6, read/3, write/3, pread/4, pwrite/4, seek/4, getattr/2, open_call/3, clunk/2,
         path_call/4]).
-export_type([path_call/0, open_call/0]).

-type path_call() :: {mkdir, binary(), 0..8#7777} | {unlinkat, binary(), non_neg_integer()}
                   | {renameat, binary(), binary()} | {stat, binary(), follow | nofollow}
                   | {access, binary(), 0..7, follow | nofollow}
                   | {chmod, binary(), 0..8#7777, follow | nofollow}
                   | {truncate, binary(), non_neg_integer()}.
-type open_call() :: fsync | {ftruncate, non_neg_integer()} | {fchmod, 0..8#7777}.

-include_lib("kernel/include/file.hrl").

-doc """
The namespace a starter hands its program, before any narrowing: the
runtime's mounts as they stand now (prim_file:erx_mounts/0). A facet's
mount names the facet, never a pid, so each open reaches the grant the
facet registry holds then, less every display's facet
(erx_facets:program_table/1).
""".
-spec table() -> erx_path:table().
table() ->
    prim_file:erx_mounts().

-doc """
Starts a description that opens `Path` for the calling handler, with the
open's reply slot `Slot`, the program's `Flags` and `Mode` (`none` for an
`lopen`), over `Table` from `Cwd`; its answer follows as a message.
`Table` is the program's table as the handler resolved it for this open,
each facet's grant in place and no display's facet
(erx_facets:program_table/1).
""".
-spec open(non_neg_integer(), binary(), non_neg_integer(), none | non_neg_integer(),
           erx_path:table(), erx_path:place()) -> pid().
open(Slot, Path, Flags, Mode, Table, Cwd) ->
    Handler = self(),
    spawn_link(fun() -> init(Handler, Slot, Path, Flags, Mode, Table, Cwd) end).

-doc "Reads at most `Count` bytes at the description's offset, for reply slot `Slot`.".
-spec read(pid(), non_neg_integer(), pos_integer()) -> ok.
read(Description, Slot, Count) ->
    Description ! {read, Slot, Count},
    ok.

-doc "Writes `Bytes` at the description's offset, for reply slot `Slot`.".
-spec write(pid(), non_neg_integer(), binary()) -> ok.
write(Description, Slot, Bytes) ->
    Description ! {write, Slot, Bytes},
    ok.

-doc "Reads at most `Count` bytes at `Offset`, leaving the description's offset, for reply slot `Slot`.".
-spec pread(pid(), non_neg_integer(), non_neg_integer(), pos_integer()) -> ok.
pread(Description, Slot, Offset, Count) ->
    Description ! {pread, Slot, Offset, Count},
    ok.

-doc "Writes `Bytes` at `Offset`, leaving the description's offset, for reply slot `Slot`.".
-spec pwrite(pid(), non_neg_integer(), non_neg_integer(), binary()) -> ok.
pwrite(Description, Slot, Offset, Bytes) ->
    Description ! {pwrite, Slot, Offset, Bytes},
    ok.

-doc """
Moves the description's offset by `Offset` from the file's start, the
offset or the file's end (`Whence` `bof`, `cur` or `eof`), as FreeBSD's
lseek moves a regular file's (file:position/2, whose backends follow
erx_file_remote:seek_to/2), for
reply slot `Slot`; a refused move leaves the offset where it was.
""".
-spec seek(pid(), non_neg_integer(), integer(), bof | cur | eof) -> ok.
seek(Description, Slot, Offset, Whence) ->
    Description ! {seek, Slot, Offset, Whence},
    ok.

-doc "The file's attributes, its times in whole POSIX seconds, for reply slot `Slot`.".
-spec getattr(pid(), non_neg_integer()) -> ok.
getattr(Description, Slot) ->
    Description ! {getattr, Slot},
    ok.

-doc "An fsync, ftruncate or fchmod of the file (prim_file:erx_open_call/2), for reply slot `Slot`.".
-spec open_call(pid(), non_neg_integer(), open_call()) -> ok.
open_call(Description, Slot, Op) ->
    Description ! {open_call, Slot, Op},
    ok.

-doc "Closes the file once the requests sent before are answered, for reply slot `Slot`.".
-spec clunk(pid(), non_neg_integer()) -> ok.
clunk(Description, Slot) ->
    Description ! {clunk, Slot},
    ok.

-doc """
Runs `Call` for the calling handler over `Table` from `Cwd`, for reply slot
`Slot`; its answer follows as a message and the process ends.
""".
-spec path_call(non_neg_integer(), path_call(), erx_path:table(), erx_path:place()) -> pid().
path_call(Slot, Call, Table, Cwd) ->
    Handler = self(),
    spawn_link(fun() -> Handler ! {erx_file_done, Slot, prim_file:erx_call_at(Call, Table, Cwd)} end).

init(Handler, Slot, Path, Flags, Mode, Table, Cwd) ->
    process_flag(trap_exit, true),
    case prim_file:erx_open_at(Path, Flags, Mode, Table, Cwd) of
        {ok, File} ->
            Handler ! {erx_file_opened, Slot, {ok, self()}},
            serve(Handler, File);
        {error, Errno} ->
            Handler ! {erx_file_opened, Slot, {error, Errno}}
    end.

serve(Handler, File) ->
    receive
        {read, Slot, Count} ->
            Handler ! {erx_file_done, Slot, file:read(File, Count)},
            serve(Handler, File);
        {write, Slot, Bytes} ->
            Handler ! {erx_file_done, Slot, file:write(File, Bytes)},
            serve(Handler, File);
        {pread, Slot, Offset, Count} ->
            Handler ! {erx_file_done, Slot, file:pread(File, Offset, Count)},
            serve(Handler, File);
        {pwrite, Slot, Offset, Bytes} ->
            Handler ! {erx_file_done, Slot, file:pwrite(File, Offset, Bytes)},
            serve(Handler, File);
        {seek, Slot, Offset, Whence} ->
            Handler ! {erx_file_done, Slot, file:position(File, {Whence, Offset})},
            serve(Handler, File);
        {getattr, Slot} ->
            Handler ! {erx_file_done, Slot, file:read_file_info(File, [{time, posix}])},
            serve(Handler, File);
        {open_call, Slot, Op} ->
            Handler ! {erx_file_done, Slot, prim_file:erx_open_call(File, Op)},
            serve(Handler, File);
        {clunk, Slot} ->
            Handler ! {erx_file_done, Slot, file:close(File)};
        {'EXIT', Handler, _} ->
            _ = file:close(File)
    end.

