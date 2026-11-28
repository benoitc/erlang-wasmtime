# Hosting scripts

`wasmtime_script_worker` runs scripts your users send you, in JavaScript,
Python or Lua, each request in a fresh sandbox with its own directory, a deadline
and bounded output. You need it when tenants give you source code and not
compiled modules. An adapter tells the worker how to run one language; five
ship with the library and you can write your own. The functions are
erlang_wasm's `wasm_script_worker`.

## Get an interpreter

The interpreters are built by other projects and are not in the package.

| Language | Adapter | File |
|---|---|---|
| JavaScript | `wasmtime_javascript_command` | wasmedge-quickjs `wasmedge_quickjs.wasm`, release v0.5.0-alpha |
| Python | `wasmtime_python_command` | a CPython WASI command with its standard library inside the module |

```sh
curl -fsSLo qjs.wasm \
  https://github.com/second-state/wasmedge-quickjs/releases/download/v0.5.0-alpha/wasmedge_quickjs.wasm
```

## Restore a started interpreter

The adapters above start the interpreter in every request. These start it
once, when the worker starts, take a [snapshot](snapshots.md), and restore it
for each request, which takes a fraction of a millisecond for QuickJS and Lua
and a few milliseconds for CPython:

| Language | Adapter | Files | Built by |
|---|---|---|---|
| JavaScript | `wasmtime_javascript` | `qjs_reactor.wasm` | `scripts/build-quickjs-reactor.sh` |
| Lua | `wasmtime_lua` | `lua_reactor.wasm` | `scripts/build-lua-reactor.sh` |
| Python | `wasmtime_python` | `py_reactor.wasm`, `py_reactor_lib` | `scripts/build-python-reactor.sh` |

The reactors are not in the package: build them with wasi-sdk, from the
sources in `test/fixtures/lang`.

```erlang
{ok, _} = application:ensure_all_started(erlang_wasmtime),
{ok, W} = wasmtime_script_worker:start_link(wasmtime_lua, #{path => "lua_reactor.wasm"}),
{ok, #{result := #{~"answer" := 42}}} =
    wasmtime_script_worker:run(W, ~"function main(c) return {answer = c.value + 1} end", #{
        ~"value" => 41
    }).
```

The script defines `main(context)` as above. Each request starts from the
captured interpreter, so nothing one script does is seen by the next. The
result leaves on a channel of its own, bounded by `max_result_bytes`, apart
from what the script prints.

Workers started with the same adapter and options share one capture. It is
bounded by `capture_timeout`, 60 seconds; CPython needs more, and its own
limits:

```erlang
{ok, P} = wasmtime_script_worker:start_link(wasmtime_python, #{
    path => "py_reactor.wasm",
    lib => "py_reactor_lib",
    capture_timeout => 120_000,
    limits => wasmtime_python:limits()
}).
```

With code that does not change between requests, give CPython an `entry`: it
runs at the capture and hands `worker.set_entry` the function each request
calls, so nothing is compiled per request.

```erlang
Entry = ~"import worker\nworker.set_entry(lambda c: c['value'] + 1)\n",
{ok, E} = wasmtime_script_worker:start_link(wasmtime_python, Opts#{entry => Entry}),
{ok, #{result := 42}} = wasmtime_script_worker:run(E, #{context => #{~"value" => 41}}).
```

With `restore_ahead => true`, the worker restores the next request's
instance while it is idle, so a request does not wait for its restore:

```erlang
{ok, W} = wasmtime_script_worker:start_link(wasmtime_lua, #{
    path => "lua_reactor.wasm", restore_ahead => true
}).
```

The instance is restored into the next request's directory, with what the
request before was made with: the first request, and one an adapter
configures differently, restore as usual. An idle worker holds that instance.

`runner_min_heap_words` and `capture_min_heap_words` give the process of a
request, and of the capture, a heap floor; each adapter has its own default,
and a floor over half of `max_heap_words` is not applied.

## Start a worker and run a script

```erlang
{ok, _} = application:ensure_all_started(erlang_wasmtime),
{ok, W} = wasmtime_script_worker:start_link(wasmtime_javascript_command, #{path => "qjs.wasm"}),
{ok, #{result := #{~"answer" := 42}, stdout := Printed}} =
    wasmtime_script_worker:run(W, ~"export function main(c) { return {answer: c.value + 1}; }", #{
        ~"value" => 41
    }).
```

The script exports `main(context)`. The context and the result are JSON
values. What the script printed is in `stdout` and `stderr`.

Python, with the limits CPython needs:

```erlang
{ok, P} = wasmtime_script_worker:start_link(wasmtime_python_command, #{
    path => "python.wasm",
    limits => #{timeout => 60_000, max_memory_pages => 4096}
}),
{ok, #{result := 42}} = wasmtime_script_worker:run(P, ~"def main(c):\n    return c['value'] + 1\n", #{
    ~"value" => 41
}).
```

## Do not wait for the answer

```erlang
{ok, Ref} = wasmtime_script_worker:submit(W, Source, Context),
case wasmtime_script_worker:await(W, Ref, 100) of
    {error, #{kind := still_running}} -> ok = wasmtime_script_worker:cancel(W, Ref);
    Outcome -> Outcome
end.
```

`await/3`'s timeout bounds your wait, not the request. `cancel/2` is what
stops a script.

## Read a failure

Every failure is `{error, #{class, kind, msg, ctx}}`
(`wasmtime_worker_error`).

| `class` | `kind` | Meaning |
|---|---|---|
| `adapter` | `adapter_failure`, `ctx.code` `exception` | the script raised; the message is in `msg` |
| `adapter` | `adapter_failure`, `ctx.code` `no_entry_point`, `no_result`, `bad_result` | no `main`, or a result that is not JSON |
| `adapter` | `exit` | the interpreter exited with `ctx.code` |
| `worker` | `timeout` | the request ran past `timeout`; the script was interrupted |
| `worker` | `cancelled` | `cancel/2`, or the process that submitted died |
| `worker` | `output_limit` | the script wrote more than `max_output_bytes` |
| `worker` | `result_limit` | the result is larger than `max_result_bytes` |
| `worker` | `insufficient_limit` | the request needs more than the worker's limits; `ctx.limit` names it |
| `worker` | `busy` | the worker is running another request |
| `worker` | `crashed` | the adapter crashed |
| `worker` | `cleanup_saturated` | too many requests are waiting to be cleaned up |
| `runtime` | `runtime_failure` | a trap or a link error; the runtime's error is in `ctx.error` |

## Set the limits

`limits` in the worker's options is merged over these defaults
(`wasmtime_script_worker:default_limits/0`):

| Limit | Default | Bounds |
|---|---:|---|
| `timeout` | 5 s | one request, wall clock; `infinity` to rely on `cancel/2` |
| `max_memory_pages` | 256 | the guest's linear memory, 16 MB |
| `max_output_bytes` | 1 MiB | stdout and stderr, each |
| `max_request_bytes` | 1 MiB | the source and the encoded context |
| `max_staged_bytes` | 8 MiB | the files the adapter stages for the request |
| `max_staged_files` | 64 | how many |
| `max_result_bytes` | 1 MiB | the result of a snapshot adapter |
| `fuel` | none | instructions; the engine must be compiled with `compile => #{fuel => true}` |

An adapter never raises a limit for you: a request that needs more answers
`insufficient_limit`.

## Say where request files go

```erlang
%% sys.config
[{erlang_wasmtime, [{scratch_roots, #{scratch => "/var/lib/myapp/scratch"}}]}].
```

Each request gets a directory `req-...` under the root. Once the request is
answered, whatever its outcome, the adapter's `cleanup/1` runs and the
directory is removed, in the background. Without `scratch_roots` the root is a
directory in the user cache that only this node uses. A worker picks a root
with `root => Name`.

When the application starts, it removes the request directories an earlier
run of the node left in the configured roots, after a crash for instance. So
give each node its own roots, and set `scratch_roots` in production: the
default directory of a run that crashed is never looked at again.

The cleanups are bounded for the whole node:

```erlang
[{erlang_wasmtime, [{reaper_options, #{
    max_cleanup_jobs => 8,       %% at once
    cleanup_queue_len => 256,    %% waiting
    cleanup_timeout => 30_000    %% each, in milliseconds
}}]}].
```

A cleanup past `cleanup_timeout` is killed and its directory removed without
it. When as many requests as `max_cleanup_jobs` and `cleanup_queue_len`
together are running or waiting to be cleaned, `submit` answers
`kind => cleanup_saturated`; try again later.
`wasmtime_script_worker:cleanup_stats/0` shows how close you are, and
`cleanup_requests/0` which requests are waiting and for which worker. Without
the `erlang_wasmtime` application, each worker cleans up before it answers.

## Run several at once

A worker runs one request at a time. Start several over the same engine;
the engine is compiled once.

```erlang
Pool = [element(2, wasmtime_script_worker:start_link(wasmtime_javascript_command, Opts))
        || _ <- lists:seq(1, 8)].
```

## Write an adapter

An adapter is a module with the `wasmtime_worker_adapter` behaviour: it
loads what it runs (`artifact/1`), says what a request needs
(`requirements/2`), stages files and names the calls to make (`prepare/3`),
says what each call's result means (`classify/2`) and turns what happened
into an answer (`decode/2`). `src/wasmtime_javascript_command.erl` is short
and a good start; `test/wasmtime_test_adapter.erl` runs plain exports
without a script.

To start your runtime once, add `snapshot_capability/1`: the module, from
`wasmtime:load/1`, the imports and WASI the capture gets, the calls that start
it, a `validate` fun and a `post_restore` fun. A request whose execution spec
is a `reactor` over that module is restored from the image.
`src/wasmtime_lua.erl` is short and does this. A host function writes a
result with `wasmtime_script_worker:channel_write/2` to `channels.result` of
its environment.

Check your adapter with `wasmtime_adapter_conformance`: a Common Test suite
runs its cases, `base_cases/0` and those your `by_capability` fixtures ask
for, against workers it starts. `test/wasmtime_conformance_SUITE.erl` is a
suite to copy; the module's documentation lists the fixtures.

What differs from an erlang_wasm adapter: WASI is an instantiate option
here, so `prepare/3` and the capture answer `options => #{wasi => ...}`,
without `stdout` and `stderr`, which the worker captures.

## Notes

- A request that returns a constant takes about 7 ms with wasmedge-quickjs
  on an M4 Pro (20 requests in a row, one worker): the engine starts for
  each one.
- The command adapters run the interpreter from its start in every request;
  for a pre-initialized CPython without a worker, see
  [pre-initialization](preinit.md).
- An image of CPython holds its hash seed, so every restored request shares
  it. Start the worker again to change it.
- `compiled => true` is refused: Wasmtime compiles every module.
- The script sees one read-only directory with its source and context, no
  environment, no network, and only the monotonic clock.
- A script that floods its output runs to its deadline; the answer is then
  `timeout`, not `output_limit`. `output_limit` is for a script that ended
  after writing too much.
- The JavaScript bootstrap is written for wasmedge-quickjs, which imports
  WasmEdge's socket functions; the adapter binds them to functions that
  answer `ENOSYS`.
- A writable mount needs `trusted => true` in the worker's options. The
  shipped adapters mount nothing writable.
