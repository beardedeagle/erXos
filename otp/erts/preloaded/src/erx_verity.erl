%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_verity).
-moduledoc """
The hash-checking reader of EROFS images (docs/design-storage.md, Reading
EROFS images, and invariant E1): the one funnel through which the EROFS
reader, `erx_erofs`, reaches an image's blocks.

`open/2` takes the pid of the block service's window on the image and the
image's layout, `erx_verity_tree:layout()`: the image's offset and length
and its dm-verity hash tree's offset and length in the window, the tree's
salt and its root hash. It asks the window its length, refuses a layout
with another key, whose image is empty, does not start on a block or is
not whole blocks, whose
tree does not start on a block at or past the image's end, is not as long
as `erx_verity_tree` gives for the image, or does not fit the window, and
returns an opaque handle that holds the pid and the layout, a record named
for this module.

`open_file/3` opens an image that lies in a file rather than a window: it
takes a file server's grant (`erx_file_remote:grant()`), a fid on it open
for reading, and the layout, which it checks as `open/2` does against the
file's length, which a `getattr` gives. The image's blocks are then the
file's 4 KiB blocks, read by positioned reads on the fid. It is the EROFS
file mount's open: `erx_ns`'s process walks the file the app's record
names to a fid it owns and opens it with the record's layout, so its
handle always has a tree.

Nothing in the handle's value stops a module from taking the window or
the fid out of it; what keeps every other module off them is the build
check `Erx::ErofsReads`, which refuses every naming of this module outside
it but these:

* each mounter's one open: `open/2` in `erx_storage_system`, on the
  `system` window with its layout, and `open_file/3` in `erx_ns`, for the
  app mount;
* the call `read/3` and the type `image()` in the reader, which mounts the
  handle they open, and whose other calls the check keeps to modules that
  reach no state.

`read/3` runs in the calling process, so a slow read delays only its
caller. It checks the request against the image's size and the per-call
limit, then takes what the process's cache holds of the blocks it needs:
the data blocks asked for and, on each level of the tree, the blocks that
hold their hashes. It asks the source only for what the cache lacks, all
at once: on the data level the run from the first block it lacks to the
last, and on each level above the run of the blocks that hold that run's
hashes, again from the first it lacks to the last, up to the first level
whose needed blocks the cache holds every one of. A read whose blocks the
cache holds asks for nothing. A window is sent a `gen_server` call for
each block of each run with an alias of its own, so each answer is
matched to its block whatever order they come in; a file is sent one 9P
exchange with one positioned read for each run (at most
`ERX_VERITY_READ_BLOCKS_MAX` blocks, a 9P read's limit), whose answers
come in the order of the reads.
Each answer must be whole blocks, as many as its request named; then it
checks the runs level by level, top first, in `check/3`: each block
against its hash in the block above it, which a run above it checked or
the cache holds, the top block against the root hash, every hash the
SHA-256 of the salt and the block. A block whose parent is neither does
not match, so a run left out fails the read rather than passing it. It
returns the data blocks only if every block read matched, each a binary
of `ERX_EROFS_BLOCK_SIZE` bytes, and only then keeps the blocks it read.
Every failure, a bad request, a refused, short or late answer, a window
or file server that ended and a block that does not match its hash
included, answers `{error, eio}` and keeps nothing.

The cache (docs/design-storage.md, Reading EROFS images) is the calling
process's own, in its process dictionary, so its memory is that process's
and it ends with it: two generations, each a map from the image and a
source block to a block that matched the image's tree, each block a binary
copied to its own 4 KiB so it keeps no larger answer alive. A block read
enters the current generation; when that holds half of
`ERX_VERITY_CACHE_BLOCKS`, the older generation is dropped and the current
becomes the older; a block found in the older generation enters the
current again, so the blocks reads keep using stay, the tree's upper
blocks first among them. A process holds at most `ERX_VERITY_CACHE_BLOCKS`
blocks, of every image it reads together. Each `open/2` and `open_file/3`
makes a reference that names the image in the cache, so two handles never
share a block, and nothing the source answers names one: a block enters
under the image and source block the read asked for, and only after it
matched. An image never changes while it is open, so a kept block never
goes stale; one whose handle is gone stays until the bound drops it.

A file's exchange waits as `erx_file_remote` waits, until
the answers or the server's end, with no deadline of its own. A call to a
window waits at most `ANSWER_WAIT` for each request; its aliases end with
it, so an answer that arrives later is dropped by the runtime, and one
that arrived as it ended is taken out of the mailbox. Like the reader over
it, it calls only BIFs and preloaded modules, the SHA-256 built-ins of
`erx_bytes` and `erx_verity_tree` and the 9P client `erx_file_remote`, since it runs in
whatever process reads
a path, the code server included.

Every handle has a tree: a drive's volume, which nothing authenticates, is read
through the media domain's own block source, `erx_media_blocks`, never through
this module.
""".

-export([open/2, open_file/3, read/3]).
-export_type([image/0]).

-include("generated/erx_abi.hrl").

-define(BLOCK, ?ERX_EROFS_BLOCK_SIZE).
%% The window's sectors in one image block.
-define(SECTORS, (?BLOCK div ?ERX_VIRTIO_BLK_SECTOR_SIZE)).
%% The hashes one tree block holds.
-define(HASHES, (?BLOCK div ?ERX_VERITY_HASH_SIZE)).
%% How long a call waits for each of the window's answers, its deadline this times the
%% requests it sends, since the window answers them one at a time: longer than the
%% window's own wait for the device process (35 s in erx_blk_window), so a window that
%% answers a device that did not is heard first.
-define(ANSWER_WAIT, 40000).

%% The process dictionary's key of the calling process's cache, and the most blocks each
%% of its two generations holds.
-define(CACHE, {?MODULE, cache}).
-define(GENERATION, (?ERX_VERITY_CACHE_BLOCKS div 2)).

%% A file's run is one positioned read, so the most blocks a read returns must fit a 9P
%% read.
-if(?ERX_VERITY_READ_BLOCKS_MAX * ?ERX_EROFS_BLOCK_SIZE > ?ERX_P9_IO_MAX).
-error("verity_read_blocks_max blocks pass p9_io_max: a file's run would not be one read").
-endif.

%% An open image: its source, the image's size in blocks, how its blocks are checked, and
%% the reference that names it in the cache. A tree is checked against its salt (kept as
%% the SHA-256 state after it, made once at open and continued by every block's hash,
%% since a state is a value), its root hash and the source block where each level starts:
%% level 0 the image's own blocks, then the tree's levels, the lowest first, the top last.
-record(erx_verity, {source :: source(),
                 blocks :: non_neg_integer(),
                 tree :: checking(),
                 name :: reference()}).

%% Where an image's blocks come from: the block service's window on it, or a fid open
%% for reading on a file server's grant, whose blocks are the file's 4 KiB blocks.
-type source() :: {window, pid()} | {file, {pid(), binary(), ro | rw | rx}, non_neg_integer()}.

%% How an open image's blocks are checked against its tree.
-type checking() :: #{salted := erx_bytes:sha256_state(), root_hash := <<_:256>>,
                      starts := tuple()}.

-doc "An open image: its window or file, which only this module reads through.".
-opaque image() :: #erx_verity{}.

%% Blocks First to Last of a level, counted from the level's block 0: level 0 the image's
%% own blocks, the levels above the tree's, the lowest first.
-type span() :: {Level :: non_neg_integer(), First :: non_neg_integer(), Last :: non_neg_integer()}.

%% The blocks a read holds, by source block: those the cache gave it and those it checked.
-type known() :: #{non_neg_integer() => binary()}.

%% The cache: the current generation and the older one, each from an image's name and a
%% source block to a block that matched the image's tree.
-type cache() :: {generation(), generation()}.
-type generation() :: #{{reference(), non_neg_integer()} => binary()}.

-doc """
Opens the image the window `Window` holds under `Layout`, or answers
`{error, eio}` when the window does not say its length or the layout does
not fit it.
""".
-spec open(pid(), erx_verity_tree:layout()) -> {ok, image()} | {error, eio}.
open(Window, Layout) when is_pid(Window) ->
    case call(Window, [info]) of
        {ok, [{ok, #{sectors := Sectors}}]} when is_integer(Sectors), Sectors >= 0 ->
            opened({window, Window}, Sectors div ?SECTORS, Layout);
        _ ->
            {error, eio}
    end;
open(_, _) ->
    {error, eio}.

opened(Source, WindowBlocks, #{image_offset := Offset, image_length := Length, tree_offset := TreeOffset,
                            tree_length := TreeLength, salt := Salt, root_hash := <<_:256>> = Root} = Layout)
  when map_size(Layout) =:= 6, is_integer(Offset), Offset >= 0, Offset rem ?BLOCK =:= 0,
       is_integer(Length), Length > 0, Length rem ?BLOCK =:= 0,
       is_integer(TreeOffset), TreeOffset >= Offset + Length, TreeOffset rem ?BLOCK =:= 0,
       TreeOffset div ?BLOCK =< WindowBlocks,
       is_integer(TreeLength), is_binary(Salt) ->
    Blocks = Length div ?BLOCK,
    TreeBlocks = erx_verity_tree:blocks(Blocks),
    case TreeLength =:= TreeBlocks * ?BLOCK andalso TreeOffset div ?BLOCK + TreeBlocks =< WindowBlocks of
        true ->
            Lengths = erx_verity_tree:levels(Blocks),
            Starts = starts(lists:reverse(Lengths, []), TreeOffset div ?BLOCK, []),
            {ok, #erx_verity{source = Source, blocks = Blocks, name = make_ref(),
                         tree = #{salted => erx_bytes:sha256_update(erx_bytes:sha256_init(), Salt),
                                  root_hash => Root,
                                  starts => list_to_tuple([Offset div ?BLOCK | Starts])}}};
        false ->
            {error, eio}
    end;
opened(_, _, _) ->
    {error, eio}.

-doc """
Opens the image the file `Fid` holds under `Layout`, a fid open for reading
on the grant `Grant` (`erx_file_remote:grant()`): the EROFS file mount's,
which `erx_ns`'s process walked and owns. The file's length, by a
`getattr`, bounds the layout as a window's does, and every block is checked.
`{error, eio}` when the server does not say the
length or the layout does not fit the file.
""".
-spec open_file({pid(), binary(), ro | rw | rx}, non_neg_integer(), erx_verity_tree:layout()) ->
          {ok, image()} | {error, eio}.
open_file({Server, _, _} = Grant, Fid, Layout) when is_pid(Server), is_integer(Fid), is_map(Layout) ->
    case erx_file_remote:exchange(Grant, [{getattr, Fid, ?ERX_P9_GETATTR_MASK_SIZE}]) of
        [{ok, #{size := Size}}] when is_integer(Size), Size >= 0 ->
            opened({file, Grant, Fid}, Size div ?BLOCK, Layout);
        _ ->
            {error, eio}
    end;
open_file(_, _, _) ->
    {error, eio}.

%% The source block where each tree level starts, the lowest first, from the length of
%% each level in blocks, top first, as they lie from the tree's first block At.
starts([], _At, Starts) -> Starts;
starts([Length | Lengths], At, Starts) -> starts(Lengths, At + Length, [At | Starts]).

-doc """
Returns `Count` blocks of the image from block `Block`, 1 to
`ERX_VERITY_READ_BLOCKS_MAX` of them, each a binary of
`ERX_EROFS_BLOCK_SIZE` bytes that matched the image's tree, or
`{error, eio}`.
""".
-spec read(image(), non_neg_integer(), pos_integer()) -> {ok, [binary()]} | {error, eio}.
read(#erx_verity{source = Source, blocks = Blocks, tree = Tree, name = Name}, Block, Count)
  when is_integer(Block), Block >= 0, is_integer(Count),
       Count >= 1, Count =< ?ERX_VERITY_READ_BLOCKS_MAX, Block + Count =< Blocks ->
    Last = Block + Count - 1,
    Held = take(Name, path(Tree, 0, Block, Last)),
    Spans = wanted(Tree, Held, 0, Block, Last),
    maybe
        {ok, Runs} ?= fetched(Source, [run(Tree, Span) || Span <- Spans]),
        Read = zip(Spans, Runs),
        {ok, Known} ?= check(Tree, Held, lists:reverse(Read, [])),
        remember(Name, Tree, Read),
        {ok, [map_get(at(Tree, 0, I), Known) || I <- indexes(Last, Block, [])]}
    else
        error -> {error, eio}
    end;
read(_, _, _) ->
    {error, eio}.

%% The source blocks that hold blocks First to Last of Level and, on each level above it,
%% the tree blocks that hold their hashes: every block a read of them may need.
-spec path(checking(), non_neg_integer(), non_neg_integer(), non_neg_integer()) -> [non_neg_integer()].
path(Tree, Level, First, Last) ->
    Blocks = indexes(at(Tree, Level, Last), at(Tree, Level, First), []),
    case Level =:= top(Tree) of
        true -> Blocks;
        false -> Blocks ++ path(Tree, Level + 1, First div ?HASHES, Last div ?HASHES)
    end.

%% The spans a read of blocks First to Last of Level fetches, Level's first: the run from
%% the first of them Held lacks to the last, then, the same way, the run of the blocks on
%% the level above that hold that run's hashes, up to the top or to the first level of
%% whose needed blocks Held has every one. Held having every block asked for, none.
-spec wanted(checking(), known(), non_neg_integer(), non_neg_integer(), non_neg_integer()) -> [span()].
wanted(Tree, Held, Level, First, Last) ->
    case [I || I <- indexes(Last, First, []), not is_map_key(at(Tree, Level, I), Held)] of
        [] ->
            [];
        [From | _] = Lacking ->
            To = last(Lacking),
            case Level =:= top(Tree) of
                true -> [{Level, From, To}];
                false ->
                    [{Level, From, To} | wanted(Tree, Held, Level + 1, From div ?HASHES, To div ?HASHES)]
            end
    end.

%% The source blocks of a span: its first and how many.
run(Tree, {Level, First, Last}) -> {at(Tree, Level, First), Last - First + 1}.

at(#{starts := Starts}, Level, Index) -> element(Level + 1, Starts) + Index.

top(#{starts := Starts}) -> tuple_size(Starts) - 1.

%% The blocks of each run {At, Count} of source blocks, in order, or error once an answer
%% is missing, refused or not whole blocks: a window is asked one block a request, a file
%% one positioned read a run, all at once.
-spec fetched(source(), [{non_neg_integer(), pos_integer()}]) -> {ok, [[binary()]]} | error.
fetched(_Source, []) ->
    {ok, []};
fetched({window, Pid}, Runs) ->
    Requests = [{read, At * ?SECTORS, ?SECTORS}
                || {First, Count} <- Runs, At <- indexes(First + Count - 1, First, [])],
    case call(Pid, Requests) of
        {ok, Answers} -> grouped(Runs, Answers, []);
        error -> error
    end;
fetched({file, Grant, Fid}, Runs) ->
    Requests = [{read, Fid, At * ?BLOCK, Count * ?BLOCK} || {At, Count} <- Runs],
    split_runs(Runs, erx_file_remote:exchange(Grant, Requests), []).

%% A window's answers, one a block, as each run's blocks.
grouped([], [], Groups) ->
    {ok, lists:reverse(Groups, [])};
grouped([{_At, Count} | Runs], Answers, Groups) ->
    {Run, Rest} = split(Count, Answers, []),
    case whole(Run, []) of
        {ok, Blocks} -> grouped(Runs, Rest, [Blocks | Groups]);
        error -> error
    end.

whole([], Blocks) ->
    {ok, lists:reverse(Blocks, [])};
whole([{ok, Block} | Answers], Blocks) when is_binary(Block), byte_size(Block) =:= ?BLOCK ->
    whole(Answers, [Block | Blocks]);
whole(_, _) ->
    error.

%% A file's answers, one a run, each its run's blocks.
split_runs([], [], Groups) ->
    {ok, lists:reverse(Groups, [])};
split_runs([{_At, Count} | Runs], [{ok, Data} | Answers], Groups)
  when is_binary(Data), byte_size(Data) =:= Count * ?BLOCK ->
    Blocks = [binary:part(Data, I * ?BLOCK, ?BLOCK) || I <- indexes(Count - 1, 0, [])],
    split_runs(Runs, Answers, [Blocks | Groups]);
split_runs(_, _, _) ->
    error.

%% The pure check of the spans read, the top level's first: each block against its hash
%% in the block above it, which a span above it checked or the cache held (Held), the top
%% level's one block against the root hash. It answers the blocks Held had and the blocks
%% read, once every block read matched.
-spec check(checking(), known(), [{span(), [binary()]}]) -> {ok, known()} | error.
check(_Tree, Known, []) ->
    {ok, Known};
check(Tree, Known, [{{Level, First, _Last}, Blocks} | Read]) ->
    case matched(Tree, Known, Level, First, Blocks) of
        {ok, Checked} -> check(Tree, Checked, Read);
        error -> error
    end.

%% Known with blocks Index on of Level, once each matched its hash.
matched(_Tree, Known, _Level, _Index, []) ->
    {ok, Known};
matched(Tree, Known, Level, Index, [Block | Blocks]) ->
    case hash(Tree, Block) =:= slot(Tree, Known, Level, Index) of
        true -> matched(Tree, Known#{at(Tree, Level, Index) => Block}, Level, Index + 1, Blocks);
        false -> error
    end.

%% The hash block Index of Level must have: the root hash for the top level's block 0,
%% else its slot in the block above that holds it, or none when Known lacks that block.
slot(#{root_hash := Root} = Tree, Known, Level, Index) ->
    case Level =:= top(Tree) of
        true when Index =:= 0 ->
            Root;
        true ->
            none;
        false ->
            Parent = at(Tree, Level + 1, Index div ?HASHES),
            case Known of
                #{Parent := Block} ->
                    Slot = (Index rem ?HASHES) * ?ERX_VERITY_HASH_SIZE,
                    binary:part(Block, Slot, ?ERX_VERITY_HASH_SIZE);
                #{} -> none
            end
    end.

hash(#{salted := Salted}, Block) ->
    erx_bytes:sha256_final(erx_bytes:sha256_update(Salted, Block)).

%% The cache --------------------------------------------------------------------------

-spec cache() -> cache().
cache() ->
    case get(?CACHE) of
        {#{}, #{}} = Cache -> Cache;
        undefined -> {#{}, #{}}
    end.

%% Takes from the cache the blocks of the image Name among the source blocks Ats, and
%% moves each it finds in the older generation into the current one: the cache changes.
-spec take(reference(), [non_neg_integer()]) -> known().
take(Name, Ats) ->
    take(Name, Ats, cache(), #{}).

take(_Name, [], Cache, Held) ->
    _ = put(?CACHE, Cache),
    Held;
take(Name, [At | Ats], {Current, Older} = Cache, Held) ->
    Key = {Name, At},
    case {Current, Older} of
        {#{Key := Block}, _} -> take(Name, Ats, Cache, Held#{At => Block});
        {_, #{Key := Block}} -> take(Name, Ats, kept(Key, Block, Cache), Held#{At => Block});
        _ -> take(Name, Ats, Cache, Held)
    end.

%% Keeps the blocks a read checked, each copied to a binary of its own.
remember(Name, Tree, Read) ->
    _ = put(?CACHE, remembered(Name, Tree, Read, cache())),
    ok.

remembered(_Name, _Tree, [], Cache) ->
    Cache;
remembered(Name, Tree, [{_Span, []} | Read], Cache) ->
    remembered(Name, Tree, Read, Cache);
remembered(Name, Tree, [{{Level, First, Last}, [Block | Blocks]} | Read], Cache) ->
    Kept = kept({Name, at(Tree, Level, First)}, binary:copy(Block), Cache),
    remembered(Name, Tree, [{{Level, First + 1, Last}, Blocks} | Read], Kept).

%% The cache with Block in its current generation; a full current generation becomes the
%% older one first, and the older one is dropped.
-spec kept({reference(), non_neg_integer()}, binary(), cache()) -> cache().
kept(Key, Block, {Current, Older}) when is_map_key(Key, Current) ->
    {Current#{Key := Block}, Older};
kept(Key, Block, {Current, _Older}) when map_size(Current) >= ?GENERATION ->
    {#{Key => Block}, Current};
kept(Key, Block, {Current, Older}) ->
    {Current#{Key => Block}, Older}.

%% The window's answers to Requests, in order, or error once one is missing: the window
%% ended or did not answer by the deadline. Each request is a gen_server call made by
%% hand, since gen_server is not preloaded: {'$gen_call', {Pid, Tag}, Request}, whose
%% Tag [alias | Alias] is gen's form for a reply sent to the alias Alias. Each request has
%% its own reply alias, so an answer can only be its own request's; the monitor, which
%% ends with the call, sees the window end.
-dialyzer({no_improper_lists, call/2}).
call(Pid, Requests) ->
    Monitor = monitor(process, Pid),
    Tags = [[alias | alias([reply])] || _ <- Requests],
    _ = [Pid ! {'$gen_call', {self(), Tag}, Request} || {Tag, Request} <- zip(Tags, Requests)],
    Deadline = erlang:monotonic_time(millisecond) + ?ANSWER_WAIT * length(Requests),
    Answers = answers(Monitor, Tags, Deadline, []),
    demonitor(Monitor, [flush]),
    _ = [unalias(Alias) || [alias | Alias] <- Tags],
    drop(Tags),
    Answers.

answers(_, [], _, Answers) ->
    {ok, lists:reverse(Answers, [])};
answers(Monitor, [Tag | Tags], Deadline, Answers) ->
    receive
        {Tag, Answer} -> answers(Monitor, Tags, Deadline, [Answer | Answers]);
        {'DOWN', Monitor, process, _, _} -> error
    after max(0, Deadline - erlang:monotonic_time(millisecond)) ->
        error
    end.

%% An answer that arrived after its call gave up, before its alias ended.
drop(Tags) ->
    _ = [receive {Tag, _} -> ok after 0 -> ok end || Tag <- Tags],
    ok.

%% lists:seq/2, lists:split/2, lists:zip/2 and lists:last/1, which this module cannot call
%% (lists is not preloaded; its reverse/2 is a BIF): From to To in order onto a tail, a
%% list's first N elements and the rest, two lists paired, and a list's last element. As
%% indexes/3 makes no index of an empty
%% range, split/3 takes no element for a count below one.
indexes(To, From, Indexes) when To < From -> Indexes;
indexes(To, From, Indexes) -> indexes(To - 1, From, [To | Indexes]).

split(N, List, Taken) when N =< 0 -> {lists:reverse(Taken, []), List};
split(N, [Head | List], Taken) -> split(N - 1, List, [Head | Taken]).

zip([A | As], [B | Bs]) -> [{A, B} | zip(As, Bs)];
zip([], []) -> [].

last([Element]) -> Element;
last([_ | Elements]) -> last(Elements).

