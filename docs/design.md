# Design

How the NIF is put together, for the person about to change it. The user
guides say what the library does; this says why it is built the way it is
and which rules a change must keep. Every claim here is about the code as
it is; when you change the code, change this page in the same commit.

## Read this first

The whole runtime rests on one rule:

> A Wasmtime store is used by exactly one thread at a time. While the guest
> runs, that thread is the instance's worker thread. At any other time it is
> whichever thread holds the instance mutex.

Everything that looks like a lock or a "busy" error is that rule applied.
Wasmtime itself has no thread affinity: a store may be driven from any
thread, but never from two at once.

## Where things are

| Task | Open |
|---|---|
| Add or change how a value crosses (numbers, v128, references) | `c_src/nif_values.c`, then `nif_refs.c` for GC objects |
| Change when a call starts, ends, is interrupted or cancelled | `c_src/nif_instance.c` (queue, worker, destructors) and `nif_call.c` |
| Change cooperative core fibers (`start_fiber`, `resume_fiber`, `drop_fiber`) | `c_src/nif_fiber.c`, `c_src/nif_host.c`, `scripts/wasmtime-patches/0012-*` |
| Change what an instance is given at creation (options, WASI, imports) | `c_src/nif_instantiate.c` |
| Change how host functions are served | `c_src/nif_host.c` and `run_host/4` in `src/wasmtime.erl` |
| Change streams (stdin/stdout, the `erlang` imports) | `c_src/nif_stream.c` |
| Change engine settings, compile options, the pooling allocator, precompiled compatibility | `c_src/nif_engine.c` and `src/wasmtime_options.erl` |
| Change pre-initialization | `src/wasmtime_preinit.erl` (parse, instrument, rewrite) and `c_src/nif_preinit.c` (what is read back) |
| Change what `clocks => monotonic` allows | `c_src/nif_clock.c` (preview 1), `refuse_wall_clock` in `c_src/nif_component.c` (WASI 0.2) |
| Change how components link, call, describe or serve imports | `c_src/nif_component.c`, `src/wasmtime_component.erl`, `src/wasmtime_wit_check.erl` |
| Change how a component is served HTTP requests | `src/wasmtime_http_serve.erl`, `c_src/nif_http.c`, `scripts/wasmtime-patches/0006-*` |
| Change the HTTP listener | `src/wasmtime_http_listener.erl` (processes, responses), `src/wasmtime_http1.erl` (reading), `src/wasmtime_http1_writer.erl` (writing), then "The HTTP listener" |
| Change how a component's own requests reach a transport | `src/wasmtime_http_transport.erl`, `c_src/nif_http.c`, `scripts/wasmtime-patches/0007-*` |
| Change network grants or the limits on what a component asks of the host | `src/wasmtime_net.erl` (the grant), `c_src/nif_net.c`, `scripts/wasmtime-patches/0005-*` (the checks) |
| Change how WIT values map to terms | `c_src/nif_cvalues.c` |
| Measure a change against the CPython reactor | `bench/reactor_bench.erl`, run by `scripts/bench-reactor.sh` |
| Change an error's class, kind or context | `c_src/nif_atoms.c` and `src/wasmtime_error.erl`, then "Errors" |
| Add a NIF entry point | `c_src/nif_api.c`, then [CONTRIBUTING.md](../CONTRIBUTING.md) |
| Change the build, the download, the archives | `scripts/`, [building](building.md), [RELEASING.md](../RELEASING.md) |

`c_src/nif.h` holds every struct and the prototypes shared between files.
`src/wasmtime.erl` is the public API and owns instantiate defaults and
option validation; `src/wasmtime_options.erl` builds and checks the engine
key from compile options; `src/wasmtime_nif.erl` is only the NIF stub
table. Options
reach the NIF as maps read by key (`parse_options`, `configure_wasi` in
`nif_instantiate.c`), never by tuple position, so the two sides cannot
drift silently: a missing or ill-typed key is `badarg` naming the key.

## Ownership

```mermaid
flowchart LR
  Erl[Erlang process] -->|holds| H[handle_t]
  Erl -->|holds| M[module resource]
  Erl -->|holds| R[ref_t]
  H -->|1 ref| I[instance_t]
  W[worker thread] -->|1 ref| I
  R -->|1 ref| I
  I -->|1 ref| M
  M -->|uses| E[engine_t, never freed]
  I -->|owns| S[Wasmtime store, inbox, capture]
  M -->|owns| L[linker entries: linker, InstancePre, hostfns]
  I -->|uses| L
  X[externref payload env] -->|freed by| GC[Wasmtime collector]
```

| Object | Kept alive by | Destructor runs on | Destructor may |
|---|---|---|---|
| `module_res_t` | Erlang terms, every instance made from it | a scheduler | delete the Wasmtime module and its linker entries (no instance can be using them: each holds the module) |
| `linker_entry_t` | its module, or one instance when the module's cache is full or store-owned memories are imported (`owns_entry`) | `module_dtor` or `instance_dtor` | free the linker, the InstancePre (when shared) and the host function table |
| `engine_t` | the registry (never freed until unload) | unload | delete the engine |
| `handle_t` | Erlang terms | a scheduler | set `stopping`, interrupt the running request, release its instance reference. Never wait for the thread. |
| `instance_t` | the handle, the worker thread, every `ref_t` | whichever drops the last reference | free everything: the thread has exited (it releases its reference as its last act), so nothing else can touch the store |
| the Wasmtime store | the `instance_t` | the worker thread as it exits, after `destroy/1`; otherwise `instance_dtor` | after `destroy/1` the store goes before the `instance_t`: `instantiated` is cleared under `mu` first, so every scheduler-side access answers `stopped` |
| `ref_t` | Erlang terms | a scheduler | unroot (`wasmtime_*_unroot` takes no context and only drops a liveness `Arc`), release its instance reference |
| externref payload (`payload_t`) | the Wasmtime GC object | Wasmtime's collector, any thread | free the env; it gets no store |

Rules that follow:

- A message never carries a resource term. Every message carries the
  Erlang reference made at instantiate time (`#instance.ref`, copied into
  `inst->ref_env`), so a worker thread cannot resurrect a resource from a
  mailbox. Refs (`ref_t`) do travel in messages as results and host call
  arguments; they are ordinary resources whose lifetime is by refcount.
- No destructor blocks. `handle_dtor` signals; `instance_dtor` runs only
  when the thread is gone; `ref_dtor` needs no lock.
- The store is freed early only on `destroy/1`. A dropped handle keeps it
  until the last `ref_t` goes, because a ref may outlive its handle
  (`ref_lifetime` in the tests).
- The worker thread is detached and owns one instance reference. The
  handle owns the other. A failed instantiate sets `stopping` so the
  thread exits and releases its reference; the handle still exists (the
  Erlang side got an error and drops it).

## The instance state machine

State lives in `instance_t` under `inst->mu`; `inst->cv` is the one
condition variable, broadcast whenever something a waiter cares about
changed.

| Field | Meaning |
|---|---|
| `queue.state` | `ST_IDLE` (no request), `ST_RUNNING` (guest executing on the worker), `ST_IN_HOST` (guest parked in a host function, store usable by the mutex holder) |
| `queue.head`, `queue.tail`, `queue.current` | the request queue and the request being served |
| `queue.stopping` | no request will ever start again; the worker exits when the queue drains |
| `queue.exited` | the worker is gone (or never started); `destroy/1` answers at once |
| `queue.destroy` | the `destroy/1` caller, answered by the worker once the store is freed |
| `host.abort` | the current request must end: set by `stop_current`, read by host and stream waits |
| `interrupt` (atomic) | same signal for the guest itself, read by the epoch callback, which `stop_current` reaches at once by bumping the epoch |
| `req->cancelled` | the caller does not want the result (died or timed out): run nothing if not started, send nothing if running |
| `host.has_reply`, `host.reply` | the host call answer arrived |
| `interrupted_fired`, `host.failed`, `host.error` | how the running request ended, worker thread only, read by `outcome` |
| `wasm.instantiated` | the store holds a live instance; false before `do_instantiate` succeeds |

Transitions, by who makes them:

| Entry point | Thread | Does |
|---|---|---|
| `enqueue` | scheduler | refuses when `stopping`; refuses `reentrant` when `state == ST_IN_HOST` and the caller is the process serving that host call; monitors the caller; appends; broadcasts |
| `worker_main` | worker | pops; skips `cancelled`; `ST_RUNNING`, clears `abort`, `interrupt`, `interrupted_fired`, `host.failed`; runs; `ST_IDLE`; sends the result unless `cancelled`; a failed instantiate sets `stopping` |
| `host_exchange` | worker (inside the guest) | `ST_IN_HOST` while waiting for `host_reply`, bounded by `host_timeout`; spins up to `HOST_SPIN_NS` with `mu` released before the condition wait; `abort` ends the wait as `interrupted`; back to `ST_RUNNING` |
| `inbox_wait` | worker (inside the guest) | waits on `cv` for bytes, `close/1` or `abort`; state stays `ST_RUNNING` |
| `nif_host_reply` | scheduler | stores the reply if `ST_IN_HOST` and the id matches; broadcasts |
| `stop_current` | any, with `mu` | sets `abort` and `interrupt`; fires the request's cancel handle (a component waiting inside Wasmtime); broadcasts; bumps the engine's epoch so the guest reaches the epoch callback now, not at the next tick |
| `nif_destroy` | scheduler | `stopping`; the running request is stopped (not cancelled: its caller gets the error); records the caller in `queue.destroy` |
| `nif_interrupt` | scheduler | `stop_current` if a request runs |
| `nif_cancel` | scheduler | marks the request `cancelled` (running: also `stop_current`); the result is dropped in the NIF |
| `instance_down` | scheduler (monitor) | the dead process's running request is `cancelled` and stopped, its queued ones `cancelled` |
| `handle_dtor` | scheduler | `stopping`, current `cancelled`, `stop_current` |
| `epoch_callback` | worker (inside the guest) | if `interrupt`: fail the call with an `interrupted` error, else extend the deadline by one tick |

"Busy" for scheduler-side store access (`with_export`, `with_ref`,
`with_memory`, `nif_externref`, `nif_gc`): refused when `state ==
ST_RUNNING`. Allowed when idle or `ST_IN_HOST`, because then the guest is
parked and the mutex holder is the only user of the store. A host function
therefore may read memory, globals, tables and refs of the instance it
runs on, but may not call it (`enqueue` would queue behind itself).

`timeout` on `call/4` is implemented by the caller: `wait_result/3` calls
`cancel/2` after the timeout; `ok` means the result will never be sent,
`not_running` means it already is in the mailbox and is returned.
`settle/2` answers a host call that was in flight so nothing lingers.

## Message contracts

| Message | Sender | To | When |
|---|---|---|---|
| `{wasmtime_result, Ref, Id, Result}` | worker (`send_result`) | the request's caller | a request ended and was not cancelled |
| `{wasmtime_result, Ref, Id, ok}` | worker, as it exits | the `destroy/1` caller | the store is freed |
| `{wasmtime_host_call, Ref, HostId, {Module, Name}, Args}` | worker (`host_exchange`) | the `host` process, or the caller for the start section | the guest called an import backed by Erlang |
| `{wasmtime_stream, Ref, stdout \| stderr \| channel, Bytes}` | worker (`stream_send`) | the `stream` process; with output sinks, the running request's caller | the guest wrote to a `stream` stdio or called `erlang.send` |

Replies go the other way through NIFs, never messages: `host_reply/3`,
`send/2`, `close/1`. Terms in a message are built in a fresh
`enif_alloc_env` and sent with `enif_send(NULL, ...)`, the only way a
non-scheduler thread may send.

## Errors

Every error is `{error, #{class, kind, msg, ctx}}` with erlang_wasm's five
classes, built in two places only: `nif_atoms.c` and `wasmtime_error`.

- A trap with a code is mapped by `trap_rows`; a component's trap arrives as
  an error and is recognised by Wasmtime's wording (`trap_by_text`). A new
  Wasmtime version can add codes or reword: an unknown one is `trap/trap`
  with Wasmtime's text as `msg`.
- `malformed` and `invalid`, link failures and a few GC accesses are told
  apart by Wasmtime's wording too; the fallback is a generic kind, never a
  wrong class of failure.
- A host function's failure is a whole error map: Erlang builds it
  (`run_host`) and passes it to `host_reply`, the NIF builds it for the
  failures it sees itself. It is kept in `host.error_env`, which only the
  worker thread touches, and copied into the result.

## Values

Two paths cross the boundary, chosen per function type by `shape_of`:

| Path | Wasmtime API | Carries | Why |
|---|---|---|---|
| raw | `wasmtime_func_call_unchecked`, `wasmtime_func_new_unchecked`, `wasmtime_val_raw_t` | i32, i64, f32, f64, v128 | the typed API aborts the process on v128 |
| typed | `wasmtime_func_call`, `wasmtime_func_new`, `wasmtime_val_t` | everything including references | the raw API hands out unrooted GC references and checks no types: a wrong reference is undefined behaviour |

A signature with both v128 and a reference cannot cross (`unsupported_type`).

Rules:

- Never call `wasm_valtype_kind`: it aborts on GC and non-nullable types.
  `vtype_of` reads `wasmtime_valtype_t` instead and gives the kind, the
  family (`FAM_NUM`, `FAM_EXTERN`, `FAM_FUNC`, `FAM_ANY`, `FAM_EXN`) and
  nullability.
- `term_to_val` always produces an owned root (a clone of the `ref_t`'s
  root, or a fresh `i31`). The caller unroots it (`unroot_vals`) unless the
  callee takes ownership. `wasmtime_func_call` does not take ownership of
  arguments; a typed callback's `results` are taken over by Wasmtime, and
  so are its `args`, which is why `host_callback_typed` clones before
  `val_to_term`.
- `val_to_term` consumes the value: the resulting `ref_t` owns the root.
  It returns 0 for a kind that cannot cross (`exnref`).
- The kind of a raw value always comes from the function type, never from
  the value.

## Linking

Everything an instance is linked against that does not depend on its
store is built once per module and shape, in a `linker_entry_t`: the WASI
functions, the `clocks` and stdio shadows, the Erlang host functions, the
`erlang.*` imports, and Wasmtime's `InstancePre`, which checks the imports
once. The shape is `{Imports, Wasi, Monotonic, StdinStream, TtyMask}`;
`link_entry` in `nif_instantiate.c` finds or builds the entry under the
module's mutex. A module keeps `MAX_LINKERS` (16) entries; an instance
with a further shape gets a private one.

What stays per instance: the store, its WASI context (arguments,
environment, preopens, stdio, the stdin pipe), the shim. Rules that follow:

- No callback may take its instance from its env. Every store's data is
  its instance, and callbacks call `caller_inst`. A host function's env is
  its index in the entry's `hostfns`.
- Nothing in an entry may refer to a store. `wasmtime_linker_get` on an
  entry's linker would materialize a function in one store; the originals
  of shadowed WASI functions come from the engine's WASI-only linker
  (`engine_wasi_linker`, `take_real_wasi`) instead.
- An entry is read-only once published: several instance threads
  instantiate from one `InstancePre` at once.

On the CPython reactor this took instantiation from about 150 us to 70 us
on macOS: `wasmtime_linker_define_wasi` alone was 60 us per instance.

## Components

A `module_res_t` holds either a core module (`mod`) or a component
(`comp`); `module_kind/1` says which, `compile` and `deserialize` decide
(the binary's layer field, or trying the module then the component for a
`.cwasm`). Everything per instance above holds for components: one
worker thread, the same queue, host calls through `host_exchange`,
`destroy/1`, pooling. The differences:

- The linker is a `wasmtime_component_linker_t` in the same per-module
  cache, under a key starting with `component`; the C API has no component
  InstancePre, so each instance runs `wasmtime_component_linker_instantiate`.
- Host functions are bound by walking the component type's imports:
  `{Interface, Function}` with or without the interface's version, or
  `{<<>>, Function}` at the root. The key sent to Erlang is the one the
  caller wrote.
- `clocks => monotonic` puts two functions in front of each of Wasmtime's
  wall clocks, `WALL_CLOCK` (`wasi:clocks/wall-clock@0.2.12`) and, with
  WASI 0.3, `SYSTEM_CLOCK` (`wasi:clocks/system-clock@0.3.0`); they set
  `clock_refused` and fail the call. A Wasmtime bump must check both names
  (RELEASING.md).
- WASI 0.3 hosts are added to every WASI component linker when the library
  has them (`wasi3_available`), after the 0.2 ones: a 0.3 program built
  through an adapter imports both. They read the same WASI context.
- Resources are integer handles into `wasm.res`, owned clones of
  `wasmtime_component_resource_any_t`, freed with the store. A drop runs
  the guest's destructor, which is guest code, so it is a queued request
  (`{drop, Handle}`) run on the worker.
- A component instance that trapped cannot be entered again (Component
  Model); calls answer Wasmtime's error.
- When the library has this project's blocking calls (`async_available`),
  components run on Wasmtime's async path: async WASI hosts, and
  instantiate, call and guest resource drop through the `_blocking`
  functions, which drive the future on the instance thread inside Tokio.
  The thread blocks, which it may; no scheduler waits on it. Do not use the
  C API's `wasmtime_call_future_poll`: it polls outside Tokio, where a WASI
  timer panics.
- Each component request has a `wasmtime_cancel_t`, created and deleted by
  `worker_main` under `mu` and fired by `stop_current`. A cancelled
  operation may leave the guest suspended, so `wasm.cancelled` refuses any
  further call (`note_cancel`).
- A host function stays synchronous, also for an `async func` import (a
  concurrent host function that completes at once): the C API panics on
  nothing there, but no other task of the store runs while Erlang answers.
- A resource declared by an interface the import map serves is defined as a
  host resource (`add_host_resource`): its type id is its rank in the
  linker entry, and `host_resource_id` in `nif_cvalues.c` compares a value's
  type with those ids to tell a host handle, which crosses as its rep, from
  a guest one, which crosses as a table handle. The guest's drop reaches
  Erlang through `host_exchange` under `{Interface, "[resource-drop]Name"}`,
  so it only ever runs inside a request. The table of host objects is
  Erlang's (`wasmtime_component`, the serving process's dictionary).

A resource an interface `use`s from another has one type in the component,
so the linker gives it the same host type and the same drop in both
(`add_host_resource`); two types would not link.

Rules for `nif_cvalues.c`, which a change must keep:

- The C API converts values with `unwrap()` on UTF-8 and `char`: a bad one
  panics and aborts the VM. Every string and `char` from Erlang is checked
  first (`valid_utf8`, `valid_char`).
- Names inside a value (record fields, variant cases, enum cases, flags)
  are always copied from the type, never from the term, so they are valid
  by construction.
- The C API panics converting a `stream`, `future` or `error-context` from
  the guest. Every type the guest fills is checked by `ctype_crosses`
  before it can: a function's result before the call, a host import's
  parameters at link time. A new path that converts guest values needs the
  same check.
- The one exception: a function whose parameter or result is itself a
  stream or future with a boolean, number, char or string payload
  (`cstream_type`) goes through
  `wasmtime_component_func_call_streams_blocking`, which reads the end in
  Wasmtime and hands back its content. Its payload converts without a type.
  Nested ones stay refused, and so do compound payloads.
- A result end is the guest's to fill. The patched call stops at
  `stream_limit` (8 MiB by default; a byte counts 1, any other element 32,
  what it costs as a host value), reading strings one at a time
  since the guest picks their size, and the store is not entered again: the
  guest was cut off in the middle.
- The call runs on the event loop that traps when nothing can progress, so a
  guest waiting for itself is a trap and not a thread that never returns.

Streams read while the guest writes them (`nif_channel.c`):

- An end is a channel in the library holding one chunk; the guest's next
  write waits for the host to take it. The instance owns the table of ends,
  touched only on its thread, and frees it before the store.
- The guest runs only inside a request. A read runs the event loop until the
  end holds something, until only ends waiting for the host are left
  pending (`idle`), or until its own timeout, which returns from the loop and
  leaves the store as it is.
- That timeout is seen only when the loop gets control. A guest computing, or
  inside a WASI 0.2 call that blocks, is stopped by the caller's cancel, one
  second later (`GRACE` in `wasmtime_async`), and the store is spent.
- `pump/2` tells finished from idle by the library's table of tasks and
  transmits, empty only when nothing is left.
- Sinks are Erlang funs kept by the calling process (`wasmtime_async`): the
  loop waits for an end to hold something, takes it without running the guest
  and calls the sink, so no host code runs on the instance thread.
- A host import with a stream or future of its own is linked with the
  library's streams callback: its arguments arrive as ends the NIF turns into
  channels, and a stream or future result is a channel the library reads. The
  guest waits for the function, so the function asks the instance for nothing
  (`wasmtime_async` answers `reentrant`): what it writes is kept in its
  process until it returns, and crosses with the reply.
- A writer's id is chosen by the host, from 2^62 up, so a writer made inside
  the function is named before the instance knows it.
- A start dropped before its export resolved leaves a task half done: no
  guest code runs in that store again.
- Every slot of a vector is blanked before it is filled, so an error half
  way leaves a value `wasmtime_component_val_delete` can free.

## Network grants and host limits

`src/wasmtime_net.erl` turns a grant into address rules, and `net_grant` in
`nif_net.c` reads them; the checks run inside Wasmtime. Sockets use the WASI
context's address check, which Wasmtime asks before every connect, bind,
listen and datagram. Outgoing HTTP goes through hooks that resolve the
authority once and connect to an address that passed, so a name cannot
resolve to one address for the check and another for the connection.

Rules a change must keep:

- A grant reaches the guest only with the library that checks it: without
  `wasi_limits` the NIF refuses rules, it never widens them to `all`.
- An IPv4-mapped IPv6 address is the IPv4 host, in the rules and in the
  address checked.
- Only TCP connect rules grant HTTP.
- `resource_limit` is counted in two places, because the objects live in two:
  the serving process counts host resources
  (`host_limit` in `src/wasmtime_component.erl`), Wasmtime's resource table counts
  WASI's.

## Serving HTTP

`nif_http.c` gives one request to the handler; the response comes back in
parts (head, chunks, trailers), each sent to the request's caller through
`host_exchange` while the guest waits. One part is in the node at a time, and
a slow reader slows the guest.

Rules a change must keep:

- A part goes to the caller, never to the `host` process, and waits without
  `host_timeout`: only the request's end (its timeout, `interrupt`, the
  caller's death) gives up on a reader.
- A request that ends any other way than served (abandoned between two parts,
  a failed body, no response) may leave the guest suspended in the store:
  `wasm.cancelled` is set so no guest code runs there again.
- Nothing bounds a streamed body as a whole. A caller that collects it
  bounds what it collects (`run` in `src/wasmtime_http_serve.erl`).

## Outgoing requests and the transport

With a transport, the library checks the grant, resolves the name, reads the
body, then calls back on whichever thread polls the request. `on_request` in
`nif_http.c` sends it to the serving process and returns; the answer comes
later through `http_reply/2`.

Rules a change must keep:

- The callback runs on any thread and may outlive the request that made it:
  it touches only its channel, which the store owns and frees, never the
  instance. The worker updates the channel's target before each request.
- It never blocks.
- A request is answered once: `http_reply/2` takes the responder with an
  atomic exchange, and a reply term that is collected unanswered fails the
  request.
- The transport runs in the serving process while the guest waits, so a call
  from it into that instance is refused (`start_call` in `src/wasmtime.erl`).
- A grant without `resolve` refuses host names. A library that cannot is not
  given the grant.

## The HTTP listener

A keeper process owns the listening socket and watches the starter; the
acceptor linked to it owns one process per connection; a connection runs each
request's guest in a linked process it can kill at the deadline. Killing the
acceptor ends everything below it.

The peer is not trusted. Rules a change must keep (RFC 9112, RFC 9110, RFC
9931):

- A request's framing is read one way or the request is refused: no
  `Content-Length` beside `Transfer-Encoding`, no repeated length, no coding
  but `chunked`, CRLF only, no folded lines, no space before a colon.
- After a refusal the connection is closed; nothing already received is read
  as another request. `CONNECT` is refused this way.
- Every line, head, field count, chunk line, trailer section and body has a
  bound, every read and write a deadline, and connections a count.
- Only ASCII is case-folded: field values may hold any byte above it.
- A guest's status and fields are checked before a byte is written, framing
  fields are dropped, and the body is held to a declared length.
- A response cut after its head ends in a reset, never a clean close.

## Node memory budget

`nif_budget.c` counts, in one atomic, the bytes every store's linear memories
hold, GC heaps included. The patched library asks it before each growth, the
first allocation of a memory too, on the thread running the store.

- A growth is added with a compare and swap against the limit, so concurrent
  growth cannot pass it together.
- A store gives back what it was granted when it is deleted, never earlier: a
  growth that failed after being granted is given back through the library's
  failure callback, and one refused by `memory_limit`, the memory's type or
  Wasmtime's own limits was never granted.
- A failed instantiation gives its bytes back before the caller hears of it,
  and frees its store on the instance thread.
- There is no limit unless one is set: erlang_wasm's default of 16384 pages
  would refuse work this library runs today.

## Engines and precompiled modules

One engine per distinct compile option set, in a registry keyed by
`{Fuel, OptLevel, SortedProposalOverrides, Allocator}` (normalised by
`compile_key/1` on the Erlang side so equal maps mean the same engine),
capped at `MAX_ENGINES` (32) because engines are never freed. Every
engine has epoch interruption on, copy-on-write memory images on and
`concurrency_support` off; the ticker thread bumps all of them every
`EPOCH_TICK_NS`.

`Allocator` is `on_demand` or `{pooling, Instances, MaxMemory,
KeepResident, CoreInstances, Memories, Tables}`; the last three are the
slots instances are made of (a component takes several), and the
per-component maxima are set to the same totals. Wasmtime builds the pool inside `Engine::new` and the C
API unwraps the result, so a pool it cannot build aborts the process. Three
guards stand in front of it: `pooling_key/4` in `wasmtime_options.erl` checks the
bounds, `parse_allocator` in `nif_engine.c` checks them again (the NIF can
be called directly), and `pool_fits` (`nif_os.c`) reserves the address space the pool
will ask for (about 4 GB per slot) and releases it, so a host under
`ulimit -v` gets `pool_too_large`; it counts 4 GB per memory slot and
1 MB and a 2 MB call stack per core instance slot (the pool holds one
stack per core instance slot, where Wasmtime defaults to 1000). Change the bounds in both files.

The allocator is not recorded in a precompiled module: the same `.cwasm`
loads on a pooled engine and on the default one.

A `.cwasm` (`serialize/1`, `deserialize/1,2`) records the engine it was
made with. Wasmtime accepts it when:

| Recorded | Check |
|---|---|
| tunables (fuel, epoch, concurrency support, collector, memory layout) | exact |
| shared compiler flags (opt_level) | exact |
| WebAssembly features (proposals) | subset of the loading engine's |
| target triple | exact |
| ISA flags | subset of the host's |

Consequences: `deserialize/1` tries the default engine then the fuel one;
`deserialize/2` picks by options; a module compiled with proposals off
loads anywhere; the full and runtime-only libraries share `make_config`
so they accept the same files (concurrency support is part of that check:
on with the blocking calls, and component async with it unless reference
types are turned off, since Wasmtime cannot build that engine); the WASI shim shipped in `priv/shims` (for the streamed stdout rule under "Streams")
must be compiled with the same settings, which is why
`scripts/precompile-shims.sh` mirrors `make_config` flag by flag and
`shim_files_load` in the tests fails when they drift.

With a `stdout` or `stderr` sink (a pid, device or fun) the instance is told
`stream => caller`: bytes go to whoever waits for the request, which delivers
them in `wait_result/3`, and forwards what has no sink to the `stream`
process. One sender and one receiver keep them ahead of the result. Bytes
written with no request running are dropped.

## The module cache

`load/1,2` needs an Erlang process, `wasmtime_module_cache`, under
`wasmtime_sup`; the only other one is the actors' registry, which monitors
actors and deletes the row of one that was killed. The actors' table belongs
to the supervisor so a registry restart keeps it. It maps the hash of the
source and its engine key to a module reference, counts claims per loading
process and gives them back when that process dies. Rules:

- Compiling happens in the caller, never in the server: the server only
  updates maps. A second loader of the same key waits for the first one's
  result; if the first dies, the next waiter compiles.
- The cache holds a reference, not the module: removing an entry frees
  nothing while an instance or a term still refers to the module.
- Nothing else may depend on the application being started. `compile/2`,
  `instantiate/3` and the rest work without it (`cache_not_started` in the
  tests).

## Script workers

An adapter with `snapshot_capability/1` is captured at the worker's start, in a
process of its own under `capture_timeout` (`wasmtime_worker_capture`), and
`wasmtime_worker_images` keeps one image per adapter and options while any
worker holds it. The capture's imports and directories are trusted and exist
before any request: its empty directories are in the user's cache, never in a
shared temporary one, since what is in them is read before the snapshot.
A request restores the image with its own imports and directories, in the
capture's order.

A request's directory and its adapter's `cleanup/1` are the reaper's
(`wasmtime_worker_reaper`): the worker reserves the directory before making it
and hands it over with the answer, and the runner gives it the adapter state,
so a killed worker's requests are cleaned too. A directory's name carries the
run of the node, and at start the reaper removes from the configured roots
every request directory of another run: no journal is needed, and only one
node may use a root.

With `restore_ahead` the worker restores the next instance while idle, into
the directory the next request will use, from the shape of the request before:
WASI is fixed at restore, so an instance is used only if the request would
make exactly that shape, and its host functions are forwarders the runner
points at the request's own (`wasmtime_worker_ahead`). What is not used is
destroyed and its directory removed.


`wasmtime_script_worker` is a gen_server holding at most one request. Each
request runs in a runner process that owns the instance; the worker owns
the deadline, the request's directory and the adapter's state. Rules:

- Cleaning is the worker's, never the runner's: the runner may be killed
  at any point, the worker outlives it. `finish/2` stops the runner and
  waits for its `DOWN` before removing files, so nothing writes into a
  directory being deleted. Killing the runner drops its instance handle,
  which interrupts the guest.
- The runner sends two messages, `prepared` (the adapter's state, so
  `cleanup/1` can run if the runner dies) and `outcome`. A late one is
  ignored: `ref` no longer names the request.
- The kernel interprets no result: `classify/2` says what a call's answer
  means. The one exception is a `timeout` error, which is the worker's to
  name.
- A path staged by an adapter is relative and made of plain names
  (`safe_path/1`); the byte and file bounds are held in the stage function
  as well as checked against `requirements/2`, which an adapter could get
  wrong.

## Streams

Every instance has one inbox (a list of byte chunks under `mu`).
`send/2` appends, `close/1` marks end of input. Two guest faces read it:

- the `erlang.recv` import, one whole chunk per call;
- stdin, when `stdin => stream`: the read end of a pipe, given to Wasmtime
  as a stdin file (`/dev/fd/N`, or a named pipe in a private directory
  where that path cannot be opened, `private_fifo` in `nif_os.c`). The
  pump thread (`pump_main`, one per such instance, holding an instance
  reference) copies inbox chunks into the write end without blocking and
  closes it on `close/1` once drained. Wasmtime reads the pipe
  asynchronously, so preview 1 and WASI 0.2 reads and 0.2 pollables all
  wait correctly.

A guest blocked in a stdin read is inside Wasmtime, where the epoch cannot
reach it. `stop_current` and `nif_destroy` call `stdin_abort`, which makes
the pump close the pipe: the read returns end of file, the guest runs, and
the epoch callback ends it. The cost, documented in [streams](streams.md):
an interrupted instance's stdin stays closed.

The `stream` stdout rule below needs the real `fd_fdstat_get` for other
fds, but Wasmtime's WASI functions find the guest memory through their
*caller's* `memory` export, and a host-to-host call has no caller. The shim
module (`scripts/stdin-shim.wat`, embedded as `SHIM_WASM`) imports the
guest memory, exports it as `memory` and forwards; the override calls the
shim's export. A full build compiles the shim once per engine; a
runtime-only build has no compiler and loads
`priv/shims/<platform>-<plain|fuel>.cwasm`. The shim also exports an
`fd_read` forwarder, no longer used; it stays so the precompiled shims need
not be rebuilt.

Output is push: the custom stdout/stderr callback (`stream_write`) and
`erlang.send` deliver one message per write; the mailbox is the buffer.
What a write is depends on the guest's C library: it fully buffers a
stdout it believes is a file, so a `stream` stdout or stderr also shadows
`fd_fdstat_get` and reports a character device without seek and tell
rights (wasi-libc's `isatty` test); musl then line-buffers and every line
is one message. Wasmtime's custom stdout reports no terminal to WASI 0.2
either, and there is no preview 1 function to shadow there, so a
component's streamed stdout is buffered by its C library.

## Pre-initialization

`preinit/3` is Wizer's algorithm, ported to Erlang so the build needs no
Rust and the runtime-only library can load the result. Wizer drives
Wasmtime's Rust `Store`; ours are C API stores, which it cannot reach.

1. `wasmtime_preinit:parse/1` reads the sections it rewrites (types,
   imports, tables, memories, globals, exports, data) and copies every
   other section byte for byte, the code and debug info included.
2. `instrument/1` exports each defined memory, mutable global and table as
   `__wasmtime_preinit_<kind>_<index>`. Nothing may be imported (refused at
   parse), so defined indices start at 0.
3. The instrumented module is compiled and instantiated with the caller's
   options; the tables' fingerprints (`preinit_table`: size and each
   funcref's identity) are taken; the init calls run; the fingerprints are
   compared, since a snapshot does not carry tables.
4. `preinit_memory` scans each memory for non-zero ranges per page, merges
   gaps up to `MERGE_GAP` bytes and caps the count at `MAX_SEGMENTS` by
   merging the smallest gaps (Wizer's numbers). `preinit_global` returns
   each global's bits, so a NaN payload survives.
5. `rewrite/3` sets the memories' minimum sizes and the mutable globals'
   initial values, turns old active data segments into empty passive ones
   (indices stay put), appends the snapshot as active segments, drops the
   start section and the removed exports, and adjusts the data count.

`dense/1` then fills zero gaps: Wasmtime maps a memory image only when the
segments cover half the initialized span or the span is under 16 MB
(`try_static_init` in wasmtime-environ; the C API cannot change that size),
and copies every segment at each instantiation otherwise. `?ALWAYS_DENSE`
mirrors Wasmtime's default; if a Wasmtime upgrade changes the rule, change
`dense/1` with it and check `sparse_memory_is_dense` in the tests.

`snapshot/2` on a live instance is the same passes split in two
(`prepare/2`, `capture/4` in `wasmtime_preinit.erl`): an instance made with
`snapshotable => true` is an instance of the instrumented module, which the
module cache keeps with the source bytes; the capture reads it and compiles
the rewritten module. The table fingerprints are taken when the instance is
made, so the rule is the same: tables as the element segments left them.

Where the image comes from, and how a pool slot is reset, differs by
platform; [preinit](preinit.md) has the table.

## What can still stop the node

A NIF runs in the VM's address space. What remains after the guards above:

| Cause | Why it is not caught |
|---|---|
| A panic in Wasmtime | the C API is built with `panic = abort`; a Rust panic cannot unwind into C |
| Host memory exhausted inside Wasmtime (compiling a large module, creating a store) | Rust aborts on a failed allocation |
| A C API call that aborts on an input it does not support | `wasm_valtype_kind` is never called, stream and future types are refused before conversion, and a GC reference from another instance is refused before the call (Wasmtime aborts on it); new calls must be checked for the same |
| A memory-safety bug in the NIF | the ASan run (CONTRIBUTING.md) is the guard |
| The pool's address space taken by something else between `pool_fits` and `Engine::new` | the probe and the reservation are two calls |

Everything a guest can do is an error term: traps, out-of-bounds access,
running past `memory_limit` or a pool slot, exhausting fuel or a deadline,
a failed host function. A process that must survive the first three rows
too needs the instances in another OS process; see [features](features.md),
"Deferred".

## Build pipeline

`scripts/fetch-wasmtime.sh` resolves the C API in this order: an explicit
`WASMTIME_C_API_DIR`; a cached archive; a download from this repo's
release checked against `scripts/*.sha256`; a source build. A function a
patch adds is declared weak and tested before use, so an unpatched library
links (`sockets_available`, `limits_available`, `pagemap_scan`). The build
script resets the cloned Wasmtime tree before applying the patches, since a
patch that is already applied cannot be told apart once two touch the same
lines. `scripts/build-nif.sh` probes what the
library can do (`NIF_HAVE_COMPILER`, `_WAT`, `_WASI`, by `nm` or a link
test, cross-checked with `conf.h`), records the platform in
`priv/wasmtime_platform`, and rebuilds only when the stamp file
(`_build/wasmtime_nif.stamp`, the library path and flags) changed.

Decisions and their reasons:

| Decision | Reason |
|---|---|
| Download at build time, not in the hex package | hex caps a package at 8 MB; the full C API is 15 MB |
| Full library linked statically, runtime library shared | a static runtime build's LTO objects made an 8 MB NIF against 4 MB shared (measured before component async, which with WASI 0.3 brings the shared library to 6.6 MB) |
| Wasmtime's `min/` archives are not used | no WASI, no GC: they cannot load what the full build compiles |
| FreeBSD full library comes from this repo's release | Wasmtime publishes none |
| musl archives built with rustup targets and a `zig cc` wrapper | Alpine containers do not run on arm64 runners and Alpine's cargo is too old; the wrapper drops `--target=`, maps `-lgcc_s` to `-lunwind`, drops the Cortex-A53 erratum flag |
| `concurrency_support` off in every engine | the runtime library has no component model; the tunable is recorded in `.cwasm` files |
| Stdin shim compiled by the Wasmtime CLI | the C API has no precompile entry point, `module_new` refuses a foreign target, and each archive carries one Cranelift backend |
| Shims compiled with every proposal off and an explicit target | features are checked as a subset, ISA flags become baseline for the platform |
| Erlang never waits inside a NIF | one OS thread per instance, requests queued, results as messages; schedulers stay free |
| Raw value path kept next to the typed one | v128 needs raw, references need typed |
| Pre-initialization in Erlang, not the `wizer` crate | no Rust in the build; Wizer drives Rust stores the C API does not expose |
| Tables compared at snapshot time instead of an instruction scan | the scan needs a full code decoder; the comparison catches what matters for the snapshot |
| No out-of-process mode | a pipe crossing per call and host call would cost more than the request budget, and a crash would still lose every instance in the port |

## Cooperative core fibers

`start_fiber/3,4`, `resume_fiber/3,4` and `drop_fiber/2` run core exports on
Wasmtime's `StoreFiber` (`scripts/wasmtime-patches/0012-*`, `c_src/nif_fiber.c`).
Only one fiber executes on the store's worker thread at a time. When a raw host
function returns `{suspend, Payload}`, `host_exchange_ex` unlocks `inst->mu`
and calls `wasmtime_core_fiber_suspend`, which saves `CallThreadState` TLS,
`stack_limit`, `async_guard_range`, MPK and the executor into the suspended
`StoreFiber` and returns control to the worker thread, leaving the store idle.

Rules a change must keep:

- `inst->mu` is unlocked before `wasmtime_core_fiber_suspend` and re-locked
  after it returns, so memory access and fiber drop never deadlock.
- Dropping a fiber (`drop_fiber/2`) or stopping an instance (`worker_main`
  exit, `instance_dtor` and `Store::run_manual_drop_routines`) disposes every
  suspended fiber by resuming it with an error; `host_outcome` returns an
  uncatchable trap (`HOST_FIBER_ABORT`) without setting `host.failed` or
  trapping the store, unwinding every Wasm and Rust frame cleanly before the
  `FiberStack` is returned to the allocator.
- Fiber entry points and suspending host callbacks use the raw ABI
  (`wasmtime_val_raw_t`), avoiding `RootScope` LIFO interleaving across
  suspended fibers.

## Numbers

| Value | Where | Why | If you change it |
|---|---|---|---|
| 4 MB thread stack | `nif_instantiate` | Wasmtime runs the guest on the native stack (`max_wasm_stack` 512 KB) with our callbacks above it; macOS threads default to 512 KB | smaller: stack overflow inside deep guests on macOS; larger: address space only, not resident |
| 10 ms epoch tick | `EPOCH_TICK_NS` | how often a running guest's epoch callback runs; `stop_current` bumps the epoch itself, so it no longer bounds interrupt latency | the cost of the callback in long guests |
| 16 linkers per module | `MAX_LINKERS` | a module sees a handful of import shapes; the cap bounds what a caller varying its imports can make the module hold | more instances build a private linker (about 80 us) |
| 10,000,000 units plus the memory limit, initialization fuel | `INIT_FUEL`, `give_init_fuel` in `nif_instantiate.c` | copying data costs about one unit per byte and cannot exceed the memory; the rest covers initializers and a short start section, and ends a looping one | metered modules that fail to instantiate with `out_of_fuel`, or how long a looping start section runs |
| 20 us host reply spin | `HOST_SPIN_NS` | a reply from an idle process comes back in 2 to 3 us; sleeping on the condition variable costs a wake-up of several | CPU burnt when the host fun is slow |
| 10,000 pooled instances, 4 GB per slot | `POOL_MAX_INSTANCES`, `POOL_MAX_MEMORY` in `nif_engine.c`, the same in `wasmtime_options.erl` | a slot may not exceed Wasmtime's 4 GB memory reservation; 10,000 slots reserve about 40 TB of address space | aborts in `Engine::new` if the C and Erlang checks drift |
| 10,000 snapshot segments, merged across 4-byte gaps | `MAX_SEGMENTS`, `MERGE_GAP` in `nif_preinit.c` | Wizer's values: a segment costs about 4 bytes to encode, and Wasmtime handles tens of thousands slowly | the size of pre-initialized modules |
| 100,000 pooled core instances and tables | `POOL_MAX_SLOTS` in `nif_engine.c`, the same in `wasmtime_options.erl` | a component takes several core instances and tables per instance; a slot costs about 3 MB (with its call stack) and 160 KB of address space | aborts in `Engine::new` if the C and Erlang checks drift |
| 16 MB always-dense span | `?ALWAYS_DENSE` in `wasmtime_preinit.erl` | Wasmtime's `memory_guaranteed_dense_image_size` default | whether a snapshot is mapped or copied at each instantiation |
| 256 cached modules | `?DEFAULT_MAX_RESIDENT` in `wasmtime_module_cache.erl`, `max_resident_modules` in the application environment | compiled code stays mapped while the cache holds it; a bound turns a loader that never unloads into an error | `cache_full` sooner or later |
| 8 cleanups at once, 256 waiting, 30 s each | `?DEFAULTS` in `wasmtime_worker_reaper.erl`, `reaper_options` | erlang_wasm's | how much cleanup work a node holds before refusing requests |
| 30 s artifact load, 60 s capture, 1 MiB result | `?ARTIFACT_TIMEOUT`, `?CAPTURE_TIMEOUT`, `?WORKER_LIMITS` in `wasmtime_script_worker.erl` | bounds a hanging `artifact/1` callback at worker startup, plus erlang_wasm's capture and result defaults | which adapters and runtimes can start, and how large a result may be |
| Script worker limits: 5 s, 1 MiB output and request, 8 MiB and 64 staged files; 500 ms kill grace | `?WORKER_LIMITS`, `?KILL_GRACE` in `wasmtime_script_worker.erl` | erlang_wasm's defaults, so a request sized for one runtime fits the other; the grace is how long the worker waits past the deadline for the runner, which interrupts the guest itself, before killing it | what a tenant's request may cost |
| 5 s worker timeout, 1 s kill grace | `?DEFAULT_TIMEOUT`, `?KILL_GRACE` in `wasmtime_instance_worker.erl` | erlang_wasm's default; the grace is how long a caller waits past the deadline for a worker stuck in its own host function before killing it | when a request without a deadline of its own is interrupted |
| 32 engines | `MAX_ENGINES` | engines are never freed; a bound turns a leak into an error | `too_many_configurations` sooner or later |
| 32 values | `MAX_VALS` | stack arrays for arguments and results | signatures wider than this are `unsupported_type` |
| 30 s host timeout | `DEFAULT_HOST_TIMEOUT` | a guest parked forever behind a dead handler would pin its thread | how long a slow host fun may take before the guest traps |
| 16 MB inbox, 16 MB per captured stream | `DEFAULT_INBOX_LIMIT`, `DEFAULT_OUTPUT_LIMIT` | bound what a guest or a sender can queue without anyone reading | `inbox_full` and the dropped counters |
| Listener: 60 s per request, 8 MiB body, 256 connections, 100 requests each | `?REQUEST_TIMEOUT` and the rest in `wasmtime_http_listener.erl` | the first two are erlang_wasm's; a connection may hold an instance, which is a thread, and a body | how much a client population can hold of the node |
| Listener: 8 KiB request and field lines, 64 KiB head, 100 fields, 4 KiB chunk line, 4 empty lines | `wasmtime_http1.erl` | RFC 9112 asks for 8000 octets of request line; the rest bounds what one request makes the node keep | which clients are refused with 414 or 431 |
| 8 MiB HTTP body | `?DEFAULT_HTTP_BODY_LIMIT` in `wasmtime_wasi_opts.erl` | erlang_wasm's bound on a request's body and a response's, so a guest meets the same one on both | the largest download or upload without `http_max_body_bytes` |
| 256 MB memory limit | `DEFAULT_MEMORY_LIMIT` | a guest is isolated by default; growing past this traps | the memory a guest may claim |
| 10 instances, 100 tables, 10 M elements | limits in `nif_options/3` | store limiter defaults matching Wasmtime's own | resource caps per store |
| 128 fibers per store | `max_fibers_opt` in `src/wasmtime.erl`, `wasmtime_store_set_max_fibers` | each live fiber holds a 2 MB guard-paged native stack (lazily committed); the cap bounds virtual address space per instance | `fiber_limit` sooner or later |
| 64 WIT type nesting depth | `DESCRIBE_MAX_DEPTH` in `c_src/nif_component.c` | bounds recursion when walking component types in `component_describe` | `type_too_deep` on deeper types |
| 256 MiB stored / 1 GiB inflated snapshot, 512 MiB file store cap | `?SNAP_MAX_STORED`, `?SNAP_MAX_INFLATED` in `src/wasmtime.erl`; `?DEFAULT_MAX_BYTES` in `src/wasmtime_snapshot_storage_file.erl` | bounds decompression and disk usage on snapshot decode and persistent storage | `snapshot_too_large` or earlier LRU eviction |
