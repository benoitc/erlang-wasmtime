# Switch between erlang_wasm and erlang_wasmtime

[erlang_wasm](https://github.com/benoitc/erlang_wasm) runs WebAssembly in pure
Erlang; `erlang_wasmtime` compiles it to native machine code through Wasmtime's
Cranelift compiler for near-native speed performance, comparable to a browser
WebAssembly engine, while keeping the same API. They share module roles,
function names, options, workers and error shapes, so you can write your
application once and pick the runtime in configuration.

This page compares `erlang_wasm` 0.21.0 with `erlang_wasmtime`.

## When to use each runtime

| | `erlang_wasm` | `erlang_wasmtime` |
|---|---|---|
| Execution model | Pure Erlang inside BEAM processes | Native Cranelift code via Wasmtime 51 NIF (one OS thread per instance) |
| Speed | Pure BEAM speed | Near-native speed, orders of magnitude faster on CPU-heavy guests |
| Failure domain | BEAM process isolation; cannot crash the VM | NIF in the VM address space; guest failures are error terms, but a Wasmtime panic or OOM can stop the node |
| Build requirements | Pure Erlang only | C compiler and prebuilt Wasmtime C API (~15 MB, or ~7 MB runtime-only) |
| Extra capabilities | Shared memories, component threads, composable WASI import maps, `wasm:encode/1` | `preinit/3` + pooling allocator, `.cwasm` precompilation, cooperative core fibers, `interrupt/1`, process streams |

**Choose `erlang_wasm` when** you want no native dependencies, strict BEAM
process isolation, shared memories across instances, component cooperative
threads, or custom WASI import maps wrapped function by function.

**Choose `erlang_wasmtime` when** you need near-native execution speed inside
Erlang for CPU-intensive workloads, embedded language runtimes (QuickJS,
CPython, Lua), or heavy WASI/system guests, or when you want `preinit/3`
copy-on-write restores and `.cwasm` precompilation.

Both applications can live in the same release and even run side by side in the
same node: their module names never collide.

## Add the runtimes

Add the one you use, or both. Their modules never collide.

```erlang
{deps, [
    %% the application is `wasm`, the Hex package `erlang_wasm`
    {wasm, "0.21.0", {pkg, erlang_wasm}},
    {erlang_wasmtime, "0.4.0"}
]}.
```

If `erlang_wasmtime` is optional in your release, list it under
`optional_applications` in your `.app.src` so the NIF is only loaded when your
configuration selects it. This library builds a NIF and needs a C compiler;
`erlang_wasm` does not. See [building](building.md).

## Choose the runtime in one place

Keep every difference in one module of your own. The rest of your code calls
it, or calls `my_wasm:mod(core)` for what both runtimes spell the same.

```erlang
-module(my_wasm).
-export([runtime/0, mod/1, start/0]).

runtime() ->
    application:get_env(my_app, wasm_runtime, wasmtime).

mod(Role) ->
    maps:get(Role, modules(runtime())).

modules(wasmtime) ->
    #{
        app => erlang_wasmtime,
        core => wasmtime,
        error => wasmtime_error,
        limits => wasmtime_limits,
        engine => wasmtime_engine,
        memory => wasmtime_memory,
        worker => wasmtime_instance_worker,
        script_worker => wasmtime_script_worker,
        worker_error => wasmtime_worker_error,
        snapshot_storage_file => wasmtime_snapshot_storage_file,
        wasi => wasmtime_wasi,
        wasi_preview1 => wasmtime_wasi_preview1,
        wasi_preview2 => wasmtime_wasi_preview2,
        wasi_preview3 => wasmtime_wasi_preview3,
        wasi_config => wasmtime_wasi_config,
        wasi_nn => wasmtime_wasi_nn,
        http_listener => wasmtime_http_listener,
        http_transport => wasmtime_http_transport,
        component => wasmtime_component,
        async => wasmtime_async,
        actor => wasmtime_actor,
        javascript => wasmtime_javascript,
        javascript_command => wasmtime_javascript_command,
        lua => wasmtime_lua,
        python => wasmtime_python,
        python_command => wasmtime_python_command
    };
modules(wasm) ->
    #{
        app => wasm,
        core => wasm,
        error => wasm_error,
        limits => wasm_limits,
        engine => wasm_engine,
        memory => wasm_memory,
        worker => wasm_instance_worker,
        script_worker => wasm_script_worker,
        worker_error => wasm_worker_error,
        snapshot_storage_file => wasm_snapshot_storage_file,
        wasi => wasi,
        wasi_preview1 => wasi_preview1,
        wasi_preview2 => wasi_preview2,
        wasi_preview3 => wasi_preview3,
        wasi_config => wasi_config,
        wasi_nn => wasi_nn,
        http_listener => wasi_http_listener,
        http_transport => wasi_http_transport,
        component => wasm_component,
        async => wasm_async,
        actor => wasm_actor,
        javascript => wasm_javascript,
        javascript_command => wasm_javascript_command,
        lua => wasm_lua,
        python => wasm_python,
        python_command => wasm_python_command
    }.

start() ->
    {ok, _} = application:ensure_all_started(mod(app)),
    ok.
```

Switch in `sys.config`, `wasm` or `wasmtime`:

```erlang
[{my_app, [{wasm_runtime, wasm}]}].
```

## Write the calls both accept

Load with `load/1`, instantiate with `instantiate/3`, and match errors on
`class` and `kind`.

```erlang
ok = my_wasm:start(),
W = my_wasm:mod(core),
{ok, Module} = W:load(Bytes),

Log = fun(Ctx, [Ptr, Len]) ->
    {ok, Text} = W:read_memory(Ctx, Ptr, Len),
    logger:info("guest: ~ts", [Text]),
    {ok, []}
end,
Imports = #{{~"env", ~"log"} => Log},

{ok, Inst} = W:instantiate(Module, Imports, #{max_memory_pages => 256}),
case W:call(Inst, ~"run", [-1]) of
    {ok, Results} -> {ok, Results};
    {error, #{class := trap, kind := Kind}} -> {trapped, Kind};
    {error, #{class := exhaustion, kind := Kind}} -> {over_limit, Kind};
    {error, Error} -> {error, iolist_to_binary(W:format_error(Error))}
end.
```

In a host function:

- take what you need from `Ctx` with `read_memory/3`, `write_memory/3` and
  `memory_size/1`, or `maps:get(instance, Ctx)`; the other keys are not
  shared
- answer `{ok, Results}` or `{trap, Reason}`

## Run WASI programs and components

Pass only the keys both take. `run/2` answers the exit status and output, and
`imports/1` gives an import map for `instantiate/3`.

```erlang
Wasi = my_wasm:mod(wasi),
Config = #{
    args => [~"prog"],
    env => #{~"MODE" => ~"production"},
    dirs => [{~"/data", "/srv/app/data", read}],
    clocks => [monotonic]
},
{ok, Module} = (my_wasm:mod(core)):load(Program),
{ok, Status, Stdout, Stderr} = Wasi:run(Module, Config).
```

A component goes through `my_wasm:mod(component)`:

```erlang
Component = my_wasm:mod(component),
{ok, Inst} = Component:instantiate(Bytes, #{}),
{ok, Result} = Component:call(Inst, ~"greet", {[string], string}, [~"you"]),
ok = Component:destroy(Inst).
```

Give a typed host function with `Component:import_fun/2`, which both take. The
`wasi_preview2` and `wasi_preview3` runners and `wasm_actor` have the same
calls here under the `wasmtime_` prefix.

## Put deadlines in a worker

On erlang_wasm a `timeout` given to a call does not stop the guest. The
instance worker stops it on both.

```erlang
Worker = my_wasm:mod(worker),
Limits = my_wasm:mod(limits),
{ok, Pid} = Worker:start_link(Module, #{
    imports => Imports,
    limits => Limits:merge(Limits:untrusted(), #{fuel => infinity})
}),
{error, #{class := exhaustion, kind := timeout}} =
    Worker:call(Pid, ~"spin", [], 100).
```

Take the limit presets from the runtime you are on, as above: erlang_wasm's
hold limits this library refuses. Its `untrusted/0` also bounds fuel, which
ends an endless loop with `out_of_fuel` before the deadline does; set `fuel`
yourself when the two must answer alike.

## Run scripts

The script workers take the same calls. For JavaScript both adapters run the
same file, wasmedge-quickjs `v0.5.0-alpha` (see [javascript](javascript.md));
for Python, give each adapter the build its own guide names.

```erlang
ScriptWorker = my_wasm:mod(script_worker),
{ok, S} = ScriptWorker:start_link(my_wasm:mod(javascript_command), #{path => Qjs}),
{ok, #{result := Result}} = ScriptWorker:run(S, Source, #{~"value" => 41}).
```

Directories for request files come from `scratch_roots` in the environment of
the runtime's application, `wasm` or `erlang_wasmtime`.

## Handle what differs

| Subject | erlang_wasm | Here | In shared code |
|---|---|---|---|
| Integer results | an argument handed back can stay unsigned | always signed | pass signed values |
| NaN | `{nan, Sign, Payload}` | `nan` | match both |
| `exports/1` values | `{Kind, Index}` | `{Kind, undefined}` | match the kind only |
| `msg` and `ctx` | its own wording and extra keys | Wasmtime's detail in `ctx.detail` | match `class` and `kind` |
| `call_indirect` past the table | `undefined_element` | `out_of_bounds_table_access` | match both |
| An instance's owner | the process that made it | any process with the handle | use it where you made it, or use a worker |
| A call after `destroy/1` | raises | `{error, #{kind := stopped}}` | do not call it |
| `validate/1` | takes a module | takes a module or bytes | pass a module |
| Fuel | `fuel` at instantiate or per call | the same, on a module loaded with `fuel => true` | load with `load(Bytes, #{fuel => true})`, which both accept |
| `timeout` on a call | does not stop the guest | stops it | use a worker |
| Snapshot of an instance with imports | needs `snapshot_hooks` | `snapshot_hooks` is refused | add the option on erlang_wasm only |
| Saved snapshot files | its own format | its own format | save one per runtime |
| `max_host_calls`, `max_heap_words` | on instances and workers | workers only | set them on a worker |
| `max_depth` | enforced | refused | leave it out |
| Host-created memories (`wasm_memory` / `wasmtime_memory`) | shareable across instances | bound to one store; second instance refused (`unsupported`) | create one memory per instance |
| `{error, Reason}` from a host function | not accepted | traps | answer `{trap, Reason}` |

Only erlang_wasm has `wasm:encode/1`, the compiled tier, shared memories,
component cooperative threads and the `link` option. Only `erlang_wasmtime`
has [precompiled modules](precompiled.md), `preinit/3`, cooperative core
fibers, streams to a process and `interrupt/1`.
[Features](features.md) lists every error and every refusal.

## What does not switch

Keep this code on one runtime:

| You use | Why |
|---|---|
| a component's raw host function, taking flat values | erlang_wasm's receives the core values; here a two-argument fun receives terms. Use `import_fun/2` |
| component snapshots (`wasm_component:snapshot/2` and friends) | not available here; core module snapshots (`snapshot/1,2`, `encode_snapshot/1`, `decode_snapshot/2`, `wasmtime_snapshot_storage*`) work on both |
| shared linear memories (`wasm_memory:new_shared/1`) | refused here; ordinary single-instance `wasmtime_memory` works on both |
| component cooperative threads (`thread.new-indirect` and friends) | refused here |
| WASI import maps you change or wrap function by function | Wasmtime implements WASI itself; use the `wasi` option map or `wasmtime_wasi_config` |
| `wasi_http_h1`, HTTP/2, HTTP rules by host name | not available here |
| `wasm_engine` default limit | `wasmtime_engine` has no page limit unless you set one, where erlang_wasm defaults to 16384 pages |
| `wasi_nn` | `wasmtime_wasi_nn`; destroy the instance with its `close_resource/1`, see [wasi:nn](wasi-nn.md) |
| `max_sockets` or `timeout` in a network grant | refused here |
| cleanup action registration, and the conformance cases about it | not available here |

## Notes

- Compiled modules, instances, references and snapshots belong to the
  runtime that made them. Switch at start-up, not while they live.
- Running both in one node works: each is its own application.
- Test your suite under both settings; a difference that matters to your
  code shows there first.
