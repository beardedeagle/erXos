%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_media_blocks).
-moduledoc """
The block source of a drive's EROFS volume (docs/design-drives.md, "EROFS,
unauthenticated"): the function `erx_erofs:mount_source/2` reads an image
through, over one volume of a medium.

source/3 takes the medium's own read, a function from a sector of the medium,
not of the volume, and a count of sectors to their bytes (never the volume's
read, which places its sectors already, so they would be placed twice), the volume, an entry erx_media_table:read/2
answered, and the most sectors one read of the medium may ask for. The source
it answers reads the image's 4 KiB blocks, block B being the volume's eight
sectors from 8B, each run placed by erx_media_table:place/3, so no read reaches a
sector outside the volume. It takes 1 to `ERX_VERITY_READ_BLOCKS_MAX` blocks a
call, the hash-checking reader's bound, and reads them in runs of at most the
medium's limit. Every failure, a request outside the bound or the volume, a read
that answers anything but its sectors' bytes, and an answer of another length,
answers `{error, eio}`, as the hash-checking reader answers. There is no hash,
since nothing a drive carries could authenticate it, and every byte the source
answers is untrusted, for the decoder to check.
""".

-export([source/3]).
-export_type([read/0]).

-include("generated/erx_abi.hrl").

-define(SECTOR, ?ERX_MBR_SECTOR_SIZE).
-define(BLOCK, ?ERX_EROFS_BLOCK_SIZE).
%% The volume's sectors in one image block.
-define(SECTORS, (?BLOCK div ?SECTOR)).

-doc "A read of the medium: Count sectors from the medium's sector Lba, or why not.".
-type read() :: fun((non_neg_integer(), pos_integer()) -> {ok, binary()} | {error, term()}).

-doc """
The block source of Volume over the medium's Read, each read of the medium at
most RunMax sectors.
""".
-spec source(read(), erx_media_table:volume(), pos_integer()) -> erx_erofs:source().
source(Read, #{first := _, length := _} = Volume, RunMax)
  when is_function(Read, 2), is_integer(RunMax), RunMax >= 1 ->
    fun(First, Count) -> blocks(Read, Volume, RunMax, First, Count) end.

blocks(Read, Volume, RunMax, First, Count)
  when is_integer(First), First >= 0, is_integer(Count), Count >= 1, Count =< ?ERX_VERITY_READ_BLOCKS_MAX ->
    case erx_media_table:place(Volume, First * ?SECTORS, Count * ?SECTORS) of
        {ok, Lba} -> runs(Read, Lba, Count * ?SECTORS, RunMax, []);
        {error, erange} -> {error, eio}
    end;
blocks(_Read, _Volume, _RunMax, _First, _Count) ->
    {error, eio}.

%% Sectors sectors from Lba, read at most RunMax a time, cut into blocks.
runs(_Read, _Lba, 0, _RunMax, Done) ->
    {ok, cut(iolist_to_binary(lists:reverse(Done)), [])};
runs(Read, Lba, Sectors, RunMax, Done) ->
    Now = min(Sectors, RunMax),
    case Read(Lba, Now) of
        {ok, Bytes} when is_binary(Bytes), byte_size(Bytes) =:= Now * ?SECTOR ->
            runs(Read, Lba + Now, Sectors - Now, RunMax, [Bytes | Done]);
        _Failed ->
            {error, eio}
    end.

cut(<<>>, Blocks) -> lists:reverse(Blocks);
cut(<<Block:?BLOCK/binary, Rest/binary>>, Blocks) -> cut(Rest, [Block | Blocks]).
