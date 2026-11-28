%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_media_durability).
-moduledoc """
The media service's durability facet (docs/design-drives.md, "Finishing a volume" and
"The ordered end"; abi/services/durability.txt): the mint of the service `durability`
and the facet's erx_facet callback, through which the system domain's ordered end
freezes the media service (docs/design-system.md, "Shutting down", step 2).

* **The mint.** start_link/1 names its process the mint of `durability`
  (erx_facet:provide/2), which init's ready report carries. It takes a mint request
  only in the system domain's envelope and only for the system domain itself as the
  grantee, so no other domain can hold the facet and freeze the media; a request for
  another grantee it refuses eperm, and any other message it ignores.
* **The facet.** The one request is `{checkpoint, #{freeze => true}}`, the freezing
  checkpoint: the facet calls the freeze it was started with, erx_media_sup:freeze/0
  in the domain, which finishes every mounted volume of every drive, each writing its
  last batch and having its window flush, and answers `ok` once all have, else the
  first failure. A checkpoint without a freeze answers `{error, enotsup}`: the media
  service offers none, since only the vault uses it. Anything else is refused
  `{error, badarg}` before it reaches the freeze.
* **Once.** A freeze is final. The facet freezes at its first freezing checkpoint and
  answers every later one with that first answer, so a repeated request neither
  reports the finished volumes as a failure nor turns a failure into success.

The decisions are pure, mint_request/2 and checkpoint/2; the freeze is the effect,
which a test hands start_link/1 or a grant in place of the domain's.
""".
-behaviour(erx_facet).

-export([start_link/1, mint_request/2, checkpoint/2]).
-export([mint_init/2]).
-export([init/1, admit/3]).
-export_type([freeze/0]).

-doc "The media service's freeze: `ok` once every volume finished, else the first failure.".
-type freeze() :: fun(() -> ok | {error, atom()}).
%% What the facet has answered: no freezing checkpoint yet, or the first one's answer.
-type frozen() :: no | {yes, ok | {error, atom()}}.

-doc """
Starts the mint of `durability`, linked to the caller, erx_media_sup. Freeze is the
media service's freeze, which every facet the mint starts calls.
""".
-spec start_link(freeze()) -> {ok, pid()}.
start_link(Freeze) when is_function(Freeze, 0) ->
    proc_lib:start_link(?MODULE, mint_init, [self(), Freeze]).

-doc false.
mint_init(Parent, Freeze) ->
    ok = erx_facet:provide(durability, self()),
    proc_lib:init_ack(Parent, {ok, self()}),
    mint(erx_kernel_records:system_domain(), Freeze).

mint(System, Freeze) ->
    receive
        Message ->
            _ = case mint_request(System, Message) of
                    {grant, Tag, Grant} -> erx_facet:minted(Tag, facet(Grant#{freeze => Freeze}));
                    {refuse, Tag} -> erx_facet:minted(Tag, {error, eperm});
                    unknown -> ok
                end,
            mint(System, Freeze)
    end.

%% The facet of the system domain, the one grantee (mint_request/2): it travels on this
%% domain's system connection, which no introduction makes and which lasts as long as
%% this domain, so the facet ends only with the mint, as the system domain's grants of
%% erx_fs_mint and erx_driver_ctl do. erx_connections holds no connection to the
%% system domain, so asking it for one refuses every mint.
facet(Grant) ->
    erx_facet:start(?MODULE, Grant#{ends_with => [self()], exports => erx_dist}, #{}).

-doc """
The mint's decision on Message, given the system domain's number System: a grant of
`durability` to the system domain itself, in the system domain's envelope, is
`{grant, Tag, Limits}` with the grantee added; one in that envelope for any other
grantee is `{refuse, Tag}`, which the mint answers `{error, eperm}`
(abi/services/durability.txt); any other message is `unknown`, which the mint does not
answer, since only the system domain asks for a mint.
""".
-spec mint_request(pos_integer(), term()) -> {grant, pos_integer(), map()} | {refuse, pos_integer()} | unknown.
mint_request(System, {erx_origin, System, {erx_facet_mint, Tag, durability, System, Principal, Limits}})
  when is_integer(Tag), Tag > 0, is_binary(Principal), is_map(Limits) ->
    {grant, Tag, Limits#{grantee => System}};
mint_request(System, {erx_origin, System, {erx_facet_mint, Tag, durability, Other, _Principal, _Limits}})
  when is_integer(Tag), Tag > 0, Other =/= System ->
    {refuse, Tag};
mint_request(_System, _Message) ->
    unknown.

-doc """
The answer to a checkpoint request Request, given what the facet answered before,
Frozen: the freeze to run, `freeze`, for the first freezing checkpoint; the first
answer again for a later one; and a refusal for a checkpoint without a freeze or any
other request.
""".
-spec checkpoint(term(), frozen()) -> freeze | {answer, ok | {error, atom()}}.
checkpoint({checkpoint, #{freeze := true} = Options}, no) when map_size(Options) =:= 1 ->
    freeze;
checkpoint({checkpoint, #{freeze := true} = Options}, {yes, Answer}) when map_size(Options) =:= 1 ->
    {answer, Answer};
checkpoint({checkpoint, #{freeze := false} = Options}, _Frozen) when map_size(Options) =:= 1 ->
    {answer, {error, enotsup}};
checkpoint(_Request, _Frozen) ->
    {answer, {error, badarg}}.

-doc false.
init(#{freeze := Freeze}) when is_function(Freeze, 0) ->
    {ok, #{freeze => Freeze, frozen => no}}.

%% No operation/1: the manifest's rows grant `operations none`, which erx_facet takes as
%% every operation only for a callback without it (erx_facet:operations/2); with it, the
%% empty list would refuse every checkpoint eperm before admit/3.
-doc false.
admit(Request, _From, #{freeze := Freeze, frozen := Frozen} = State) ->
    case checkpoint(Request, Frozen) of
        freeze ->
            Answer = Freeze(),
            {reply, Answer, State#{frozen := {yes, Answer}}};
        {answer, Answer} ->
            {reply, Answer, State}
    end.
