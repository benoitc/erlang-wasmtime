-module(wasmtime_async).
-moduledoc """
erlang_wasm's `wasm_async` host ends: your side of a stream or future shared
with a guest. You read one an export returned from
`wasmtime_component:start_async/4,5` or one a guest passed to your host
function, and write one your host function returned.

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
-export([host_stream/1, host_future/1, host_write/3, host_future_resolve/2]).
-export([new_end/3, pump/2, destroyed/1, host_call/3]).

-export_type([host_end/0, guest_end/0, sink/0, read_error/0]).

%% What the guest is given past a timeout to stop by itself, waiting on
%% nothing but the host, before it is interrupted.
-define(GRACE, 1000).
-define(MAX_TIMEOUT, 16#FFFFFFFF).
%% Writers a host function makes are numbered by it, from here up, apart from
%% the ids the instance gives.
-define(WRITER_IDS, (1 bsl 62)).
%% As many elements as one read or sink call asks for: an end holds far less.
-define(MAX_COUNT, 16#FFFFFFFF).

-record(host_end, {
    instance :: wasmtime:instance(),
    id :: pos_integer(),
    kind :: stream | future
}).
%% The guest's end of a writer, for a host function to return.
-record(guest_end, {id :: pos_integer()}).

-doc "Your end of a stream or future.".
-opaque host_end() :: #host_end{}.

-doc "What a host function returns for a stream or future it writes.".
-opaque guest_end() :: #guest_end{}.

-doc "Takes what the guest writes, and its end.".
-type sink() :: fun((binary() | [term()] | eof) -> ok | closed).

-doc "Why nothing was read or written.".
-type read_error() ::
    timeout | async_deadlock | unknown_end | reentrant | wasmtime_error:error().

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
host_read(#host_end{instance = Inst} = End, Max, Timeout) when is_integer(Max), Max > 0 ->
    case in_host_function(Inst) of
        true ->
            {error, reentrant};
        false ->
            case take(End, min(Max, ?MAX_COUNT)) of
                empty -> read(End, min(Max, ?MAX_COUNT), deadline(Timeout));
                Taken -> read_answer(Taken)
            end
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
        Stopped ->
            stalled(Stopped)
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
    %% what is already held goes to the sink at once; inside a host function
    %% the guest is waiting, so at the next pump or read
    Held =
        case in_host_function(Inst) of
            true -> empty;
            false -> take(End, Max)
        end,
    case Held of
        unknown_end ->
            {error, unknown_end};
        {error, _} = Error ->
            Error;
        Taken ->
            ok = put_sinks(Inst, (sinks(Inst))#{Id => {End, Sink, Max}}),
            give(Inst, Id, Taken)
    end.

-doc """
A new stream your host function writes and the guest reads: `{GuestEnd,
Writer}`. Return `GuestEnd` as the function's result; write with
`host_write/3` and end it with `host_close/1`, before returning or later.
erlang_wasm's element type is not needed: the function's type gives it. Only
inside a host function.
""".
-spec host_stream(term()) -> {guest_end(), host_end()}.
host_stream(_Type) -> new_writer(stream).

-doc "As `host_stream/1`, for a future: resolve it with `host_future_resolve/2`.".
-spec host_future(term()) -> {guest_end(), host_end()}.
host_future(_Type) -> new_writer(future).

-doc """
Write `Elements` (a binary for a `stream<u8>`, else a list) to your writer:
`ok` once the guest's end has room for them, which it has when it took what
was written before. The guest reads them when it next runs: during a call into
its instance, such as `wasmtime_component:pump/2`.

Inside the host function that made the writer, what you write is kept until it
returns. `{error, dropped}` when the guest dropped its end, otherwise errors as
`host_read/3` answers them.
""".
-spec host_write(host_end(), binary() | [term()], timeout()) ->
    ok | {error, dropped | read_error()}.
host_write(#host_end{instance = Inst, id = Id, kind = Kind}, Elements, Timeout) ->
    case {get(pending(Id)), in_host_function(Inst)} of
        {#{closed := true}, _} ->
            {error, unknown_end};
        {#{data := Data} = Writer, _} ->
            _ = put(pending(Id), Writer#{data := written(Kind, Data, Elements)}),
            ok;
        {undefined, true} ->
            {error, reentrant};
        {undefined, false} ->
            write(Inst, Id, Elements, deadline(Timeout))
    end.

-doc "Resolve your future with `Value`.".
-spec host_future_resolve(host_end(), term()) -> ok | {error, dropped | read_error()}.
host_future_resolve(#host_end{kind = future} = Writer, Value) ->
    case host_write(Writer, Value, infinity) of
        ok -> host_close(Writer);
        {error, _} = Error -> Error
    end;
host_future_resolve(#host_end{}, _Value) ->
    {error, unknown_end}.

-doc """
Drop your end. The guest sees a reader gone at its next write, and a writer's
stream ended after what was written. A future closed before it was resolved
traps the guest that reads it.
""".
-spec host_close(host_end()) -> ok.
host_close(#host_end{instance = Inst, id = Id}) ->
    ok = forget_sink(Inst, Id),
    case {get(pending(Id)), in_host_function(Inst)} of
        {#{} = Writer, _} ->
            _ = put(pending(Id), Writer#{closed := true}),
            ok;
        %% the guest waits for the function: closed at the next pump or read
        {undefined, true} ->
            _ = put(closing(Inst), [Id | closing_ids(Inst)]),
            ok;
        {undefined, false} ->
            close(Inst, Id)
    end.

close(Inst, Id) ->
    _ = wasmtime:component_request(Inst, {close, Id}, [], #{timeout => infinity}),
    ok.

new_writer(Kind) ->
    case get({?MODULE, host}) of
        undefined ->
            error(not_in_a_host_function);
        {Inst, Made} ->
            Id = ?WRITER_IDS + erlang:unique_integer([positive, monotonic]),
            _ = put({?MODULE, host}, {Inst, [Id | Made]}),
            _ = put(pending(Id), #{data => none, closed => false}),
            {#guest_end{id = Id}, new_end(Inst, Id, Kind)}
    end.

%% What a writer holds while its host function still runs.
pending(Id) -> {?MODULE, pending, Id}.

written(future, _, Value) ->
    {data, Value};
written(stream, none, Elements) ->
    {data, Elements};
written(stream, {data, Before}, Elements) when is_binary(Before), is_binary(Elements) ->
    {data, <<Before/binary, Elements/binary>>};
written(stream, {data, Before}, Elements) when is_list(Before), is_list(Elements) ->
    {data, Before ++ Elements};
%% not elements of one stream: the function's result is refused for it
written(stream, {data, Before}, Elements) ->
    {data, {Before, Elements}}.

write(Inst, Id, Elements, Deadline) ->
    case wasmtime:component_request(Inst, {write, Id, Elements}, [], #{timeout => infinity}) of
        {ok, written} ->
            ok;
        {ok, full} ->
            case wait(Inst, [Id | maps:keys(sinks(Inst))], Deadline) of
                {ok, {ready, Id}} ->
                    write(Inst, Id, Elements, Deadline);
                {ok, {ready, Sink}} ->
                    ok = deliver(Inst, Sink),
                    case expired(Deadline) of
                        true -> {error, timeout};
                        false -> write(Inst, Id, Elements, Deadline)
                    end;
                Stopped ->
                    stalled(Stopped)
            end;
        {ok, Why} ->
            {error, Why};
        {error, _} = Error ->
            Error
    end.

%% A wait that ended without what was waited for.
stalled({ok, {timeout, _}}) -> {error, timeout};
%% finished or idle: nothing moves until the host acts
stalled({ok, {_, _}}) -> {error, async_deadlock};
stalled({error, #{class := exhaustion, kind := timeout}}) -> {error, timeout};
stalled({error, _} = Error) -> Error.

%% Run a host function with its streams and futures: the guest's become host
%% ends, a #guest_end{} in the result what the NIF takes. While it runs, the
%% instance cannot be asked for anything (it waits for the function).
-doc false.
-spec host_call(wasmtime:instance(), [term()], fun(([term()]) -> term())) -> term().
host_call(Inst, Args0, Run) ->
    Args = [
        case Arg of
            {wasmtime_end, Id, Kind} -> new_end(Inst, Id, Kind);
            _ -> Arg
        end
     || Arg <- Args0
    ],
    Outer = put({?MODULE, host}, {Inst, []}),
    try
        case Run(Args) of
            {ok, #guest_end{id = Id}} -> {ok, handed(Id)};
            Reply -> Reply
        end
    after
        {_, Made} = get({?MODULE, host}),
        _ = [erase(pending(Id)) || Id <- Made],
        _ =
            case Outer of
                undefined -> erase({?MODULE, host});
                _ -> put({?MODULE, host}, Outer)
            end
    end.

handed(Id) ->
    case get(pending(Id)) of
        %% not a writer of this call: refused as the result
        undefined ->
            #guest_end{id = Id};
        #{data := Data, closed := Closed} ->
            _ = erase(pending(Id)),
            {wasmtime_writer, Id, Data, Closed}
    end.

in_host_function(Inst) ->
    case get({?MODULE, host}) of
        undefined -> false;
        {Running, _} -> wasmtime:handle(Running) =:= wasmtime:handle(Inst)
    end.

closing(Inst) -> {?MODULE, closing, wasmtime:handle(Inst)}.

closing_ids(Inst) ->
    case get(closing(Inst)) of
        undefined -> [];
        Ids -> Ids
    end.

%% wasmtime_component:pump/2
-doc false.
-spec pump(wasmtime:instance(), timeout()) ->
    {finished | idle | timeout, non_neg_integer()}
    | {error, reentrant | wasmtime_error:error()}.
pump(Instance, Timeout) ->
    case in_host_function(Instance) of
        true -> {error, reentrant};
        false -> pump_until(Instance, deadline(Timeout))
    end.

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
    _ = erase(closing(Inst)),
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
    _ = [close(Inst, Id) || Id <- closing_ids(Inst)],
    _ = erase(closing(Inst)),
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
