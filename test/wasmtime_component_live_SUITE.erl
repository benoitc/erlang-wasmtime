%% Streams and futures read while the guest writes them: start_async and the
%% host ends of wasmtime_async.
-module(wasmtime_component_live_SUITE).
-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([all/0, init_per_suite/1, end_per_suite/1]).
-export([
    read_in_pieces/1,
    slow_reader_holds_the_guest/1,
    elements_and_values/1,
    futures/1,
    close_an_end/1,
    guest_that_cannot_write/1,
    call_waiting_for_the_host/1,
    timeout_of_a_waiting_guest/1,
    timeout_of_a_computing_guest/1,
    trap_while_reading/1,
    start_that_cannot_resolve/1,
    refusals/1,
    destroy_with_open_ends/1,
    pump_runs_what_is_left/1,
    pump_that_stops/1,
    sinks/1,
    sink_that_closes/1,
    sinks_served_by_a_read/1,
    host_returns_whole_values/1,
    host_writes_as_the_guest_reads/1,
    host_future_resolved_later/1,
    host_writer_the_guest_drops/1,
    host_is_given_a_stream/1,
    host_function_cannot_wait/1,
    host_results_refused/1
]).

-define(SIG, {[], none}).

all() ->
    [
        read_in_pieces,
        slow_reader_holds_the_guest,
        elements_and_values,
        futures,
        close_an_end,
        guest_that_cannot_write,
        call_waiting_for_the_host,
        timeout_of_a_waiting_guest,
        timeout_of_a_computing_guest,
        trap_while_reading,
        start_that_cannot_resolve,
        refusals,
        destroy_with_open_ends,
        pump_runs_what_is_left,
        pump_that_stops,
        sinks,
        sink_that_closes,
        sinks_served_by_a_read,
        host_returns_whole_values,
        host_writes_as_the_guest_reads,
        host_future_resolved_later,
        host_writer_the_guest_drops,
        host_is_given_a_stream,
        host_function_cannot_wait,
        host_results_refused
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
    Dir = string:replace(?config(data_dir, Config), "component_live_SUITE", "component_SUITE"),
    {ok, Bin} = file:read_file(
        filename:join(unicode:characters_to_list(Dir), "streams.component.wasm")
    ),
    {ok, Mod} = wasmtime:compile(Bin),
    Mod.

instance(Config) -> instance(Config, #{}).

%% Funs for the guest's `host` imports; the others answer with nothing.
instance(Config, Funs) ->
    Unused = fun(_, _) -> {error, unused} end,
    Imports = maps:from_list([
        {{~"host", Name}, maps:get(Name, Funs, Unused)}
     || Name <- [~"feed", ~"words", ~"answer", ~"sync-feed", ~"take", ~"check"]
    ]),
    {ok, Inst} = wasmtime:instantiate(?config(module, Config), #{
        wasi => #{}, imports => Imports
    }),
    Inst.

start(Inst, Name, Args) ->
    wasmtime_component:start_async(Inst, <<"run#", Name/binary>>, ?SIG, Args).

call(Inst, Name, Args) ->
    wasmtime:call(Inst, <<"run#", Name/binary>>, Args, #{timeout => 5000}).

read_all(End, Max) -> read_all(End, Max, []).
read_all(End, Max, Acc) ->
    case wasmtime_async:host_read(End, Max, 5000) of
        {ok, Chunk} ->
            true = byte_size(Chunk) =< Max,
            read_all(End, Max, [Chunk | Acc]);
        eof ->
            iolist_to_binary(lists:reverse(Acc))
    end.

read_in_pieces(Config) ->
    Inst = instance(Config),
    {ok, End} = start(Inst, ~"make-stream", [1, 6, 100_000]),
    Want = iolist_to_binary([binary:copy(<<B>>, 100_000) || B <- lists:seq(1, 6)]),
    Want = read_all(End, 70_000),
    {error, unknown_end} = wasmtime_async:host_read(End, 1, 5000),
    {ok, 6} = call(Inst, ~"written", []),
    {ok, Empty} = start(Inst, ~"make-stream", [1, 0, 0]),
    eof = wasmtime_async:host_read(Empty, 1, 5000),
    ok.

%% One chunk waits for the host; the guest's next write waits behind it.
slow_reader_holds_the_guest(Config) ->
    Inst = instance(Config),
    {ok, End} = start(Inst, ~"make-stream", [1, 100, 100_000]),
    {ok, <<1>>} = wasmtime_async:host_read(End, 1, 5000),
    Written = [
        begin
            {ok, N} = call(Inst, ~"written", []),
            N
        end
     || _ <- lists:seq(1, 20)
    ],
    true = lists:max(Written) =< 2,
    10_000_000 - 1 = byte_size(read_all(End, 1 bsl 20)),
    {ok, 100} = call(Inst, ~"written", []),
    ok.

elements_and_values(Config) ->
    Inst = instance(Config),
    {ok, Strings} = start(Inst, ~"make-strings", [2, 0]),
    {ok, [~"item 0"]} = wasmtime_async:host_read(Strings, 10, 5000),
    {ok, [~"item 1"]} = wasmtime_async:host_read(Strings, 10, 5000),
    eof = wasmtime_async:host_read(Strings, 10, 5000),
    {ok, Numbers} = start(Inst, ~"echo-s64", [[-1, 0, 1]]),
    {ok, [-1]} = wasmtime_async:host_read(Numbers, 1, 5000),
    {ok, [0]} = wasmtime_async:host_read(Numbers, 1, 5000),
    {ok, [1]} = wasmtime_async:host_read(Numbers, 1, 5000),
    eof = wasmtime_async:host_read(Numbers, 1, 5000),
    %% a result that is neither comes back as with call_async
    {ok, 20} = start(Inst, ~"sum-stream", [<<1, 2, 3, 4, 10>>]),
    ok.

futures(Config) ->
    Inst = instance(Config),
    {ok, Future} = start(Inst, ~"make-future", [41]),
    {ok, 42} = wasmtime_async:host_future_await(Future, 5000),
    {error, unknown_end} = wasmtime_async:host_future_await(Future, 5000),
    {ok, Greeting} = start(Inst, ~"greet", [~"you"]),
    {ok, [~"hello you"]} = wasmtime_async:host_read(Greeting, 1, 5000),
    {ok, Stream} = start(Inst, ~"make-stream", [1, 1, 1]),
    {error, unknown_end} = wasmtime_async:host_future_await(Stream, 5000),
    ok.

close_an_end(Config) ->
    Inst = instance(Config),
    {ok, End} = start(Inst, ~"make-stream", [1, 100, 10]),
    {ok, _} = wasmtime_async:host_read(End, 5, 5000),
    ok = wasmtime_async:host_close(End),
    ok = wasmtime_async:host_close(End),
    {error, unknown_end} = wasmtime_async:host_read(End, 5, 5000),
    %% the guest finds its reader gone and stops
    {ok, N} = call(Inst, ~"written", []),
    true = N < 100,
    {ok, N} = call(Inst, ~"written", []),
    ok.

%% Nothing the host waits for can come: said at once, and not by a trap.
guest_that_cannot_write(Config) ->
    Inst = instance(Config),
    {ok, Held} = start(Inst, ~"make-stream", [7, 2, 3]),
    {ok, Stuck} = start(Inst, ~"stuck-stream", []),
    %% also while another stream waits to be read
    {error, async_deadlock} = wasmtime_async:host_read(Stuck, 1, infinity),
    <<7, 7, 7, 8, 8, 8>> = read_all(Held, 100),
    {error, async_deadlock} = wasmtime_async:host_read(Stuck, 1, infinity),
    {ok, 1} = call(Inst, ~"sum-stream", [<<1>>]),
    ok.

%% While the guest waits for the host to read, a call that can go no further
%% is ended by its timeout, not by a deadlock trap.
call_waiting_for_the_host(Config) ->
    Inst = instance(Config),
    {ok, _Held} = start(Inst, ~"make-stream", [1, 2, 3]),
    {error, #{class := exhaustion, kind := timeout}} =
        wasmtime:call(Inst, ~"run#stuck", [], #{timeout => 200}),
    ok.

timeout_of_a_waiting_guest(Config) ->
    Inst = instance(Config),
    {ok, End} = start(Inst, ~"slow-stream", [500]),
    {ok, <<1>>} = wasmtime_async:host_read(End, 10, 5000),
    {error, timeout} = wasmtime_async:host_read(End, 10, 20),
    {ok, <<2, 3>>} = wasmtime_async:host_read(End, 10, 5000),
    ok.

timeout_of_a_computing_guest(Config) ->
    Inst = instance(Config),
    {ok, End} = start(Inst, ~"spin-stream", []),
    {ok, <<1>>} = wasmtime_async:host_read(End, 10, 5000),
    {error, timeout} = wasmtime_async:host_read(End, 10, 100),
    {error, #{class := link, kind := interrupted_instance}} = call(Inst, ~"written", []),
    ok = wasmtime:destroy(Inst).

trap_while_reading(Config) ->
    Inst = instance(Config),
    {ok, End} = start(Inst, ~"trap-stream", []),
    {ok, <<1, 1, 1, 1>>} = wasmtime_async:host_read(End, 10, 5000),
    {error, #{class := trap, kind := unreachable}} = wasmtime_async:host_read(End, 10, 5000),
    {error, #{class := trap}} = call(Inst, ~"written", []),
    ok.

start_that_cannot_resolve(Config) ->
    Inst = instance(Config),
    {error, #{class := trap, kind := async_deadlock}} = start(Inst, ~"stuck", []),
    {error, #{class := link, kind := interrupted_instance}} = call(Inst, ~"written", []),
    ok.

refusals(Config) ->
    Inst = instance(Config),
    {error, #{class := link, kind := unsupported_type}} = start(Inst, ~"pairs", []),
    {error, #{class := link, kind := unknown_export}} = start(Inst, ~"nowhere", []),
    {error, #{class := link, kind := argument_type}} = start(Inst, ~"sum-stream", [[1]]),
    {error, #{class := link, kind := argument_arity}} = start(Inst, ~"sum-stream", []),
    {error, #{class := link, kind := unsupported_option}} = wasmtime_component:start_async(
        Inst, ~"run#written", ?SIG, [], #{wait_hook => self()}
    ),
    {ok, Core} = wasmtime:compile({wat, ~"(module (func (export \"f\")))"}),
    {ok, Module} = wasmtime:instantiate(Core),
    {error, #{class := link, kind := unsupported}} =
        wasmtime_component:start_async(Module, ~"f", ?SIG, []),
    ok.

destroy_with_open_ends(Config) ->
    Inst = instance(Config),
    Ends = [
        begin
            {ok, End} = start(Inst, ~"make-stream", [1, 10, 1000]),
            End
        end
     || _ <- lists:seq(1, 10)
    ],
    {ok, _} = wasmtime_async:host_read(hd(Ends), 1, 5000),
    ok = wasmtime:destroy(Inst),
    {error, #{class := link}} = wasmtime_async:host_read(hd(Ends), 1, 5000),
    ok = wasmtime_async:host_close(hd(Ends)),
    %% and left to the garbage collector
    {Pid, Ref} = spawn_monitor(fun() ->
        Left = instance(Config),
        {ok, _} = start(Left, ~"make-stream", [1, 10, 1000])
    end),
    receive
        {'DOWN', Ref, process, Pid, Reason} -> ?assertEqual(normal, Reason)
    after 5000 -> ct:fail(timeout)
    end.

pump(Inst, Timeout) -> wasmtime_component:pump(Inst, Timeout).

pump_runs_what_is_left(Config) ->
    Inst = instance(Config),
    {finished, 0} = pump(Inst, 5000),
    {ok, End} = start(Inst, ~"make-stream", [1, 2, 3]),
    %% the guest waits for its stream to be read
    {idle, 1} = pump(Inst, 5000),
    <<1, 1, 1, 2, 2, 2>> = read_all(End, 10),
    {finished, 0} = pump(Inst, infinity),
    %% a task that waits for itself is left, with nothing of the host's
    {ok, _} = start(Inst, ~"stuck-stream", []),
    {idle, 0} = pump(Inst, 5000),
    ok.

pump_that_stops(Config) ->
    Waiting = instance(Config),
    {ok, Slow} = start(Waiting, ~"slow-stream", [500]),
    {ok, <<1>>} = wasmtime_async:host_read(Slow, 10, 5000),
    {timeout, 0} = pump(Waiting, 20),
    %% the task is over; what it wrote last still waits to be read
    {finished, 0} = pump(Waiting, 5000),
    {ok, <<2, 3>>} = wasmtime_async:host_read(Slow, 10, 5000),
    Computing = instance(Config),
    {ok, Spin} = start(Computing, ~"spin-stream", []),
    {ok, <<1>>} = wasmtime_async:host_read(Spin, 10, 5000),
    {error, #{class := exhaustion, kind := timeout}} = pump(Computing, 100),
    Trapping = instance(Config),
    {ok, Trap} = start(Trapping, ~"trap-stream", []),
    {ok, _} = wasmtime_async:host_read(Trap, 10, 5000),
    {error, #{class := trap, kind := unreachable}} = pump(Trapping, 5000),
    ok.

%% A sink that sends the test what it is given.
sink_to(Pid, Tag) ->
    fun(Got) ->
        Pid ! {Tag, Got},
        ok
    end.

sunk(Tag) -> sunk(Tag, []).
sunk(Tag, Acc) ->
    receive
        {Tag, eof} -> {eof, lists:reverse(Acc)};
        {Tag, Got} -> sunk(Tag, [Got | Acc])
    after 0 -> {open, lists:reverse(Acc)}
    end.

sinks(Config) ->
    Inst = instance(Config),
    {ok, Bytes} = start(Inst, ~"make-stream", [1, 3, 4]),
    {ok, Strings} = start(Inst, ~"make-strings", [2, 0]),
    {ok, Future} = start(Inst, ~"make-future", [1]),
    ok = wasmtime_async:host_sink(Bytes, sink_to(self(), bytes), 3),
    ok = wasmtime_async:host_sink(Strings, sink_to(self(), strings)),
    ok = wasmtime_async:host_sink(Future, sink_to(self(), future)),
    {finished, 0} = pump(Inst, 5000),
    {eof, Chunks} = sunk(bytes),
    true = lists:all(fun(C) -> byte_size(C) =< 3 end, Chunks),
    <<1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3>> = iolist_to_binary(Chunks),
    {eof, [[~"item 0"], [~"item 1"]]} = sunk(strings),
    {eof, [[2]]} = sunk(future),
    {error, unknown_end} = wasmtime_async:host_sink(Bytes, sink_to(self(), bytes)),
    %% destroying the instance ends the sinks still open
    {ok, Never} = start(Inst, ~"stuck-stream", []),
    ok = wasmtime_async:host_sink(Never, sink_to(self(), never)),
    {idle, 0} = pump(Inst, 5000),
    ok = wasmtime_component:destroy(Inst),
    {eof, []} = sunk(never),
    ok.

sink_that_closes(Config) ->
    Inst = instance(Config),
    {ok, End} = start(Inst, ~"make-stream", [1, 100, 10]),
    ok = wasmtime_async:host_sink(End, fun(_) -> closed end),
    {finished, 0} = pump(Inst, 5000),
    {ok, Written} = call(Inst, ~"written", []),
    true = Written < 100,
    {error, unknown_end} = wasmtime_async:host_read(End, 1, 5000),
    %% a guest writing without end is stopped by the pump's timeout
    {ok, Endless} = start(Inst, ~"make-stream", [1, 100_000_000, 8]),
    ok = wasmtime_async:host_sink(Endless, fun(_) -> ok end),
    {timeout, _} = pump(Inst, 100),
    ok = wasmtime_async:host_close(Endless),
    {finished, 0} = pump(Inst, 5000),
    ok.

sinks_served_by_a_read(Config) ->
    Inst = instance(Config),
    {ok, Sunk} = start(Inst, ~"make-stream", [7, 3, 2]),
    {ok, Read} = start(Inst, ~"slow-stream", [50]),
    ok = wasmtime_async:host_sink(Sunk, sink_to(self(), sunk)),
    <<1, 2, 3>> = read_all(Read, 10),
    {eof, Chunks} = sunk(sunk),
    <<7, 7, 8, 8, 9, 9>> = iolist_to_binary(Chunks),
    ok.

%% A host function answering with the value Make() gives.
returns(Make) -> fun(_Inst, []) -> {ok, [Make()]} end.

host_returns_whole_values(Config) ->
    Inst = instance(Config, #{
        ~"feed" => returns(fun() -> <<1, 2, 3, 4, 10>> end),
        ~"sync-feed" => returns(fun() -> <<5, 5>> end),
        ~"words" => returns(fun() -> [~"a", ~"b"] end),
        ~"answer" => returns(fun() -> 42 end)
    }),
    {ok, 20} = call(Inst, ~"sum-feed", []),
    {ok, 10} = call(Inst, ~"sum-sync-feed", []),
    {ok, ~"ab"} = call(Inst, ~"join-words", []),
    {ok, 42} = call(Inst, ~"ask", []),
    {ok, 42} = call(Inst, ~"relay-answer", []),
    {ok, <<1, 2, 3, 4, 10>>} = call(Inst, ~"relay-feed", []),
    Empty = instance(Config, #{~"feed" => returns(fun() -> <<>> end)}),
    {ok, 0} = call(Empty, ~"sum-feed", []),
    %% a writer finished before the function returns is a whole value too
    Written = instance(Config, #{
        ~"feed" => returns(fun() ->
            {Guest, Writer} = wasmtime_async:host_stream(u8),
            ok = wasmtime_async:host_write(Writer, <<1, 2>>, 0),
            ok = wasmtime_async:host_write(Writer, <<3>>, 0),
            ok = wasmtime_async:host_close(Writer),
            {error, unknown_end} = wasmtime_async:host_write(Writer, <<4>>, 0),
            Guest
        end),
        ~"answer" => returns(fun() ->
            {Guest, Writer} = wasmtime_async:host_future(u32),
            ok = wasmtime_async:host_future_resolve(Writer, 7),
            Guest
        end)
    }),
    {ok, 6} = call(Written, ~"sum-feed", []),
    {ok, 7} = call(Written, ~"ask", []),
    ok.

%% A function that returns a writer it keeps, sending it to the test.
keeps(Kind) ->
    Test = self(),
    returns(fun() ->
        {Guest, Writer} =
            case Kind of
                stream -> wasmtime_async:host_stream(u8);
                future -> wasmtime_async:host_future(u32)
            end,
        Test ! {writer, Writer},
        Guest
    end).

writer() ->
    receive
        {writer, Writer} -> Writer
    after 0 -> ct:fail(no_writer)
    end.

host_writes_as_the_guest_reads(Config) ->
    Inst = instance(Config, #{~"feed" => keeps(stream)}),
    {ok, Echo} = start(Inst, ~"relay-feed", []),
    Writer = writer(),
    ok = wasmtime_async:host_write(Writer, ~"one", 5000),
    {ok, ~"one"} = wasmtime_async:host_read(Echo, 100, 5000),
    %% nothing to read until more is written
    {error, async_deadlock} = wasmtime_async:host_read(Echo, 100, 5000),
    ok = wasmtime_async:host_write(Writer, ~"two", 5000),
    ok = wasmtime_async:host_write(Writer, <<>>, 5000),
    {ok, ~"two"} = wasmtime_async:host_read(Echo, 100, 5000),
    %% the guest holds one chunk and the host's end another: a third write
    %% waits for a reader
    ok = wasmtime_async:host_write(Writer, ~"a", 5000),
    {error, #{class := link, kind := argument_type}} =
        wasmtime_async:host_write(Writer, [1], 5000),
    ok = wasmtime_async:host_close(Writer),
    {error, unknown_end} = wasmtime_async:host_write(Writer, ~"b", 5000),
    {error, unknown_end} = wasmtime_async:host_read(Writer, 1, 5000),
    <<"a">> = read_all(Echo, 100),
    %% a sink pumps what is written
    {ok, Sunk} = start(Inst, ~"relay-feed", []),
    Second = writer(),
    ok = wasmtime_async:host_sink(Sunk, sink_to(self(), echo)),
    ok = wasmtime_async:host_write(Second, ~"sunk", 5000),
    {idle, _} = pump(Inst, 5000),
    ok = wasmtime_async:host_close(Second),
    {finished, 0} = pump(Inst, 5000),
    {eof, [~"sunk"]} = sunk(echo),
    ok.

host_future_resolved_later(Config) ->
    Inst = instance(Config, #{~"answer" => keeps(future)}),
    {ok, Answer} = start(Inst, ~"relay-answer", []),
    Writer = writer(),
    {error, async_deadlock} = wasmtime_async:host_future_await(Answer, 5000),
    {idle, 1} = pump(Inst, 5000),
    ok = wasmtime_async:host_future_resolve(Writer, 9),
    {error, unknown_end} = wasmtime_async:host_future_resolve(Writer, 10),
    {ok, 9} = wasmtime_async:host_future_await(Answer, 5000),
    %% a future closed without a value traps the guest that reads it
    Broken = instance(Config, #{~"answer" => keeps(future)}),
    {ok, Never} = start(Broken, ~"relay-answer", []),
    ok = wasmtime_async:host_close(writer()),
    {error, #{class := trap, kind := dropped_future}} =
        wasmtime_async:host_future_await(Never, 5000),
    ok.

host_writer_the_guest_drops(Config) ->
    Inst = instance(Config, #{~"feed" => keeps(stream)}),
    {ok, undefined} = call(Inst, ~"drop-feed", []),
    Writer = writer(),
    {error, dropped} = wasmtime_async:host_write(Writer, ~"late", 5000),
    {error, unknown_end} = wasmtime_async:host_write(Writer, ~"later", 5000),
    %% a reader the guest passes back to the host learns it at the next write
    {ok, Echo} = start(Inst, ~"relay-feed", []),
    Passed = writer(),
    ok = wasmtime_async:host_close(Echo),
    ok = wasmtime_async:host_write(Passed, ~"unread", 5000),
    {finished, 0} = pump(Inst, 5000),
    {error, dropped} = wasmtime_async:host_write(Passed, ~"late", 5000),
    ok.

%% The host is given the guest's stream and hands it to a sink, which moves
%% once the function has returned.
host_is_given_a_stream(Config) ->
    Test = self(),
    Take = fun(_Inst, [Stream]) ->
        ok = wasmtime_async:host_sink(Stream, sink_to(Test, taken)),
        {ok, [7]}
    end,
    Check = fun(_Inst, [Future]) ->
        ok = wasmtime_async:host_sink(Future, sink_to(Test, checked)),
        {ok, [1]}
    end,
    Inst = instance(Config, #{~"take" => Take, ~"check" => Check}),
    {ok, 7} = call(Inst, ~"give", [3, 2]),
    {open, []} = sunk(taken),
    {finished, 0} = pump(Inst, 5000),
    {eof, Chunks} = sunk(taken),
    <<1, 1, 2, 2, 3, 3>> = iolist_to_binary(Chunks),
    {ok, 1} = call(Inst, ~"give-future", [5]),
    {finished, 0} = pump(Inst, 5000),
    {eof, [[5]]} = sunk(checked),
    %% or keeps the end and reads it between calls
    Keep = fun(_Inst, [Stream]) ->
        Test ! {writer, Stream},
        {ok, [0]}
    end,
    Reader = instance(Config, #{~"take" => Keep}),
    {ok, 0} = call(Reader, ~"give", [2, 1]),
    <<1, 2>> = read_all(writer(), 10),
    %% or closes it, which waits until the guest runs again
    Close = fun(_Inst, [Stream]) ->
        ok = wasmtime_async:host_close(Stream),
        {ok, [0]}
    end,
    Closer = instance(Config, #{~"take" => Close}),
    {ok, 0} = call(Closer, ~"give", [100, 1]),
    {finished, 0} = pump(Closer, 5000),
    {ok, Written} = call(Closer, ~"written", []),
    true = Written < 100,
    ok.

host_function_cannot_wait(Config) ->
    Test = self(),
    Take = fun(#{instance := Inst}, [Stream]) ->
        Test !
            {inside, [
                wasmtime_async:host_read(Stream, 1, 5000),
                wasmtime_component:pump(Inst, 5000)
            ]},
        {ok, [0]}
    end,
    Inst = instance(Config, #{~"take" => Take}),
    {ok, 0} = call(Inst, ~"give", [1, 1]),
    receive
        {inside, Got} -> [{error, reentrant}, {error, reentrant}] = Got
    after 0 -> ct:fail(not_called)
    end,
    ?assertError(not_in_a_host_function, wasmtime_async:host_stream(u8)),
    ok.

host_results_refused(Config) ->
    Bad = [
        returns(fun() -> [1, 2] end),
        returns(fun() ->
            {Guest, Writer} = wasmtime_async:host_stream(u8),
            ok = wasmtime_async:host_write(Writer, ~"a", 0),
            ok = wasmtime_async:host_write(Writer, [1], 0),
            Guest
        end)
    ],
    [
        begin
            Inst = instance(Config, #{~"feed" => Fun}),
            {error, #{class := trap, kind := host_error}} = call(Inst, ~"sum-feed", [])
        end
     || Fun <- Bad
    ],
    Raising = instance(Config, #{
        ~"feed" => fun(_, []) ->
            _ = wasmtime_async:host_stream(u8),
            error(boom)
        end
    }),
    {error, #{class := trap, kind := host_error}} = call(Raising, ~"sum-feed", []),
    ?assertError(not_in_a_host_function, wasmtime_async:host_stream(u8)),
    ok.
