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

-export([host_read/3, host_future_await/2, host_close/1]).
-export([new_end/3]).

-export_type([host_end/0, read_error/0]).

%% What the guest is given past a timeout to stop by itself, waiting on
%% nothing but the host, before it is interrupted.
-define(GRACE, 1000).
-define(MAX_TIMEOUT, 16#FFFFFFFF).

-record(host_end, {
    instance :: wasmtime:instance(),
    id :: pos_integer(),
    kind :: stream | future
}).

-doc "Your end of a stream or future.".
-opaque host_end() :: #host_end{}.

-doc "Why nothing was read.".
-type read_error() ::
    timeout | async_deadlock | unknown_end | wasmtime_error:error().

-doc false.
-spec new_end(wasmtime:instance(), pos_integer(), stream | future) -> host_end().
new_end(Instance, Id, Kind) -> #host_end{instance = Instance, id = Id, kind = Kind}.

-doc """
Take at most `Max` elements, running the guest until there are some:
`{ok, Elements}` (a binary for a `stream<u8>`, else a list), or `eof` once the
guest has dropped its writer and everything was read.

`{error, timeout}` after `Timeout` milliseconds: the instance stays usable
when the guest was waiting, and is interrupted when it was still computing.
`{error, async_deadlock}` when the guest can write nothing before you act,
such as reading another of its streams. `{error, unknown_end}` for an end
already closed or read to its end. A guest that traps answers `{error, Error}`
as a call does.
""".
-spec host_read(host_end(), pos_integer(), timeout()) ->
    {ok, binary() | [term()]} | eof | {error, read_error()}.
host_read(#host_end{instance = Inst, id = Id, kind = Kind}, Max, Timeout) when
    is_integer(Max), Max > 0
->
    {Soft, Hard} = timeouts(Timeout),
    Request = {read, Id, min(Max, ?MAX_TIMEOUT), Soft},
    case wasmtime:component_request(Inst, Request, [], #{timeout => Hard}) of
        {ok, {data, Value}} when Kind =:= future -> {ok, [Value]};
        {ok, {data, Elements}} -> {ok, Elements};
        {ok, eof} -> eof;
        {ok, idle} -> {error, async_deadlock};
        {ok, Why} when Why =:= timeout; Why =:= unknown_end -> {error, Why};
        {error, #{class := exhaustion, kind := timeout}} -> {error, timeout};
        {error, _} = Error -> Error
    end.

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

-doc "Drop your end: the guest sees it gone at its next write.".
-spec host_close(host_end()) -> ok.
host_close(#host_end{instance = Inst, id = Id}) ->
    _ = wasmtime:component_request(Inst, {close, Id}, [], #{timeout => infinity}),
    ok.

%% The guest's own timeout, and the one after which it is interrupted.
timeouts(infinity) -> {-1, infinity};
timeouts(Ms) when is_integer(Ms), Ms >= 0 -> {Ms, min(Ms + ?GRACE, ?MAX_TIMEOUT)}.
