%% Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
%% SPDX-License-Identifier: BSD-2-Clause

%% A stand-in for the kernel log's debug record, for host tests of the SD device process's
%% init/1 (test/host/erx_blk_sd_test.rb): the log's own module loads a NIF the host does not
%% have, so its debug/1 raises undef there, and init/1's answer, the state a read is then
%% given (test/erlang/erx_blk_sd_read_tests.erl), would be lost with the raise. Here a
%% record is taken and dropped.

-module(erx_log).

-export([debug/1]).

debug(_Bytes) ->
    ok.
