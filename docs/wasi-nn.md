# wasi:nn

`wasi:nn` lets a component ask the host to run a machine-learning model. The
component holds no model and no engine: it names a model, hands over input
tensors and gets output tensors back, and the host runs the model natively.
Read this page when your component imports `wasi:nn`, or when you write the
module that connects an inference engine.

There is no inference engine here. You give a **backend**: an Erlang module
with the `wasmtime_wasi_nn` behaviour that calls your engine. The module is
erlang_wasm's `wasi_nn` under another name.

The interface is a release candidate upstream (`0.2.0-rc-2024-10-28`), so the
callbacks and the `nn` option may change with it.

## Run a command that uses a model

```erlang
Grant = #{backend => my_nn,
          models => [~"default"],
          backend_opts => #{}},
{ok, #{stdout := Out}} =
    wasmtime_wasi_preview2:run_command(Bin, ~"a prompt", #{nn => Grant}).
```

| key | what it is | left out |
|---|---|---|
| `backend` | your module | required |
| `models` | the names this guest may pass to `load-by-name` | required |
| `encodings` | the formats this guest may bring as bytes, with `load` | none: `load` is refused |
| `max_tensor_bytes` | how many bytes of tensors the host holds for this guest | 16 MiB |
| `backend_opts` | any term, handed to your backend | `undefined` |

A name outside `models` answers `not-found`, as a name your backend does not
know does, so a guest cannot find out which models you have. `encodings` is a
grant of its own because a model the guest brings is a file a native engine
parses: `openvino`, `onnx`, `tensorflow`, `pytorch`, `tensorflowlite`,
`ggml` or `autodetect`.

Without `nn`, a component that imports `wasi:nn` is refused.

## Call a component yourself

Merge the imports, make room for the tensors, and destroy the instance with
the closer so what the guest did not drop is freed:

```erlang
Imports = wasmtime_wasi_nn:imports(Grant),
{ok, I} = wasmtime_component:instantiate(Bin, Imports, #{
    wasi => #{},
    transfer_limit => 1024 * 1024 * 1024
}),
{ok, Result} = wasmtime:call(I, ~"run", [~"default", Input]),
ok = wasmtime_component:destroy(I, fun wasmtime_wasi_nn:close_resource/1).
```

A tensor the guest hands over counts about 32 bytes per byte against
`transfer_limit`, 128 MiB by default, so a tensor over about 4 MiB needs a
larger one, which takes a library with this project's patches (`features/0`,
`wasi_limits`). `run_command/3` then sets it from `max_tensor_bytes`.
Crossing costs memory in proportion while the call runs.

## Write a backend

Four functions, and a fifth if it loads a model from bytes. This one answers
its input unchanged:

```erlang
-module(my_nn).
-behaviour(wasmtime_wasi_nn).
-export([load_by_name/2, init_execution_context/1, compute/2, close/1]).

load_by_name(Name, _BackendOpts) ->
    {ok, #{model => Name}}.

init_execution_context(Graph) ->
    {ok, Graph}.

compute(_Context, [{_Name, #{data := Data}} | _]) ->
    {ok, [{~"output", #{dimensions => [byte_size(Data)], type => u8, data => Data}}]};
compute(_Context, []) ->
    {error, {invalid_argument, ~"no input"}}.

close(_GraphOrContext) ->
    ok.
```

| callback | called when | answer |
|---|---|---|
| `load_by_name(Name, BackendOpts)` | the guest loads a granted name | `{ok, Graph}` |
| `load(Parts, Encoding, Target, BackendOpts)`, optional | the guest brings a model in a granted format | `{ok, Graph}` |
| `init_execution_context(Graph)` | the guest starts a session | `{ok, Context}` |
| `compute(Context, Inputs)` | the guest runs the model | `{ok, Outputs}` |
| `close({graph, Graph})`, `close({context, Context})` | the guest drops it, or its instance is destroyed | `ok` |

`Inputs` and `Outputs` are lists of `{Name, Tensor}`, a tensor being
`#{dimensions => [N], type => Type, data => Binary}` with `Type` one of
`fp16`, `fp32`, `fp64`, `bf16`, `u8`, `i32` or `i64`. The length of `data`
should be the product of the dimensions times the element size; the host does
not check, because guests that send text commonly give dimensions `[1]`.
`wasmtime_wasi_nn:check_tensor/1` checks it for you.

On failure answer `{error, {Code, Message}}`, `Message` a UTF-8 binary of at
most 1024 bytes and `Code` one of `invalid_argument`, `invalid_encoding`,
`timeout`, `runtime_error`, `unsupported_operation`, `too_large`,
`not_found`, `security` or `unknown`. A callback that raises, or answers
another shape, gives the guest a `runtime-error`.

## Limits

- All the live tensors of one process may hold `max_tensor_bytes` together.
  Over it, creating a tensor traps with `nn_tensor_limit_reached`, and a
  `compute` whose outputs do not fit answers `too-large`.
- A model brought with `load` passes through the guest's memory, so
  `memory_limit` bounds it.
- `resource_limit` bounds the live graphs, contexts, tensors and errors.
- `compute` blocks the instance until your backend answers, within the
  instance's `host_timeout` (30 s by default). `fuel` does not count it.
- A guest that uses a handle it dropped, or a handle of another type, traps:
  Wasmtime checks handles before the host sees them. erlang_wasm answers
  `invalid-argument` there.
