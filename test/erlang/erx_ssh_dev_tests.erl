%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

%% erx_ssh_dev's daemon on stock OTP (docs/design-ssh.md, "Stages", stage 1):
%% root logs in with the development key or a key of root's home copy, gets a
%% shell on a tty whose size and ending reach the channel, an exec on that tty when
%% it asked for one and as a job without one, a command out of bounds refused;
%% another user name with that key and root with another key are
%% refused, a key in authorized_keys2 beside the file included, an empty or
%% missing keys file admits no one, a home file whose key line carries options,
%% or that is past 16 KiB, admits none of its keys, the host key is made once,
%% owner-only and whole, its directory synced after its rename, kept, and a damaged
%% one refuses the start, a start removes the private keys a stopped install left
%% and nothing else, a start that fails is tried again after a pause that doubles to
%% a minute or at once at an installation, and start/1
%% refuses a runtime whose release is not a development build's. The import
%% writes the medium's keys as the home copy only when there is none and the
%% medium answers a key, never replaces one, and never writes an empty file.
%% The tty is a stand-in
%% (tty/3) that speaks the six messages: it reports its size and TERM as
%% output, echoes input, ends with the status `exit N` names and with sigint
%% on Ctrl-C, as the session's line discipline would. The job relay is a stand-in
%% too (job/1) that speaks the job messages, tagged with the channel's alias as
%% erx_ssh_job tags them, and checks the channel keeps to them: pieces of at most
%% tty_line_data_max bytes, one unanswered at a time, each output answered before
%% the next. A job whose input is not answered holds the client to the window it
%% was given, and a job message without the alias, from another process, changes
%% nothing. The work directory is ERX_SSH_DEV_WORK, which the host test makes and
%% removes.
-module(erx_ssh_dev_tests).

-include_lib("eunit/include/eunit.hrl").
-include("generated/erx_abi.hrl").
-include_lib("kernel/include/file.hrl").
-include_lib("public_key/include/public_key.hrl").

daemon_test_() ->
    {setup, fun start/0, fun stop/1,
     fun(Context) ->
             [?_test(the_banner_names_erxos(Context)),
              ?_test(a_shell_runs_on_a_tty(Context)),
              ?_test(ctrl_c_ends_with_int(Context)),
              ?_test(exec_runs_as_a_job(Context)),
              ?_test(a_job_that_crashes_ends_with_1(Context)),
              ?_test(a_malformed_job_message_closes_the_channel(Context)),
              ?_test(the_window_waits_for_the_job(Context)),
              ?_test(an_untagged_job_message_changes_nothing(Context)),
              ?_test(ssh_messages_of_another_channel_change_nothing(Context)),
              ?_test(an_end_of_input_before_exec_reaches_the_job(Context)),
              ?_test(exec_runs_on_a_tty(Context)),
              ?_test(an_exec_out_of_bounds_is_refused(Context)),
              ?_test(root_logs_in_with_a_home_key(Context)),
              ?_test(a_home_line_with_options_admits_none(Context)),
              ?_test(a_home_file_past_16_kib_admits_none(Context)),
              ?_test(another_user_is_refused(Context)),
              ?_test(another_key_is_refused(Context)),
              ?_test(the_host_key_is_kept(Context)),
              ?_test(no_keys_admit_no_one(Context)),
              ?_test(the_host_key_is_owner_only(Context)),
              ?_test(an_existing_directory_is_narrowed(Context)),
              ?_test(the_rename_is_synced_into_its_directory(Context)),
              ?_test(only_stale_keys_of_this_module_are_removed(Context))]
     end}.

%% Stock OTP's release has no build facts, so it is not a development build's.
start_refuses_a_release_build_test() ->
    ?assertMatch({error, {not_development, _}}, erx_ssh_dev:start(0)).

%% The build kind start/1 takes from build facts as the image build writes them:
%% only a development configuration is a development build.
the_build_kind_test() ->
    Facts = fun(Configuration) ->
                    {ok, _} = erx_build:parse_facts(<<"revision unknown\ndate unknown\nconfiguration ",
                                                      Configuration/binary, "\nkernel unknown\n">>)
            end,
    ?assertEqual([{development, true}, {local, true}, {release, false}, {release_local, false}, {unknown, false},
                  {none, false}],
                 [{development, erx_build:development_facts(Facts(<<"qemu-virt/development">>))},
                  {local, erx_build:development_facts(Facts(<<"qemu-virt/development-local">>))},
                  {release, erx_build:development_facts(Facts(<<"qemu-virt/release">>))},
                  {release_local, erx_build:development_facts(Facts(<<"qemu-virt/release-local">>))},
                  {unknown, erx_build:development_facts(Facts(<<"unknown">>))},
                  {none, erx_build:development_facts({error, {no_facts, "none"}})}]).

start() ->
    Work = os:getenv("ERX_SSH_DEV_WORK"),
    [Keys, Host, Client, Wrong, Card] = [filename:join(Work, Name) || Name <- ["keys", "host", "client", "wrong", "card"]],
    ok = lists:foreach(fun(Dir) -> ok = file:make_dir(Dir) end, [Keys, Client, Wrong, Card]),
    Public = client_key(Client),
    Login = filename:join(Keys, "authorized_keys"),
    ok = file:write_file(Login, Public),
    %% The wrong key sits beside the login key under the second name OpenSSH
    %% reads; the daemon reads exactly the file it was given.
    ok = file:write_file(filename:join(Keys, "authorized_keys2"), client_key(Wrong)),
    %% Root's home copy holds the card key's line, as the import writes it.
    ok = lists:foreach(fun(Dir) -> ok = file:make_dir(Dir) end, [filename:join(Work, "root"), filename:dirname(home(Work))]),
    ok = file:write_file(home(Work), client_key(Card)),
    {ok, Daemon} = erx_ssh_dev:daemon(0, options(Login, Host)),
    {ok, Info} = ssh:daemon_info(Daemon),
    #{work => Work, daemon => Daemon, port => proplists:get_value(port, Info),
      login => Login, host => Host, client => Client, wrong => Wrong, card => Card}.

%% The daemon's options with the stand-in tty and job relay and root's home copy in
%% the work directory.
options(Login, Host) ->
    #{keys => Login, home => home(os:getenv("ERX_SSH_DEV_WORK")), host => Host, open => fun tty/3,
      job => fun job/1}.

home(Work) -> filename:join([Work, "root", ".ssh", "authorized_keys"]).

%% The stand-in tty: it names itself to the channel, reports its size and TERM, and
%% then answers the channel's messages until the channel ends, its hangup. An exec
%% `exit N` on it writes `exec` and its size, and ends with status N.
tty(Channel, #{run := shell, size := {Rows, Columns}, vars := #{<<"TERM">> := [Term]}}, Notify) ->
    {ok, spawn(fun() ->
                       Ref = monitor(process, Channel),
                       Channel ! {tty_open, self()},
                       Channel ! {tty_output, 0, iolist_to_binary(io_lib:format("size ~b ~b ~s\r\n", [Rows, Columns, Term]))},
                       tty_loop(Channel, Ref, Notify, 1)
               end)};
tty(Channel, #{run := {exec, <<"exit ", Status/binary>>}, size := {Rows, Columns}}, Notify) ->
    {ok, spawn(fun() ->
                       Channel ! {tty_open, self()},
                       Channel ! {tty_output, 0, iolist_to_binary(io_lib:format("exec ~b ~b\r\n", [Rows, Columns]))},
                       Notify({exited, binary_to_integer(Status)})
               end)}.

tty_loop(Channel, Ref, Notify, N) ->
    receive
        {'DOWN', Ref, process, _, _} -> ok;
        {tty_taken, _} -> tty_loop(Channel, Ref, Notify, N);
        {tty_size, Rows, Columns} ->
            Channel ! {tty_output, N, iolist_to_binary(io_lib:format("size ~b ~b\r\n", [Rows, Columns]))},
            tty_loop(Channel, Ref, Notify, N + 1);
        {tty_input, _, <<3>>} -> Notify({signaled, sigint});
        {tty_input, _, <<"exit ", Status/binary>>} -> Notify({exited, binary_to_integer(Status)});
        {tty_input, _, Bytes} ->
            Channel ! {tty_output, N, Bytes},
            tty_loop(Channel, Ref, Notify, N + 1)
    end.

%% The stand-in job relay, started for the calling channel with an alias of the
%% channel's, as erx_ssh_job:start/2 starts the relay. For `exit N` it writes each
%% piece of input back as standard output, `end of input` on standard error at
%% job_eof, and ends with status N; `hold` does the same with status 0, but tells
%% the test (registered as this module) that it holds the first piece and answers
%% it only once the test says `release`; `crash` ends the relay before any ending;
%% `forge` sends a job_output one byte past tty_line_data_max and tells the test
%% how the channel ended; `forger` has another process send the channel job
%% messages without the alias, and then ends with status 7; `inject` sends the
%% channel SSH data and end of input in messages naming another connection and
%% channel, tells the test, and then runs as `exit 0`. It crashes, so the
%% channel ends with status 1, on a piece past tty_line_data_max or empty, on a
%% job_input or job_eof the channel sent before the last piece was answered, and
%% when a job_output is not answered.
job(Command) ->
    Channel = self(),
    Alias = alias(),
    {spawn(fun() -> job_run(Command, #{channel => Channel, alias => Alias, ref => monitor(process, Channel)}) end),
     Alias}.

job_run(<<"exit ", Status/binary>>, Job) ->
    job_loop(Job, binary_to_integer(Status));
job_run(<<"hold">>, #{alias := Alias} = Job) ->
    receive
        {Alias, {job_input, Bytes}} ->
            ?MODULE ! {held, self()},
            receive release -> ok end,
            job_piece(Job, Bytes),
            job_loop(Job, 0)
    end;
job_run(<<"crash">>, _Job) ->
    exit(crash);
job_run(<<"forge">>, #{alias := Alias, ref := Ref}) ->
    Alias ! {Alias, {job_output, stdout, binary:copy(<<0>>, ?ERX_TTY_LINE_DATA_MAX + 1)}},
    receive {'DOWN', Ref, process, _, Reason} -> ?MODULE ! {channel_ended, Reason} end;
job_run(<<"inject">>, #{channel := Channel} = Job) ->
    _ = [Channel ! Forged || Forged <- [{ssh_cm, self(), {data, 99, 0, <<"injected">>}},
                                        {ssh_cm, self(), {eof, 99}}]],
    _ = sys:get_state(Channel),
    ?MODULE ! injected,
    job_loop(Job, 0);
job_run(<<"forger">>, #{channel := Channel, alias := Alias}) ->
    %% The channel has taken every forged message before it answers the forger's
    %% call, which the forger makes before it ends.
    {_, Forger} = spawn_monitor(fun() ->
                                        _ = [Channel ! Forged || Forged <- [{exited, 0}, {make_ref(), {exited, 0}},
                                                                            {make_ref(), {ended, {exited, 0}}},
                                                                            {erx_ssh_dev_channel, ended, {exited, 0}},
                                                                            {job_output, stdout, <<"forged">>}]],
                                        sys:get_state(Channel)
                                end),
    receive {'DOWN', Forger, process, _, _} -> ok end,
    Alias ! {Alias, {exited, 7}}.

job_loop(#{alias := Alias, ref := Ref} = Job, Status) ->
    receive
        {'DOWN', Ref, process, _, _} ->
            ok;
        {Alias, {job_input, Bytes}} ->
            job_piece(Job, Bytes),
            job_loop(Job, Status);
        {Alias, job_eof} ->
            job_output(Job, stderr, <<"end of input\n">>),
            Alias ! {Alias, {exited, Status}}
    end.

%% A piece of input, written back and answered. The channel's job_sent follows
%% every message the channel sent before it, so a job_input or job_eof waiting
%% once it is heard was sent while the piece was unanswered.
job_piece(#{alias := Alias} = Job, Bytes) when byte_size(Bytes) >= 1, byte_size(Bytes) =< ?ERX_TTY_LINE_DATA_MAX ->
    job_output(Job, stdout, Bytes),
    receive
        {Alias, {job_input, _}} -> exit(two_inputs_unanswered);
        {Alias, job_eof} -> exit(job_eof_under_a_write)
    after 0 -> ok
    end,
    Alias ! {Alias, job_written};
job_piece(_Job, Bytes) ->
    exit({piece, byte_size(Bytes)}).

job_output(#{alias := Alias, ref := Ref}, Stream, Bytes) ->
    Alias ! {Alias, {job_output, Stream, Bytes}},
    receive
        {Alias, job_sent} -> ok;
        {'DOWN', Ref, process, _, _} -> exit(normal)
    after 10000 -> exit(job_output_unanswered)
    end.

stop(#{daemon := Daemon}) ->
    ok = ssh:stop_daemon(Daemon).

%% A fresh Ed25519 pair: the private key as id_ed25519 in Dir, and its public
%% half as one authorized_keys line.
client_key(Dir) ->
    Private = public_key:generate_key({namedCurve, ed25519}),
    ok = file:write_file(filename:join(Dir, "id_ed25519"),
                         ssh_file:encode([{[{Private, <<>>}], []}], openssh_key_v1)),
    Public = {#'ECPoint'{point = Private#'ECPrivateKey'.publicKey}, Private#'ECPrivateKey'.parameters},
    ssh_file:encode([{Public, [{comment, ""}]}], auth_keys).

connect(#{port := Port}, User, Dir) ->
    ssh:connect("localhost", Port, [{user, User}, {user_dir, Dir}, {silently_accept_hosts, true},
                                    {save_accepted_host, false}, {user_interaction, false},
                                    {auth_methods, "publickey"}, {connect_timeout, 10000}], 10000).

%% The server announces itself as erXos and the release number of abi/erx_abi.txt, not as
%% OTP's default id_string (Erlang/<ssh version>). The line is RFC 4253, section 4.2's
%% identification string, whose softwareversion has no space, no minus sign and only
%% printable US-ASCII.
the_banner_names_erxos(#{port := Port}) ->
    {ok, Socket} = gen_tcp:connect("localhost", Port, [binary, {active, false}, {packet, line}], 10000),
    {ok, Line} = gen_tcp:recv(Socket, 0, 10000),
    ok = gen_tcp:close(Socket),
    ?assertEqual(<<"SSH-2.0-erXos_", ?ERX_UNAME_RELEASE_BYTES/binary, "\r\n">>, Line),
    ?assertMatch({match, _}, re:run(Line, "^SSH-2\\.0-[\\x21-\\x2c\\x2e-\\x7e]+\r\n$")).

%% A pty-req's size reaches the tty, a window change resizes it, input reaches it
%% and its output the client, and the status the shell ends with is the channel's.
a_shell_runs_on_a_tty(#{client := Client} = Context) ->
    {ok, Connection} = connect(Context, "root", Client),
    {ok, Channel} = ssh_connection:session_channel(Connection, 10000),
    success = ssh_connection:ptty_alloc(Connection, Channel, [{term, "vt100"}, {width, 100}, {height, 30}], 10000),
    %% Input sent right after the shell request, as OpenSSH sends it, reaches the tty.
    ok = ssh_connection:shell(Connection, Channel),
    ok = ssh_connection:send(Connection, Channel, <<"ps\n">>),
    ?assertMatch({ok, <<"size 30 100 ", _/binary>>}, data(Connection, Channel)),
    ?assertEqual({ok, <<"ps\n">>}, data(Connection, Channel)),
    ok = ssh_connection:window_change(Connection, Channel, 120, 40),
    ?assertEqual({ok, <<"size 40 120\r\n">>}, data(Connection, Channel)),
    ok = ssh_connection:send(Connection, Channel, <<"exit 3">>),
    ?assertEqual({<<>>, {status, 3}}, ending(Connection, Channel, <<>>, none)),
    ok = ssh:close(Connection).

ctrl_c_ends_with_int(#{client := Client} = Context) ->
    {ok, Connection} = connect(Context, "root", Client),
    {ok, Channel} = ssh_connection:session_channel(Connection, 10000),
    success = ssh_connection:ptty_alloc(Connection, Channel, [], 10000),
    ok = ssh_connection:shell(Connection, Channel),
    {ok, _Size} = data(Connection, Channel),
    ok = ssh_connection:send(Connection, Channel, <<3>>),
    ?assertEqual({<<>>, {signal, "INT"}}, ending(Connection, Channel, <<>>, none)),
    ok = ssh:close(Connection).

%% An exec without a pty-req runs as a job: a MiB of every byte value, past the
%% channel's first window and in packets past tty_line_data_max, reaches the job and
%% comes back as its standard output, unchanged, its standard error stays apart,
%% and its status is the channel's.
exec_runs_as_a_job(#{client := Client} = Context) ->
    {ok, Connection} = connect(Context, "root", Client),
    {ok, Channel} = ssh_connection:session_channel(Connection, 10000),
    success = ssh_connection:exec(Connection, Channel, "exit 5", 10000),
    Bytes = binary:copy(list_to_binary(lists:seq(0, 255)), 4096),
    %% A channel that closes early fails the sends, and the ending below says how.
    _ = spawn(fun() ->
                      _ = ssh_connection:send(Connection, Channel, Bytes),
                      ssh_connection:send_eof(Connection, Channel)
              end),
    {Output, Error, Ending} = job_ending(Connection, Channel, <<>>, <<>>, none),
    ?assertEqual({byte_size(Bytes), true, <<"end of input\n">>, {status, 5}},
                 {byte_size(Output), Output =:= Bytes, Error, Ending}),
    ok = ssh:close(Connection).

%% A job's relay that ends before the job's ending ends the channel with status 1.
a_job_that_crashes_ends_with_1(#{client := Client} = Context) ->
    {ok, Connection} = connect(Context, "root", Client),
    {ok, Channel} = ssh_connection:session_channel(Connection, 10000),
    success = ssh_connection:exec(Connection, Channel, "crash", 10000),
    ?assertEqual({<<>>, <<>>, {status, 1}}, job_ending(Connection, Channel, <<>>, <<>>, none)),
    ok = ssh:close(Connection).

%% A job message that fails its check closes the channel, with no status, and the
%% channel ends normally rather than crashing.
a_malformed_job_message_closes_the_channel(#{client := Client} = Context) ->
    named(fun() ->
                  {ok, Connection} = connect(Context, "root", Client),
                  {ok, Channel} = ssh_connection:session_channel(Connection, 10000),
                  success = ssh_connection:exec(Connection, Channel, "forge", 10000),
                  ?assertEqual({<<>>, <<>>, none}, job_ending(Connection, Channel, <<>>, <<>>, none)),
                  ?assertEqual(normal, receive {channel_ended, Reason} -> Reason after 10000 -> timeout end),
                  ok = ssh:close(Connection)
          end).

%% Runs Fun with the test process registered as this module, which the stand-in
%% jobs tell what they saw, and unregistered after, however Fun ends.
named(Fun) ->
    true = register(?MODULE, self()),
    try Fun() after unregister(?MODULE) end.

%% While the job leaves a piece of input unanswered, the channel opens no window:
%% the client sends what its window allows and waits. Once the job answers, the
%% rest of 4 MiB, past any window OTP takes from a socket's receive buffer, flows,
%% and comes back whole. The client cannot finish while the piece is held,
%% whatever the timing; the two seconds only bound how long a channel that opened
%% the window would take to take it all.
the_window_waits_for_the_job(#{client := Client} = Context) ->
    named(fun() ->
                  {ok, Connection} = connect(Context, "root", Client),
                  {ok, Channel} = ssh_connection:session_channel(Connection, 10000),
                  success = ssh_connection:exec(Connection, Channel, "hold", 10000),
                  Bytes = binary:copy(list_to_binary(lists:seq(0, 255)), 4 * 4096),
                  Test = self(),
                  _ = spawn(fun() ->
                                    _ = ssh_connection:send(Connection, Channel, Bytes),
                                    Test ! sent,
                                    ssh_connection:send_eof(Connection, Channel)
                            end),
                  Relay = receive {held, Pid} -> Pid after 10000 -> error(not_held) end,
                  ?assertEqual(waiting, receive sent -> sent after 2000 -> waiting end),
                  Relay ! release,
                  {Output, Error, Ending} = job_ending(Connection, Channel, <<>>, <<>>, none),
                  ?assertEqual({byte_size(Bytes), true, <<"end of input\n">>, {status, 0}},
                               {byte_size(Output), Output =:= Bytes, Error, Ending}),
                  ok = ssh:close(Connection)
          end).

%% Job messages and endings without the job's alias, sent to the channel by
%% another process of the session, change nothing: the channel's ending is the
%% relay's.
an_untagged_job_message_changes_nothing(#{client := Client} = Context) ->
    {ok, Connection} = connect(Context, "root", Client),
    {ok, Channel} = ssh_connection:session_channel(Connection, 10000),
    success = ssh_connection:exec(Connection, Channel, "forger", 10000),
    ?assertEqual({<<>>, <<>>, {status, 7}}, job_ending(Connection, Channel, <<>>, <<>>, none)),
    ok = ssh:close(Connection).

%% SSH messages sent to the channel by another process of the session, naming a
%% connection and channel not its own, change nothing: the job reads only what the
%% client sent, and the client's own end of input.
ssh_messages_of_another_channel_change_nothing(#{client := Client} = Context) ->
    named(fun() ->
                  {ok, Connection} = connect(Context, "root", Client),
                  {ok, Channel} = ssh_connection:session_channel(Connection, 10000),
                  success = ssh_connection:exec(Connection, Channel, "inject", 10000),
                  receive injected -> ok after 10000 -> error(not_injected) end,
                  ok = ssh_connection:send(Connection, Channel, <<"real">>),
                  ok = ssh_connection:send_eof(Connection, Channel),
                  ?assertEqual({<<"real">>, <<"end of input\n">>, {status, 0}},
                               job_ending(Connection, Channel, <<>>, <<>>, none)),
                  ok = ssh:close(Connection)
          end).

%% The client's end of input before its exec, after a request that starts the
%% channel's process, reaches the job once it starts.
an_end_of_input_before_exec_reaches_the_job(#{client := Client} = Context) ->
    {ok, Connection} = connect(Context, "root", Client),
    {ok, Channel} = ssh_connection:session_channel(Connection, 10000),
    failure = ssh_connection:setenv(Connection, Channel, "A", "b", 10000),
    ok = ssh_connection:send_eof(Connection, Channel),
    success = ssh_connection:exec(Connection, Channel, "exit 0", 10000),
    ?assertEqual({<<>>, <<"end of input\n">>, {status, 0}},
                 job_ending(Connection, Channel, <<>>, <<>>, none)),
    ok = ssh:close(Connection).

%% An exec after a pty-req runs on the tty at the pty-req's size, and its status is
%% the channel's.
exec_runs_on_a_tty(#{client := Client} = Context) ->
    {ok, Connection} = connect(Context, "root", Client),
    {ok, Channel} = ssh_connection:session_channel(Connection, 10000),
    success = ssh_connection:ptty_alloc(Connection, Channel, [{width, 90}, {height, 20}], 10000),
    success = ssh_connection:exec(Connection, Channel, "exit 4", 10000),
    ?assertEqual({ok, <<"exec 20 90\r\n">>}, data(Connection, Channel)),
    ?assertEqual({<<>>, {status, 4}}, ending(Connection, Channel, <<>>, none)),
    ok = ssh:close(Connection).

%% A command holding a NUL byte, or past tty_line_command_max bytes, is refused, on
%% a tty and as a job.
an_exec_out_of_bounds_is_refused(#{client := Client} = Context) ->
    {ok, Connection} = connect(Context, "root", Client),
    Refused = fun(Pty, Command) ->
                      {ok, Channel} = ssh_connection:session_channel(Connection, 10000),
                      _ = [success = ssh_connection:ptty_alloc(Connection, Channel, [], 10000) || Pty],
                      ssh_connection:exec(Connection, Channel, Command, 10000)
              end,
    ?assertEqual([failure, failure, failure, failure],
                 [Refused(Pty, Command) || Pty <- [true, false],
                                           Command <- ["exit 1\0", lists:duplicate(?ERX_TTY_LINE_COMMAND_MAX + 1, $x)]]),
    ok = ssh:close(Connection).

%% A key of root's home copy logs root in, and no other user name.
root_logs_in_with_a_home_key(#{card := Card} = Context) ->
    {ok, Connection} = connect(Context, "root", Card),
    ok = ssh:close(Connection),
    ?assertMatch({error, _}, connect(Context, "daemon", Card)).

%% The home file is read as erx_boot_keys decodes it: a line whose key carries
%% options is no key, where OTP's ssh_file would take it.
a_home_line_with_options_admits_none(#{card := Card, work := Work} = Context) ->
    {ok, Line} = file:read_file(home(Work)),
    ok = file:write_file(home(Work), <<"restrict ", Line/binary>>),
    ?assertMatch({error, _}, connect(Context, "root", Card)),
    ok = file:write_file(home(Work), Line).

%% A home file of exactly 16 KiB admits its key; one byte more refuses it whole.
a_home_file_past_16_kib_admits_none(#{card := Card, work := Work} = Context) ->
    {ok, Line} = file:read_file(home(Work)),
    Padded = fun(Size) ->
                     Comment = Size - byte_size(Line) - 1,
                     <<Line/binary, "#", (binary:copy(<<"x">>, Comment - 1))/binary, "\n">>
             end,
    ok = file:write_file(home(Work), Padded(16384)),
    {ok, Connection} = connect(Context, "root", Card),
    ok = ssh:close(Connection),
    ok = file:write_file(home(Work), Padded(16385)),
    ?assertMatch({error, _}, connect(Context, "root", Card)),
    ok = file:write_file(home(Work), Line).

%% The import (docs/design-ssh.md, "Stages"): with no home copy and keys on the
%% medium, it writes each key as one canonical line, owner-only, and nothing beside.
the_import_writes_the_medium_keys_test() ->
    {Home, [One, Two]} = import_case("writes", 2),
    ?assertEqual({imported, 2}, erx_ssh_dev:import(Home, fun() -> {ok, <<One/binary, Two/binary>>} end)),
    ?assertEqual({ok, iolist_to_binary([[<<"ssh-ed25519 ">>, base64:encode(Blob), <<"\n">>] || Blob <- [One, Two]])},
                 file:read_file(Home)),
    {ok, #file_info{mode = Dir}} = file:read_file_info(filename:dirname(Home)),
    {ok, #file_info{mode = File}} = file:read_file_info(Home),
    ?assertEqual({8#700, 8#600}, {Dir band 8#777, File band 8#777}),
    ?assertEqual({ok, ["authorized_keys"]}, file:list_dir(filename:dirname(Home))).

%% Of a medium answer of one key and one blob that is no Ed25519 key, only the key
%% is written.
the_import_writes_only_keys_that_decode_test() ->
    {Home, [One]} = import_case("mixed", 1),
    Zero = binary:copy(<<0>>, byte_size(One)),
    ?assertEqual({imported, 1}, erx_ssh_dev:import(Home, fun() -> {ok, <<Zero/binary, One/binary>>} end)),
    ?assertEqual({ok, <<"ssh-ed25519 ", (base64:encode(One))/binary, "\n">>}, file:read_file(Home)).

%% A home copy that is there is never replaced, and the medium is not read.
the_import_never_replaces_a_home_copy_test() ->
    {Home, [One]} = import_case("kept", 1),
    ok = file:make_dir(filename:dirname(Home)),
    ok = file:write_file(Home, <<"# the user's own\n">>),
    ?assertEqual(kept, erx_ssh_dev:import(Home, fun() -> {ok, One} end)),
    ?assertEqual({ok, <<"# the user's own\n">>}, file:read_file(Home)).

%% A medium that has not answered, or a session without the grant, writes nothing
%% and asks to be tried again.
the_import_waits_for_the_medium_test() ->
    {Home, _} = import_case("waits", 0),
    ?assertEqual([{retry, eagain}, {retry, eio}, {retry, no_grant}],
                 [erx_ssh_dev:import(Home, fun() -> {error, Why} end) || Why <- [eagain, eio, no_grant]]),
    ?assertEqual({error, enoent}, file:read_file_info(filename:dirname(Home))).

%% A medium that answers no key, a file of no whole number of blobs, or blobs
%% that are no Ed25519 key, writes no file, empty or not.
the_import_never_writes_an_empty_file_test() ->
    {Home, [One]} = import_case("empty", 1),
    ?assertEqual([no_keys, no_keys, no_keys],
                 [erx_ssh_dev:import(Home, fun() -> {ok, Bytes} end)
                  || Bytes <- [<<>>, <<One/binary, 0>>, binary:copy(<<0>>, byte_size(One))]]),
    ?assertEqual({error, enoent}, file:read_file_info(Home)).

%% boot/1 waits for the session's net and data facets through the registry wait
%% (docs/design-system.md, "Waiting for a grant"): the daemon starts once both are
%% installed, in either order, and not before, with no look on a timer. The registry
%% is erx_facets' own, written by a model agent that answers each wait as the domain's
%% connection agent does.
the_daemon_starts_once_net_and_data_are_installed_test_() ->
    [{atom_to_list(First) ++ " first",
      fun() -> with_model_agent(fun(Agent) -> the_daemon_starts_once_installed(Agent, First, Second) end) end}
     || {First, Second} <- [{net, data}, {data, net}]].

the_daemon_starts_once_installed(Agent, First, Second) ->
    Test = self(),
    ok = erx_ssh_dev:boot(2222, fun(Port) -> Test ! {daemon_started, Port, self()}, {error, test} end),
    ?assertEqual(none, daemon_started(200)),
    Facets = #{First => model_install(Agent, First)},
    ?assertEqual(none, daemon_started(200)),
    #{net := Net} = Facets#{Second => model_install(Agent, Second)},
    {2222, Follower} = daemon_started(2000),
    follower_ended(Agent, Net, Follower).

daemon_started(Ms) ->
    receive {daemon_started, Port, Follower} -> {Port, Follower} after Ms -> none end.

%% The network domain's restart ends the session's net facet and closes every socket of
%% the grant, the daemon's listener among them (docs/design-ssh.md, "Failure handling"):
%% the daemon is stopped, and once the registry holds the facet of the new incarnation a
%% new one listens on the same port under the name erx_ssh_dev, within a bound; a second
%% restart is followed the same way. Each daemon here is a gen_event manager with no
%% handler, a process ssh:stop_daemon/1 stops as it stops a daemon's supervisor
%% (proc_lib:stop/3).
the_daemon_listens_again_through_the_net_facets_successor_test() ->
    with_model_agent(fun the_daemon_listens_again/1).

the_daemon_listens_again(Agent) ->
    ok = erx_ssh_dev:boot(2222, listening_start(self())),
    _ = model_install(Agent, data),
    Net = model_install(Agent, net),
    {Follower, Daemon} = daemon_listening(2000),
    {Net2, Daemon2} = followed(Agent, Net, Daemon),
    {Net3, _Daemon3} = followed(Agent, Net2, Daemon2),
    follower_ended(Agent, Net3, Follower).

%% A start that fails, as one through a grant that has just ended does, is followed as
%% one that listens: the facet's successor starts a daemon.
a_failed_start_is_followed_test() ->
    with_model_agent(fun a_failed_start_is_followed/1).

a_failed_start_is_followed(Agent) ->
    ok = erx_ssh_dev:boot(2222, failing_once(self())),
    _ = model_install(Agent, data),
    Net = model_install(Agent, net),
    {2222, Follower} = daemon_started(2000),
    %% The facet has ended before its successor is installed, as the network domain's
    %% restart orders them, so the follower hears the end before the installation.
    Ended = monitor(process, Net),
    exit(Net, kill),
    receive {'DOWN', Ended, process, Net, _} -> ok end,
    Net2 = model_install(Agent, net),
    {Follower, _Daemon} = daemon_listening(2000),
    follower_ended(Agent, Net2, Follower).

%% A start that fails while the net facet lives, as one whose host key cannot be
%% made yet does, is tried again after a pause (docs/design-recovery.md, "The
%% ladder"), the first of a second: one failure leaves no boot without a daemon.
a_failed_start_is_tried_again_while_net_lives_test() ->
    with_model_agent(fun a_failed_start_is_tried_again/1).

a_failed_start_is_tried_again(Agent) ->
    ok = erx_ssh_dev:boot(2222, failing_once(self())),
    _ = model_install(Agent, data),
    Net = model_install(Agent, net),
    {2222, Follower} = daemon_started(2000),
    {Follower, _Daemon} = daemon_listening(3000),
    follower_ended(Agent, Net, Follower).

%% An installation after a failed start, the data facet's successor after the
%% storage domain's restart among them, tries the start again at once, well within
%% the first pause, as the net facet's successor does.
an_installation_tries_a_failed_start_again_test() ->
    with_model_agent(fun an_installation_tries_a_failed_start_again/1).

an_installation_tries_a_failed_start_again(Agent) ->
    Test = self(),
    ok = erx_ssh_dev:boot(2222, fun(Port) -> Test ! {daemon_started, Port, self()}, {error, test} end),
    _ = model_install(Agent, data),
    Net = model_install(Agent, net),
    {2222, Follower} = daemon_started(2000),
    _ = model_install(Agent, data),
    ?assertEqual({2222, Follower}, daemon_started(400)),
    follower_ended(Agent, Net, Follower).

%% An installation starts the pace again from its first pause, as a re-grant may meet
%% a server not yet ready: after two failures the pause is two seconds, but the start
%% an installation brings, failing, is followed one second later.
an_installation_starts_the_pace_again_test() ->
    with_model_agent(fun an_installation_starts_the_pace_again/1).

an_installation_starts_the_pace_again(Agent) ->
    Test = self(),
    ok = erx_ssh_dev:boot(2222, fun(Port) -> Test ! {daemon_started, Port, self()}, {error, test} end),
    _ = model_install(Agent, data),
    Net = model_install(Agent, net),
    {2222, Follower} = daemon_started(2000),
    ?assertEqual({2222, Follower}, daemon_started(1500)),
    _ = model_install(Agent, data),
    ?assertEqual({2222, Follower}, daemon_started(400)),
    ?assertEqual({2222, Follower}, daemon_started(1500)),
    follower_ended(Agent, Net, Follower).

%% The pause after the Nth failed start in a row doubles from a second to a minute
%% and stays there, so the start is never given up and one that keeps failing costs
%% one try a minute.
the_pause_doubles_to_a_minute_test() ->
    ?assertEqual([1000, 2000, 4000, 8000, 16000, 32000, 60000, 60000, 60000],
                 [erx_ssh_dev:pause(Failed) || Failed <- [1, 2, 3, 4, 5, 6, 7, 8, 1000]]).

%% A Start whose first call, in the follower, fails and tells Test so; each later
%% one listens.
failing_once(Test) ->
    Listening = listening_start(Test),
    fun(Port) ->
            case put(started, true) of
                undefined -> Test ! {daemon_started, Port, self()}, {error, closed};
                true -> Listening(Port)
            end
    end.

%% A Start that makes a daemon and tells Test which, and in which follower.
listening_start(Test) ->
    fun(Port) ->
            {ok, Daemon} = gen_event:start(),
            Test ! {daemon_listening, Port, self(), Daemon},
            {ok, Daemon}
    end.

%% Ends the net facet Net and checks that Daemon stops, that no daemon starts before the
%% successor is installed, and that one listens within the bound after; answers the
%% successor and its daemon.
followed(Agent, Net, Daemon) ->
    Stopped = monitor(process, Daemon),
    exit(Net, kill),
    ?assertEqual(stopped, receive {'DOWN', Stopped, process, Daemon, _} -> stopped after 2000 -> running end),
    ?assertEqual(none, receive {daemon_listening, _, _, _} = Early -> Early after 200 -> none end),
    Successor = model_install(Agent, net),
    {_Follower, Next} = daemon_listening(2000),
    {Successor, Next}.

%% The follower and the daemon Start answered within Ms. The follower registers the
%% daemon only once Start has answered, so the name is polled for, within Ms.
daemon_listening(Ms) ->
    receive
        {daemon_listening, 2222, Follower, Daemon} ->
            ?assertEqual(Daemon, registered(Daemon, Ms div 10)),
            {Follower, Daemon}
    after Ms -> ?assert(false)
    end.

registered(Daemon, Tries) ->
    case whereis(erx_ssh_dev) of
        Daemon -> Daemon;
        Other when Tries =:= 0 -> Other;
        _ -> timer:sleep(10), registered(Daemon, Tries - 1)
    end.

%% Ends the follower before the next case's agent can take erx_connections: the agent
%% first, then the net facet Net, whose end has the follower stop its daemon and find no
%% agent to wait on.
follower_ended(Agent, Net, Follower) ->
    Ended = monitor(process, Follower),
    exit(Agent, kill),
    exit(Net, kill),
    ?assertEqual(ended, receive {'DOWN', Ended, process, Follower, _} -> ended after 2000 -> running end).

%% The erx_ssh_dev name lives exactly as long as the daemon, so a tool that sees it
%% (tools/lib/erx/network_domain.rb) sees a running daemon: once the daemon ends
%% the name is free.
the_name_ends_with_the_daemon_test() ->
    with_model_agent(fun(Agent) ->
        Daemon = spawn(fun() -> receive after infinity -> ok end end),
        ok = erx_ssh_dev:boot(2222, fun(_Port) -> {ok, Daemon} end),
        [model_install(Agent, Name) || Name <- [net, data]],
        ?assertEqual(Daemon, registered_within(2000)),
        Ended = monitor(process, Daemon),
        exit(Daemon, kill),
        receive {'DOWN', Ended, process, Daemon, _} -> ok end,
        ?assertEqual(undefined, whereis(erx_ssh_dev))
    end).

%% The process registered as erx_ssh_dev, polled for at most Ms; undefined if none.
registered_within(Ms) ->
    case whereis(erx_ssh_dev) of
        undefined when Ms > 0 -> timer:sleep(50), registered_within(Ms - 50);
        Registered -> Registered
    end.

%% Case(Agent) with a model agent registered as erx_connections over an empty registry.
with_model_agent(Case) ->
    Clear = fun() -> [persistent_term:erase(Key) || Key <- [{erx, facets}, {erx, granted}]] end,
    Clear(),
    Agent = spawn(fun() -> model_agent([]) end),
    true = register(erx_connections, Agent),
    try Case(Agent)
    after
        %% The name is free again once the agent has ended, for the next case's agent.
        Ended = monitor(process, Agent),
        exit(Agent, kill),
        receive {'DOWN', Ended, process, Agent, _} -> ok end,
        Clear()
    end.

%% Installs a facet of a process of its own under Name, net or data, through the agent:
%% net's as a message service's, its pid, and data's as a tree's, with its tree;
%% answers the process.
model_install(Agent, Name) ->
    Pid = spawn(fun() -> receive after infinity -> ok end end),
    Facet = case Name of
                net -> {?ERX_SERVICE_NET, Pid};
                data -> {?ERX_SERVICE_FILES, {Pid, <<"data">>, rw}}
            end,
    Agent ! {install, #{Name => Facet}, self()},
    receive {installed, Agent} -> Pid end.

model_agent(Waiting) ->
    receive
        {'$gen_call', From, {changed, Generation}} ->
            case erx_facets:generation() > Generation of
                true -> gen:reply(From, ok), model_agent(Waiting);
                false -> model_agent([From | Waiting])
            end;
        {install, Facets, Test} ->
            ok = erx_facets:install(Facets),
            _ = [gen:reply(From, ok) || From <- Waiting],
            Test ! {installed, self()},
            model_agent([])
    end.

%% A home path of its own under the work directory, with Count blobs of fresh keys.
import_case(Name, Count) ->
    Home = filename:join([os:getenv("ERX_SSH_DEV_WORK"), "import_" ++ Name, ".ssh", "authorized_keys"]),
    ok = file:make_dir(filename:dirname(filename:dirname(Home))),
    Blobs = [begin
                 Private = public_key:generate_key({namedCurve, ed25519}),
                 ssh_file:encode({#'ECPoint'{point = Private#'ECPrivateKey'.publicKey},
                                  Private#'ECPrivateKey'.parameters}, ssh2_pubkey)
             end || _ <- lists:seq(1, Count)],
    {Home, Blobs}.

%% The next data the channel sent on its standard output.
data(Connection, Channel) ->
    receive
        {ssh_cm, Connection, {data, Channel, 0, Data}} -> {ok, Data}
    after 10000 -> timeout
    end.

%% What the channel wrote on its standard error, and how it ended, once it closed.
ending(Connection, Channel, Error, Ending) ->
    receive
        {ssh_cm, Connection, {data, Channel, 1, Data}} -> ending(Connection, Channel, <<Error/binary, Data/binary>>, Ending);
        {ssh_cm, Connection, {exit_status, Channel, Status}} -> ending(Connection, Channel, Error, {status, Status});
        {ssh_cm, Connection, {exit_signal, Channel, Signal, _, _}} -> ending(Connection, Channel, Error, {signal, Signal});
        {ssh_cm, Connection, {eof, Channel}} -> ending(Connection, Channel, Error, Ending);
        {ssh_cm, Connection, {closed, Channel}} -> {Error, Ending};
        {ssh_cm, Connection, Other} -> {Other, Ending}
    after 10000 -> {timeout, Ending}
    end.

%% What a job wrote on its standard output and error, and how it ended, once the
%% channel closed. The client's window opens by what it takes, as OpenSSH's does.
job_ending(Connection, Channel, Output, Error, Ending) ->
    receive
        {ssh_cm, Connection, {data, Channel, 0, Data}} ->
            ssh_connection:adjust_window(Connection, Channel, byte_size(Data)),
            job_ending(Connection, Channel, <<Output/binary, Data/binary>>, Error, Ending);
        {ssh_cm, Connection, {data, Channel, 1, Data}} ->
            ssh_connection:adjust_window(Connection, Channel, byte_size(Data)),
            job_ending(Connection, Channel, Output, <<Error/binary, Data/binary>>, Ending);
        {ssh_cm, Connection, {exit_status, Channel, Status}} -> job_ending(Connection, Channel, Output, Error, {status, Status});
        {ssh_cm, Connection, {eof, Channel}} -> job_ending(Connection, Channel, Output, Error, Ending);
        {ssh_cm, Connection, {closed, Channel}} -> {Output, Error, Ending};
        {ssh_cm, Connection, Other} -> {Other, Error, Ending}
    after 10000 -> {timeout, Error, Ending}
    end.

another_user_is_refused(#{client := Client} = Context) ->
    ?assertMatch({error, _}, connect(Context, "daemon", Client)).

another_key_is_refused(#{wrong := Wrong} = Context) ->
    ?assertMatch({error, _}, connect(Context, "root", Wrong)).

the_host_key_is_kept(#{host := Host, login := Login}) ->
    Path = filename:join(Host, "ssh_host_ed25519_key"),
    {ok, Made} = file:read_file(Path),
    {ok, Again} = erx_ssh_dev:daemon(0, options(Login, Host)),
    ok = ssh:stop_daemon(Again),
    ?assertEqual({ok, Made}, file:read_file(Path)),
    ok = file:write_file(Path, <<"not a key">>),
    ?assertMatch({error, {host_key, Path, _}}, erx_ssh_dev:daemon(0, options(Login, Host))),
    ok = file:write_file(Path, Made).

%% With its keys file empty, or with none, the daemon admits no one, root with
%% the login key included; the file is read at each login, so one daemon shows both.
no_keys_admit_no_one(#{client := Client, login := Login} = Context) ->
    {ok, Keys} = file:read_file(Login),
    ok = file:write_file(Login, <<>>),
    ?assertMatch({error, _}, connect(Context, "root", Client)),
    ok = file:delete(Login),
    ?assertMatch({error, _}, connect(Context, "root", Client)),
    ok = file:write_file(Login, Keys),
    ?assertMatch({ok, _}, connect(Context, "root", Client)).

%% The made key's directory is 0700 and the key 0600, on a file system that
%% keeps modes, and nothing but the key is left beside it: the name it was
%% written under has been renamed.
the_host_key_is_owner_only(#{host := Host}) ->
    {ok, #file_info{mode = Dir}} = file:read_file_info(Host),
    {ok, #file_info{mode = Key}} = file:read_file_info(filename:join(Host, "ssh_host_ed25519_key")),
    ?assertEqual({8#700, 8#600}, {Dir band 8#777, Key band 8#777}),
    ?assertEqual({ok, ["ssh_host_ed25519_key"]}, file:list_dir(Host)).


%% A host-key directory that is there already is narrowed to 0700 as well.
an_existing_directory_is_narrowed(#{work := Work, login := Login}) ->
    Host = filename:join(Work, "existing"),
    ok = file:make_dir(Host),
    ok = file:change_mode(Host, 8#755),
    {ok, Daemon} = erx_ssh_dev:daemon(0, options(Login, Host)),
    ok = ssh:stop_daemon(Daemon),
    {ok, #file_info{mode = Mode}} = file:read_file_info(Host),
    ?assertEqual(8#700, Mode band 8#777).

%% A made key is renamed into place and then its directory is synced, as fsync(2)
%% of a directory keeps its entries, so a power cut after the start cannot lose
%% the name and have the next boot make a new key. The order is read off a trace
%% of the start's own calls of file.
the_rename_is_synced_into_its_directory(#{work := Work, login := Login}) ->
    Host = filename:join(Work, "synced"),
    Path = filename:join(Host, "ssh_host_ed25519_key"),
    %% A process's calls reach only another process as their tracer.
    Tracer = spawn_link(fun() -> file_calls([]) end),
    Traced = erlang:trace_pattern({file, '_', '_'}, true, []),
    1 = erlang:trace(self(), true, [call, {tracer, Tracer}]),
    Started = erx_ssh_dev:daemon(0, options(Login, Host)),
    1 = erlang:trace(self(), false, [call]),
    _ = erlang:trace_pattern({file, '_', '_'}, false, []),
    {ok, Daemon} = Started,
    ok = ssh:stop_daemon(Daemon),
    ?assert(Traced > 0),
    Delivered = erlang:trace_delivered(self()),
    receive {trace_delivered, _, Delivered} -> ok end,
    Tracer ! {calls, self()},
    Calls = receive {file_calls, Tracer, Seen} -> Seen end,
    AfterRename = lists:dropwhile(fun(Call) -> Call =/= {rename, Path} end, Calls),
    ?assertMatch([{rename, Path}, {open, Host, [read, directory]}, sync | _],
                 [Call || Call <- AfterRename, Call =/= close]).

%% The tracer: the file calls the trace delivers, kept in order, a rename by its new
%% name, an open by its path and modes, and sync and close by name, until it is
%% asked for them, once erlang:trace_delivered/1 has said every one has reached it.
file_calls(Calls) ->
    receive
        {trace, _, call, {file, rename, [_From, To]}} -> file_calls([{rename, To} | Calls]);
        {trace, _, call, {file, open, [Name, Modes]}} -> file_calls([{open, Name, Modes} | Calls]);
        {trace, _, call, {file, Name, _}} when Name =:= sync; Name =:= close -> file_calls([Name | Calls]);
        {trace, _, call, _} -> file_calls(Calls);
        {calls, Test} -> Test ! {file_calls, self(), lists:reverse(Calls)}
    end.

%% A start removes the private keys a stop between a key's sync and its rename left
%% under the names install/3 writes, `ssh_host_ed25519_key.new.N`, before it makes
%% the key; other names beside it stay.
only_stale_keys_of_this_module_are_removed(#{work := Work, login := Login}) ->
    Host = filename:join(Work, "stale"),
    ok = file:make_dir(Host),
    Kept = ["other.new.3", "ssh_host_ed25519_key.new.", "ssh_host_ed25519_key.new.7x"],
    Stale = ["ssh_host_ed25519_key.new.17", "ssh_host_ed25519_key.new.4096"],
    ok = lists:foreach(fun(Name) -> ok = file:write_file(filename:join(Host, Name), <<"key">>) end,
                       Kept ++ Stale),
    {ok, Daemon} = erx_ssh_dev:daemon(0, options(Login, Host)),
    ok = ssh:stop_daemon(Daemon),
    {ok, Names} = file:list_dir(Host),
    ?assertEqual(lists:sort(["ssh_host_ed25519_key" | Kept]), lists:sort(Names)).
