# Changelog

## 0.5.0 (2026-12-08)

Full API parity with `erlang_wasm` 0.21.0 and clearer guidance on choosing
between `erlang_wasm` and `erlang_wasmtime`.

- `wasmtime:encode_snapshot/1` and `wasmtime:decode_snapshot/2` encode and
  decode core module snapshots in memory with SHA-256 integrity checks and
  bounded decompression, matching `erlang_wasm`.
- `wasmtime_snapshot_storage` and `wasmtime_snapshot_storage_file` provide
  pluggable persistent storage (with a bounded file-backed LRU default) for
  script worker snapshots, matching `wasm_snapshot_storage` and
  `wasm_snapshot_storage_file`.
- `wasmtime_wasi_config:imports/1` and the `config` option on
  `wasmtime_wasi_preview2`, `wasmtime_wasi_preview3` and `wasmtime_http_serve`
  provide `wasi:config/store` key-value configuration to components.
- `wasmtime_component:describe/1` inspects a component's exported and imported
  WIT signatures without instantiating it, and `wasmtime_component:check/2`
  validates Erlang arguments against a WIT signature before calling.
- `wasmtime_worker_reaper` now validates `reaper_options` values (refusing
  non-maps, `max_cleanup_jobs =< 0`, `cleanup_queue_len < 0` and
  `cleanup_timeout =< 0`) so misconfigured limits cannot stall cleanup.
- `wasmtime_script_worker` now runs `Adapter:artifact/1` in an isolated child
  process bounded by `artifact_timeout` (default 30 s), preventing a hanging or
  crashing adapter from blocking worker or supervisor startup while preserving
  module cache claims.
- Documentation (`README.md` and `docs/erlang-wasm.md`) now compares
  `erlang_wasm` and `erlang_wasmtime` side by side, explains when to use each
  runtime, and highlights `erlang_wasmtime`'s near-native Cranelift performance.

## 0.4.0 (2026-12-08)

Wasmtime 51, WASI 0.3, component async and live streams, HTTP serving and
custom transports, snapshot script adapters, `wasi:nn`, node memory budgets,
host-provided memories, custom sections, cooperative core fibers, and full
`erlang_wasm` error and API parity.

- Core modules can now run multiple cooperative call stacks on one instance
  with `start_fiber/3,4`, `resume_fiber/3,4` and `drop_fiber/2`. A host
  function returns `{suspend, Payload}` to park the current fiber and hand
  control back to Erlang while leaving the store idle for memory access or
  another fiber. Bounded by `max_fibers` (default 128).
- `wasmtime:custom_sections/1` and `wasmtime_component:custom_sections/1` read
  top-level custom sections from `.wasm` bytes or cached modules without
  instantiating them. `wasmtime:import_types/1` reports the signatures of a
  core module's function imports.
- Core modules that import an ordinary linear memory can now be given one
  created from Erlang with `wasmtime_memory:new/1,2,3`. Each memory binds to
  one instance, respects store and node memory limits, and can be read and
  written through the instance even when the module does not re-export it.
- You can cap the memory all instances on the node hold together, with
  `wasmtime_engine`, as on erlang_wasm. There is no cap unless you set one.
- A module with a shared memory is now refused with `kind => unsupported`.
  Threads were listed as supported by mistake: no module with a shared memory
  could be instantiated.
- Components can use `wasi:nn` with your own backend module, as on
  erlang_wasm.
- A component whose interfaces share a host resource can now be instantiated.
- You can read a stream or future a component returns while it is still being
  written, with `start_async` and `wasmtime_async`, as on erlang_wasm. A slow
  reader holds the component back. `pump` runs what the component has left to
  do, and a sink takes a stream as it is written.
- Host functions can take and return streams and futures, and write one while
  the component reads it.
- Components can take and return streams and futures: you pass and get their
  whole content, up to `stream_limit` bytes for results (8 MiB by default).
- `wasmtime_adapter_conformance` checks that a worker adapter behaves as the
  worker expects.
- A rewritten staged file now counts once against the staging limits, and an
  adapter that asks to run nothing gets an error.
- Breaking: a script worker's request is cleaned up after it is answered, not
  before. Too many waiting cleanups refuse new requests with
  `cleanup_saturated`, and `cleanup_stats/0` shows them.
- Request directories left by a worker that was killed, or by an earlier run
  of the node, are now removed.
- Script workers can start an interpreter once and restore it for each
  request, with erlang_wasm's `javascript`, `lua` and `python` adapters, which
  take a fraction of a millisecond per request for QuickJS and Lua. With
  `restore_ahead` a request does not wait for its restore.
- `wasmtime_http_listener` serves HTTP/1.1 with a component, streaming WASI
  0.3 responses as the guest writes them.
- You can send a component's outgoing HTTP requests with your own module
  (`http_transport`), as on erlang_wasm.
- Breaking: an HTTP request naming a host now needs `resolve => allow` in the
  grant, as on erlang_wasm. A name that does not resolve fails with
  `DNS-error`.
- `run_serve` gives a component that serves HTTP, WASI 0.2 or 0.3, one request
  and returns its response.
- A request an address grant refuses now fails for the guest with
  `HTTP-request-denied`, as on erlang_wasm.
- Components can be granted the network and outgoing HTTP address by address,
  in erlang_wasm's `net` form, instead of all or nothing.
- Breaking: the body of an HTTP request a component sends, and of a response
  it gets, are now limited to 8 MiB each. Pass `http_max_body_bytes` for larger
  ones.
- New limits for components: `resource_limit`, `transfer_limit` and
  `http_max_field_bytes`. A component can also be given `initial_cwd`.
- Breaking: a `network` or `http` value that is not a grant raises
  `{bad_net_grant, Term}` instead of answering an error.
- Copying too much data out of a component in one call reported the wrong
  error. It is now `hostcall_fuel`.
- Breaking: errors now have erlang_wasm's shape, `class`, `kind`, `msg` and
  `ctx`, with its five classes and its kind names. `message`, `trace` and
  `status` are gone: use `msg`, `ctx.trace` and `ctx.wasi_exit`. Script
  worker errors use `msg` too.
- Breaking: a host function receives a context map holding the instance,
  not the instance itself. The memory functions accept either.
- Breaking: `proc_exit` is an error whatever the status, including 0;
  `run/1,2` still answers `ok` for status 0.
- Breaking: `memory_size/1,2` answers the number of pages, `exports/1` a
  map, `validate/1,2` `{ok, Module}`, and `func_type_of/2` and
  `func_types_of/1` answer erlang_wasm's error tuples.
- Breaking: erlang_wasm options this library cannot honour, unknown `wasi`
  keys, and `max_depth` or `max_host_calls` on a call are refused instead of
  ignored.
- erlang_wasm's `wasi`, `wasi_preview1`, `wasi_preview2`, `wasi_preview3`
  and `wasm_actor` have their counterparts here under the `wasmtime_` prefix,
  and `wasmtime_component` takes `wasm_component`'s calls.
- `extern/2` gives one instance's function to another.
- `stdout` and `stderr` can go to a process, an io device or a fun, and a
  core module's randomness can be seeded or withheld.
- Both workers take `max_host_calls` and `max_heap_words`, and the module
  cache can be capped by size, by load rate and by module size.
- Components accept imports named under `$root`.
- A new guide explains how to write code that runs on this library and on
  erlang_wasm, and how to switch between them.
- Host functions can be given as `{Module, Function}` and can answer
  `{trap, Reason}`. `wasmtime_error` builds and formats errors.
- The `wasi` options accept `env` as a map and `clocks` as a list.
- A module whose start function never returns could hang `instantiate`
  whatever its `timeout`. Fixed.
- A `wasi` `env` map or `clocks` list crashed the caller. Fixed.
- A module compiled with fuel metering failed to instantiate with
  `out_of_fuel` when it had data or a start function. Fixed: `fuel` given at
  instantiate now pays for it, and without `fuel` it gets an allowance.
- `fuel => infinity` left a metered instance with no fuel. Fixed.
- Wasmtime 51.0.0. Modules and components precompiled with an earlier
  version are refused: precompile them again.
- Modules using the wide arithmetic proposal (128-bit integer operations)
  now compile.
- A runtime-only library built from source on macOS with some Rust releases
  could not be linked. Fixed.
- Components built for WASI 0.3 run, with the same `wasi` options as 0.2.
- The runtime-only library has grown from about 4 MB to about 7 MB with
  component async and WASI 0.3.
- Components can export and import `async func`. Streams and futures cannot
  cross yet.
- `timeout`, `interrupt/1` and a dead caller now stop a component that waits
  on a timer or a socket; before, it held its instance until the wait ended.
- `network => all` in the `wasi` options lets a component use TCP, UDP and
  name lookup. Off by default, and all or nothing: any address the node can
  reach.

## 0.3.0 (2026-11-20)

Components and WASI 0.2, with erlang_wasm's term mapping: a componentize-py
agent per request in 0.75 ms on an M4 Pro, 1.27 ms on a 4-vCPU x86_64
runner.

The API now follows erlang_wasm's, so code written for one runtime reads
the same on the other.

- `instantiate/3` takes the import map as its second argument.
  `instantiate/2` takes the import map or the options map. The `imports`
  option still works and is deprecated.
- `get_global/2` answers the value in a list, like a call result.
  `global_get/2` is deprecated: calling it gives a compiler warning.
- `load/1,2`, `load_file/1` and `unload/1`: a cache of compiled modules for
  the node. Loading the same bytes twice compiles once. `erlang_wasmtime`
  is now an application with a supervisor; the cache needs it started, the
  rest of the library does not.
- `wasmtime_script_worker` runs scripts through an adapter, one request at
  a time, each in a fresh instance with its own directory, a deadline and
  bounded output. `wasmtime_javascript_command` and
  `wasmtime_python_command` ship; `wasmtime_worker_adapter` is the behaviour
  for your own.
- An import you give `instantiate/3` now wins over the WASI function of
  the same name. It was a link error before.
- Host resources for components: a `resource` in an interface you serve is
  kept by `wasmtime_component` (`host_new/2`, `host_get/1`,
  `host_update/2`, `host_drop/1`), and the guest holds handles to it.
- `http => all` in the `wasi` options lets a component send HTTP requests
  through `wasi:http`. Off by default, and all or nothing: any server the
  node can reach. Not in runtime-only builds. `network => all` is refused:
  this Wasmtime cannot open sockets to a guest.
- Snapshots: `snapshot/1,2` captures an instance made with
  `snapshotable => true`, `restore/3` starts new instances from that point,
  `save_snapshot/2` and `load_snapshot/2` keep the image across restarts.
  Core modules only; the image holds memories and globals.
- `wasmtime_instance_worker`: one instance in a process, one request at a
  time, a deadline on each, and a fresh instance per request unless you
  ask to reuse it. A deadline interrupts the guest and the worker lives on.
- `exports/1` also takes an instance. `pin/2`, `release/2`, `release_all/1`
  and the `profile` option are accepted and do nothing: references stay
  alive as long as you hold them, and Wasmtime has one compile tier.
- `format_error/1` renders an error on one line for logs.
- `func_types_of/1` and `func_type_of/2` give the types of a module's
  function exports without instantiating it.
- `wasmtime_limits` has the presets of erlang_wasm's `wasm_limits`.
  `instantiate/3` takes `timeout`, `fuel` and `max_memory_pages`: the first
  two apply to every call on the instance unless the call gives its own.
  The limits this runtime cannot enforce (`max_depth`, `max_heap_words`,
  `max_host_calls`) are refused, not ignored.
- Pools sized for components: `pooling` takes `core_instances`, `memories`
  and `tables` (each `instances` by default); a component instance's store
  allows 100 core instances by default instead of 10.
- `bench/agent_bench.erl`: a componentize-py agent per request, 0.75 ms and
  5,900 requests a second with 14 callers on an M4 Pro.
- Components: `compile/2`, `deserialize/1,2`, `deserialize_file/1,2` and
  `validate/1` take components; `module_kind/1`; `call/3,4` by `Export` or
  `Interface#Function`, answering `{ok, Value}`; every WIT value crosses
  with erlang_wasm's term mapping; host imports keyed `{Interface,
  Function}`, raw funs answering `{ok, [V]}` or erlang_wasm's typed
  `import_fun/2`; resources as integer handles with `drop_resource/2,3`;
  pooling and precompiled components.
- WASI 0.2 for components with a `wasi` option, from the same keys as
  preview 1; `run/1,2`; streamed stdin and stdout; `clocks => monotonic`
  traps the wall clock with `kind => clock_refused`.
- Wasmtime archives revision 4: every archive carries Wasmtime's `LICENSE`
  and `PATCHES.md` with the patches applied; the runtime-only library adds
  the component model (4.2 MB on macOS arm64, from 2.5 MB).
- `stdin => stream` is a pipe Wasmtime reads, filled by a thread per
  instance: the `fd_read` override is gone, streamed stdin works on
  runtime-only builds without a shim, and WASI 0.2 components will read it
  the same way. Stopping a guest (`timeout`, `interrupt/1`, `destroy/1`)
  now ends its stdin, since that is what wakes a blocked read.
- `clocks => monotonic`: a refused clock answers `ENOTCAPABLE` (76) instead
  of `ENOTSUP` (58), the errno erlang_wasm uses.

## 0.2.0 (2026-09-26)

A fresh, pre-initialized CPython per request in about 1.2 ms (M4), 2.2 ms
(x86_64 cloud vCPU).

- `preinit/3`: run a module's init exports once and get a module that
  starts in their state (Wizer's pre-initialization, in Erlang). Init calls
  as a list or a fun; `_initialize` removed when called; `remove_exports`.
  Snapshots are laid out so Wasmtime maps them copy-on-write.
- `allocator => pooling` compile option with `instances`, `max_memory` and
  `keep_resident`. Out-of-range settings are `badarg` and a pool the host
  cannot reserve is `pool_too_large`, where Wasmtime would abort.
- `deserialize_file/1,2`: load a `.cwasm` by mapping it; its memory image is
  then shared copy-on-write on macOS too.
- `destroy/1`: stop an instance and free its store before returning, so a
  pool slot is free at once.
- `wasi => #{clocks => monotonic}`: wall and CPU clocks answer `ENOTSUP`.
- `wat2wasm/1`.
- Instances of a module share a linker and a Wasmtime `InstancePre` per
  import and WASI shape: WASI and host functions are defined once, not per
  instance (CPython: 150 us to 70 us to instantiate on macOS).
- Linux and musl full C API archives are this project's, built with
  `scripts/wasmtime-patches`: a pool slot is reset by restoring only the
  pages the guest wrote (`PAGEMAP_SCAN`), which Wasmtime's C API cannot
  turn on, and the scan no longer stops after 32 dirty regions.
- `timeout` and `interrupt/1` stop the guest at once instead of at the next
  10 ms epoch tick.
- A host call spins briefly for the reply before sleeping: 2.5 us round trip
  when idle, from 6 us.
- `compile_options()` and `module_options/1` carry `allocator` (and
  `pooling`); the engine key the NIF reads has a fourth element.
- `bench/reactor_bench.erl` and `scripts/bench-reactor.sh`: the acceptance
  benchmark with hornbeam's CPython reactor; `docs/preinit.md`,
  `docs/throughput.md`.

## 0.1.1 (2026-08-29)

- Wasmtime archives come from `wasmtime-runtime-<version>-r<revision>`
  releases (`scripts/wasmtime-runtime.rev`); a build recipe change gets a
  new revision instead of replacing pinned assets. Revision 2 rebuilds every
  archive with the recipe this release ships: the FreeBSD full library now
  has LTO and panic abort like Wasmtime's own releases.
- Hex package lists the C header, the precompiled shims and the examples;
  ex_doc covers every guide, the design note, contributing and releasing.

## 0.1.0 (2026-08-29)

First release.

- Compile modules from binary or text, list imports and exports.
- Instantiate with Erlang-backed host functions, WASI preview 1 with explicit
  capabilities, memory and table caps.
- Call exports with integer, float and v128 values; traps reported by kind.
- Interrupt a call with a timeout or from another process.
- Read and write linear memory from Erlang.
- One OS thread per instance; callers never block inside a NIF.
- Wasmtime 48.0.1, downloaded at build time and linked statically.
- Ownership: Erlang holds a handle, the instance is owned by the handle and by
  its detached worker thread; messages carry an Erlang reference, never a
  resource term. No destructor blocks a scheduler.
- A call `timeout` cancels the request by id; its result is dropped in the
  NIF. A caller that dies has its running call interrupted and its queued
  calls dropped. A host function calling the instance it runs on is refused
  with `kind => reentrant`. Interrupting a guest parked in a host function
  reports `kind => interrupt`.
- Values cross the boundary through the raw C API so `v128` works; the typed
  path aborts the process on it.
- `serialize/1` and `deserialize/1` for Wasmtime's precompiled form.
- `read_memory/4`, `write_memory/4`, `memory_size/2` address an exported
  memory by name.
- `host => Pid` routes host calls to a dedicated process; `handle_host_call/2`
  serves them there.
- Worker threads get a 4 MB stack on every platform.
- `call_async/3` and `await/2,3`.
- Fuel metering: `compile/2` with `fuel => true`, `call/4` with `fuel`,
  `fuel_remaining/1`; `validate/1`; `trace` frames on trap errors;
  `global_get/2`, `global_set/3`, `table_size/2`, `table_grow/3`.
- Compile options: `opt_level` and `proposals` in `compile/2` and
  `validate/2`, `deserialize/2` for matching options, `module_options/1`.
  One engine per option set, capped at 32.
- WASI stdio without files: `stdin => {binary, Bytes}`, `stdout`/`stderr =>
  capture` read back with `read_output/1` under an `output_limit`;
  `args`/`env => inherit`.
- Streams: `send/2` and `close/1` feed a running guest; `stdin`, `stdout`,
  `stderr => stream` and the `erlang.send`/`erlang.recv` imports; output
  arrives as `{wasmtime_stream, Ref, Kind, Bytes}` in the `stream` process;
  `inbox_limit`; `ref/1`. Runtime-only builds load the stdin forwarding
  shim precompiled per platform from `priv/shims`.
- A `stream` stdout or stderr reports itself to the guest as a terminal
  (`fd_fdstat_get` shadowed like `fd_read`), so C libraries line-buffer it:
  scripts need no flush and CPython no `-u`.
- `examples/transform`: user-defined event transforms, one QuickJS worker
  per script over streams, with reload, timeouts and memory limits.
- References across the boundary: `funcref`, `externref` and GC values as
  `ref()` terms in calls, host functions, globals and tables; `null` and
  `{i31, N}`; `externref/2`, `externref_data/1`, `call_ref/3,4`,
  `ref_info/1`, `table_get/3`, `table_set/4`, `table_grow/4`,
  `struct_get/2`, `struct_set/3`, `array_len/1`, `array_get/2`,
  `array_set/3`, `gc/1`. A dropped ref is unrooted by its destructor.
- Runtime-only builds (`WASMTIME_RUNTIME_ONLY=1`): no compiler, a 4 MB shared
  library; `features/0` reports the linked library's capabilities and
  `compile/1`, `{wat, _}`, `serialize/1` and the `wasi` option answer
  `kind => unavailable` where absent. Automatic source build of the C API
  for platforms without a prebuilt archive. FreeBSD archives published from
  this repository.
