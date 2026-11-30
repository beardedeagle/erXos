%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

-module(erx_cpufreq_records_tests).
-moduledoc """
The CPU clocks' records, `[cpufreq]` and `[cpufreq, Clock]`
(erx_cpufreq_records): a clock the service has not described yet, one it
runs with values and with each status the platform gives, a machine with
no clock, a runtime with no service and a service that does not answer,
each as `/proc/cpufreq/CLOCK/status` renders it, and the records reached
by any scope. test/host/erx_cpufreq_records_test.rb seeds a status shown
as a value, a missing service answered as failed, a scoped path list
without `[cpufreq, _]` and a list of small numbers rendered as a string.
""".

-include_lib("eunit/include/eunit.hrl").

%% The Pi 4's clock as erx_cpufreq:clocks/1 answers it before its description.
describing() ->
    #{name => <<"arm">>, cpus => 2#1111, sets => 0, scale => unknown, levels => unknown, sustained => unknown,
      selects => unknown, floor => unknown, cap => unknown, low => unknown, high => unknown,
      applied => unknown, delivered => unknown, frequency => unknown, limited => unknown,
      available => unknown, set_duration => unknown}.

%% The same clock once set to 1500, as the Raspberry Pi's driver leaves it: the
%% firmware's answer applied, nothing read.
running() ->
    (describing())#{sets := 1, scale := list, levels := [600, 1500], sustained := 1500, selects := service,
                    floor := 1500, cap := 1500, low := 1500, high := 1500, applied := {1500, 1500},
                    delivered := unsupported, frequency := unsupported, limited := unsupported,
                    available := unsupported, set_duration := 2000000}.

record(Clock) ->
    {ok, [Record]} = erx_cpufreq_records:records({ok, [Clock]}),
    Record.

%% Each attribute's line of /proc/cpufreq/arm/status, its value as the tree renders it.
rendered(Clock) ->
    #{attrs := Attrs} = record(Clock),
    #{Key => erx_render:value(Attr) || Key := Attr <- Attrs}.

a_clock_before_its_description_is_unknown_test() ->
    #{path := Path, kind := Kind, id := Id, attrs := Attrs} = record(describing()),
    ?assertEqual({[cpufreq, <<"arm">>], cpu_clock, <<"arm">>}, {Path, Kind, Id}),
    {ok, Keys} = erx_schema:attributes(cpu_clock),
    ?assertEqual(lists:sort(Keys), lists:sort(maps:keys(Attrs))),
    ?assertEqual(#{cpus => <<"15">>, sets => <<"0">>},
                 maps:with([cpus, sets], rendered(describing()))),
    ?assertEqual([<<"[unknown]">>], lists:usort([Text || Key := Text <- rendered(describing()),
                                                         Key =/= cpus, Key =/= sets])).

a_running_clock_shows_its_values_test() ->
    ?assertEqual(#{cpus => <<"15">>, sets => <<"1">>, scale => <<"list">>, levels => <<"[600,1500]">>,
                   sustained => <<"1500">>, selects => <<"service">>, floor => <<"1500">>, cap => <<"1500">>,
                   low => <<"1500">>, high => <<"1500">>, applied => <<"{1500,1500}">>,
                   delivered => <<"[unsupported]">>, frequency => <<"[unsupported]">>,
                   limited => <<"[unsupported]">>, available => <<"[unsupported]">>,
                   set_duration => <<"2000000">>},
                 rendered(running())).

%% A set the firmware did not answer in time, refused, or answered with nothing
%% the driver could read: each is the status it gave, never a level.
each_failed_set_is_its_status_test_() ->
    [?_assertEqual(Text, maps:get(applied, rendered((running())#{applied := Status})))
     || {Status, Text} <- [{{timeout, 1000}, <<"[timeout 1000]">>}, {{error, busy}, <<"[error]">>},
                           {{error, malformed}, <<"[error]">>}, {unsupported, <<"[unsupported]">>},
                           {unknown, <<"[unknown]">>}]].

%% A value outside the schema's types is refused, not shown: a level past the
%% type's top, a range of three levels, a scale the schema does not name.
a_value_outside_the_schema_is_refused_test_() ->
    [?_assertEqual({service, {error, invalid}}, maps:get(Key, maps:get(attrs, record((running())#{Key := Bad}))))
     || {Key, Bad} <- [{sustained, 1 bsl 32}, {applied, {600, 1000, 1500}}, {scale, steps},
                       {levels, <<"600 1500">>}, {limited, 1}]].

%% Small levels are numbers, never text: a list that would print as a string does not.
small_levels_render_as_numbers_test() ->
    ?assertEqual(<<"[10,13]">>, maps:get(levels, rendered((running())#{levels := [10, 13]}))).

a_machine_without_clocks_lists_none_test() ->
    ?assertEqual({ok, []}, erx_cpufreq_records:records({ok, []})).

a_missing_or_silent_service_is_its_status_test_() ->
    [?_assertEqual(Error, erx_cpufreq_records:records(Error)) || Error <- [{error, unsupported}, {error, failed}]].

%% Where no frequency service runs, as in this test's runtime, the listing and
%% every clock are unsupported, as /proc/cpufreq/arm/status shows it.
a_runtime_without_the_service_is_unsupported_test() ->
    ?assertEqual({error, unsupported}, erx_cpufreq_records:collect()),
    ?assertEqual({error, unsupported}, erx_inspector:inspect([cpufreq], all, #{})),
    ?assertEqual({error, unsupported}, erx_inspector:inspect([cpufreq, <<"arm">>], all, #{})).

%% A service that exits on the call, or does not answer within the wait, is a failure,
%% not an empty machine.
a_failed_or_silent_service_is_failed_test_() ->
    {timeout, 30, [fun() -> ?assertEqual({error, failed}, with_service(Service, fun erx_cpufreq_records:collect/0)) end
                   || Service <- [fun() -> exit(crashed) end, fun() -> receive after infinity -> ok end end]]}.

%% Fun's answer while a stand-in for the service, which takes its first call and runs
%% Answer, is registered under the service's name.
with_service(Answer, Fun) ->
    Pid = spawn(fun() -> receive {'$gen_call', _From, clocks} -> Answer() end end),
    true = register(erx_cpufreq, Pid),
    Monitor = monitor(process, Pid),
    try Fun()
    after
        exit(Pid, kill),
        receive {'DOWN', Monitor, process, Pid, _} -> ok end
    end.

%% Every attribute is `visible any`: a scoped caller reaches the listing and each
%% clock, and reads every attribute.
any_scope_reads_the_records_test() ->
    Record = record(running()),
    [?assertEqual({ok, machine}, erx_inspector:declared_reachable(Path, erx_schema:resolve(Path), [5]))
     || Path <- [[cpufreq], [cpufreq, <<"arm">>]]],
    ?assertEqual(Record, erx_inspector:scoped(Record, machine, [5])).
