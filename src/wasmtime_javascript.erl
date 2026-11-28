-module(wasmtime_javascript).
-moduledoc """
Run JavaScript from an image of an already-started engine: erlang_wasm's
`wasm_javascript`.

The tenant contract is `wasmtime_javascript_command`'s, `main(context)` with
JSON in and out, over a reactor instead of a command: the worker starts
quickjs-ng once, and every request restores that point.

```erlang
{ok, W} = wasmtime_script_worker:start_link(wasmtime_javascript, #{path => "qjs_reactor.wasm"}),
{ok, #{result := #{~"answer" := 42}}} =
    wasmtime_script_worker:run(W,
        ~"export function main(c) { return {answer: c.value + 1}; }", #{~"value" => 41}).
```

`path` names the reactor, built by `scripts/build-quickjs-reactor.sh`. The
source and context are staged into the request's read-only directory, the
script's only one, and the result comes back through the `worker.result`
import, apart from stdout. The guest gets no network and only the monotonic
clock. The `erlang_wasmtime` application must be started.
""".

-behaviour(wasmtime_worker_adapter).

-export([
    artifact/1,
    requirements/2,
    prepare/3,
    decode/2,
    cleanup/1,
    capabilities/1,
    conformance_fixtures/1,
    classify/2,
    snapshot_capability/1,
    defaults/1
]).

-define(DEFAULT_SOURCE, ~"export function main(context) { return context; }").
-define(VERSION, ~"qjs-reactor-1").

%% a request fell from 56 ms to 21 ms with it on erlang_wasm; measured there
defaults(_Limits) -> #{runner_min_heap_words => 200_000}.

artifact(Opts) -> wasmtime_reactor:artifact(Opts, ~"a QuickJS reactor").

requirements(Request, _Artifact) ->
    wasmtime_reactor:requirements(Request, ?DEFAULT_SOURCE, 500, 64).

prepare(Request, #{module := Module}, #{stage := Stage} = Env) ->
    Files = wasmtime_reactor:files(~"main.js", Request, ?DEFAULT_SOURCE),
    case wasmtime_script_v1:stage_all(Stage, Files) of
        {error, Error} ->
            {error, Error, #{}};
        ok ->
            {ok,
                wasmtime_reactor:spec(Module, wasmtime_reactor:request_set(~"qjs", Env), ~"handle"),
                #{}}
    end.

decode(Result, _State) ->
    wasmtime_script_v1:channel_outcome(Result, ~"the engine exited").

cleanup(_State) -> ok.

capabilities(_Artifact) -> wasmtime_reactor:capabilities(?VERSION).

snapshot_capability(#{module := Module}) ->
    wasmtime_reactor:snapshot_cap(?VERSION, Module, wasmtime_reactor:init_set(~"qjs", ~"qjs")).

conformance_fixtures(_Artifact) ->
    #{
        base => #{
            echo => #{
                source => ~"export function main(c) { return {answer: c.value + 1}; }",
                context => #{~"value" => 41}
            },
            failure => #{source => ~"export function main(c) { throw new Error('boom'); }"},
            runaway => #{source => ~"export function main(c) { for (;;) {} }"},
            state_change => #{
                source =>
                    ~"export function main(c) { globalThis.n = (globalThis.n || 0) + 1; return {n: globalThis.n}; }"
            }
        },
        by_capability => #{}
    }.

classify(Result, _State) -> wasmtime_reactor:classify(Result).
