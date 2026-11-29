%% Streams and futures as whole values: exports that take or return them.
-module(wasmtime_component_streams_SUITE).
-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([all/0, init_per_suite/1, end_per_suite/1]).
-export([
    result_stream/1,
    argument_stream/1,
    both_ways/1,
    arguments_handed_back/1,
    arguments_left_unread/1,
    futures/1,
    other_elements/1,
    erlang_wasm_api/1,
    bad_values_are_refused/1,
    compound_payload_refused/1,
    limit_of_result_streams/1,
    limit_values/1,
    stuck_guest_traps/1,
    trap_while_streaming/1,
    timeout_while_streaming/1
]).

all() ->
    [
        result_stream,
        argument_stream,
        both_ways,
        arguments_handed_back,
        arguments_left_unread,
        futures,
        other_elements,
        erlang_wasm_api,
        bad_values_are_refused,
        compound_payload_refused,
        limit_of_result_streams,
        limit_values,
        stuck_guest_traps,
        trap_while_streaming,
        timeout_while_streaming
    ].

init_per_suite(Config0) ->
    case wasmtime_test:needs([compiler, wasi], Config0) of
        {skip, _} = Skip ->
            Skip;
        Config ->
            %% the test guest imports host functions with streams
            case wasmtime:features() of
                #{component_host_streams := true} ->
                    [{module, compile(Config)} | Config];
                #{component_host_streams := false} ->
                    {skip, "the test guest needs a library that gives host functions streams"}
            end
    end.

end_per_suite(_) -> ok.

compile(Config) ->
    Dir = string:replace(?config(data_dir, Config), "component_streams_SUITE", "component_SUITE"),
    {ok, Bin} = file:read_file(
        filename:join(unicode:characters_to_list(Dir), "streams.component.wasm")
    ),
    {ok, Mod} = wasmtime:compile(Bin),
    Mod.

instance(Config) -> instance(Config, #{}).
instance(Config, Opts) ->
    %% the guest declares imports these cases do not use
    Unused = fun(_, _) -> {error, unused} end,
    Imports = maps:from_list([
        {{~"host", Name}, Unused}
     || Name <- [~"feed", ~"words", ~"answer", ~"sync-feed", ~"take", ~"check"]
    ]),
    {ok, Inst} = wasmtime:instantiate(?config(module, Config), Opts#{
        wasi => #{}, imports => Imports
    }),
    Inst.

call(Inst, Name, Args) -> call(Inst, Name, Args, #{}).
call(Inst, Name, Args, Opts) ->
    wasmtime:call(Inst, <<"run#", Name/binary>>, Args, Opts).

result_stream(Config) ->
    Inst = instance(Config),
    {ok, <<1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3>>} = call(Inst, ~"make-stream", [1, 3, 4]),
    {ok, <<>>} = call(Inst, ~"make-stream", [1, 0, 0]),
    %% the writer waits for the reader, chunk after chunk
    {ok, Big} = call(Inst, ~"make-stream", [7, 20, 100_000]),
    2_000_000 = byte_size(Big),
    ok.

argument_stream(Config) ->
    Inst = instance(Config),
    {ok, 20} = call(Inst, ~"sum-stream", [<<1, 2, 3, 4, 10>>]),
    {ok, 0} = call(Inst, ~"sum-stream", [<<>>]),
    {ok, 100_000} = call(Inst, ~"sum-stream", [binary:copy(<<1>>, 100_000)]),
    ok.

both_ways(Config) ->
    Inst = instance(Config),
    Bytes = crypto:strong_rand_bytes(300_000),
    {ok, Bytes} = call(Inst, ~"echo", [Bytes]),
    {ok, <<>>} = call(Inst, ~"echo", [<<>>]),
    ok.

%% The guest returns the very end it was given, without reading it.
arguments_handed_back(Config) ->
    Inst = instance(Config),
    {ok, ~"as given"} = call(Inst, ~"pass", [~"as given"]),
    {ok, <<>>} = call(Inst, ~"pass", [<<>>]),
    {ok, [~"a", ~"b"]} = call(Inst, ~"pass-strings", [[~"a", ~"b"]]),
    {ok, []} = call(Inst, ~"pass-strings", [[]]),
    {ok, 9} = call(Inst, ~"pass-future", [9]),
    {ok, 1} = call(Inst, ~"sum-stream", [<<1>>]),
    ok.

arguments_left_unread(Config) ->
    Inst = instance(Config),
    {ok, 7} = call(Inst, ~"ignore", [~"unread", 1]),
    %% one the guest keeps can be read by a later call
    {ok, undefined} = call(Inst, ~"keep", [<<1, 2, 3>>]),
    {ok, 6} = call(Inst, ~"read-kept", []),
    {ok, undefined} = call(Inst, ~"keep", [<<9>>]),
    ok = wasmtime:destroy(Inst).

futures(Config) ->
    Inst = instance(Config),
    {ok, 42} = call(Inst, ~"make-future", [41]),
    {ok, 42} = call(Inst, ~"read-future", [42]),
    {ok, ~"hello you"} = call(Inst, ~"greet", [~"you"]),
    {ok, $€} = call(Inst, ~"echo-char", [$€]),
    ok.

other_elements(Config) ->
    Inst = instance(Config),
    {ok, [~"item 0", ~"item 1", ~"item 2"]} = call(Inst, ~"make-strings", [3, 0]),
    {ok, []} = call(Inst, ~"make-strings", [0, 0]),
    {ok, ~"a€b"} = call(Inst, ~"join", [[~"a", ~"€", ~"b"]]),
    Ints = [-(1 bsl 63), -1, 0, (1 bsl 63) - 1],
    {ok, Ints} = call(Inst, ~"echo-s64", [Ints]),
    Floats = [1.5, nan, infinity, neg_infinity, -0.0],
    {ok, Floats} = call(Inst, ~"echo-f64", [Floats]),
    {ok, [true, false, true]} = call(Inst, ~"echo-bools", [[true, false, true]]),
    ok.

erlang_wasm_api(Config) ->
    Inst = instance(Config),
    {ok, 20} = wasmtime_component:call_async(
        Inst, ~"run#sum-stream", {[{stream, u8}], u32}, [<<1, 2, 3, 4, 10>>]
    ),
    {ok, Ref} = wasmtime:call_async(Inst, ~"run#echo", [~"later"]),
    {ok, ~"later"} = wasmtime:await(Inst, Ref, 5000),
    ok.

bad_values_are_refused(Config) ->
    Inst = instance(Config),
    Bad = [
        {~"sum-stream", [[1, 2]]},
        {~"echo-s64", [<<1>>]},
        {~"echo-s64", [[1, a]]},
        {~"echo-s64", [[1 bsl 63]]},
        {~"join", [[~"a", <<255>>]]},
        {~"greet", [<<255>>]},
        {~"echo-char", [16#D800]},
        {~"read-future", [-1]}
    ],
    [
        {Name, {error, #{class := link, kind := argument_type}}} = {Name, call(Inst, Name, Args)}
     || {Name, Args} <- Bad
    ],
    %% refused before the guest ran
    {ok, 1} = call(Inst, ~"sum-stream", [<<1>>]),
    ok.

compound_payload_refused(Config) ->
    Inst = instance(Config),
    {error, #{class := link, kind := unsupported_type}} = call(Inst, ~"pairs", []),
    {ok, 1} = call(Inst, ~"sum-stream", [<<1>>]),
    ok.

limit_of_result_streams(Config) ->
    %% exactly the limit fits
    {ok, <<_:12/binary>>} =
        call(instance(Config, #{stream_limit => 12}), ~"make-stream", [1, 3, 4]),
    Over = fun(Limit, Name, Args) ->
        Inst = instance(Config, #{stream_limit => Limit}),
        {error, #{class := exhaustion, kind := stream_limit}} = call(Inst, Name, Args),
        %% the guest was cut off in the middle: the instance is spent
        {error, #{class := trap}} = call(Inst, ~"written", [])
    end,
    Over(11, ~"make-stream", [1, 3, 4]),
    Over(1000, ~"make-stream", [1, 1000, 100_000]),
    Over(1000, ~"make-strings", [2, 10_000]),
    Over(1000, ~"make-strings", [1_000_000, 0]),
    Over(1000, ~"echo-s64", [lists:seq(1, 200)]),
    %% an element of a list counts 32 bytes, whatever its WIT size
    Bools = lists:duplicate(100, true),
    {ok, Bools} = call(instance(Config, #{stream_limit => 3200}), ~"echo-bools", [Bools]),
    Over(3199, ~"echo-bools", [Bools]),
    Over(3, ~"make-future", [1]),
    Over(3, ~"greet", [~"you"]),
    %% 8 MiB when left out
    Default = instance(Config),
    {error, #{class := exhaustion, kind := stream_limit}} =
        call(Default, ~"make-stream", [1, 9, 1 bsl 20]),
    {ok, Nine} = call(
        instance(Config, #{stream_limit => infinity}), ~"make-stream", [1, 9, 1 bsl 20]
    ),
    9 = byte_size(Nine) div (1 bsl 20),
    %% argument streams are the caller's own and are not counted
    {ok, 100} = call(
        instance(Config, #{stream_limit => 0}), ~"sum-stream", [binary:copy(<<1>>, 100)]
    ),
    ok.

limit_values(Config) ->
    Mod = ?config(module, Config),
    {error, #{class := link, kind := invalid_limits}} =
        wasmtime:instantiate(Mod, #{stream_limit => -1, wasi => #{}}),
    {ok, Core} = wasmtime:compile({wat, ~"(module)"}),
    {error, #{class := link, kind := unsupported_option}} =
        wasmtime:instantiate(Core, #{stream_limit => 1}),
    ok.

%% A guest that waits for itself is a trap, not a call that never returns.
stuck_guest_traps(Config) ->
    [
        {Name, {error, #{class := trap, kind := async_deadlock}}} =
            {Name, call(instance(Config), Name, [], #{timeout => 10000})}
     || Name <- [~"stuck", ~"stuck-stream"]
    ],
    ok.

trap_while_streaming(Config) ->
    Inst = instance(Config),
    {error, #{class := trap, kind := unreachable}} = call(Inst, ~"trap-stream", []),
    {error, #{class := trap}} = call(Inst, ~"written", []),
    ok.

timeout_while_streaming(Config) ->
    Inst = instance(Config, #{stream_limit => infinity}),
    {error, #{kind := timeout}} =
        call(Inst, ~"make-stream", [1, 100_000_000, 64], #{timeout => 200}),
    %% the worker answers again at once
    {error, #{class := link}} = call(Inst, ~"written", [], #{timeout => 2000}),
    ok = wasmtime:destroy(Inst).
