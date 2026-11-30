%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_prim_file_stand_in).
-moduledoc """
A stand-in for erXos's prim_file beneath erx_file_description in
erx_prog_handler's tests, whose stock emulator has no erXos prim_file:
test/host/erx_prog_handler_test.rb compiles the real erx_file_description
with this module's name in place of prim_file's. The namespace is the table
the test puts under the persistent term {erx_file_description, table}, or
the release slice alone. An open or a path call answers enoent, and is told
first to the process persistent_term names under erx_win, if any, as
`{erx_win, {open, Path, Table}}` or `{erx_win, {path_call, Call, Table}}`.
A path call made while persistent_term names a process under
{erx_prim_file_stand_in, hold} is withheld instead, as a server that has not
answered yet: that process is sent `{held, Call, Caller}` and the call
answers what a `{release, Answer}` to the caller brings.
""".

-export([erx_mounts/0, erx_open_at/5, erx_call_at/3]).

erx_mounts() ->
    persistent_term:get({erx_file_description, table},
                        [#{point => [], provider => release, root => [], rights => ro}]).

erx_open_at(Path, _Flags, _Mode, Table, _Cwd) ->
    tell({open, Path, Table}),
    {error, enoent}.

erx_call_at(Call, Table, _Cwd) ->
    case persistent_term:get({?MODULE, hold}, undefined) of
        Test when is_pid(Test) ->
            Test ! {held, Call, self()},
            receive {release, Answer} -> Answer end;
        undefined ->
            tell({path_call, Call, Table}),
            {error, enoent}
    end.

tell(What) ->
    case persistent_term:get(erx_win, undefined) of
        Test when is_pid(Test) -> Test ! {erx_win, What};
        undefined -> ok
    end.
