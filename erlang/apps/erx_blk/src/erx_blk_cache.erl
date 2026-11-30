%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_blk_cache).
-moduledoc """
A volume's metadata cache (docs/design-storage.md, "The metadata cache"):
what the medium holds at each address the volume read or wrote, as the
block's bytes and the forms its kinds decode to.

An entry is keyed by its block's address and changes only through the
volume's one write path: written/4 replaces the entry at an address
with the bytes a write answered ok put there, and discarded/3 removes
the entries of a range, so no entry disagrees with the medium and
nothing else invalidates anything. A form is made only by its kind's
decoder, from the entry's bytes, the first time it is needed: by admit/3
for the kind a read was made for, and by form/3 from the bytes already
held for any other; a written block enters as its bytes alone.

Each kind is metadata, kept past a trim, or step, kept only until the
next trim, as a file's data is. Whether an entry is kept follows from
the kind it entered as. A form whose decoder failed is the failure, and
its entry too leaves at the next trim, so the next request reads the
block again.

Metadata is held in two least-recently-used segments: probation, which
every block enters, and protected. A hit in probation moves the block to
protected, unless it entered since the last trim: a step run again from
the start meets its own blocks again, and that is no reuse. Protected
holds at most three quarters of the share, its least recently used
entries going back to probation's most recent end when a promotion
passes that, and trim/1 evicts probation's least recently used entry
first. So a walk that meets many blocks once passes through probation
and leaves the protected ones in place.

The charge is the bytes of the blocks held, each copied out of the run
it arrived in, plus the memory of both tables as ETS reports it, in
words times the word size; trim/1 evicts until it is within the share.
Each entry also carries its weight, its block's bytes and the growth of
the entries table's memory its insertion and its forms made, so the
segments divide the charge rather than the blocks alone. The tables are
private to the process that made them, so only the volume reaches them,
and they end with it.
""".

-export([new/1, form/3, admit/3, written/4, discarded/3, trim/1, charge/1, entries/1]).
-export_type([cache/0, kind/0, kinds/0, form/0]).

-record(cache, {entries :: ets:tid(), order :: ets:tid(), kinds :: kinds(),
                share :: non_neg_integer()}).
%% An entry of the entries table; it is kept past a trim while its place
%% is outside the step segment.
-record(entry, {address :: non_neg_integer(), bytes :: binary(), place :: place(),
                forms :: #{kind() => form()}, weight :: non_neg_integer()}).

-opaque cache() :: #cache{}.
-type kind() :: atom().
-type form() :: {ok, term()} | {error, term()}.
-type decoder() :: fun((binary()) -> form()).
-type kinds() :: #{kind() => {metadata | step, decoder()}}.
-type segment() :: probation | protected | step.
%% An order key: the segment and when the entry last moved there. The
%% order table also holds a counter row for each segment, keyed
%% {counter, Segment}, and the mark of the last trim, keyed mark; the atom
%% counter sorts before every segment's name, so a segment's entries
%% follow its first key, {Segment, 0}, and nothing else does.
-type place() :: {segment(), pos_integer()}.

-define(SEGMENTS, [probation, protected, step]).
%% A segment's counter row: {Key, Bytes of its blocks, Weight of its entries}.
-define(COUNTER_BYTES, 2).
-define(COUNTER_WEIGHT, 3).
%% Both tables are reachable only by the process that made them.
-define(ACCESS, private).

-doc """
A cache of the given kinds, each metadata or step with its decoder, that
trims to Share bytes, its tables owned by the calling process.
""".
-spec new(#{kinds := kinds(), share := non_neg_integer()}) -> cache().
new(#{kinds := Kinds, share := Share}) ->
    Order = ets:new(erx_blk_cache_order, [ordered_set, ?ACCESS]),
    ets:insert(Order, [{mark, 0} | [{{counter, Segment}, 0, 0} || Segment <- ?SEGMENTS]]),
    #cache{entries = ets:new(erx_blk_cache_entries, [set, ?ACCESS, {keypos, #entry.address}]),
           order = Order, kinds = Kinds, share = Share}.

-doc """
The form of kind Kind of the block at Address: {ok, Form}, or {error,
Failure} when its decoder refused the bytes, made from the bytes held
when the entry has no form of that kind yet; miss when the cache holds
no bytes there. A hit in protected moves the entry to protected's most
recent end, and one in probation from a later step than the read moves
it to protected.
""".
-spec form(cache(), non_neg_integer(), kind()) -> form() | miss.
form(#cache{entries = Entries} = Cache, Address, Kind) ->
    case ets:lookup(Entries, Address) of
        [] ->
            miss;
        [#entry{forms = #{Kind := Form}} = Entry] ->
            touch(Cache, Entry),
            Form;
        [#entry{bytes = Bytes, forms = Forms} = Entry] ->
            Form = decode(Cache, Kind, Bytes),
            Decoded = reweigh(Cache, Entry, Forms#{Kind => Form}),
            case Form of
                {ok, _} -> touch(Cache, Decoded);
                {error, _} -> move(Cache, Decoded, step)
            end,
            Form
    end.

-doc """
Takes Bytes, read from the medium at Address for kind Kind, with that
kind's form decoded. Bytes the cache already holds there are the
medium's, since every write replaces them, so they are kept and only
the missing form is made from them.
""".
-spec admit(cache(), {non_neg_integer(), kind()}, binary()) -> ok.
admit(Cache, {Address, Kind}, Bytes) ->
    case form(Cache, Address, Kind) of
        miss ->
            Own = own(Bytes),
            Form = decode(Cache, Kind, Own),
            Segment = case Form of
                          {ok, _} -> entry_segment(Cache, Kind);
                          {error, _} -> step
                      end,
            enter(Cache, Address, Own, Segment, #{Kind => Form});
        _Held ->
            ok
    end.

-doc """
Takes Bytes, which a write answered ok put at Address as kind Kind, over
whatever the cache held there, with no form: the first use decodes them.
A step kind's block is only removed, since no later step reads it here.
""".
-spec written(cache(), non_neg_integer(), kind(), binary()) -> ok.
written(Cache, Address, Kind, Bytes) ->
    case entry_segment(Cache, Kind) of
        step -> remove(Cache, Address);
        Segment -> enter(Cache, Address, own(Bytes), Segment, #{})
    end.

-doc "Removes the entries of the Count blocks from First, which a discard covered.".
-spec discarded(cache(), non_neg_integer(), non_neg_integer()) -> ok.
discarded(#cache{entries = Entries} = Cache, First, Count) ->
    Addresses = case Count =< ets:info(Entries, size) of
                    true ->
                        lists:seq(First, First + Count - 1);
                    false ->
                        %% Only the keys leave the table, never the entries. The
                        %% head is a match pattern, not an entry, so it is built
                        %% as a tuple, not as an #entry{} its wildcards would break.
                        Head = erlang:make_tuple(record_info(size, entry), '_',
                                                 [{1, entry}, {#entry.address, '$1'}]),
                        ets:select(Entries, [{Head,
                                              [{'>=', '$1', First}, {'<', '$1', First + Count}],
                                              ['$1']}])
                end,
    lists:foreach(fun(Address) -> remove(Cache, Address) end, Addresses).

-doc """
Removes every step entry and every entry a decoder refused, then evicts
probation's least recently used entries, and protected's once probation
is empty, until the charge is within the share or nothing is left.
""".
-spec trim(cache()) -> ok.
trim(#cache{order = Order} = Cache) ->
    drop_segment(Cache, step),
    evict(Cache),
    ets:insert(Order, {mark, erlang:unique_integer([monotonic, positive])}),
    ok.

-doc """
The charge in bytes: the blocks' bytes and both tables' memory as ETS
reports it.
""".
-spec charge(cache()) -> non_neg_integer().
charge(#cache{entries = Entries, order = Order}) ->
    Blocks = lists:sum([ets:lookup_element(Order, {counter, S}, ?COUNTER_BYTES) || S <- ?SEGMENTS]),
    Blocks + (ets:info(Entries, memory) + ets:info(Order, memory)) * erlang:system_info(wordsize).

-doc """
Every entry, by address: its bytes and the forms made of them, for an
inspection of what the cache holds against the medium.
""".
-spec entries(cache()) -> [{non_neg_integer(), binary(), #{kind() => form()}}].
entries(#cache{entries = Entries}) ->
    lists:sort([{A, Bytes, Forms} || #entry{address = A, bytes = Bytes, forms = Forms} <- ets:tab2list(Entries)]).

%%% Entries and their order

decode(#cache{kinds = Kinds}, Kind, Bytes) ->
    {_Class, Decoder} = maps:get(Kind, Kinds),
    Decoder(Bytes).

%% The segment a block entering as Kind takes: probation for metadata,
%% else step.
entry_segment(#cache{kinds = Kinds}, Kind) ->
    case maps:get(Kind, Kinds) of
        {metadata, _} -> probation;
        {step, _} -> step
    end.

%% Bytes as a binary of their own, copied when they are part of a larger
%% one, so neither the entry nor a form decoded from it keeps a run alive.
own(Bytes) ->
    case binary:referenced_byte_size(Bytes) > byte_size(Bytes) of
        true -> binary:copy(Bytes);
        false -> Bytes
    end.

%% Puts Own, bytes own/1 made, at Address in Segment with Forms, over any
%% entry there, weighed by its bytes and the table memory it added.
enter(#cache{entries = Entries, order = Order} = Cache, Address, Own, Segment, Forms) ->
    remove(Cache, Address),
    Place = place(Segment),
    Before = ets:info(Entries, memory),
    ets:insert(Entries, #entry{address = Address, bytes = Own, place = Place, forms = Forms, weight = 0}),
    Weight = byte_size(Own) + table_growth(Entries, Before),
    ets:update_element(Entries, Address, {#entry.weight, Weight}),
    ets:insert(Order, {Place, Address}),
    count(Cache, Segment, byte_size(Own), Weight),
    ok.

%% Entry with Forms in place of its forms, its weight grown by what that
%% added to the table, as the entry now is.
reweigh(#cache{entries = Entries} = Cache, #entry{address = Address, place = {Segment, _},
                                                  weight = Weight} = Entry, Forms) ->
    Before = ets:info(Entries, memory),
    ets:update_element(Entries, Address, {#entry.forms, Forms}),
    Growth = table_growth(Entries, Before),
    ets:update_element(Entries, Address, {#entry.weight, Weight + Growth}),
    count(Cache, Segment, 0, Growth),
    Entry#entry{forms = Forms, weight = Weight + Growth}.

table_growth(Table, Before) ->
    (ets:info(Table, memory) - Before) * erlang:system_info(wordsize).

%% A hit's move: from probation to protected unless the entry entered
%% since the last trim, then demoting protected's least recently used
%% entries while protected passes its part of the share; within protected,
%% to its most recent end; a step entry stays.
touch(#cache{order = Order} = Cache, #entry{place = {probation, Tick}} = Entry) ->
    case Tick > ets:lookup_element(Order, mark, 2) of
        true -> ok;
        false -> move(Cache, Entry, protected), demote(Cache)
    end;
touch(Cache, #entry{place = {protected, _}} = Entry) ->
    move(Cache, Entry, protected);
touch(_Cache, #entry{place = {step, _}}) ->
    ok.

move(#cache{entries = Entries, order = Order} = Cache,
     #entry{address = Address, bytes = Bytes, place = {From, _} = Old, weight = Weight}, To) ->
    New = place(To),
    ets:delete(Order, Old),
    ets:insert(Order, {New, Address}),
    ets:update_element(Entries, Address, {#entry.place, New}),
    case From =:= To of
        true ->
            ok;
        false ->
            count(Cache, From, -byte_size(Bytes), -Weight),
            count(Cache, To, byte_size(Bytes), Weight)
    end.

%% Protected holds at most three quarters of the share by weight.
demote(#cache{order = Order, share = Share} = Cache) ->
    case ets:lookup_element(Order, {counter, protected}, ?COUNTER_WEIGHT) > Share * 3 div 4 of
        true ->
            {_Place, Address} = oldest(Cache, protected),
            [Entry] = ets:lookup(Cache#cache.entries, Address),
            move(Cache, Entry, probation),
            demote(Cache);
        false ->
            ok
    end.

evict(#cache{share = Share} = Cache) ->
    case charge(Cache) > Share andalso victim(Cache) of
        {_Place, Address} -> remove(Cache, Address), evict(Cache);
        _NoneOrWithin -> ok
    end.

%% The entry an eviction takes: probation's least recently used, else
%% protected's, else none.
victim(Cache) ->
    case oldest(Cache, probation) of
        none -> oldest(Cache, protected);
        Oldest -> Oldest
    end.

drop_segment(Cache, Segment) ->
    case oldest(Cache, Segment) of
        none -> ok;
        {_, Address} -> remove(Cache, Address), drop_segment(Cache, Segment)
    end.

%% The least recently used entry of Segment, as {Place, Address}, or none.
oldest(#cache{order = Order}, Segment) ->
    case ets:next(Order, {Segment, 0}) of
        {Segment, _} = Place -> {Place, ets:lookup_element(Order, Place, 2)};
        _ -> none
    end.

remove(#cache{entries = Entries, order = Order} = Cache, Address) ->
    case ets:take(Entries, Address) of
        [] ->
            ok;
        [#entry{bytes = Bytes, place = {Segment, _} = Place, weight = Weight}] ->
            ets:delete(Order, Place),
            count(Cache, Segment, -byte_size(Bytes), -Weight),
            ok
    end.

count(#cache{order = Order}, Segment, Bytes, Weight) ->
    ets:update_counter(Order, {counter, Segment}, [{?COUNTER_BYTES, Bytes}, {?COUNTER_WEIGHT, Weight}]),
    ok.

-spec place(segment()) -> place().
place(Segment) -> {Segment, erlang:unique_integer([monotonic, positive])}.
