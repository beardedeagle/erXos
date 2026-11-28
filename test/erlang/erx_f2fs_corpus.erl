%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_f2fs_corpus).
-moduledoc """
The fixed F2FS corpora's images, decoded from the files the fetch step
provides (docs/design-f2fs.md, "Corpora"). Each is a file source in
deps.lock, which pins the file by its URL and SHA-256 for the fetch step
and the image it encodes by decoded_sha256 and decoded_bytes, which
image/2 checks before it answers; the schema in
tools/lib/erx/dependencies.rb validates every row.

syzkaller's seeds are test programs that hold one image as a string
"$" and base64 of zlib; Fuchsia's image is base64 of zstd, as its host
serves the file's text. A file is read only up to the bound of its form,
and decompression stops at the pinned size of the image, so a damaged or
hostile file costs at most the encoded file and its base64-decoded copy,
twice the image it claims to be (its chunks and their concatenation), and
for the zstd form the window its frame declares, which zstd caps at
128 MiB.

verdict/2 judges a corpus image by the verdict table of "Corpora", from
Linux's observation of it, made in a hostile-image guest, and erXos's,
made on the host. fsck.f2fs's observation is no argument of it: it
decides nothing about erXos's verdict and excuses nothing, so it is kept
apart in the corpus results and never reaches the judge.
""".

-export([pins/1, fetched/2, image/2, metadata/1, verdict/2, compared/2]).
-export_type([pin/0, linux/0, erxos/0, verdict/0]).

-define(PROGRAM_BYTES, 1 bsl 20).
-define(ENCODED_BYTES, 32 bsl 20).
-define(BLOCK, 4096).
-define(BLOCKS_PER_SEG, 512).
%% A failure that names the structure it broke a rule of, and the rule.
-define(NAMES_A_RULE(Failure),
        (is_tuple(Failure) andalso tuple_size(Failure) =:= 2 andalso is_atom(element(1, Failure)))).

-doc """
A corpus image's pin: its deps.lock source id, the form of the file that
encodes it, the file's name, and the decoded image's size and SHA-256 (hex).
""".
-type pin() :: #{id := string(), form := syzkaller | fuchsia, filename := string(),
                 bytes := pos_integer(), sha256 := binary()}.
-doc """
Linux's observation of an image, made in a hostile-image guest: its
ro,norecovery mount listed, with the listing; mounted, but its tree's
record failed; its mount refused; or the guest's batch ended during the
image, at its deadline (ended_timed_out) or with a kernel that stopped
(ended_failed).
""".
-type linux() :: {mounted, erx_f2fs_listing:listing()} | unlisted | refused | ended_timed_out | ended_failed.
-doc """
erXos's observation of an image, made on the host: its mount, read-write
or read-only, with its listing, or the mount's failure.
""".
-type erxos() :: {mounted, erx_f2fs_listing:listing()} | {refused, term()}.
-doc "A path whose entries differ, with Linux's side and erXos's, as erx_f2fs_listing:diff/2 states it.".
-type difference() :: {[binary()], term(), term()}.
-doc """
A verdict: passed, with the differences an erXos error excused; passed on
erXos's own rows alone, Linux's end recorded as a Linux finding; or
failed, with the row it broke.
""".
-type verdict() :: {pass, [difference()]} | {linux_finding, ended_timed_out | ended_failed} |
                   {fail, {refusal_names_no_rule, term()} | {refusal_linux_makes, term()} |
                          linux_refuses_erxos_mounts | linux_listed_nothing |
                          {differences, [difference()]}}.

-doc """
The F2FS corpus images that deps.lock, at Lock, pins, in its order: every
source whose id starts with "f2fs-", each of which must pin its decoded
image. The caller has validated deps.lock with the schema
(Erx::DependencySchema), the one check of its rows, which bounds
decoded_bytes.
""".
-spec pins(file:filename_all()) -> [pin()].
pins(Lock) ->
    {ok, Text} = file:read_file(Lock),
    #{<<"sources">> := Sources} = json:decode(Text),
    [pin(Source) || #{<<"id">> := <<"f2fs-", _/binary>>} = Source <- Sources].

pin(#{<<"id">> := Id, <<"filename">> := Filename,
      <<"decoded_bytes">> := Bytes, <<"decoded_sha256">> := Sha256}) ->
    #{id => binary_to_list(Id), form => form(Id), filename => binary_to_list(Filename),
      bytes => Bytes, sha256 => Sha256}.

form(<<"f2fs-fuchsia">>) -> fuchsia;
form(<<"f2fs-syzkaller-", _/binary>>) -> syzkaller.

-doc "Where the fetch step put Pin's file, under ThirdParty (build/third_party).".
-spec fetched(file:filename_all(), pin()) -> file:filename_all().
fetched(ThirdParty, #{id := Id, filename := Filename}) ->
    filename:join([ThirdParty, Id, Filename]).

-doc """
Pin's image, decoded from File: {error, Reason} when File is too large for
its form, does not decode, or decodes to bytes other than the pinned image's.
""".
-spec image(pin(), file:filename_all()) -> {ok, binary()} | {error, term()}.
image(#{form := Form, bytes := Bytes, sha256 := Sha256}, File) ->
    try
        Image = decode(Form, read(File, encoded_bound(Form)), Bytes),
        require(byte_size(Image) =:= Bytes, size),
        require(binary:encode_hex(crypto:hash(sha256, Image), lowercase) =:= Sha256, sha256),
        {ok, Image}
    catch
        throw:{corpus, Reason} -> {error, Reason}
    end.

-doc """
Image's superblock, read by erx_f2fs_codec, and the checkpoint packs of
its two that are valid, each a header block and its payload blocks: a pack
is valid when its header and copy read with the same version and the
header reads whole with its payload. {error, Reason} when the superblock
does not read, the image is shorter than the volume it describes, or
neither pack is valid.
""".
-spec metadata(binary()) ->
          {ok, erx_f2fs_codec:superblock(), [{binary(), [binary()]}]} | {error, term()}.
metadata(Image) ->
    maybe
        {ok, #{cp_blkaddr := Start, block_count := Blocks} = Super} ?=
            erx_f2fs_codec:superblock(block(Image, 0)),
        true ?= Blocks * ?BLOCK =< byte_size(Image) orelse {error, short_image},
        Packs = [Pack || Address <- [Start, Start + ?BLOCKS_PER_SEG],
                         {ok, Pack} <- [pack(Super, Image, Address)]],
        true ?= Packs =/= [] orelse {error, no_valid_pack},
        {ok, Super, Packs}
    end.

pack(#{cp_payload := PayloadBlocks} = Super, Image, Start) ->
    maybe
        {ok, #{cp_pack_total_block_count := Total, checkpoint_ver := Version}} ?=
            erx_f2fs_codec:checkpoint(block(Image, Start)),
        {ok, #{checkpoint_ver := Version}} ?=
            erx_f2fs_codec:checkpoint_copy(block(Image, Start + Total - 1)),
        Header = block(Image, Start),
        Payload = [block(Image, Start + 1 + N) || N <- lists:seq(0, PayloadBlocks - 1)],
        {ok, _} ?= erx_f2fs_codec:checkpoint(Super, Header, Payload),
        {ok, {Header, Payload}}
    end.

%% A copy, so that what metadata/1 answers does not keep the image alive.
block(Image, Address) ->
    binary:copy(binary:part(Image, Address * ?BLOCK, ?BLOCK)).

-doc """
The verdict on one image of the fixed corpora, from Linux's observation
and erXos's (docs/design-f2fs.md, "Corpora", the verdict table). An erXos
refusal must name a structure and a rule; when Linux mounted the image,
it must also be a rule Linux does not apply (rule_linux_lacks/1), and any
other refusal fails, a bug until explained. An image Linux refuses and
erXos mounts fails. When both mount it, the listings must agree but for
what compared/2 excuses. When the guest's batch ended during the image,
only erXos's own rows are judged, and Linux's end is the finding.
""".
-spec verdict(linux(), erxos()) -> verdict().
verdict(_Linux, {refused, Failure}) when not ?NAMES_A_RULE(Failure) ->
    {fail, {refusal_names_no_rule, Failure}};
verdict(Ended, _Erxos) when Ended =:= ended_timed_out; Ended =:= ended_failed ->
    {linux_finding, Ended};
verdict(refused, {refused, _Failure}) ->
    {pass, []};
verdict(refused, {mounted, _Listing}) ->
    {fail, linux_refuses_erxos_mounts};
verdict(unlisted, {refused, Failure}) ->
    linux_mounted_erxos_refused(Failure);
verdict({mounted, _Listing}, {refused, Failure}) ->
    linux_mounted_erxos_refused(Failure);
verdict(unlisted, {mounted, _Listing}) ->
    {fail, linux_listed_nothing};
verdict({mounted, Linux}, {mounted, Erxos}) ->
    case compared(Linux, Erxos) of
        {[], Excused} -> {pass, Excused};
        {Failing, _Excused} -> {fail, {differences, Failing}}
    end.

linux_mounted_erxos_refused(Failure) ->
    case rule_linux_lacks(Failure) of
        true -> {pass, []};
        false -> {fail, {refusal_linux_makes, Failure}}
    end.

-doc """
Linux's listing and erXos's of one tree compared by erx_f2fs_listing:diff/2:
the differences that fail, and those excused. A difference is excused only
at or beneath a path erXos answers with an error naming a rule Linux does
not apply, so such an error excuses its own entry and what lies beneath
it, never a sibling, a parent or any other entry, and every other
difference fails. A path is a list of names, so beneath is a prefix of
whole names.
""".
-spec compared(erx_f2fs_listing:listing(), erx_f2fs_listing:listing()) ->
          {Failing :: [difference()], Excused :: [difference()]}.
compared(Linux, Erxos) ->
    Excusing = [Path || {Path, {error, Failure}} <- Erxos, rule_linux_lacks(Failure)],
    Beneath = fun({Path, _, _}) -> lists:any(fun(Root) -> lists:prefix(Root, Path) end, Excusing) end,
    {Excused, Failing} = lists:partition(Beneath, erx_f2fs_listing:diff(Linux, Erxos)),
    {Failing, Excused}.

%% The rules of erXos's that Linux does not apply, the one list of what may
%% excuse a refusal or an entry (docs/design-f2fs.md, "Corpora"): a feature
%% or checkpoint flag outside R or W, but for ERROR, which Linux refuses too
%% ([F 55]); a geometry rule of "Scope: features
%% and forms", a block other than 4096 bytes, a segment other than 512
%% blocks or a device list; and the bounds "Reading the medium" adds to
%% Linux's, the version bitmaps' room, i_namelen against its field, an
%% inline file's i_size against its inline area, and a dentry's name
%% holding a / or NUL byte or longer than 255 bytes.
rule_linux_lacks({superblock, {features, _Bits}}) -> true;
rule_linux_lacks({checkpoint, {flags, Bits}}) -> Bits -- [error] =/= [];
rule_linux_lacks({superblock, Rule}) -> lists:member(Rule, [log_blocksize, log_blocks_per_seg, device_list]);
rule_linux_lacks({checkpoint, bitmap_room}) -> true;
rule_linux_lacks({inode, Rule}) -> lists:member(Rule, [namelen, inline_data]);
rule_linux_lacks({Structure, Rule}) when Structure =:= dentry_block; Structure =:= inline_dentries ->
    lists:member(Rule, [name, name_len]);
rule_linux_lacks(_Failure) -> false.

encoded_bound(syzkaller) -> ?PROGRAM_BYTES;
encoded_bound(fuchsia) -> ?ENCODED_BYTES.

%% File's bytes, refused past Bound: at most Bound + 1 bytes are read.
read(File, Bound) ->
    case file:open(File, [read, raw, binary]) of
        {ok, Device} ->
            try file:read(Device, Bound + 1) of
                {ok, Bytes} when byte_size(Bytes) =< Bound -> Bytes;
                {ok, _} -> fail(file_too_large);
                eof -> fail(empty_file);
                {error, Reason} -> fail({file, Reason})
            after
                file:close(Device)
            end;
        {error, Reason} ->
            fail({file, Reason})
    end.

%% The image a file encodes, at most Limit bytes of it.
decode(syzkaller, Program, Limit) ->
    inflate(base64(image_string(Program)), Limit);
decode(fuchsia, Text, Limit) ->
    unzstd(base64(Text), Limit).

%% The one "$..." string of a syzkaller program: its base64 text.
image_string(Program) ->
    case binary:split(Program, <<"\"$">>, [global]) of
        [_Before, After] ->
            case binary:split(After, <<"\"">>) of
                [Base64, _Rest] -> Base64;
                [_Unterminated] -> fail(image_string)
            end;
        _ -> fail(image_string)
    end.

base64(Text) ->
    try base64:decode(string:trim(Text))
    catch error:_ -> fail(base64)
    end.

%% zlib's and zstd's streams yield their output a bounded chunk at a time,
%% each step answering {more, Input, Output}, with the input to pass to the
%% next step, or {done, Output}; collect/3 counts each chunk against Limit
%% before it asks for the next.
inflate(Compressed, Limit) ->
    Z = zlib:open(),
    try
        ok = zlib:inflateInit(Z),
        collect(fun(Input) -> zlib_step(zlib:safeInflate(Z, Input)) end, Compressed, Limit)
    catch error:Reason -> fail({zlib, Reason})
    after
        zlib:close(Z)
    end.

zlib_step({continue, Output}) -> {more, [], Output};
zlib_step({finished, Output}) -> {done, Output};
zlib_step({need_dictionary, _Adler, _Output}) -> fail(need_dictionary).

unzstd(Compressed, Limit) ->
    {ok, Context} = zstd:context(decompress),
    try
        collect(fun(Input) -> zstd_step(zstd:stream(Context, Input)) end, Compressed, Limit)
    catch error:Reason -> fail({zstd, Reason})
    after
        zstd:close(Context)
    end.

%% zstd answers a remainder while it has input left; once the input is
%% spent it may still hold output, so it is asked again with none until it
%% answers no more. A truncated stream so ends short of its image.
zstd_step({continue, Remainder, Output}) -> {more, Remainder, Output};
zstd_step({continue, <<>>}) -> {done, <<>>};
zstd_step({continue, Output}) -> {more, <<>>, Output}.

collect(Step, Input, Limit) ->
    collect(Step, Input, Limit, 0, []).

collect(Step, Input, Limit, Total, Chunks) ->
    case Step(Input) of
        {more, Next, Output} ->
            collect(Step, Next, Limit, counted(Total, Output, Limit), [Output | Chunks]);
        {done, Output} ->
            counted(Total, Output, Limit),
            iolist_to_binary(lists:reverse([Output | Chunks]))
    end.

counted(Total, Output, Limit) ->
    Size = Total + iolist_size(Output),
    require(Size =< Limit, too_large),
    Size.

require(true, _Reason) -> ok;
require(false, Reason) -> fail(Reason).

fail(Reason) ->
    throw({corpus, Reason}).
