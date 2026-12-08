# erlang-wasmtime

Wasmtime bindings for Erlang (also findable as wasmtime-erlang). WebAssembly
modules compile to native machine code through Wasmtime's Cranelift compiler
for near-native execution speed, comparable to a browser WebAssembly engine,
while running inside Erlang and sharing the same API as
[erlang_wasm](https://github.com/benoitc/erlang_wasm). A module can call Erlang
functions when it needs to, the way `erlang-python` lets Python call Erlang.

```erlang
{ok, Mod}  = wasmtime:compile({wat, ~"""
    (module
      (import "env" "log" (func $log (param i32) (result i32)))
      (func (export "run") (param i32) (result i32)
        local.get 0 call $log))
    """}),
{ok, Inst} = wasmtime:instantiate(Mod, #{
    {~"env", ~"log"} => fun(_Ctx, [N]) -> logger:info("got ~p", [N]), {ok, [N * 2]} end}),
{ok, [84]} = wasmtime:call(Inst, ~"run", [42]).
```

Nothing raises for guest failures. Compile, link, trap, WASI and host errors
all come back as `{error, #{class => ..., kind => ..., msg => ..., ctx => ...}}`, the shape
erlang_wasm uses.

## Choosing between erlang_wasm and erlang_wasmtime

`erlang_wasmtime` and [erlang_wasm](https://github.com/benoitc/erlang_wasm)
share the same API, error shape, options, workers and script adapters so an
application can switch between them in configuration (see
[Switch to or from erlang_wasm](docs/erlang-wasm.md)). The difference is how
WebAssembly executes:

| | `erlang_wasm` | `erlang_wasmtime` |
|---|---|---|
| Runtime | Pure Erlang (interpreter + optional BEAM/JIT tier) | Wasmtime 51 (Cranelift native code) in a C NIF |
| Execution speed | Pure BEAM speed; best for light logic and fast Erlang host calls | Near-native speed, comparable to a browser WebAssembly engine |
| Fault isolation | Isolated inside a BEAM process; a bug cannot crash the VM | NIF in the VM address space; guest traps are terms, but a Wasmtime panic or OOM can stop the node |
| Preemption and scheduling | Scheduled directly by BEAM reductions | One OS thread per instance; BEAM schedulers never block |
| Build and deploy | Pure Erlang, no C toolchain or native library | Needs a C compiler at build time (downloads Wasmtime C API, ~15 MB, or ~7 MB runtime-only) |
| Notable extras | Shared memories (`wasm_memory`), component threads, WASI import maps you can wrap function by function | `preinit/3` with pooling allocator (~0.1 ms CPython restore, ~1.2 ms full request on M4), `.cwasm` precompilation, cooperative core fibers, streams to a process, `interrupt/1` |

### When to use `erlang_wasm`

- You want zero native code: no C compiler in CI, no platform-specific NIFs,
  and full BEAM process isolation so a runtime bug can never take down the
  node.
- Your guests are short-lived, light on CPU, or spend most of their time
  calling back into Erlang host functions.
- You need pure-BEAM features `erlang_wasmtime` does not provide: shared linear
  memories across instances, component cooperative threads, or custom WASI
  import maps wrapped function by function.

### When to use `erlang_wasmtime`

- You need near-native WebAssembly performance inside Erlang for CPU-heavy
  guests, interpreters (QuickJS, CPython, Lua), parsers, image or data
  processing, or booting full guest systems (such as `unkernel_beam`).
- You want `preinit/3` and the pooling allocator for sub-millisecond cold
  starts, or `.cwasm` ahead-of-time precompilation and runtime-only nodes.
- You want the same API as `erlang_wasm` so you can keep `erlang_wasm` as a
  pure-Erlang fallback or test suite default and turn on `erlang_wasmtime`
  when you need native speed.

## What you get

- Native execution: Wasmtime 51, statically linked into one NIF.
- Host functions: an import backed by an Erlang fun, run in the calling process.
- Isolation by default: no WASI, no filesystem, no host functions and a 256 MB
  memory cap unless you grant more. Each instance has its own store, memory and
  OS thread.
- Interruption: `timeout` on a call, or `wasmtime:interrupt/1` from any process,
  stops a running guest at once.
- Pre-initialization: `preinit/3` captures a guest after its init exports ran;
  with the pooling allocator each request gets a fresh CPython with its
  interpreter started in about 0.1 ms, 1.2 ms for a whole request on an M4. See
  [throughput](docs/throughput.md).
- Components and WASI 0.2: typed WIT values as Erlang terms, with the same
  mapping as erlang_wasm.
- WASI preview 1 with explicit capabilities: `args`, `env`, preopened `dirs`,
  stdio redirected to files or inherited, and clocks restricted to the
  monotonic one.
- Linear memory access from Erlang while the guest is idle or inside a host call.
- References as terms: `funcref`, `externref` (wrapping any Erlang term) and
  GC structs and arrays cross calls, host functions, globals and tables.
- Precompiled modules: compile once, `deserialize/1` in milliseconds.
- Runtime-only builds: `WASMTIME_RUNTIME_ONLY=1` gives a NIF and library of about 7 MB without the
  compiler for nodes that only load precompiled modules.
- Host functions served by the caller or by a dedicated process.
- erlang_wasm's API: `instantiate/3`, `get_global/2`, `load/1,2`,
  `wasmtime_limits`, so code written for one runtime reads the same on the
  other.
- A cache of compiled modules for the node: `load/1,2` compiles the same
  bytes once.
- Workers: `wasmtime_instance_worker` runs one instance in a process with a
  deadline per request and a fresh instance each time.
- Snapshots: capture a running instance, restore it per request, keep the
  image on disk.
- Script hosting: `wasmtime_script_worker` runs your users' JavaScript and
  Python, one sandbox, one directory and one deadline per request.
- Host resources and outgoing HTTP for components.
- Streams: a long-running guest reads what `send/2` queues and its writes
  arrive as messages, through stdin/stdout for stock WASI programs or the
  `erlang` imports for modules you build.

## Install

```erlang
{deps, [{erlang_wasmtime, "0.5.0"}]}.
```

The first `rebar3 compile` downloads the pinned Wasmtime C API release for your
platform (about 15 MB, checksum verified) and builds the NIF. You need a C
compiler and `curl`; a platform without a prebuilt archive builds Wasmtime
from source with `git`, `cmake` and Rust. See [docs/building.md](docs/building.md)
for offline builds, runtime-only builds and supported platforms.

Requires OTP 27 or later.

`erlang_wasmtime` is an application. Compiling, instantiating and calling
work without it started. `load/1,2`, snapshots and the script adapters need
it: a release starts it for you, a shell needs
`application:ensure_all_started(erlang_wasmtime)`.

## Documentation

- [Run JavaScript](docs/javascript.md): QuickJS in the sandbox, the shortest path to a demo
- [Run Python](docs/python.md): CPython's WASI build, with the standard library
- [Getting started](docs/getting-started.md)
- [Host functions](docs/host-functions.md)
- [WASI](docs/wasi.md)
- [Streams](docs/streams.md): talk to a guest while it runs
- [Workers](docs/worker.md): one instance in a process, a deadline per request
- [Actors](docs/actors.md): a component as a process that handles typed messages
- [Hosting scripts](docs/scripting.md): run your users' JavaScript and Python, one sandbox per request
- [References](docs/references.md): funcref, externref and GC values as terms
- [Precompiled modules](docs/precompiled.md): compile once, load in milliseconds
- [Components](docs/components.md): WIT values as terms, imports, resources, WASI 0.2
- [Pre-initialization](docs/preinit.md): start the guest once, give every request a fresh copy
- [Snapshots](docs/snapshots.md): capture a running instance, restore it per request
- [Throughput](docs/throughput.md): what a pre-initialized CPython costs per request
- [Building and shipping](docs/building.md)
- [Troubleshooting](docs/troubleshooting.md)
- [Design](docs/design.md): how the NIF is put together, for contributors; see also [CONTRIBUTING.md](CONTRIBUTING.md)
- [Features](docs/features.md): what is implemented, what is refused, what is deferred
- [Switch to or from erlang_wasm](docs/erlang-wasm.md): write your code once, choose the runtime in your configuration
- [Examples](examples/README.md): user-defined event transforms in JavaScript, a guest that reads ETS, logs and notifies processes

## Related

- [erlang_wasm](https://github.com/benoitc/erlang_wasm): a pure-Erlang
  WebAssembly runtime with the same API. Pick it when you want zero native code
  and BEAM process isolation; pick `erlang_wasmtime` when you need near-native
  speed.
- [erlang-python](https://github.com/benoitc/erlang-python): the embedding
  pattern this project copies, for Python.

## License

Apache-2.0
