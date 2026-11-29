%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_cmd_newfs_msdos).
-moduledoc """
`newfs_msdos [options] file`: writes an empty FAT16 or FAT32 volume onto a
drive's raw file or into an image file, with FreeBSD 15.1's command line and
FreeBSD's layout (docs/design-newfs-msdos.md).

* **The command line** is parsed with FreeBSD's option string
  (newfs_msdos.c:76), so a letter erXos refuses is named, not reported as
  unknown, and each number is read as FreeBSD's argtou/argtooff read it, with
  FreeBSD's messages ("The surface"). It gives erx_fat_format's options().
* **plan/2** is the layout (erx_fat_format:layout/2) and its written set, judged
  by the readers before anything is opened: the media domain's table reader must
  find no table, and its decision for the volume (erx_media_volume:reading/2)
  must read FAT of the layout's type and mount it writable. Each read the readers
  make is answered from erx_fat_format:sector/2 for a sector of the written set
  and raises `{not_written, N}` for any other, so no reader judges a sector the
  format leaves as it was. A plan they refuse is refused with their reason. FAT12
  by size is refused with the form that works (erx_fat_format:fat16_hint/3, whose
  search runs this same plan/2).
* **The effect** ("Writing"): the size from `stat` (or `-C`), the plan, one open,
  the size again from `fstat` on the open file, refused with nothing written if it
  changed, then the written set but sector 0 in ascending runs of at most 128
  sectors, a flush, sector 0, and a flush. `-N` prints and opens nothing.

Every effect goes through an io() map of functions, the file module's by
default (run/2) and a test's own through run/3. Every refusal is the command's
one failure path: a throw caught once in run/3, printed as `newfs_msdos:
MESSAGE` on standard error, status 1.
""".

-behaviour(erx_cmd).
-erx_command(newfs_msdos).
-erx_usage("newfs_msdos [ -options ] special [disktype]").
-erx_needs_apps([erx_fat, erx_media]).

-export([run/2, run/3, plan/2, message/2]).
-export_type([io/0, plan/0, refusal/0]).

-include_lib("kernel/include/file.hrl").
-include("generated/erx_abi.hrl").

%% FreeBSD's option string (newfs_msdos.c:76): every letter it knows, so that a
%% letter erXos refuses is recognized and named.
-define(OPTIONS, "@:NAB:C:F:I:L:O:S:a:b:c:e:f:h:i:k:m:n:o:r:s:T:u:").
-define(SECTOR, 512).
%% The most sectors one write carries: the file protocol's largest request
%% (abi/protocols/9p.txt, p9_io_max), which the raw files take.
-define(RUN_SECTORS, (?ERX_P9_IO_MAX div ?SECTOR)).
-define(FAILED, {error, {reported, <<"1">>}}).
-define(UNIX_EPOCH_GREGORIAN, 62167219200).

-doc """
The effects the command makes, each a function: `stat` of a path (its type, its
size in bytes and its modification time in UNIX seconds); `open` of a path for
reading and writing; `resize`, which empties an open file and sets its size, for
`-C`; `fstat`, the size of an open file in bytes; `pwrite`, `sync` and `close`;
and `clock`, the time to format at, as the UNIX seconds of the local calendar
time and the microsecond.
""".
-type io() :: #{stat := fun((binary()) -> {ok, #{type := atom(), size := non_neg_integer(), mtime := integer()}}
                                        | {error, term()}),
                open := fun((binary()) -> {ok, term()} | {error, term()}),
                resize := fun((term(), non_neg_integer()) -> ok | {error, term()}),
                fstat := fun((term()) -> {ok, non_neg_integer()} | {error, term()}),
                pwrite := fun((term(), non_neg_integer(), binary()) -> ok | {error, term()}),
                sync := fun((term()) -> ok | {error, term()}),
                close := fun((term()) -> ok | {error, term()}),
                clock := fun(() -> {non_neg_integer(), 0..999999})}.

-doc "A layout the readers accept, and the sectors its format writes.".
-type plan() :: #{layout := erx_fat_format:layout(), written := [erx_fat_format:run()]}.

-doc """
Why a plan is refused: the layout's own refusal, or the readers' verdict on it
(docs/design-newfs-msdos.md, "The verdict's refusals").
""".
-type refusal() :: erx_fat_format:refusal() | {verdict, verdict()}.
-type verdict() :: {table, atom()}
                 | {fat_size, FatSectors :: pos_integer(), Clusters :: pos_integer(), 16 | 32}
                 | {type, Clusters :: pos_integer(), 16 | 32}
                 | {longer_than_file, Size :: pos_integer(), FileSectors :: non_neg_integer()}
                 | {too_large, Clusters :: pos_integer(), Max :: pos_integer()}
                 | {format, erx_media_probe:name(), Oem :: binary() | none}
                 | {unmountable, iodata()}.

%% What the command line asks for: the format's options but its time, the
%% operand (undefined until the options are folded and the operands read), -N,
%% -C's size in bytes (0 when not given, as in FreeBSD) and -T.
-record(command, {options = #{} :: map(),
                  file :: binary() | undefined,
                  no_create = false :: boolean(),
                  create = 0 :: non_neg_integer(),
                  timestamp = none :: binary() | none}).

%% ---------------------------------------------------------------------------
%% The command
%% ---------------------------------------------------------------------------

run(Args, Ctx) -> run(Args, Ctx, io()).

-doc "run/2 with its effects made through Io.".
-spec run([binary()], erx_cmd:ctx(), io()) -> ok | {error, usage} | {error, {reported, binary()}}.
run(Args, Ctx, Io) ->
    try
        newfs(command(Args), Ctx, Io)
    catch
        throw:{?MODULE, usage} ->
            {error, usage};
        throw:{?MODULE, Message} ->
            erx_cmd:say(Ctx, ["newfs_msdos: ", Message, $\n]),
            ?FAILED
    end.

refuse(Message) -> throw({?MODULE, Message}).

newfs(#command{options = Options0, file = File, no_create = NoCreate, create = Create} = Command, Ctx, Io) ->
    Path = erx_cmd:path(Ctx, File),
    Options = Options0#{time => time(Command, Ctx, Io)},
    Sectors = case Create of
                  0 -> stat_sectors(Path, File, Io);
                  Bytes -> Bytes div ?SECTOR
              end,
    Plan = case plan(Options, Sectors) of
               {ok, Accepted} -> Accepted;
               {error, Refusal} -> refuse(message(Refusal, File))
           end,
    case NoCreate of
        true -> report(Plan, File, Ctx);
        false -> format(Plan, Path, File, Create, Sectors, Ctx, Io)
    end.

%% The file's size in sectors before the open (step 1 of "Writing").
stat_sectors(Path, File, #{stat := Stat}) ->
    case Stat(Path) of
        {ok, #{type := directory}} -> refuse(not_a_file(File));
        {ok, #{size := Bytes}} -> Bytes div ?SECTOR;
        {error, Reason} -> refuse([File, ": ", erx_cmd:format_error(Reason)])
    end.

not_a_file(File) -> [File, ": name a file; a drive's sectors are /media/raw/diskN/data or sN.data"].

%% The format's time: -T's file's modification time or number of seconds, or the
%% clock's local time (mkfs_msdos.c:711-720).
time(#command{timestamp = none}, _Ctx, #{clock := Clock}) ->
    Clock();
time(#command{timestamp = Arg}, Ctx, #{stat := Stat}) ->
    case Stat(erx_cmd:path(Ctx, Arg)) of
        {ok, #{mtime := Mtime}} when Mtime >= 0 -> {Mtime, 0};
        _ ->
            case number(Arg) of
                {ok, Seconds} -> {Seconds, 0};
                error -> refuse(["Can't parse timestamp '", Arg, "'"])
            end
    end.

%% Steps 3 to 8 of "Writing".
format(Plan = #{layout := Layout, written := Written}, Path, File, Create, Sectors, Ctx, Io) ->
    #{fstat := Fstat, pwrite := Pwrite, sync := Sync, close := Close} = Io,
    Fd = opened(Path, File, Create, Io),
    try
        case Fstat(Fd) of
            {ok, Bytes} when Bytes div ?SECTOR =:= Sectors -> ok;
            {ok, Bytes} ->
                refuse([File | io_lib:format(": its size changed from ~b to ~b sectors as it was opened; nothing was written",
                                             [Sectors, Bytes div ?SECTOR])]);
            {error, Reason} -> refuse([File, ": ", erx_cmd:format_error(Reason)])
        end,
        report(Plan, File, Ctx),
        Write = fun({First, Count}) -> Pwrite(Fd, First * ?SECTOR, sectors(Layout, First, Count)) end,
        lists:foreach(fun(Run) -> wrote(Write(Run), File) end, runs(Written)),
        wrote(Sync(Fd), File),
        wrote(Write({0, 1}), File),
        wrote(Sync(Fd), File)
    after
        Close(Fd)
    end.

%% Step 3: the one open, which with -C also creates the file, empties it and sets its
%% size, as FreeBSD's open with O_CREAT | O_TRUNC and ftruncate (mkfs_msdos.c:270-285).
%% Without -C the open, as every Erlang open for writing does, creates a file missing
%% at the path, unlike FreeBSD's O_RDWR: a file removed after the stat is left there
%% empty, and the size check refuses the format with nothing written. A raw file
%% cannot be created (erx_media_raw_tree), so only image files can meet this.
opened(Path, File, 0, #{open := Open}) ->
    case Open(Path) of
        {ok, Fd} -> Fd;
        {error, Reason} -> refuse([File, ": ", erx_cmd:format_error(Reason)])
    end;
opened(Path, File, Create, #{open := Open, resize := Resize, close := Close}) ->
    case Open(Path) of
        {ok, Fd} ->
            case Resize(Fd, Create) of
                ok -> Fd;
                {error, Reason} ->
                    Close(Fd),
                    refuse(io_lib:format("failed to initialize ~b bytes: ~ts", [Create, erx_cmd:format_error(Reason)]))
            end;
        {error, Reason} ->
            refuse(["failed to create ", File, ": ", erx_cmd:format_error(Reason)])
    end.

wrote(ok, _File) -> ok;
wrote({error, Reason}, File) ->
    refuse([File, ": write failed: ", erx_cmd:format_error(Reason), "; the volume is not formatted"]).

%% The written set but sector 0, in ascending runs of at most ?RUN_SECTORS sectors.
runs(Written) ->
    lists:append([split(First, Count) || {First0, Count0} <- Written,
                                         {First, Count} <- [without_zero(First0, Count0)], Count > 0]).

without_zero(0, Count) -> {1, Count - 1};
without_zero(First, Count) -> {First, Count}.

split(First, Count) when Count =< ?RUN_SECTORS -> [{First, Count}];
split(First, Count) -> [{First, ?RUN_SECTORS} | split(First + ?RUN_SECTORS, Count - ?RUN_SECTORS)].

sectors(Layout, First, Count) ->
    << <<(erx_fat_format:sector(Layout, N))/binary>> || N <- lists:seq(First, First + Count - 1) >>.

%% FreeBSD's warnings on standard error, then its two lines on standard output.
report(#{layout := Layout}, File, Ctx) ->
    {Lines, Warnings} = erx_fat_format:report(Layout, File),
    lists:foreach(fun(Warning) -> erx_cmd:say(Ctx, ["newfs_msdos: ", Warning, $\n]) end, Warnings),
    erx_cmd:write(Ctx, Lines).

%% ---------------------------------------------------------------------------
%% The command line
%% ---------------------------------------------------------------------------

%% FreeBSD's main (newfs_msdos.c:75-184): each option in order, the first
%% refusal ending the parse; then the operands and the checks between options.
command(Args) ->
    case erx_cmd:getopt(Args, ?OPTIONS) of
        {ok, Flags, Operands} -> operands(lists:foldl(fun option/2, #command{}, Flags), Operands);
        {error, usage} -> throw({?MODULE, usage})
    end.

operands(#command{} = Command, [File]) ->
    checked(Command#command{file = File});
operands(#command{}, [_File, DiskType]) ->
    refuse([DiskType, ": erXos has no disktab"]);
operands(#command{}, _Operands) ->
    throw({?MODULE, usage}).

checked(#command{no_create = true, create = Create}) when Create > 0 ->
    refuse("create (-C) is incompatible with -N");
checked(#command{create = 0, file = File} = Command) ->
    case binary:match(File, <<"/">>) of
        nomatch -> refuse(not_a_file(File));
        _ -> Command
    end;
checked(Command) ->
    Command.

option($N, C) -> C#command{no_create = true};
option($A, C) -> set(align, true, C);
option({$C, Arg}, C) -> C#command{create = offset(Arg, "create size")};
option({$F, Arg}, C) when Arg =:= <<"12">>; Arg =:= <<"16">>; Arg =:= <<"32">> ->
    set(fat_type, binary_to_integer(Arg), C);
option({$F, Arg}, _C) -> refuse([Arg, ": bad FAT type"]);
option({$I, Arg}, C) -> set(volume_id, unsigned(Arg, 0, 16#ffffffff, "volume ID"), C);
option({$L, Arg}, C) -> set(label, Arg, C);
option({$O, Arg}, C) -> set(oem, Arg, C);
option({$S, Arg}, C) ->
    case unsigned(Arg, 1, 16#ffff, "bytes/sector") of
        ?SECTOR -> C;
        _ -> refuse(["-S ", Arg, ": erXos drives have 512-byte sectors"])
    end;
option({$b, Arg}, C) -> set(cluster, {b, unsigned(Arg, 1, 16#ffffffff, "block size")}, C);
option({$c, Arg}, C) -> set(cluster, {c, unsigned(Arg, 1, 16#ff, "sectors/cluster")}, C);
option({$i, Arg}, C) -> set(info_sector, unsigned(Arg, 1, 16#ffff, "info sector"), C);
option({$k, Arg}, C) -> set(backup_sector, unsigned(Arg, 1, 16#ffff, "backup sector"), C);
option({$m, Arg}, C) -> set(media, unsigned(Arg, 0, 16#ff, "media descriptor"), C);
option({$n, Arg}, C) -> set(fats, unsigned(Arg, 1, 16#ff, "number of FATs"), C);
option({$r, Arg}, C) -> set(reserved, unsigned(Arg, 1, 16#ffff, "reserved sectors"), C);
option({$s, Arg}, C) -> set(size, unsigned(Arg, 1, 16#ffffffff, "file system size"), C);
option({$T, Arg}, C) -> C#command{timestamp = Arg};
option({Letter, _Arg}, _C) -> refuse(refused(Letter)).

set(Key, Value, #command{options = Options} = C) -> C#command{options = Options#{Key => Value}}.

%% The options FreeBSD has and erXos refuses (docs/design-newfs-msdos.md, "Options").
refused($@) -> "-@ is not supported: format the volume's file, /media/raw/diskN/sN.data";
refused($B) -> "-B is not supported: nothing boots a PC from a volume erXos formats";
refused($a) -> "-a is not supported: a FAT smaller than its clusters makes a volume erXos does not mount";
refused($e) -> "-e is not supported: the FAT16 root holds 512 entries";
refused($f) -> "-f is not supported: every standard floppy format is FAT12";
refused(Letter) when Letter =:= $h; Letter =:= $o; Letter =:= $u ->
    [$-, Letter, " is not supported: erXos volumes have no disk geometry or hidden sectors"].

%% FreeBSD's argtou (newfs_msdos.c:192-204): strtoul's numbers, within Lo to Hi.
unsigned(Arg, Lo, Hi, What) ->
    case number(Arg) of
        {ok, N} when N >= Lo, N =< Hi -> N;
        _ -> refuse([Arg, ": bad ", What])
    end.

%% FreeBSD's argtooff (newfs_msdos.c:209-252): a number with at most one suffix,
%% s, k, m or g in either case.
offset(Arg, What) ->
    {Digits, Suffix} = case number(Arg) of
                           {ok, _} -> {Arg, <<>>};
                           error when byte_size(Arg) > 1 -> split_binary(Arg, byte_size(Arg) - 1);
                           error -> {Arg, <<>>}
                       end,
    case {number(Digits), shift(Suffix)} of
        %% strtoll's range: FreeBSD refuses a size it would overflow.
        {{ok, N}, {ok, Shift}} when N bsl Shift =< 16#7fffffffffffffff -> N bsl Shift;
        {{ok, _}, unsupported} -> refuse([Arg, ": not supported yet ", What]);
        _ -> refuse([Arg, ": bad ", What])
    end.

shift(<<>>) -> {ok, 0};
shift(<<S>>) when S =:= $s; S =:= $S -> {ok, 9};
shift(<<K>>) when K =:= $k; K =:= $K -> {ok, 10};
shift(<<M>>) when M =:= $m; M =:= $M -> {ok, 20};
shift(<<G>>) when G =:= $g; G =:= $G -> {ok, 30};
shift(<<P>>) when P =:= $p; P =:= $P; P =:= $l; P =:= $L -> unsupported;
shift(_) -> error.

%% A number as strtoul(3) reads one in base 0, the whole argument: decimal, 0x or 0X
%% hexadecimal, or octal after a leading 0.
number(<<"0", X, Hex/binary>>) when (X =:= $x orelse X =:= $X), Hex =/= <<>> -> digits(Hex, 16);
number(<<"0", Octal/binary>>) when Octal =/= <<>> -> digits(Octal, 8);
number(Decimal) when Decimal =/= <<>> -> digits(Decimal, 10);
number(<<>>) -> error.

digits(Digits, Base) ->
    case lists:all(fun(Digit) -> in_base(digit(Digit), Base) end, binary_to_list(Digits)) of
        true -> {ok, binary_to_integer(Digits, Base)};
        false -> error
    end.

digit(D) when D >= $0, D =< $9 -> D - $0;
digit(D) when D >= $a, D =< $f -> D - $a + 10;
digit(D) when D >= $A, D =< $F -> D - $A + 10;
digit(_) -> none.

in_base(Value, Base) -> is_integer(Value) andalso Value < Base.

%% ---------------------------------------------------------------------------
%% The plan and the readers' verdict
%% ---------------------------------------------------------------------------

-doc """
The plan for Options on a file of FileSectors sectors (see the module's doc), or
why there is none: the layout's refusal, FAT12 by size with the form that works,
or the readers' verdict.
""".
-spec plan(erx_fat_format:options(), non_neg_integer()) -> {ok, plan()} | {error, refusal()}.
plan(Options, FileSectors) ->
    case judged(Options, FileSectors) of
        {error, {fat12, none}} ->
            Accepts = fun(Other, Sectors) -> element(1, judged(Other, Sectors)) =:= ok end,
            {error, erx_fat_format:fat16_hint(Options, FileSectors, Accepts)};
        Judged ->
            Judged
    end.

judged(Options, FileSectors) ->
    case erx_fat_format:layout(Options, FileSectors) of
        {ok, Layout} ->
            Plan = #{layout => Layout, written => erx_fat_format:written(Layout, erx_media_probe:sectors())},
            case verdict(Plan, Options, FileSectors) of
                ok -> {ok, Plan};
                Verdict -> {error, {verdict, Verdict}}
            end;
        {error, _Refusal} = Refused ->
            Refused
    end.

%% The readers over the plan's sectors: the table, then the volume's decision.
verdict(#{layout := Layout} = Plan, Options, FileSectors) ->
    Read = fun(N) -> {ok, written_sector(Plan, N)} end,
    case erx_media_table:read(FileSectors, #{0 => erx_fat_format:sector(Layout, 0)}) of
        {none, [#{first := 0, length := FileSectors}]} ->
            Reads = #{read => Read,
                      read_run => fun(First, Count) ->
                                          {ok, << <<(written_sector(Plan, N))/binary>>
                                                  || N <- lists:seq(First, First + Count - 1) >>}
                                  end,
                      run_max => ?RUN_SECTORS,
                      flush => fun() -> ok end},
            {Outcome, _Fat} = erx_media_volume:reading(Reads, FileSectors),
            judge(Outcome, Layout, Read, Options, FileSectors);
        Answer ->
            {table, element(1, Answer)}
    end.

%% A sector the format writes; a reader that asks for any other has judged bytes the
%% format leaves as they were, a defect of the plan, not of its options.
written_sector(#{layout := Layout, written := Written}, N) ->
    case lists:any(fun({First, Count}) -> N >= First andalso N < First + Count end, Written) of
        true -> erx_fat_format:sector(Layout, N);
        false -> erlang:error({not_written, N})
    end.

judge(#{format := fat, fat := Type, mount := Mount} = Outcome, Layout, Read, Options, FileSectors) ->
    Planned = erx_fat_format:type(Layout),
    Clusters = erx_fat_format:clusters(Layout),
    case Mount of
        _ when Type =/= Planned -> {type, Clusters, Planned};
        rw -> ok;
        {ro, too_large} -> {too_large, Clusters, erx_fat:checked_clusters_max()};
        {ro, _} -> {unmountable, erx_media_volume:ro_reason(Outcome)};
        {none, {failed, not_its_volume}} -> admission(Read, Layout, Options, FileSectors);
        {none, Why} -> {unmountable, erx_cmd:format_error(Why)}
    end;
judge(#{format := Format}, _Layout, _Read, Options, _FileSectors) ->
    {format, Format, maps:get(oem, Options, none)}.

%% The reason the FAT server does not admit the volume, in the layout's numbers.
admission(Read, Layout, Options, FileSectors) ->
    Clusters = erx_fat_format:clusters(Layout),
    case erx_fat:admission(Read, FileSectors) of
        {error, {not_its_volume, fat_size}} ->
            {fat_size, erx_fat_format:fat_sectors(Layout), Clusters, erx_fat_format:type(Layout)};
        {error, {not_its_volume, fat32_fields}} -> {type, Clusters, erx_fat_format:type(Layout)};
        {error, {not_its_volume, longer_than_file}} -> {longer_than_file, maps:get(size, Options), FileSectors};
        {error, {not_its_volume, Reason}} -> {unmountable, atom_to_binary(Reason)};
        Other -> {unmountable, erx_cmd:format_error(Other)}
    end.

-doc """
The message newfs_msdos prints for Refusal of the operand File, without the
command's name.
""".
-spec message(refusal(), binary()) -> iodata().
message({verdict, {fat_size, FatSectors, Clusters, Type}}, _File) ->
    Need = ((Clusters + 2) * Type + ?SECTOR * 8 - 1) div (?SECTOR * 8),
    io_lib:format("FreeBSD's layout gives FATs of ~b sectors for ~b clusters, which need ~b; erXos does not write it "
                  "(another -s or -c gives another layout)", [FatSectors, Clusters, Need]);
message({verdict, {type, Clusters, 16}}, _File) ->
    io_lib:format("FreeBSD's layout gives ~b clusters, too many for FAT16; erXos does not write it "
                  "(-F 32, or another -s or -c)", [Clusters]);
message({verdict, {type, Clusters, 32}}, _File) ->
    io_lib:format("FreeBSD's layout gives ~b clusters, too few for FAT32; erXos does not write it "
                  "(another -s or -c)", [Clusters]);
message({verdict, {longer_than_file, Size, FileSectors}}, File) ->
    [io_lib:format("-s ~b: larger than ", [Size]), File, io_lib:format(" (~b sectors)", [FileSectors])];
message({verdict, {too_large, Clusters, Max}}, _File) ->
    io_lib:format("~b clusters are more than erXos mounts writable (~b); give -s for a smaller volume", [Clusters, Max]);
message({verdict, {format, Format, none}}, _File) ->
    ["the volume would read as ", atom_to_binary(Format)];
message({verdict, {format, Format, Oem}}, _File) ->
    ["-O ", Oem, ": the volume would read as ", atom_to_binary(Format)];
message({verdict, {table, Kind}}, _File) ->
    ["erXos would read the volume's boot sector as a partition table (", atom_to_binary(Kind), ")"];
message({verdict, {unmountable, Reason}}, _File) ->
    ["erXos would not mount this volume writable: ", Reason];
message(Refusal, _File) ->
    erx_fat_format:message(Refusal).

%% ---------------------------------------------------------------------------
%% The effects
%% ---------------------------------------------------------------------------

io() ->
    #{stat => fun stat/1,
      open => fun(Path) -> file:open(Path, [read, write, binary, raw]) end,
      resize => fun resize/2,
      fstat => fun(Fd) ->
                       case file:read_file_info(Fd) of
                           {ok, #file_info{size = Size}} -> {ok, Size};
                           {error, _} = Failed -> Failed
                       end
               end,
      pwrite => fun file:pwrite/3,
      sync => fun file:sync/1,
      close => fun file:close/1,
      clock => fun clock/0}.

stat(Path) ->
    case file:read_file_info(Path, [{time, posix}]) of
        {ok, #file_info{type = Type, size = Size, mtime = Mtime}} -> {ok, #{type => Type, size => Size, mtime => Mtime}};
        {error, _} = Failed -> Failed
    end.

%% O_TRUNC, then ftruncate to Bytes.
resize(Fd, Bytes) ->
    case file:position(Fd, 0) of
        {ok, 0} ->
            case file:truncate(Fd) of
                ok ->
                    case file:position(Fd, Bytes) of
                        {ok, Bytes} -> file:truncate(Fd);
                        {error, _} = Failed -> Failed
                    end;
                {error, _} = Failed -> Failed
            end;
        {error, _} = Failed -> Failed
    end.

%% The local calendar time, as FreeBSD's localtime (mkfs_msdos.c:714).
clock() ->
    Micro = erlang:system_time(microsecond),
    Local = calendar:system_time_to_local_time(Micro div 1000000, second),
    {calendar:datetime_to_gregorian_seconds(Local) - ?UNIX_EPOCH_GREGORIAN, Micro rem 1000000}.
