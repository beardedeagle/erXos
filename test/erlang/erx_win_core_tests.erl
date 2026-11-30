%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

%% EUnit cases of erx_win_core (test/host/erx_win_test.rb): the readers of what a
%% display answers a client, with the formats erx_window and erx_wctl write, and the
%% buffer layout and lines a client writes.

-module(erx_win_core_tests).
-include_lib("eunit/include/eunit.hrl").

ctl_test() ->
    ?assertMatch({ok, #{chan := #{text := <<"x8r8g8b8">>, code := 16#68081828, depth := 32},
                        scale := {1, 1}, palette := light}},
                 erx_win_core:ctl(<<"x8r8g8b8 1/1 light\n">>)),
    ?assertMatch({ok, #{chan := #{depth := 16}, scale := {3, 2}, palette := dark}},
                 erx_win_core:ctl(<<"r5g6b5 3/2 dark\n">>)),
    %% A line cut short or doubled, a channel, scale or palette out of its form, and a
    %% palette the theme does not give.
    [?assertEqual({error, eio}, erx_win_core:ctl(Bad))
     || Bad <- [<<>>, <<"\n">>, <<"x8r8g8b8 1/1 light">>, <<"x8r8g8b8 1/1 light\n\n">>,
                <<"x8r8g8b8\n">>, <<"q8 1/1 light\n">>, <<"x8r8g8b8a8 1/1 light\n">>,
                <<"x8r8g8b8 0/1 light\n">>, <<"x8r8g8b8 1/-1 light\n">>, <<"x8r8g8b8 1 light\n">>,
                <<"x8r8g8b8 1/1/1 light\n">>, <<"x8r8g8b8 1/2147483648 light\n">>,
                <<"x8r8g8b8 1/1  light\n">>, <<"x8r8g8b8 1/1 sepia\n">>, <<"x8r8g8b8 1/1 Light\n">>,
                not_a_binary]].

wctl_test() ->
    Read = erx_wctl:format({-5, 0, 1920, 1080}, true, shown),
    ?assertEqual({ok, #{rect => {-5, 0, 1920, 1080}, current => true, state => shown}},
                 erx_win_core:wctl(Read)),
    ?assertEqual({ok, #{rect => {0, 0, 8, 4}, current => false, state => hidden}},
                 erx_win_core:wctl(erx_wctl:format({0, 0, 8, 4}, false, hidden))),
    %% A rectangle upside down, too large, a word out of place, a field not right-aligned,
    %% a short read and a long one.
    Bad = [erx_wctl:format({9, 0, 8, 4}, true, shown),
           erx_wctl:format({0, 0, 16385, 4}, true, shown),
           swap_words(Read),
           <<"0          ", (binary:part(Read, 11, 61))/binary>>,
           binary:part(Read, 0, 71),
           <<Read/binary, " ">>],
    [?assertEqual({error, eio}, erx_win_core:wctl(B)) || B <- Bad].

mouse_test() ->
    Record = iolist_to_binary(io_lib:format("~c~11B ~11B ~11B ~11B ", [$m, -3, 7, 1, 2147483647])),
    ?assertEqual({ok, {mouse, -3, 7, 1, 2147483647}}, erx_win_core:mouse(Record)),
    <<_, Rest/binary>> = Record,
    ?assertEqual({ok, {resized, -3, 7, 1, 2147483647}}, erx_win_core:mouse(<<$r, Rest/binary>>)),
    Negative = iolist_to_binary(io_lib:format("~c~11B ~11B ~11B ~11B ", [$m, 0, 0, -1, 0])),
    [?assertEqual({error, eio}, erx_win_core:mouse(B))
     || B <- [<<$x, Rest/binary>>, Negative, binary:part(Record, 0, 48), <<Record/binary, 0>>,
              <<>>]].

kbd_test() ->
    ?assertEqual({ok, {typed, $a}}, erx_win_core:kbd(<<"ca", 0>>)),
    ?assertEqual({ok, {typed, 16#4e16}}, erx_win_core:kbd(<<$c, 16#4e16/utf8, 0>>)),
    ?assertEqual({ok, {down, "ab"}}, erx_win_core:kbd(<<"kab", 0>>)),
    ?assertEqual({ok, {up, []}}, erx_win_core:kbd(<<"K", 0>>)),
    [?assertEqual({error, eio}, erx_win_core:kbd(B))
     || B <- [<<"c", 0>>, <<"cab", 0>>, <<"ca">>, <<"ca", 0, 0>>, <<"xa", 0>>, <<"c", 16#ff, 0>>,
              <<"k", 16#ed, 16#a0, 16#80, 0>>, <<>>, <<"c">>]].

%% erx_chan:depth/1, the draw core's and parse/1's one test of a code.
chan_depth_test() ->
    ?assertEqual({ok, 32}, erx_chan:depth(16#68081828)),
    ?assertEqual({ok, 1}, erx_chan:depth(16#31)),
    [?assertEqual({error, einval}, erx_chan:depth(C))
     || C <- [0, 16#33, 16#78, 16#08000008, 16#100000000, -1]].

layout_test() ->
    ?assertEqual(32, erx_chan:stride(8, 32)),
    ?assertEqual(4, erx_chan:stride(1, 16)),
    ?assertEqual({ok, 8294404}, erx_win_core:bytes(1920, 1080, 32)),
    ?assertEqual({ok, (1 bsl 30) + 4}, erx_win_core:bytes(16384, 16384, 32)),
    [?assertEqual({error, einval}, erx_win_core:bytes(W, H, 32))
     || {W, H} <- [{0, 1}, {1, 0}, {16385, 1}, {1, 16385}, {-1, -1}]],
    ?assertEqual({0, 0, 8, 4}, erx_win_core:image_rect({10, 10, 30, 30}, {8, 4})),
    ?assertEqual({0, 0, 5, 3}, erx_win_core:image_rect({10, 10, 15, 13}, {8, 4})).

lines_test() ->
    ?assertEqual(<<"present 4096 8 4\n">>, erx_win_core:present(4096, 8, 4, [])),
    ?assertEqual(<<"present 0 8 4 0 0 1 1\n">>, erx_win_core:present(0, 8, 4, [{0, 0, 1, 1}])),
    %% Seventeen pixels on a diagonal: two of them join, at a cost of two pixels.
    Many = [{I, I, I + 1, I + 1} || I <- lists:seq(0, 16)],
    {ok, #{offset := 0, width := 20, height := 20, rects := Sent}} =
        erx_winctl:parse(erx_win_core:present(0, 20, 20, Many)),
    ?assertEqual(16, length(Sent)),
    ?assertEqual(17 + 2, area(Sent)),
    covers(Many, Sent),
    ?assertEqual({ok, {resize, {0, -1, 5, 6}}}, erx_wctl:parse(erx_win_core:resize({0, -1, 5, 6}))).

%% The dirty list ------------------------------------------------------------

dirty(Rects) -> lists:foldl(fun erx_win_core:add_dirty/2, [], Rects).

%% The pixels a list of rectangles copies, counting a pixel once for each rectangle.
area(Rects) -> lists:sum([(X1 - X0) * (Y1 - Y0) || {X0, Y0, X1, Y1} <- Rects]).

%% Every pixel of Added lies in a rectangle of Dirty; a failure names the pixels missed.
covers(Added, Dirty) ->
    Missed = [{X, Y} || {X0, Y0, X1, Y1} <- Added, X <- lists:seq(X0, X1 - 1), Y <- lists:seq(Y0, Y1 - 1),
                        not lists:any(fun({A0, B0, A1, B1}) -> X >= A0 andalso X < A1 andalso Y >= B0 andalso Y < B1 end,
                                      Dirty)],
    ?assertEqual({Added, Dirty, []}, {Added, Dirty, Missed}).

%% Sixteen draws of one rectangle, or of rectangles each sliding one pixel past the
%% last, copy one rectangle once, not sixteen; a rectangle inside another adds nothing
%% and one around others takes their place; pixels side by side make one rectangle; an
%% empty rectangle is dropped; and two that overlap too little to pay stay apart.
repeated_damage_is_one_rectangle_test() ->
    ?assertEqual([{2, 2, 6, 6}], dirty(lists:duplicate(16, {2, 2, 6, 6}))),
    ?assertEqual([{0, 0, 23, 8}], dirty([{X, 0, X + 8, 8} || X <- lists:seq(0, 15)])),
    ?assertEqual([{0, 0, 10, 10}], erx_win_core:add_dirty({3, 3, 4, 4}, [{0, 0, 10, 10}])),
    ?assertEqual([{0, 0, 10, 10}], erx_win_core:add_dirty({0, 0, 10, 10}, [{3, 3, 4, 4}, {5, 5, 9, 9}])),
    ?assertEqual([{0, 0, 4, 1}], dirty([{0, 0, 1, 1}, {2, 0, 3, 1}, {1, 0, 2, 1}, {3, 0, 4, 1}])),
    ?assertEqual([{0, 0, 2, 2}], erx_win_core:add_dirty({4, 4, 4, 9}, [{0, 0, 2, 2}])),
    ?assertEqual(lists:sort([{0, 0, 2, 2}, {1, 1, 3, 3}]), lists:sort(dirty([{0, 0, 2, 2}, {1, 1, 3, 3}]))).

%% Seventeen pixels apart over a 1920 by 1080 window: the seventeenth joins the two
%% nearest, so the list copies the seventeen pixels and the 99 between that pair,
%% where their bounding box would copy all 2,073,600.
sparse_damage_past_the_bound_joins_the_cheapest_pair_test() ->
    Pixels = [{X * 100, 0, X * 100 + 1, 1} || X <- lists:seq(0, 15)] ++ [{1919, 1079, 1920, 1080}],
    Dirty = dirty(Pixels),
    ?assertEqual(16, length(Dirty)),
    ?assertEqual(17 + 99, area(Dirty)),
    covers(Pixels, Dirty).

%% Whatever is added, the list holds at most 16 rectangles and covers every pixel
%% added: random rectangles, empty ones among them, on a 12 by 12 grid.
the_dirty_list_covers_every_pixel_added_test() ->
    _ = rand:seed(exsss, {16, 17, 18}),
    [begin
         Added = [{X, Y, X + rand:uniform(5) - 1, Y + rand:uniform(5) - 1}
                  || _ <- lists:seq(1, rand:uniform(40)), X <- [rand:uniform(12) - 1], Y <- [rand:uniform(12) - 1]],
         Dirty = dirty(Added),
         ?assert(length(Dirty) =< 16),
         covers(Added, Dirty)
     end || _ <- lists:seq(1, 300)],
    ok.

swap_words(Read) ->
    <<Numbers:48/binary, Focus:12/binary, State:12/binary>> = Read,
    <<Numbers/binary, State/binary, Focus/binary>>.
