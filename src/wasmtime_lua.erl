-module(wasmtime_lua).
-moduledoc """
Run Lua from an image of an already-started interpreter: erlang_wasm's
`wasm_lua`.

A script defines `main(context)`; the context and the result cross as JSON.

```erlang
{ok, W} = wasmtime_script_worker:start_link(wasmtime_lua, #{path => "lua_reactor.wasm"}),
{ok, #{result := #{~"answer" := 42}}} =
    wasmtime_script_worker:run(W, ~"function main(c) return {answer = c.value + 1} end",
        #{~"value" => 41}).
```

`path` names the reactor, built by `scripts/build-lua-reactor.sh`. Lua's
standard library is inside it, so the request's read-only directory, with the
source and context, is the only one. The result comes back through the
`worker.result` import. The `erlang_wasmtime` application must be started.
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
-export([limits/0]).

-define(DEFAULT_SOURCE, ~"function main(context) return context end").
-define(VERSION, ~"lua-reactor-1").

-doc "The limits Lua needs: none beyond the worker's own.".
-spec limits() -> map().
limits() -> #{}.

defaults(_Limits) -> #{runner_min_heap_words => 200_000}.

artifact(Opts) -> wasmtime_reactor:artifact(Opts, ~"a Lua reactor").

requirements(Request, _Artifact) ->
    wasmtime_reactor:requirements(Request, ?DEFAULT_SOURCE, 250, 16).

prepare(Request, #{module := Module}, #{stage := Stage} = Env) ->
    Files = wasmtime_reactor:files(~"main.lua", Request, ?DEFAULT_SOURCE),
    case wasmtime_script_v1:stage_all(Stage, Files) of
        {error, Error} ->
            {error, Error, #{}};
        ok ->
            {ok,
                wasmtime_reactor:spec(Module, wasmtime_reactor:request_set(~"lua", Env), ~"handle"),
                #{}}
    end.

decode(Result, _State) ->
    wasmtime_script_v1:channel_outcome(Result, ~"the interpreter exited").

cleanup(_State) -> ok.

capabilities(_Artifact) -> wasmtime_reactor:capabilities(?VERSION).

snapshot_capability(#{module := Module}) ->
    wasmtime_reactor:snapshot_cap(?VERSION, Module, wasmtime_reactor:init_set(~"lua", ~"lua")).

conformance_fixtures(_Artifact) ->
    #{
        base => #{
            echo => #{
                source => ~"function main(c) return {answer = c.value + 1} end",
                context => #{~"value" => 41}
            },
            failure => #{source => ~"function main(c) error('boom') end"},
            runaway => #{source => ~"function main(c) while true do end end"},
            state_change => #{source => ~"n = (n or 0) + 1\nfunction main(c) return {n = n} end"}
        },
        by_capability => #{}
    }.

classify(Result, _State) -> wasmtime_reactor:classify(Result).
