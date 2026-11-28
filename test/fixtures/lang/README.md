# Interpreter reactors

The C sources of the reactors the snapshot adapters run
(`wasmtime_javascript`, `wasmtime_lua`, `wasmtime_python`), from
erlang_wasm. Each exports `_initialize`, `init`, `handle` and `ready`: the
worker runs the first two once, takes a snapshot, and calls `handle` in each
restored instance.

Build one with its script, which needs wasi-sdk 34:

| Reactor | Script | Interpreter | License |
|---|---|---|---|
| `qjs_reactor.wasm` | `scripts/build-quickjs-reactor.sh` | quickjs-ng 0.16.2 | MIT |
| `lua_reactor.wasm` | `scripts/build-lua-reactor.sh` | Lua 5.4.9 | MIT |
| `py_reactor.wasm` and `py_reactor_lib` | `scripts/build-python-reactor.sh` | CPython 3.14 | PSF |

The outputs land here and are not committed, except the QuickJS and Lua ones
in `test/wasmtime_reactor_SUITE_data`. The CPython one is too large: set
`WASMTIME_LANG_DIR` to a directory holding it to run its tests.
