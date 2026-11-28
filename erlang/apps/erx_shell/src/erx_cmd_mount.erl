%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_cmd_mount).
-moduledoc """
`mount`: with no argument, one line for each entry of the domain's
namespace table (docs/design-files.md, "Building, binding and
mounting"), in FreeBSD's layout (sbin/mount/mount.c, prmount):
`SOURCE on POINT (TYPE, OPTIONS)`; with `[-r] SOURCE DIR`, the tree
SOURCE reaches placed at DIR too.

* **Source.** What provides the entry: `release` or `erofs` for a local
  provider, `PID:/TREE` for a grant, the server's pid and the tree it
  roots in, as NFS writes `host:/export`, and `ended` for a grant whose
  server ended. A bind's root within the provider follows as a path:
  `release:/lib`, `PID:/data/a`.
* **Type.** The file system behind the entry, FreeBSD's `f_fstypename`:
  a local provider's own (`release`, `erofs`), and a grant's as its
  server answers statfs at the entry's root. 9P2000.L's statfs carries
  the type as a number, a member of the `p9_magic` enum of
  abi/protocols/9p.txt, which type_name/1 prints by its member name; a
  number the enum does not hold prints in hex, as the server sent it,
  and a server that does not answer, or an ended
  grant, prints `-`, as a command prints a value it does not have
  (docs/design-shell.md, SH3).
* **Options.** FreeBSD's words (MNTOPT_NAMES in sys/sys/mount.h), in
  their order: `local` for a provider the domain reads itself, and
  `read-only` for rights other than `rw`. FreeBSD has no word for a
  grant, a tree another process serves; `grant` stands where `local`
  would, since a grant is the one kind of entry that is not local.

Each name goes through the field escape, so a line holds no control
character, and the type is a name of type_name/1's or a number of at most
ten characters, never text a server chose. The table is erXos's, so a
runtime without one, such as stock OTP on the host, answers `enotsup`.

`mount [-r] SOURCE DIR` is `erx_ns:bind/2`, and with `-r` its `bind/3`
with `[ro]` (docs/design-drives.md, "Placing a volume"): the entry at DIR
is the one SOURCE lies on, rooted at SOURCE's place, so it reaches
whatever that place holds at each lookup, and `-r` makes it a read-only
view, under which writes answer `erofs` while other entries may still
write the tree. It is the session's act alone and sends the server
nothing. The name is FreeBSD's and promises less: a session holds no
device and a server names its own formats, so a SOURCE under `/dev` and a
`-t` option are refused with a message naming the form that works,
`mount [-r] /media/diskN/sN DIR`, and the table is left as it was.
`umount` is erx_cmd_umount.
""".

-behaviour(erx_cmd).
-erx_command(mount).
-erx_usage("mount | mount [-r] SOURCE DIR").

-export([run/2]).
-export([line/2, type_name/1]).

-include("generated/erx_abi.hrl").

%% The type of the file system behind an entry: a local provider's own, the number a
%% grant's server answered statfs with, or unknown when there is none.
-type fs_type() :: release | erofs | {magic, 0..16#ffffffff} | unknown.

%% What a command line asks: the listing, a bind of one absolute path at another, a
%% refusal naming the operand that asks for a device or a type, or a usage error.
-type request() :: list | {bind, From :: binary(), To :: binary(), [] | [ro]}
                 | {refused, Subject :: binary()} | usage.

run(Args, Ctx) ->
    case request(Args, erx_cmd:cwd(Ctx)) of
        list -> list(Ctx);
        {bind, From, To, Options} -> bind(From, To, Options, Ctx);
        {refused, Subject} -> refuse(Subject, Ctx);
        usage -> {error, usage}
    end.

%% What mount's arguments ask, against the working directory Cwd: no argument lists,
%% [-r] SOURCE DIR binds, read-only with -r, and any -t, or a SOURCE that lies under
%% /dev once resolved, is refused naming it.
-spec request([binary()], binary()) -> request().
request([], _Cwd) ->
    list;
request(Args, Cwd) ->
    case erx_cmd:getopt(Args, "rt:") of
        {ok, Flags, Operands} -> placing(Flags, Operands, Cwd);
        {error, usage} -> usage
    end.

placing(Flags, Operands, Cwd) ->
    case {lists:keymember($t, 1, Flags), Operands} of
        {true, _} ->
            {refused, <<"-t">>};
        {false, [Source, Dir]} ->
            From = erx_cmd:path(Cwd, Source),
            case under_dev(From) of
                true -> {refused, From};
                false -> {bind, From, erx_cmd:path(Cwd, Dir), options(Flags)}
            end;
        {false, _} ->
            usage
    end.

%% A resolved path, so /media/../dev is /dev and lies under it.
under_dev(<<"/dev">>) -> true;
under_dev(<<"/dev/", _/binary>>) -> true;
under_dev(_Path) -> false.

options(Flags) ->
    case lists:member($r, Flags) of
        true -> [ro];
        false -> []
    end.

list(Ctx) ->
    case erlang:function_exported(prim_file, erx_table, 0) of
        true ->
            lists:foreach(fun(Entry) -> erx_cmd:write(Ctx, line(Entry, fs_type(Entry))) end,
                          prim_file:erx_table());
        false ->
            {error, enotsup}
    end.

%% The one change: erx_ns checks the place and the point and answers why it refuses,
%% which may be either operand's fault, so the report names both.
bind(From, To, Options, Ctx) ->
    case erx_ns:bind(From, To, Options) of
        ok ->
            ok;
        {error, Reason} ->
            erx_cmd:report(Ctx, [escape(From), <<" on ">>, escape(To)], Reason),
            {error, {reported, Reason}}
    end.

refuse(Subject, Ctx) ->
    erx_cmd:say(Ctx, [<<"mount: ">>, escape(Subject),
                      <<": a session mounts a tree, not a device or a type: "
                        "mount [-r] /media/diskN/sN DIR\n">>]),
    {error, {reported, einval}}.

%% The one effect: a grant's statfs, sent through erx_file_remote as every request on a
%% grant is, at the entry's root. The server's reply is untrusted; the grammar holds its
%% type to a u32, and anything else is unknown.
-spec fs_type(map()) -> fs_type().
fs_type(#{provider := release}) -> release;
fs_type(#{provider := {erofs, _}}) -> erofs;
fs_type(#{provider := {grant, Pid, Tree}, rights := Rights, root := Root}) ->
    case erx_file_remote:statfs({Pid, Tree, Rights}, {target, Root}) of
        {ok, #{type := Magic}} when is_integer(Magic), Magic >= 0, Magic =< 16#ffffffff ->
            {magic, Magic};
        _ -> unknown
    end;
fs_type(#{}) -> unknown.

-doc "The line `mount` prints for an entry, given the type of the file system behind it.".
-spec line(map(), fs_type()) -> iodata().
line(#{point := Point, provider := Provider, root := Root, rights := Rights}, Type) ->
    [escape(source(Provider, Root)), <<" on ">>, escape(path(Point)), <<" (">>,
     lists:join(<<", ">>, [type_name(Type) | locality(Provider) ++ rights_options(Rights)]),
     <<")\n">>].

-doc """
The name of a file system type: a local provider's own, and for a number a
server answered, its member's name in the `p9_magic` enum, which the ABI file
gives as FreeBSD's name where FreeBSD has the file system (`tmpfs`, `procfs`,
`devfs`), else the name its own project gives it, and `ramfs` for the made
trees with no type of their own (the start service's tree, `/svc/machine` and a
display's window tree).
""".
-spec type_name(fs_type()) -> binary().
type_name(release) -> <<"release">>;
type_name(erofs) -> <<"erofs">>;
type_name({magic, Magic}) ->
    case lists:keyfind(Magic, 2, ?ERX_P9_MAGIC_MEMBERS) of
        {Name, Magic} -> atom_to_binary(Name);
        false -> iolist_to_binary(["0x", string:lowercase(integer_to_list(Magic, 16))])
    end;
type_name(unknown) -> <<"-">>.

%% FreeBSD's local for a provider the domain reads itself; a grant, like an NFS
%% mount, has no word, its PID:/TREE source shows another process serves it.
locality(release) -> [<<"local">>];
locality({erofs, _}) -> [<<"local">>];
locality({grant, _, _}) -> [];
locality(ended) -> [].

rights_options(rw) -> [];
rights_options(_) -> [<<"read-only">>].

escape(Text) -> erx_text:escape_field(Text).

source(release, Root) -> named_source(<<"release">>, Root);
source({erofs, _Fs}, Root) -> named_source(<<"erofs">>, Root);
source({grant, Pid, Tree}, Root) ->
    iolist_to_binary([pid_to_list(Pid), $:, path([Tree | Root])]);
source(ended, Root) -> named_source(<<"ended">>, Root).

named_source(Name, []) -> Name;
named_source(Name, Root) -> iolist_to_binary([Name, $:, path(Root)]).

path([]) -> <<"/">>;
path(Names) -> iolist_to_binary([[$/, Name] || Name <- Names]).
