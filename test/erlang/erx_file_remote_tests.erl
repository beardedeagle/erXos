%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

%% EUnit cases of erx_file_remote's exchange with a server, sent/2 (docs/design-files.md,
%% Erlang clients), and of its two halves, send/2 and take/2, on stock's emulator. A process of the test plays the server, and the
%% connection as well: a reply from a server of another domain is one it puts in the
%% envelope of edit 16, {erx_origin, D, Reply}, itself. The client takes a reply at a
%% request's alias bare or in one envelope, whatever D, holds it to its request, and
%% answers eio for a request whose server ended before a reply of that shape came.
-module(erx_file_remote_tests).
-include_lib("eunit/include/eunit.hrl").
-include("generated/erx_abi.hrl").

%% The server's domain and a third one.
-define(SERVER, 5).
-define(THIRD, 9).
-define(CLUNK, {clunk, 1}).

%% A server that takes each of Count requests, sends the messages Answer(Alias, Index)
%% makes, the Index'th request's, to its alias, and ends once it has answered them all,
%% so a request no message answered meets the server's end.
server(Count, Answer) ->
    spawn(fun() ->
                  Aliases = [receive {erx_9p, Alias, _Owner, _Request} -> Alias end || _ <- lists:seq(1, Count)],
                  [[Alias ! Message || Message <- Answer(Alias, Index)]
                   || {Index, Alias} <- lists:zip(lists:seq(1, Count), Aliases)]
          end).

%% The client's answer to one clunk that the server answers with Messages(Alias).
clunk(Messages) ->
    [Answer] = erx_file_remote:sent(server(1, fun(Alias, 1) -> Messages(Alias) end), [?CLUNK]),
    Answer.

bare_reply_of_a_server_of_this_domain_is_taken_test() ->
    ?assertEqual(ok, clunk(fun(Alias) -> [{erx_9p, Alias, ok}] end)).

%% The regression: a reply from a server of another domain arrives in its envelope.
reply_from_another_domain_is_taken_in_its_envelope_test() ->
    ?assertEqual(ok, clunk(fun(Alias) -> [{erx_origin, ?SERVER, {erx_9p, Alias, ok}}] end)),
    ?assertEqual({error, enoent},
                 clunk(fun(Alias) -> [{erx_origin, ?SERVER, {erx_9p, Alias, {error, enoent}}}] end)).

%% D is not checked, as gen checks no call reply's: the alias reached the server alone,
%% so a reply at it answers for the server, from whichever domain the server had it sent.
reply_at_the_alias_is_taken_from_any_domain_test() ->
    ?assertEqual(ok, clunk(fun(Alias) -> [{erx_origin, ?THIRD, {erx_9p, Alias, ok}}] end)).

%% A reply in its envelope is untrusted as a bare one is: the grammar holds it to its
%% request, and anything else is eio.
enveloped_reply_is_held_to_its_request_test() ->
    ?assertEqual({error, eio}, clunk(fun(Alias) -> [{erx_origin, ?SERVER, {erx_9p, Alias, {ok, 1}}}] end)),
    ?assertEqual({error, eio}, clunk(fun(Alias) -> [{erx_origin, ?SERVER, {erx_9p, Alias, {error, bogus}}}] end)).

%% What is not a reply at the request's alias in at most one envelope is never taken: a
%% reply at another alias, one in a second envelope, as a tuple a sender built to look like
%% the envelope arrives, and one of another shape. The server then ends, and the request
%% answers eio.
only_a_reply_at_the_alias_in_one_envelope_is_taken_test() ->
    [?assertEqual({error, eio}, clunk(Messages))
     || Messages <- [fun(_) -> [{erx_origin, ?SERVER, {erx_9p, make_ref(), ok}}] end,
                     fun(_) -> [{erx_9p, make_ref(), ok}] end,
                     fun(Alias) -> [{erx_origin, ?SERVER, {erx_origin, ?THIRD, {erx_9p, Alias, ok}}}] end,
                     fun(Alias) -> [{erx_origin, ?SERVER, {erx_9p, Alias, ok, ok}}] end,
                     fun(Alias) -> [{erx_origin, ?SERVER, {Alias, ok}}] end,
                     fun(_) -> [] end]].

%% A request's own reply is taken past the messages before it that are not one, and a
%% later reply at the same alias is left alone.
reply_is_found_past_other_messages_test() ->
    ?assertEqual({error, enoent},
                 clunk(fun(Alias) -> [{erx_origin, ?SERVER, {erx_origin, ?SERVER, {erx_9p, Alias, ok}}},
                                      {erx_origin, ?SERVER, {erx_9p, make_ref(), ok}},
                                      {erx_origin, ?SERVER, {erx_9p, Alias, {error, enoent}}},
                                      {erx_origin, ?SERVER, {erx_9p, Alias, ok}}] end)).

%% Pipelined requests each take their own reply, whichever form it comes in.
pipelined_replies_meet_their_requests_test() ->
    Server = server(3, fun(Alias, 1) -> [{erx_origin, ?SERVER, {erx_9p, Alias, {error, enoent}}}];
                          (Alias, 2) -> [{erx_9p, Alias, ok}];
                          (_Alias, 3) -> []
                       end),
    ?assertEqual([{error, enoent}, ok, {error, eio}], erx_file_remote:sent(Server, [?CLUNK, ?CLUNK, ?CLUNK])).

%% The exchange's two halves, for a keeper that holds a read while it serves others
%% (docs/design-display.md, "Erlang clients"): send/2 answers a request's id at once, and
%% take/2 tells whether a message the caller received is that id's reply, held to its
%% request by the grammar, or its grant's end, which answers eio.
-define(READ, {read, 1, 0, 8}).

%% The earlier cases leave messages no take matched in the test's mailbox; each case
%% here starts from an empty one, and next/0 takes the first message to arrive, as a
%% keeper's receive loop takes it.
empty() ->
    receive _ -> empty() after 0 -> ok end.

next() ->
    receive Message -> Message after 1000 -> erlang:error(no_message) end.

sent_read(Answer) ->
    ok = empty(),
    {ok, Id} = erx_file_remote:send({server(1, Answer), <<"t">>, rw}, ?READ),
    Id.

sent_read_answers_eio_at_its_grants_end_test() ->
    Id = sent_read(fun(_Alias, 1) -> [] end),
    ?assertEqual({reply, {error, eio}}, erx_file_remote:take(next(), Id)).

sent_read_reply_is_held_to_its_request_test() ->
    Read = fun(Messages) ->
                   Id = sent_read(fun(Alias, 1) -> Messages(Alias) end),
                   erx_file_remote:take(next(), Id)
           end,
    ?assertEqual({reply, {ok, <<"k">>}}, Read(fun(Alias) -> [{erx_9p, Alias, {ok, <<"k">>}}] end)),
    ?assertEqual({reply, {ok, <<"k">>}}, Read(fun(Alias) -> [{erx_origin, ?SERVER, {erx_9p, Alias, {ok, <<"k">>}}}] end)),
    ?assertEqual({reply, {error, eio}}, Read(fun(Alias) -> [{erx_9p, Alias, ok}] end)),
    ?assertEqual({reply, {error, eio}}, Read(fun(Alias) -> [{erx_origin, ?SERVER, {erx_9p, Alias, {ok, 1}}}] end)).

%% A message not at the id's alias is not its reply; the grant's end met first still
%% leaves the reply that arrived before it to answer.
sent_read_takes_only_its_own_reply_test() ->
    Id = sent_read(fun(Alias, 1) -> [{erx_9p, make_ref(), {ok, <<"x">>}}, {erx_9p, Alias, {ok, <<"k">>}}] end),
    ?assertEqual(no_reply, erx_file_remote:take(next(), Id)),
    Down = receive {'DOWN', _, process, _, _} = Message -> Message after 1000 -> erlang:error(no_down) end,
    ?assertEqual({reply, {ok, <<"k">>}}, erx_file_remote:take(Down, Id)).

%% The send half refuses what exchange/2 refuses, before anything is sent: a write
%% through rights other than rw, and a walk naming ".", ".." or an empty name.
send_refuses_as_the_exchange_does_test() ->
    Server = server(1, fun(_Alias, 1) -> [] end),
    ?assertEqual({error, erofs}, erx_file_remote:send({Server, <<"t">>, ro}, {write, 1, 0, <<"k">>})),
    [?assertEqual({error, einval}, erx_file_remote:send({Server, <<"t">>, rw}, {walk, 1, 2, Names}))
     || Names <- [[<<"..">>], [<<".">>], [<<>>], [<<"d">>, <<"..">>]]],
    ?assertEqual(true, is_process_alive(Server)),
    exit(Server, kill).

%% A flush names the read's alias, and the two replies are each taken for their own id:
%% the read's with the record the server had already taken for it.
flush_names_the_sent_read_test() ->
    Server = spawn(fun() ->
                           {Read, Flush} = receive {erx_9p, A, _, ?READ} -> receive {erx_9p, F, _, {flush, A}} -> {A, F} end end,
                           Read ! {erx_9p, Read, {ok, <<"k">>}},
                           Flush ! {erx_9p, Flush, ok},
                           receive stop -> ok end
                   end),
    Grant = {Server, <<"t">>, rw},
    ok = empty(),
    {ok, Id} = erx_file_remote:send(Grant, ?READ),
    {ok, FlushId} = erx_file_remote:send_flush(Grant, Id),
    First = next(),
    Second = next(),
    ?assertEqual(no_reply, erx_file_remote:take(Second, Id)),
    ?assertEqual({reply, {ok, <<"k">>}}, erx_file_remote:take(First, Id)),
    ?assertEqual({reply, ok}, erx_file_remote:take(Second, FlushId)),
    Server ! stop.

%% A native program's open, open_flags/4, against a server of one tree: a directory d, a
%% file f and a link l at its root. Its walk stops at the first name that is not a
%% directory, its lopen refuses a link (eloop) and its lcreate meets the link at l
%% (eloop), as erx_fs_grant's do; a walk from NOFID starts at the root. The client's
%% fids come from the test's stand-in for prim_file:erx_fid/0.
-define(QDIR, {?ERX_P9_QTDIR, 0, 1}).
-define(QFILE, {0, 0, 2}).
-define(QLINK, {?ERX_P9_QTSYMLINK, 0, 3}).

tree_server() ->
    spawn(fun() -> tree_loop(#{?ERX_P9_NOFID => ?QDIR}) end).

tree_loop(Fids) ->
    receive
        {erx_9p, Alias, _Owner, Request} ->
            {Reply, Next} = tree_reply(Request, Fids),
            Alias ! {erx_9p, Alias, Reply},
            tree_loop(Next)
    end.

tree_reply({walk, From, New, Names}, Fids) ->
    Qids = walked(Names),
    {{ok, Qids}, Fids#{New => lists:last([maps:get(From, Fids) | Qids])}};
tree_reply({lopen, Fid, _}, Fids) ->
    case maps:get(Fid, Fids) of
        ?QLINK -> {{error, eloop}, Fids};
        Qid -> {{ok, Qid, 0}, Fids}
    end;
tree_reply({lcreate, _, <<"l">>, _, _, _}, Fids) ->
    {{error, eloop}, Fids};
tree_reply({lcreate, Fid, _, _, _, _}, Fids) ->
    {{ok, ?QFILE, 0}, Fids#{Fid => ?QFILE}};
tree_reply({clunk, Fid}, Fids) ->
    {ok, maps:remove(Fid, Fids)}.

walked([]) -> [];
walked([<<"d">> | Names]) -> [?QDIR | walked(Names)];
walked([<<"f">> | _]) -> [?QFILE];
walked([<<"l">> | _]) -> [?QLINK].

open(Where, Flags, Mode) ->
    erx_file_remote:open_flags({tree_server(), <<"t">>, rw}, Where, Flags, Mode).

%% O_NOFOLLOW: a link at the last name answers emlink, for an lopen and an lcreate, an
%% exclusive one eexist first; without it the link goes back to the resolver to follow,
%% and a link before the last name goes back under O_NOFOLLOW too.
nofollow_refuses_a_last_link_test_() ->
    NoFollow = ?ERX_P9_O_NOFOLLOW,
    [?_assertEqual({error, emlink}, open({target, [<<"l">>]}, NoFollow, none)),
     ?_assertEqual({error, emlink}, open({target, [<<"d">>, <<"l">>]}, NoFollow bor ?ERX_P9_O_DIRECTORY, none)),
     ?_assertEqual({error, emlink}, open({parent, [], <<"l">>}, NoFollow bor ?ERX_P9_O_WRONLY, 8#644)),
     ?_assertEqual({error, eexist}, open({parent, [], <<"l">>}, NoFollow bor ?ERX_P9_O_EXCL, 8#644)),
     ?_assertEqual({resume, 1, {[link], ok}}, open({target, [<<"l">>]}, 0, none)),
     ?_assertEqual({resume, 1, {[link], ok}}, open({parent, [], <<"l">>}, ?ERX_P9_O_WRONLY, 8#644)),
     ?_assertMatch({resume, 1, _}, open({target, [<<"l">>, <<"f">>]}, NoFollow, none)),
     ?_assertMatch({ok, _}, open({target, [<<"f">>]}, NoFollow, none))].

%% O_DIRECTORY opens a directory alone: anything else is enotdir.
directory_opens_only_a_directory_test_() ->
    [?_assertEqual({error, enotdir}, open({target, [<<"f">>]}, ?ERX_P9_O_DIRECTORY, none)),
     ?_assertMatch({ok, _}, open({target, [<<"d">>]}, ?ERX_P9_O_DIRECTORY, none)),
     ?_assertMatch({ok, _}, open({target, [<<"f">>]}, 0, none))].

%% Where a seek moves an offset, as FreeBSD's vn_seek moves a regular file's and stock
%% OTP answers on the development host: a sum past off_t is eoverflow, a negative one
%% einval.
seek_to_follows_freebsd_test_() ->
    Max = ?ERX_OFF_MAX,
    [?_assertEqual({ok, 15}, erx_file_remote:seek_to(10, 5)),
     ?_assertEqual({ok, 0}, erx_file_remote:seek_to(10, -10)),
     ?_assertEqual({error, einval}, erx_file_remote:seek_to(10, -11)),
     ?_assertEqual({error, einval}, erx_file_remote:seek_to(0, -Max - 1)),
     ?_assertEqual({ok, Max}, erx_file_remote:seek_to(Max - 1, 1)),
     ?_assertEqual({error, eoverflow}, erx_file_remote:seek_to(Max, 1)),
     ?_assertEqual({error, eoverflow}, erx_file_remote:seek_to(1, Max))].

%% The transport bound: a grant of another domain is reached through frames of at least
%% files_max_frame_min bytes, and the cross-domain transport drops a longer one without
%% a reply (design-domains.md, Payload size). The stand-in plays that transport and a
%% funnel behind it, which answers einval to what the grammar refuses, a write past
%% p9_io_max among them, and tells the test each message it dropped or took. The client refuses
%% a request whose message passes the bound with einval, sending nothing, and sends one
%% exactly at it; without the refusal the exchange waits for ever on a dropped frame.
frame_server(Test) ->
    spawn(fun() -> frame_loop(Test) end).

frame_loop(Test) ->
    receive
        {erx_9p, Alias, _Owner, _Request} = Message ->
            case erlang:external_size(Message) > ?ERX_FILES_MAX_FRAME_MIN of
                true -> Test ! {dropped, self()};
                false ->
                    Test ! {received, self()},
                    Alias ! {erx_origin, ?SERVER, {erx_9p, Alias, {error, einval}}}
            end,
            frame_loop(Test)
    end.

%% A write whose message to a grant is Bytes long when this process sends it, as the
%% client does in it: an alias made here encodes at the size of the client's.
write_of(Bytes) ->
    Alias = erlang:alias(),
    Empty = erlang:external_size({erx_9p, Alias, self(), {write, 1, 0, <<>>}}),
    erlang:unalias(Alias),
    {write, 1, 0, binary:copy(<<0>>, Bytes - Empty)}.

write_past_the_frame_bound_is_refused_before_it_is_sent_test_() ->
    {timeout, 10,
     fun() ->
             ok = empty(),
             Server = frame_server(self()),
             Grant = {Server, <<"t">>, rw},
             Over = write_of(?ERX_FILES_MAX_FRAME_MIN + 1),
             ?assertEqual([{error, einval}], erx_file_remote:exchange(Grant, [Over])),
             ?assertEqual([{error, einval}, {error, einval}],
                          erx_file_remote:exchange(Grant, [{clunk, 1}, Over])),
             ?assertEqual({error, einval}, erx_file_remote:send(Grant, Over)),
             ?assertEqual([{error, einval}],
                          erx_file_remote:exchange(Grant, [write_of(?ERX_FILES_MAX_FRAME_MIN)])),
             Taken = fun(What) -> receive {What, Server} -> What after 0 -> none end end,
             ?assertEqual(received, Taken(received)),
             ?assertEqual(none, Taken(received)),
             ?assertEqual(none, Taken(dropped)),
             exit(Server, kill)
     end}.

%% Counting the client's waits for an open file's reads (docs/design-files.md, Open files
%% and offsets). The stand-in serves one file f holding Data, whose getattr answers the
%% size Size, and answers nothing until its client has sent all it sends before it waits:
%% once 250 ms pass with no new request, it answers every request it holds and tells the
%% test what they were. So each batch it tells is one wait of the client, whatever the
%% scheduling, since the client sends a batch's requests before it waits for any reply.
%% Fault(Position, Request) answers the Position'th request of a batch in place of the
%% file, or none.
batch_server(Data, Size) ->
    batch_server(Data, Size, fun(_, _) -> none end).

batch_server(Data, Size, Fault) ->
    Test = self(),
    spawn(fun() -> batch_loop(Test, {Data, Size, Fault}, #{?ERX_P9_NOFID => ?QDIR}, []) end).

batch_loop(Test, File, Fids, Held) ->
    receive
        {erx_9p, _, _, _} = Message -> batch_loop(Test, File, Fids, [Message | Held])
    after 250 ->
            Batch = lists:zip(lists:seq(1, length(Held)), lists:reverse(Held)),
            Next = lists:foldl(fun({Position, {erx_9p, Alias, _, Request}}, Acc) ->
                                       {Reply, After} = batch_reply(Position, Request, File, Acc),
                                       Alias ! {erx_9p, Alias, Reply},
                                       After
                               end, Fids, Batch),
            [Test ! {batch, self(), [summary(Request) || {_, {erx_9p, _, _, Request}} <- Batch]} || Batch =/= []],
            batch_loop(Test, File, Next, [])
    end.

batch_reply(Position, Request, {_, _, Fault} = File, Fids) ->
    case Fault(Position, Request) of
        none -> file_reply(Request, File, Fids);
        Reply -> {Reply, Fids}
    end.

file_reply({read, _, Offset, Count}, {Data, _, _}, Fids) ->
    Start = min(Offset, byte_size(Data)),
    {{ok, binary_part(Data, Start, min(Count, byte_size(Data) - Start))}, Fids};
file_reply({getattr, _, _}, {_, Size, _}, Fids) ->
    {ok, Attr} = file_attr(),
    {{ok, Attr#{size := Size}}, Fids};
file_reply(Request, _, Fids) ->
    tree_reply(Request, Fids).

file_attr() ->
    {ok, #{valid => ?ERX_P9_GETATTR_MASK_SIZE, qid => ?QFILE, mode => ?ERX_P9_S_IFREG bor 8#644,
           uid => 0, gid => 0, nlink => 1, rdev => 0, size => 0, blksize => 4096, blocks => 0,
           atime_sec => 0, atime_nsec => 0, mtime_sec => 0, mtime_nsec => 0,
           ctime_sec => 0, ctime_nsec => 0, btime_sec => 0, btime_nsec => 0,
           gen => 0, data_version => 0}}.

summary({read, _, Offset, Count}) -> {read, Offset, Count};
summary(Request) -> element(1, Request).

%% The batches the stand-in told so far; each is told before its replies are sent, so
%% every batch of a call that has returned is already here.
batches(Server) ->
    receive {batch, Server, Batch} -> [Batch | batches(Server)] after 0 -> [] end.

pattern(Bytes) ->
    << <<(At rem 251)>> || At <- lists:seq(0, Bytes - 1) >>.

opened(Server) ->
    {ok, Fd} = erx_file_remote:open_flags({Server, <<"t">>, rw}, {target, [<<"f">>]}, 0, none),
    _ = batches(Server),
    Fd.

-define(UNIT, 65536).
-define(MIB, 1048576).

%% The reads of units From to To, each a whole unit, as one batch.
units(From, To) ->
    [{read, At * ?UNIT, ?UNIT} || At <- lists:seq(From, To)].

%% A read of 1 MiB is five waits, not sixteen: the getattr with the first unit, then the
%% other fifteen units, which lie below the file's size, four at a time. A read of the
%% last bytes is one wait, and so is a read at the end.
read_of_a_mib_is_five_waits_test_() ->
    {timeout, 30,
     fun() ->
             Data = pattern(?MIB + 100),
             Server = batch_server(Data, byte_size(Data)),
             Fd = opened(Server),
             ?assertEqual({ok, binary_part(Data, 0, ?MIB)}, erx_file_remote:read(Fd, ?MIB)),
             ?assertEqual([[getattr, {read, 0, ?UNIT}], units(1, 4), units(5, 8), units(9, 12), units(13, 15)],
                          batches(Server)),
             ?assertEqual({ok, binary_part(Data, ?MIB, 100)}, erx_file_remote:read(Fd, ?MIB)),
             ?assertEqual([[getattr, {read, ?MIB, ?UNIT}]], batches(Server)),
             ?assertEqual(eof, erx_file_remote:read(Fd, ?MIB)),
             ?assertEqual(ok, erx_file_remote:close(Fd))
     end}.

%% A file whose size is 0, as a stream file's and a /proc file's are, is read a unit at a
%% time: a second read in flight on a stream would wait for bytes no caller asked for.
read_of_a_file_of_size_0_is_a_unit_at_a_time_test_() ->
    {timeout, 30,
     fun() ->
             Data = pattern(3 * ?UNIT),
             Server = batch_server(Data, 0),
             Fd = opened(Server),
             ?assertEqual({ok, binary_part(Data, 0, 2 * ?UNIT + 1)}, erx_file_remote:read(Fd, 2 * ?UNIT + 1)),
             ?assertEqual([[getattr, {read, 0, ?UNIT}], [{read, ?UNIT, ?UNIT}], [{read, 2 * ?UNIT, 1}]],
                          batches(Server))
     end}.

%% read_file of 1 MiB reads its sixteen units in four waits, at the size its getattr
%% answered, with no getattr of its own.
read_file_of_a_mib_reads_in_four_waits_test_() ->
    {timeout, 30,
     fun() ->
             Data = pattern(?MIB),
             Server = batch_server(Data, ?MIB),
             ?assertEqual({ok, Data}, erx_file_remote:read_file({Server, <<"t">>, rw}, {target, [<<"f">>]})),
             ?assertEqual([[walk, lopen], [getattr], units(0, 3), units(4, 7), units(8, 11), units(12, 15), [clunk]],
                          batches(Server))
     end}.

%% The grant's bound on requests in flight, shared with the domain's other callers,
%% refuses the third read of a window with emfile: the read goes on from there a unit at
%% a time and answers every byte, as it would have read sent one request at a time.
emfile_in_a_window_reads_on_a_unit_at_a_time_test_() ->
    {timeout, 30,
     fun() ->
             Data = pattern(?MIB),
             Server = batch_server(Data, ?MIB, fun(3, {read, _, _, _}) -> {error, emfile};
                                                  (_, _) -> none
                                               end),
             Fd = opened(Server),
             ?assertEqual({ok, binary_part(Data, 0, 4 * ?UNIT)}, erx_file_remote:read(Fd, 4 * ?UNIT)),
             ?assertEqual([[getattr, {read, 0, ?UNIT}], units(1, 3), units(3, 3)], batches(Server))
     end}.

%% Another error in a window answers the bytes before it, as a short count; a short reply
%% answers its bytes, and the replies after either are not taken; an error before any
%% byte answers the error.
errors_and_short_replies_in_a_window_test_() ->
    {timeout, 30,
     fun() ->
             Data = pattern(?MIB),
             Eio = batch_server(Data, ?MIB, fun(2, {read, _, Offset, _}) when Offset > 0 -> {error, eio};
                                               (_, _) -> none
                                            end),
             EioFd = opened(Eio),
             ?assertEqual({ok, binary_part(Data, 0, 2 * ?UNIT)}, erx_file_remote:read(EioFd, 5 * ?UNIT)),
             Short = batch_server(binary_part(Data, 0, 2 * ?UNIT + 7), ?MIB),
             ?assertEqual({ok, binary_part(Data, 0, 2 * ?UNIT + 7)}, erx_file_remote:read(opened(Short), 5 * ?UNIT)),
             First = batch_server(Data, ?MIB, fun(2, {read, _, _, _}) -> {error, eacces}; (_, _) -> none end),
             ?assertEqual({error, eacces}, erx_file_remote:read(opened(First), 5 * ?UNIT))
     end}.

%% A line of 4 KiB is one read of a unit, and the next line comes from the buffer.
read_line_reads_a_unit_test_() ->
    {timeout, 20,
     fun() ->
             Long = <<(binary:copy(<<"a">>, 4096))/binary, "\n">>,
             Data = <<Long/binary, "rest\r\n">>,
             Server = batch_server(Data, byte_size(Data)),
             Fd = opened(Server),
             ?assertEqual({ok, Long}, erx_file_remote:read_line(Fd)),
             ?assertEqual([[{read, 0, ?UNIT}]], batches(Server)),
             ?assertEqual({ok, <<"rest\n">>}, erx_file_remote:read_line(Fd)),
             ?assertEqual([], batches(Server)),
             ?assertEqual(eof, erx_file_remote:read_line(Fd)),
             ?assertEqual([[{read, byte_size(Data), ?UNIT}]], batches(Server))
     end}.

%% Counting a listing's round trips (docs/design-files.md, Open files and offsets). The
%% stand-in serves the directory d of Names, each entry I at offset I, and answers a
%% readdir with the entries past its offset that fit its count as the wire packs them,
%% telling the test each count. So a listing of B packed bytes takes ceil(B / 65536)
%% pages, each asked at the protocol's bound, and one empty page that ends it.
listing_server(Names) ->
    Test = self(),
    Entries = lists:enumerate(Names),
    spawn(fun() -> listing_loop(Test, Entries, #{?ERX_P9_NOFID => ?QDIR}) end).

listing_loop(Test, Entries, Fids) ->
    receive
        {erx_9p, Alias, _Owner, {readdir, _, Offset, Count}} ->
            Test ! {readdir, self(), Count},
            Past = [{?QFILE, I, ?ERX_P9_DT_REG, Name} || {I, Name} <- Entries, I > Offset],
            Alias ! {erx_9p, Alias, {ok, fitting(Past, Count)}},
            listing_loop(Test, Entries, Fids);
        {erx_9p, Alias, _Owner, Request} ->
            {Reply, Next} = tree_reply(Request, Fids),
            Alias ! {erx_9p, Alias, Reply},
            listing_loop(Test, Entries, Next)
    end.

fitting([Entry | Entries], Room) ->
    case Room - erx_9p_grammar:packed_dirents([Entry]) of
        Left when Left >= 0 -> [Entry | fitting(Entries, Left)];
        _ -> []
    end;
fitting([], _) ->
    [].

readdir_counts(Server) ->
    receive {readdir, Server, Count} -> [Count | readdir_counts(Server)] after 0 -> [] end.

%% Names of eight bytes pack in 32 bytes each: 2,048 fill one page of 64 KiB.
listing_takes_a_page_per_64_kib_test() ->
    [begin
         Names = [iolist_to_binary(io_lib:format("n~7..0b", [I])) || I <- lists:seq(1, N)],
         Server = listing_server(Names),
         ?assertEqual({ok, Names}, erx_file_remote:list_dir({Server, <<"t">>, rw}, {target, [<<"d">>]})),
         ?assertEqual(lists:duplicate(Pages, ?ERX_P9_IO_MAX), readdir_counts(Server)),
         exit(Server, kill)
     end || {N, Pages} <- [{0, 1}, {2048, 2}, {2049, 3}, {6000, 4}]].
