%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

%% erXos's side of the FAT interoperability test (test/host/erx_fat_interop_test.rb):
%% the FAT server run on the development host's stock OTP over a backing file that
%% another tool made or will read. main/1 takes one command:
%%
%% * `dump IMAGE MANIFEST`: the image's first served volume (erx_media_table's
%%   reading of its partition table, or the whole image), read through erx_fat's
%%   read path, written to MANIFEST as one line per entry, then the volume process's
%%   mount outcome (erx_media_volume, its writable rule and the ownership check) and
%%   erXos's checker's verdict (erx_fat_check):
%%     dir TAB MTIME TAB READ_ONLY TAB PATH
%%     file TAB MTIME TAB READ_ONLY TAB PATH TAB SIZE TAB MD5
%%     mount TAB OUTCOME
%%     check TAB VERDICT
%%   PATH is the entry's path below the root in UTF-8, names joined by `/`; a FAT
%%   name holds neither a tab nor a newline nor a `/`.
%% * `apply IMAGE OPS OUT RESULTS`: the changes OPS lists (Erlang terms, one per
%%   line, as FatInterop::Scenario writes them) made through the volume process's
%%   calls over a RAM medium that holds IMAGE, the volume ended as its supervisor
%%   ends it, and the medium it leaves written to OUT; each change's result is a line
%%   of RESULTS.
%%
%% Any failure halts with status 1 and the failure on standard error.

-module(erx_fat_interop).
-export([main/1]).

-define(SECTOR, 512).

main(["dump", Image, Manifest]) ->
    run(fun() -> dump(medium(Image), Manifest) end);
main(["apply", Image, Ops, Out, Results]) ->
    run(fun() -> apply_ops(medium(Image), Ops, Out, Results) end).

run(Command) ->
    try
        Command(),
        halt(0)
    catch Class:Why:Stack ->
        io:format(standard_error, "~p:~p~n~p~n", [Class, Why, Stack]),
        halt(1)
    end.

medium(Image) ->
    {ok, Bytes} = file:read_file(Image),
    Bytes.

sector(Medium, Lba) -> binary:part(Medium, Lba * ?SECTOR, ?SECTOR).

%% The first volume erx_media_table serves on Medium, asking for the sectors it needs
%% as the media domain does.
placement(Medium) ->
    placement(Medium, byte_size(Medium) div ?SECTOR, #{}).

placement(Medium, Capacity, Sectors) ->
    case erx_media_table:read(Capacity, Sectors) of
        {need, Lbas} ->
            placement(Medium, Capacity, maps:merge(Sectors, maps:from_list([{Lba, sector(Medium, Lba)} || Lba <- Lbas])));
        {refused, Finding} ->
            error({table, Finding});
        {_Scheme, Volumes} ->
            [Volume | _] = [V || #{serve := yes} = V <- Volumes],
            Volume
    end.

%% A sector of Volume's placement on Medium, as erx_fat and erx_fat_check read one.
reader(Medium, #{first := First, length := Length}) ->
    fun(Sector) when Sector >= 0, Sector < Length -> {ok, sector(Medium, First + Sector)};
       (_Sector) -> {error, outside}
    end.

%% ---------------------------------------------------------------------------
%% dump
%% ---------------------------------------------------------------------------

dump(Medium, Manifest) ->
    #{length := Length} = Volume = placement(Medium),
    Read = reader(Medium, Volume),
    {ok, Fat} = erx_fat:mount(Read, Length),
    Tree = tree(Fat, erx_fat:root(Fat), []),
    Mount = with_volume(Medium, Volume, fun(Pid) -> maps:get(mount, erx_media_volume:outcome(Pid)) end),
    Check = case erx_fat_check:check(Read, Length) of
                {ok, Findings, _Repair} -> {ok, Findings};
                Other -> Other
            end,
    ok = file:write_file(Manifest, [Tree, line([<<"mount">>, term(Mount)]), line([<<"check">>, term(Check)])]).

tree(Fat, Dir, Prefix) ->
    {ok, Entries} = erx_fat:list(Dir, Fat),
    lists:map(fun({Name, Node}) -> entry(Fat, Node, Prefix ++ [Name]) end, lists:sort(Entries)).

entry(Fat, Node, Names) ->
    #{kind := Kind, size := Size, mtime := Mtime, read_only := ReadOnly} = erx_fat:attr(Node),
    Common = [atom_to_binary(Kind), integer_to_binary(Mtime), atom_to_binary(ReadOnly), lists:join($/, Names)],
    case Kind of
        dir ->
            [line(Common) | tree(Fat, Node, Names)];
        file ->
            {ok, Bytes} = erx_fat:read(Node, 0, Size + 1, Fat),
            Size = byte_size(Bytes),
            line(Common ++ [integer_to_binary(Size), binary:encode_hex(erlang:md5(Bytes), lowercase)])
    end.

line(Fields) -> [lists:join($\t, Fields), $\n].

term(Term) -> io_lib:format("~0p", [Term]).

%% Fun run on a volume process over a RAM medium holding Medium, which the volume
%% leaves as it ends: {Answer, Medium after}.
with_volume(Medium, Volume, Fun) ->
    {Answer, _} = with_volume_medium(Medium, Volume, Fun),
    Answer.

with_volume_medium(Medium, Volume, Fun) ->
    Proxy = erx_media_volume_write_tests:ram(Medium, infinity),
    ok = erx_media_volume:new_mounts(),
    process_flag(trap_exit, true),
    {ok, Pid} = erx_media_volume:start_link(Proxy, Volume),
    Answer = Fun(Pid),
    exit(Pid, shutdown),
    receive {'EXIT', Pid, _} -> ok end,
    {After, _Writes, _Log} = erx_media_volume_write_tests:ram_final(Proxy),
    {Answer, After}.

%% ---------------------------------------------------------------------------
%% apply
%% ---------------------------------------------------------------------------

apply_ops(Medium, OpsFile, Out, ResultsFile) ->
    {ok, Ops} = file:consult(OpsFile),
    Volume = placement(Medium),
    {Results, After} = with_volume_medium(Medium, Volume,
                                          fun(Pid) ->
                                                  #{mount := rw} = erx_media_volume:outcome(Pid),
                                                  Results = [change(Pid, Op) || Op <- Ops],
                                                  ok = erx_media_volume:fsync(Pid),
                                                  Results
                                          end),
    ok = file:write_file(Out, After),
    ok = file:write_file(ResultsFile, [[term(Result), ".\n"] || Result <- Results]).

%% One change, answering `ok` or, for `fill`, {filled, Size}; anything else the
%% volume answers fails the run, except under `refused`, which answers the error, or
%% {not_refused, Answer} for a change the volume made.
change(Pid, {mkdir, Path}) ->
    {Dir, Name} = parent(Pid, Path),
    {ok, dir, _} = erx_media_volume:mkdir(Pid, Dir, Name),
    ok;
change(Pid, {create, Path, Payload}) ->
    {Dir, Name} = parent(Pid, Path),
    {ok, file, File} = erx_media_volume:create(Pid, Dir, Name),
    written(Pid, File, 0, payload(Payload));
change(Pid, {write, Path, Offset, Payload}) ->
    written(Pid, file(Pid, Path), Offset, payload(Payload));
change(Pid, {append, Path, Payload}) ->
    {ok, _, _} = erx_media_volume:append(Pid, file(Pid, Path), payload(Payload)),
    ok;
change(Pid, {truncate, Path, Size}) ->
    ok = erx_media_volume:truncate(Pid, file(Pid, Path), Size);
change(Pid, {setattr, Path, Changes}) ->
    ok = erx_media_volume:setattr(Pid, node_at(Pid, Path), Changes);
change(Pid, {remove, Path}) ->
    {Dir, Name} = parent(Pid, Path),
    ok = erx_media_volume:remove(Pid, Dir, Name);
change(Pid, {rmdir, Path}) ->
    {Dir, Name} = parent(Pid, Path),
    ok = erx_media_volume:rmdir(Pid, Dir, Name);
change(Pid, {rename, From, To}) ->
    {FromDir, FromName} = parent(Pid, From),
    {ToDir, ToName} = parent(Pid, To),
    ok = erx_media_volume:rename(Pid, FromDir, FromName, ToDir, ToName);
change(Pid, {fill, Path, Payload}) ->
    {Dir, Name} = parent(Pid, Path),
    {ok, file, File} = erx_media_volume:create(Pid, Dir, Name),
    {filled, filled(Pid, File, 0, payload(Payload))};
change(Pid, {refused, Op}) ->
    try change(Pid, Op) of
        Unexpected -> {not_refused, Unexpected}
    catch error:{badmatch, {error, Errno}} -> {error, Errno}
    end.

%% Bytes written at Offset of File whole, however many calls the volume takes.
written(_Pid, _File, _Offset, <<>>) ->
    ok;
written(Pid, File, Offset, Bytes) ->
    {ok, Count} = erx_media_volume:write(Pid, File, Offset, Bytes),
    true = Count > 0,
    written(Pid, File, Offset + Count, binary:part(Bytes, Count, byte_size(Bytes) - Count)).

%% Chunk written again and again from Offset until the volume has no room; the size
%% File reaches. A short write is the volume's last.
filled(Pid, File, Offset, Chunk) ->
    case erx_media_volume:write(Pid, File, Offset, Chunk) of
        {ok, Count} when Count =:= byte_size(Chunk) -> filled(Pid, File, Offset + Count, Chunk);
        {ok, Count} -> Offset + Count;
        {error, enospc} -> Offset
    end.

payload({file, Path}) ->
    {ok, Bytes} = file:read_file(Path),
    Bytes.

%% The directory that holds Path, and Path's last name.
parent(Pid, Path) ->
    Names = binary:split(Path, <<"/">>, [global]),
    {Dirs, [Name]} = lists:split(length(Names) - 1, Names),
    {walked(Pid, Dirs), Name}.

node_at(Pid, Path) -> walked(Pid, binary:split(Path, <<"/">>, [global])).

file(Pid, Path) ->
    {Dir, Name} = parent(Pid, Path),
    {ok, file, File} = erx_media_volume:walk(Pid, Dir, Name),
    File.

walked(Pid, Names) ->
    {ok, dir, Root} = erx_media_volume:root(Pid),
    lists:foldl(fun(Name, Dir) -> {ok, _, Next} = erx_media_volume:walk(Pid, Dir, Name), Next end, Root, Names).
