# Components

A component is a WebAssembly module with a typed interface: its imports and
exports are WIT functions taking strings, records, lists, variants and
resources, not just numbers. You need it for guests built as components
(`cargo component`, `wasm32-wasip2` Rust programs, componentize-py, jco) and
for WASI 0.2. The same functions as for core modules load, instantiate and
call them; values cross as Erlang terms, with the mapping erlang_wasm uses,
so a component gives the same answers on both runtimes.

## Load and call

```erlang
{ok, Bin} = file:read_file("guest.component.wasm"),
{ok, Mod} = wasmtime:compile(Bin),          % a component is detected
component = wasmtime:module_kind(Mod),
{ok, Inst} = wasmtime:instantiate(Mod),
{ok, 42} = wasmtime:call(Inst, ~"add", [2, 40]).
```

`call/3` returns `{ok, Value}` (one value, `undefined` for a function
without result), not the list a core function returns.

An export inside an interface is named `Interface#Function`, as erlang_wasm
names it; the version may be left out when the component exports one:

```erlang
{ok, H} = wasmtime:call(Inst, ~"example:counter/counters#make-counter", [0]),
{ok, 1} = wasmtime:call(Inst, ~"example:counter/counters#[method]counter.increment", [H, 1]).
```

`exports/1` and `imports/1` list interfaces as `{Name, instance}` and each
function as `{~"iface#func", func}`, the name `call/3` takes.
erlang_wasm's `call(Inst, Export, {Params, Result}, Args)` is accepted too;
the signature is read from the component instead.

## With erlang_wasm's calls

`wasmtime_component` has the functions of erlang_wasm's `wasm_component`, for
code written around them:

```erlang
{ok, Inst} = wasmtime_component:instantiate(Bytes, Imports),
{ok, Result} = wasmtime_component:call(Inst, ~"greet", {[string], string}, [~"you"]),
ok = wasmtime_component:destroy(Inst).
```

The signature is read from the component, so what you pass is not checked.
`$root` names the component's own functions in the import map, as `""` does.

## How values look

| WIT | Erlang |
|---|---|
| `bool` | `true`, `false` |
| `s8` to `u64` | integer, range-checked |
| `f32`, `f64` | float, or `nan`, `infinity`, `neg_infinity` |
| `char` | integer code point |
| `string` | UTF-8 binary |
| `list<u8>` | binary |
| `list<T>` | list |
| `record` | map with the field names as binaries: `#{~"x" => 1}` |
| `tuple` | tuple |
| `variant` | `{~"case", Payload}`, `{~"case", undefined}` without payload (a bare `~"case"` is accepted) |
| `enum` | binary: `~"red"` |
| `option<T>` | `none`, `{some, V}` |
| `result<T, E>` | `{ok, V}`, `{error, E}`, `undefined` for a missing payload |
| `flags` | list of binaries, in declaration order |
| `map<K, V>` | map |
| `own<R>`, `borrow<R>` | integer handle |

A term that does not fit the type is `{error, #{kind := argument_type}}`,
with the reason in `msg`: an invalid UTF-8 string, a surrogate `char`, an
integer out of range, an unknown case or flag, a missing record field.
A `stream` or `future` crosses when it is itself a parameter or the result:
see "Pass streams and futures". `error-context` cannot cross.

## Provide imports

Key each function by `{Interface, Function}`, with or without the
interface's version, and answer as for a core import, with a list of zero
or one result:

```erlang
{ok, Inst} = wasmtime:instantiate(Mod, #{
    {~"example:host/clock", ~"now"} => fun(_Inst, []) -> {ok, [erlang:system_time()]} end,
    {~"example:host/clock", ~"add"} => fun(_Inst, [A, B]) -> {ok, [A + B]} end}).
```

erlang_wasm's typed form works too: a one-argument fun gets the argument
list and returns the value itself; an exception traps the guest.

```erlang
Shout = wasmtime:import_fun({[string], string}, fun([S]) -> string:uppercase(S) end),
{ok, Inst} = wasmtime:instantiate(Mod, #{{~"example:agg/host", ~"shout"} => Shout}).
```

A function the component imports at its root, outside any interface, is
keyed `{<<>>, Function}`. An import nobody provides is a link error at
`instantiate/2`.

## Resources

A resource the guest hands out is an integer handle, valid in the instance
that made it. Pass it back to the guest's methods, and drop it when done:

```erlang
{ok, C} = wasmtime:call(Inst, ~"example:counter/counters#make-counter", [5]),
{ok, 8} = wasmtime:call(Inst, ~"example:counter/counters#[method]counter.increment", [C, 3]),
ok = wasmtime:drop_resource(Inst, C).
```

Dropping runs the guest's destructor. `destroy/1` drops every handle the
instance still holds. erlang_wasm's `drop_resource/3`, with the
destructor's export name, is accepted.

## Resources the host defines

When the component imports an interface with a `resource`, the object is
yours: the guest only holds handles. `wasmtime_component` keeps what stands
behind each handle, with erlang_wasm's functions.

```erlang
Kv = ~"example:kv/store",
Imports = #{
    {Kv, ~"[constructor]bucket"} => fun(_Inst, [Name]) ->
        {ok, [wasmtime_component:host_new(bucket, {Name, []})]}
    end,
    {Kv, ~"[method]bucket.put"} => fun(_Inst, [Handle, Item]) ->
        {ok, {bucket, {Name, Items}}} = wasmtime_component:host_get(Handle),
        ok = wasmtime_component:host_update(Handle, {Name, [Item | Items]}),
        {ok, []}
    end,
    {Kv, ~"[method]bucket.count"} => fun(_Inst, [Handle]) ->
        {ok, {bucket, {_, Items}}} = wasmtime_component:host_get(Handle),
        {ok, [length(Items)]}
    end
},
{ok, Inst} = wasmtime:instantiate(Mod, Imports, #{}).
```

A host function returns the handle where the interface says `own<bucket>`
and receives it where it says `own<bucket>` or `borrow<bucket>`. When the
guest drops its handle the entry is removed. To be told, add a fun under
`{Interface, ~"[resource-drop]bucket"}`: it gets `[Handle]` and calls
`host_drop/1` itself.

- A resource is the host's when the import map has at least one key for its
  interface.
- The table belongs to the process that serves the host calls: the caller,
  or the `host` process.
- `destroy/1` on an instance that still holds handles tells nobody. Drop
  what `host_live/0` lists, or let the process end.
- A host function that takes an owned handle back (a `close`) calls
  `host_drop/1` itself. A second drop of the same handle changes nothing.
- `resource_limit` at instantiate bounds the handles live in the serving
  process; see [WASI](wasi.md#bound-what-a-component-asks-of-the-host).
- One component may define 32 host resources.

## WASI 0.2

With a `wasi` option the component gets WASI 0.2, configured by the same
keys as preview 1: `args`, `env`, `dirs`, `stdin`, `stdout`, `stderr`,
`clocks`. A command component runs with `run/1,2`:

```erlang
{ok, Inst} = wasmtime:instantiate(Mod, #{wasi => #{
    args => [~"upper"], stdin => {binary, ~"make me loud"}, stdout => capture}}),
ok = wasmtime:run(Inst),
{ok, {~"MAKE ME LOUD", <<>>, {0, 0}}} = wasmtime:read_output(Inst).
```

See [WASI](wasi.md), "WASI 0.2", for streams, clocks and exit statuses.

## Async exports and imports

An `async func` export is called like any other, with `call/3,4`; the call
returns when the function has its result:

```erlang
{ok, Component} = wasmtime:compile(Bytes),
{ok, I} = wasmtime:instantiate(Component),
{ok, Sum} = wasmtime:call(I, ~"sum", [[1, 2, 3]], #{timeout => 5000}).
```

An `async func` import is a host function like the others:

```erlang
Fetch = fun(_Inst, [Url]) -> {ok, [download(Url)]} end,
{ok, I} = wasmtime:instantiate(Component, #{imports => #{{~"", ~"fetch"} => Fetch}}).
```

Notes:

- `wasmtime:features()` says whether the library can: `component_async`.
  It needs this project's patched library (see [building](building.md)).
- This is erlang_wasm's `wasm_component:call_async/4`; no type signature is
  given, the component declares it. `wasmtime:call_async/3` is something
  else, a call you collect later with `await/2`.
- A guest's host calls run one at a time: while your function runs, no other
  task of that instance moves.
- A task still running when its function returned its result moves only
  during a later call into the instance.
- `timeout`, `interrupt/1` and a dead caller stop a call wherever it waits,
  in the guest, on a timer or on a socket. The instance cannot be entered
  again afterwards.

## Pass streams and futures

An export that takes or returns a `stream<T>` or a `future<T>` is called with
whole values. You give the argument's content up front and get the result's
content once the guest has written all of it:

```erlang
{ok, I} = wasmtime:instantiate(Component, #{wasi => #{}}),
%% sum-stream: async func(s: stream<u8>) -> u32
{ok, 20} = wasmtime:call(I, ~"sum-stream", [<<1, 2, 3, 4, 10>>]),
%% make-strings: async func(n: u32) -> stream<string>
{ok, [~"item 0", ~"item 1"]} = wasmtime:call(I, ~"make-strings", [2]),
%% greet: async func(name: future<string>) -> future<string>
{ok, ~"hello you"} = wasmtime:call(I, ~"greet", [~"you"]).
```

| WIT | Erlang |
|---|---|
| `stream<u8>` | binary |
| `stream<T>` | list |
| `future<T>` | the value of `T` |

Notes:

- `T` is a boolean, a number or a string (a `future` may also hold a
  `char`). A stream or future of anything else, or nested inside another
  type, is refused with `kind => unsupported_type`.
- `stream_limit`, 8 MiB by default, bounds what one call's result may hold:

```erlang
{ok, I} = wasmtime:instantiate(Component, #{wasi => #{}, stream_limit => 64 * 1024 * 1024}).
```

  A byte of a `stream<u8>` counts 1, any other element 32 and a string its
  length besides. Past the limit the call fails with `{exhaustion,
  stream_limit}` and the instance cannot be entered again. Your arguments are
  not counted.
- The call returns when the result is complete. A guest that never ends its
  stream is stopped by `timeout`; one that can make no progress traps with
  `async_deadlock`.
- It needs a library with this project's patches (`features/0`,
  `component_streams`; `component_host_streams` for the next section but one).

## Read a stream while the guest writes

`wasmtime_component:start_async/4,5` returns as soon as the export has its
result. A `stream` or `future` in it is your end, which you read with
`wasmtime_async` while the guest's task goes on:

```erlang
Sig = {[u8, u32, u32], {stream, u8}},
{ok, Body} = wasmtime_component:start_async(I, ~"make-stream", Sig, [1, 100, 65536]),
{ok, First} = wasmtime_async:host_read(Body, 65536, 5000),
Rest = read(Body),
ok = wasmtime_async:host_close(Body).

read(Body) ->
    case wasmtime_async:host_read(Body, 65536, 5000) of
        {ok, Chunk} -> [Chunk | read(Body)];
        eof -> []
    end.
```

- `host_read/3` answers `{ok, Elements}` (a binary for a `stream<u8>`, else a
  list), then `eof`. `host_future_await/2` waits for a future's value.
  `host_close/1` drops your end before that.
- A guest moves only while a call runs its instance. Each end holds one chunk
  (64 KiB of a `stream<u8>`, 1024 other elements or one string), so a guest
  writes no faster than you read, and `stream_limit` does not apply.
- `{error, async_deadlock}` means the guest can write nothing until you do
  something else first, such as reading another of its streams.
- `{error, timeout}` leaves the instance usable when the guest was waiting.
  A guest still computing, or blocked in a WASI 0.2 call, is interrupted and
  the instance cannot be entered again.
- While an end of yours holds a chunk, a call into the instance that waits
  for you is ended by its `timeout`, not by an `async_deadlock` trap: give
  such calls one.
- `start_async/4` itself fails with an `async_deadlock` trap when the export
  cannot reach its result, and the instance is spent.
- It needs a library with this project's patches (`features/0`,
  `component_live_streams`).

### Run what is left, or hand it to a sink

`wasmtime_component:pump/2` runs the tasks an instance still has, and a sink
takes what the guest writes as it comes, for a destination such as a file or
another process:

```erlang
{ok, Body} = wasmtime_component:start_async(I, ~"make-stream", Sig, [1, 100, 65536]),
ok = wasmtime_async:host_sink(Body, fun
    (eof) -> file:close(File);
    (Chunk) -> file:write(File, Chunk)
end),
{finished, 0} = wasmtime_component:pump(I, 5000).
```

- `pump/2` answers `{finished, 0}` when no task is left (what a task wrote
  last may still wait for you to read it), `{idle, N}` when nothing more
  happens until you act, `N` being the ends the guest waits on you for (0
  when its tasks wait for something nobody will give them), `{timeout, N}`, or
  an error when the guest traps or had to be interrupted.
- `host_sink/2,3` calls your fun with at most `Max` elements at a time, then
  with `eof`. It answers `ok`, or `closed` to drop the end.
- Sinks run in the process that set them, inside `pump/2`, `host_read/3` and
  `host_write/3` on that instance, and get `eof` from
  `wasmtime_component:destroy/1,2`.

## Streams in host functions

A host function whose result is a stream or future returns it whole, as an
argument is given:

```erlang
Feed = fun(_Inst, []) -> {ok, [<<1, 2, 3>>]} end,
Answer = fun(_Inst, []) -> {ok, [42]} end.
```

To write while the guest reads, make a stream, return the guest's end and keep
the writer:

```erlang
Self = self(),
Feed = fun(_Inst, []) ->
    {Guest, Writer} = wasmtime_async:host_stream(u8),
    Self ! {writer, Writer},
    {ok, [Guest]}
end,
{ok, I} = wasmtime:instantiate(Component, #{imports => #{{~"host", ~"feed"} => Feed}}),
{ok, Echo} = wasmtime_component:start_async(I, ~"relay-feed", {[], {stream, u8}}, []),
Writer = receive {writer, W} -> W end,
ok = wasmtime_async:host_write(Writer, ~"hello", 5000),
{ok, ~"hello"} = wasmtime_async:host_read(Echo, 100, 5000),
ok = wasmtime_async:host_close(Writer).
```

A function given a stream or future gets your end of it. The guest waits for
the function, so the function cannot read it: hand it to a sink, or send it to
whoever reads it after the call:

```erlang
Take = fun(_Inst, [Stream]) ->
    ok = wasmtime_async:host_sink(Stream, fun(Chunk) -> save(Chunk) end),
    {ok, [0]}
end,
{ok, _} = wasmtime:call(I, ~"give", [3, 1024]),
{finished, 0} = wasmtime_component:pump(I, 5000).
```

- `host_stream/1`, `host_future/1` work only inside a host function. Resolve a
  future with `host_future_resolve/2`; closing it unresolved traps the guest
  that reads it (`kind => dropped_future`).
- `host_write/3` answers `ok` once the guest's end has room, one write ahead of
  what the guest took, and `{error, dropped}` when the guest dropped its end.
  The guest reads when it next runs.
- Inside a host function, `host_read/3`, `pump/2` and a write to an earlier
  writer of the instance answer `{error, reentrant}`; `host_close/1` takes
  effect at the next pump or read.
- Close or sink every stream you are given: a guest writing into one nobody
  reads waits for ever, and a call waiting on it ends at its `timeout`.
- Sinks set by a function served by a `host` process are not run: send the end
  to the process that calls the instance.

## Notes

- A component instance that trapped cannot be called again: the Component
  Model forbids entering it. Instantiate a new one.
- Core-module functions do not apply to a component instance:
  `get_global/2`, the table functions and the memory functions answer
  `kind => component` or `no_memory`.
- Precompiled components work as modules do: `serialize/1`,
  `deserialize/1,2`, `deserialize_file/1,2`.
- A component in a pool takes one slot per core instance, memory and table
  it holds. Size the pool for it: a componentize-py agent holds 16 core
  instances, 1 memory and 2 tables, so 256 live agents need
  `#{instances => 256, core_instances => 4096, memories => 256, tables => 512}`.
  `max_instances` (per store) defaults to 100 for a component.
  [Throughput](throughput.md) has the numbers.
- `preinit/3` takes core modules only. Componentize-py already
  pre-initializes the component it builds.
- WASI interfaces are linked by version. A component importing a `wasi:*`
  interface without a version, which erlang_wasm accepts, is a link error
  here; every toolchain writes the version.
