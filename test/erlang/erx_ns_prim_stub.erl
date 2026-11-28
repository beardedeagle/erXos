%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

%% prim_file as erx_ns's process sees it, for erx_ns_tests on stock's emulator: the
%% mounts read as prim_file:erx_mounts/0 reads them, and a walk of a bind's source as
%% prim_file:erx_walk/2 answers it. The walk reaches the grant's server only where a
%% test asks (the persistent term erx_ns_prim_stub_walk); otherwise every name is a
%% directory, since most tests bind on grants that serve nothing.

-module(erx_ns_prim_stub).

-export([erx_mounts/0, erx_walk/2]).

erx_mounts() ->
    persistent_term:get(erx_ns, [#{point => [], provider => release, root => [], rights => ro}]).

erx_walk(#{provider := {grant, Pid, Tree}, rights := Rights}, Names) ->
    case persistent_term:get(erx_ns_prim_stub_walk, false) of
        true -> erx_file_remote:walk({Pid, Tree, Rights}, Names);
        false -> {[directory || _ <- Names], ok}
    end;
erx_walk(_Entry, Names) ->
    {[directory || _ <- Names], ok}.
