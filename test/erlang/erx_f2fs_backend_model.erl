%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_f2fs_backend_model).
-moduledoc """
The reference model as an erx_f2fs_interp backend: each request answers
the first reply the model gives, and its committed version counts the
times the model's durable trees changed. A trace of the model must check
against the model, which tests the interpreter and the generator apart
from any file system.
""".
-behaviour(erx_f2fs_interp).

-export([start/1, request/2, committed/1, current/1, durable/1, stop/1]).

start(_Geometry) ->
    {{erx_f2fs_model:new(), 0}, crypto:hash(sha256, <<>>)}.

request(Op, {Model, Version}) ->
    {Model1, [Reply | _]} = erx_f2fs_model:step(Op, Model),
    case erx_f2fs_model:durable(Model1) =:= erx_f2fs_model:durable(Model) of
        true -> {Reply, {Model1, Version}};
        false -> {Reply, {Model1, Version + 1}}
    end.

committed({_Model, Version}) -> Version.

current({Model, _}) -> erx_f2fs_model:listing(erx_f2fs_model:tree(Model)).

durable({Model, _}) ->
    [Tree | _] = erx_f2fs_model:durable(Model),
    erx_f2fs_model:listing(Tree).

stop(_State) -> ok.
