# Wasmtime patches

Applied by `scripts/build-wasmtime.sh` to every source build, so the
archives this project publishes (`.github/workflows/wasmtime-runtime.yml`)
carry them. On a Wasmtime bump, check each still applies and whether
upstream made it unnecessary.

- `0001-c-api-pagemap-scan.patch`: a C API setter for
  `PoolingAllocationConfig::pagemap_scan`, which Wasmtime leaves off and
  the C API does not expose. With it, a freed pool slot is reset by
  restoring only the pages the guest wrote (Linux 6.7+).
- `0002-c-api-wasi-sockets.patch`: C API switches for
  `WasiCtxBuilder::allow_tcp` and `allow_udp`, both off by default. Without
  them `wasi_config_inherit_network` gives a guest no socket
  (bytecodealliance/wasmtime#15388).

- `0003-c-api-blocking-component-calls.patch`: instantiate, call and resource
  drop that run Wasmtime's async path to completion on the calling thread,
  inside Tokio, and that another thread can cancel. The C API's own
  `wasmtime_call_future_poll` polls with no waker and outside Tokio, where a
  WASI timer panics.

- `0004-c-api-wasi-0-3.patch`: the C API links only the WASI 0.2 hosts. Adds
  the 0.3 ones, `wasi:http` included, and builds `wasmtime-wasi` and
  `wasmtime-wasi-http` with their `p3` features.

- `0005-c-api-wasi-limits-and-rules.patch`: address rules for
  `wasi:sockets` and for outgoing `wasi:http` (which connects to the address
  it checked), the initial directory, and the store's limits on WASI
  resources, copied data, header size and HTTP bodies. The one patch that
  changes more than the C API: `wasmtime-wasi-http` gains the filtered send.

- `0006-c-api-wasi-http-serve.patch`: one request given to a `wasi:http`
  handler, WASI 0.3 or 0.2, its response handed to callbacks as the guest
  makes it. A request an address rule refuses now fails with
  `HTTP-request-denied`.

- `0007-c-api-wasi-http-transport.patch`: outgoing `wasi:http` requests
  handed to the embedder, answered later from any thread, and a switch that
  refuses host names. A name that does not resolve is now `DNS-error`.

- `0008-c-api-component-streams.patch`: a call that takes and returns streams
  and futures as whole values, of booleans, numbers, chars and strings, with a
  limit on what comes back. Makes Wasmtime's deadlock-detecting event loop
  public, so the C API can run on it.

- `0009-c-api-component-channels.patch`: result streams and futures read by
  the embedder while the guest writes them, one chunk at a time. Adds to
  Wasmtime an event loop run that returns, leaving the store usable, when only
  the embedder can make it progress. A wait says whether any task is left.

- `0010-c-api-component-host-streams.patch`: host functions with stream or
  future parameters and results, and channels the embedder writes.

- `0011-c-api-memory-hook.patch`: callbacks that approve each growth of a
  store's linear memories, beside the C API's fixed limits.

- `0012-c-api-core-fibers.patch`: cooperative core-module fibers on a single
  store, backed by Wasmtime's own `StoreFiber` (`wasmtime_fiber`), with
  per-store fiber limits and clean unwind on drop.

Wasmtime 51 continues the reset scan past a full result buffer itself, which
a second patch did for 48.

Measured with CPython on a GitHub x86_64 runner, on Wasmtime 48 with both
patches: request total 2.17 ms against 3.26 ms (`keep_resident => 0`) or
4.49 ms (64 MB, first patch only); see `docs/preinit.md`.
