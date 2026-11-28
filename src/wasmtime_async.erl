-module(wasmtime_async).
-moduledoc """
erlang_wasm's `wasm_async` host ends: your side of a stream or future a
component's export returned from `wasmtime_component:start_async/4,5`, read
while the guest writes it.

```erlang
{ok, Body} = wasmtime_component:start_async(Inst, ~"run#body", Sig, []),
{ok, Chunk} = wasmtime_async:host_read(Body, 65536, 5000).
```

A guest moves only while a call runs its instance, so what it has left to do
runs inside `host_read/3` and in other calls into the instance. Each end holds
one chunk: until you take it, the guest's next write waits. Host functions the
guest calls meanwhile are served by the caller, as in `wasmtime:call/3`.

An end belongs to its instance and is gone with it. See
[components](components.md#read-a-stream-while-the-guest-writes).
""".

-export([host_read/3, host_future_await/2, host_sink/2, host_sink/3, host_close/1]).
-export([new_end/3, pump/2, destroyed/1]).

-export_type([host_end/0, sink/0, read_error/0]).

%% What the guest is given past a timeout to stop by itself, waiting on
%% nothing but the host, before it is interrupted.
-define(GRACE, 1000).
-define(MAX_TIMEOUT, 16#FFFFFFFF).
%% As many elements as one read or sink call asks for: an end holds far less.
-define(MAX_COUNT, 16#FFFFFFFF).

-record(host_end, {
    instance :: wasmtime:instance(),
    id :: pos_integer(),
    kind :: stream | future
}).

-doc "Your end of a stream or future.".
-opaque host_end() :: #host_end{}.

-doc "Takes what the guest writes, and its end.".
-type sink() :: fun((binary() | [term()] | eof) -> ok | closed).

-doc "Why nothing was read.".
-type read_error() ::
    timeout | async_deadlock | unknown_end | wasmtime_error:error().

-doc false.
-spec new_end(wasmtime:instance(), pos_integer(), stream | future) -> host_end().
new_end(Instance, Id, Kind) -> #host_end{instance = Instance, id = Id, kind = Kind}.

-doc """
Take at most `Max` elements, running the guest until there are some:
`{ok, Elements}` (a binary for a `stream<u8>`, else a list), or `eof` once the
guest has dropped its writer and everything was read. Sinks of the instance
are served meanwhile.

`{error, timeout}` after `Timeout` milliseconds: the instance stays usable
when the guest was waiting, and is interrupted when it was still computing.
`{error, async_deadlock}` when the guest can write nothing before you act,
such as reading another of its streams. `{error, unknown_end}` for an end
already closed or read to its end. A guest that traps answers `{error, Error}`
as a call does.
""".
-spec host_read(host_end(), pos_integer(), timeout()) ->
    {ok, binary() | [term()]} | eof | {error, read_error()}.
host_read(#host_end{} = End, Max, Timeout) when is_integer(Max), Max > 0 ->
    case take(End, min(Max, ?MAX_COUNT)) of
        empty -> read(End, min(Max, ?MAX_COUNT), deadline(Timeout));
        Taken -> read_answer(Taken)
    end.

%% Run the guest until End holds something, serving the sinks on the way.
read(#host_end{instance = Inst, id = Id} = End, Max, Deadline) ->
    case wait(Inst, [Id | maps:keys(sinks(Inst))], Deadline) of
        {ok, {ready, Id}} ->
            read_answer(take(End, Max));
        {ok, {ready, Sink}} ->
            ok = deliver(Inst, Sink),
            case expired(Deadline) of
                true -> {error, timeout};
                false -> read(End, Max, Deadline)
            end;
        {ok, {timeout, _}} ->
            {error, timeout};
        %% finished or idle: nothing writes into End until the host acts
        {ok, {_, _}} ->
            {error, async_deadlock};
        {error, #{class := exhaustion, kind := timeout}} ->
            {error, timeout};
        {error, _} = Error ->
            Error
    end.

read_answer({ok, _} = Ok) -> Ok;
read_answer(eof) -> eof;
read_answer(unknown_end) -> {error, unknown_end};
read_answer(empty) -> {error, async_deadlock};
read_answer({error, _} = Error) -> Error.

-doc """
Wait for the guest to resolve your future: `{ok, Value}`, `{error, dropped}`
if the guest dropped its writer first, or an error as `host_read/3` answers.
""".
-spec host_future_await(host_end(), timeout()) -> {ok, term()} | {error, dropped | read_error()}.
host_future_await(#host_end{kind = future} = End, Timeout) ->
    case host_read(End, 1, Timeout) of
        {ok, [Value]} -> {ok, Value};
        eof -> {error, dropped};
        {error, _} = Error -> Error
    end;
host_future_await(#host_end{}, _Timeout) ->
    {error, unknown_end}.

-doc #{equiv => host_sink(End, Sink, infinity)}.
-spec host_sink(host_end(), sink()) -> ok | {error, read_error()}.
host_sink(End, Sink) -> host_sink(End, Sink, infinity).

-doc """
Hand everything the guest writes to your end to `Sink`, at most `Max` elements
at a time, instead of reading it: `Sink(Elements)` answers `ok`, or `closed`
to drop the end. `Sink(eof)` is called once the guest has dropped its writer,
or when the instance is destroyed with `wasmtime_component:destroy/1,2`.

The sink runs in the process that calls it, during
`wasmtime_component:pump/2` and `host_read/3` on the same instance, which that
process has to be: a guest does not move during other waits.
""".
-spec host_sink(host_end(), sink(), pos_integer() | infinity) -> ok | {error, read_error()}.
host_sink(#host_end{instance = Inst, id = Id} = End, Sink, Max0) when is_function(Sink, 1) ->
    Max =
        case Max0 of
            infinity -> ?MAX_COUNT;
            N when is_integer(N), N > 0 -> min(N, ?MAX_COUNT)
        end,
    %% what is already held goes to the sink at once
    case take(End, Max) of
        unknown_end ->
            {error, unknown_end};
        {error, _} = Error ->
            Error;
        Taken ->
            ok = put_sinks(Inst, (sinks(Inst))#{Id => {End, Sink, Max}}),
            give(Inst, Id, Taken)
    end.

-doc "Drop your end: the guest sees it gone at its next write.".
-spec host_close(host_end()) -> ok.
host_close(#host_end{instance = Inst, id = Id}) ->
    ok = forget_sink(Inst, Id),
    _ = wasmtime:component_request(Inst, {close, Id}, [], #{timeout => infinity}),
    ok.

%% wasmtime_component:pump/2
-doc false.
-spec pump(wasmtime:instance(), timeout()) ->
    {finished | idle | timeout, non_neg_integer()} | {error, wasmtime_error:error()}.
pump(Instance, Timeout) -> pump_until(Instance, deadline(Timeout)).

pump_until(Inst, Deadline) ->
    case wait(Inst, maps:keys(sinks(Inst)), Deadline) of
        {ok, {ready, Id}} ->
            ok = deliver(Inst, Id),
            case expired(Deadline) of
                %% a guest writing into a sink without end; what it was
                %% waiting for has just been taken
                true -> {timeout, 0};
                false -> pump_until(Inst, Deadline)
            end;
        {ok, {_, _} = State} ->
            State;
        {error, _} = Error ->
            Error
    end.

%% The instance is gone: its sinks are told, and one that fails does not stop
%% the others.
-doc false.
-spec destroyed(wasmtime:instance()) -> ok.
destroyed(Inst) ->
    _ = [
        try
            Sink(eof)
        catch
            _:_ -> ok
        end
     || _ := {_, Sink, _} <- sinks(Inst)
    ],
    put_sinks(Inst, #{}).

deliver(Inst, Id) ->
    case sinks(Inst) of
        #{Id := {End, _, Max}} -> give(Inst, Id, take(End, Max));
        #{} -> ok
    end.

%% What a take answered, to the sink of end Id.
give(Inst, Id, Taken) ->
    case {sinks(Inst), Taken} of
        {#{Id := {End, Sink, _}}, {ok, Elements}} ->
            case Sink(Elements) of
                ok when End#host_end.kind =:= stream ->
                    ok;
                %% a future has given its one value
                ok ->
                    ok = forget_sink(Inst, Id),
                    _ = Sink(eof),
                    ok;
                closed ->
                    host_close(End)
            end;
        {#{Id := {_, Sink, _}}, eof} ->
            ok = forget_sink(Inst, Id),
            _ = Sink(eof),
            ok;
        {#{Id := _}, unknown_end} ->
            forget_sink(Inst, Id);
        _ ->
            ok
    end.

%% The sinks of an instance belong to the process that set them, as the host
%% resource table does.
sinks(Inst) ->
    case get({?MODULE, wasmtime:handle(Inst)}) of
        undefined -> #{};
        Sinks -> Sinks
    end.

put_sinks(Inst, Sinks) when map_size(Sinks) =:= 0 ->
    _ = erase({?MODULE, wasmtime:handle(Inst)}),
    ok;
put_sinks(Inst, Sinks) ->
    _ = put({?MODULE, wasmtime:handle(Inst)}, Sinks),
    ok.

forget_sink(Inst, Id) -> put_sinks(Inst, maps:remove(Id, sinks(Inst))).

take(#host_end{instance = Inst, id = Id, kind = Kind}, Max) ->
    case wasmtime:component_request(Inst, {take, Id, Max}, [], #{timeout => infinity}) of
        {ok, {data, Value}} when Kind =:= future -> {ok, [Value]};
        {ok, {data, Elements}} -> {ok, Elements};
        {ok, Nothing} -> Nothing;
        {error, _} = Error -> Error
    end.

%% The guest's own timeout is the time left; it is interrupted ?GRACE later.
wait(Inst, Ids, Deadline) ->
    {Soft, Hard} =
        case Deadline of
            infinity ->
                {-1, infinity};
            _ ->
                Left = max(0, Deadline - erlang:monotonic_time(millisecond)),
                {Left, min(Left + ?GRACE, ?MAX_TIMEOUT)}
        end,
    wasmtime:component_request(Inst, {wait, Ids, Soft}, [], #{timeout => Hard}).

deadline(infinity) -> infinity;
deadline(Ms) when is_integer(Ms), Ms >= 0 -> erlang:monotonic_time(millisecond) + Ms.

expired(infinity) -> false;
expired(Deadline) -> erlang:monotonic_time(millisecond) >= Deadline.
