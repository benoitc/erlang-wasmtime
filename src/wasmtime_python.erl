-module(wasmtime_python).
-moduledoc """
Run Python from an image of an already-started interpreter: erlang_wasm's
`wasm_python`.

The tenant contract is `wasmtime_python_command`'s, `main(context)` with JSON
in and out. CPython starts once when the worker starts, and every request
restores that point.

```erlang
{ok, W} = wasmtime_script_worker:start_link(wasmtime_python, #{
    path => "py_reactor.wasm",
    lib => "py_reactor_lib",
    capture_timeout => 120_000,
    limits => wasmtime_python:limits()
}),
{ok, #{result := #{~"answer" := 42}}} =
    wasmtime_script_worker:run(W, ~"def main(c):\n    return {'answer': c['value'] + 1}\n",
        #{~"value" => 41}).
```

`path` names the reactor and `lib` its standard library, preopened read-only
at `/lib`; `scripts/build-python-reactor.sh` builds both.

With `entry`, code that does not change between requests runs once, at the
capture, and hands `worker.set_entry` the callable to run: a request without
`source` calls it with its context, compiling nothing. A worker whose entry
does not set one does not start.

The image holds CPython's hash seed, drawn at start-up, so every restored
request shares it. The `erlang_wasmtime` application must be started.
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

-define(DEFAULT_SOURCE, ~"def main(context):\n    return context\n").
-define(VERSION, ~"py-reactor-2").

-doc "The limits CPython needs, to give `start_link/2` as `limits`.".
-spec limits() -> map().
limits() ->
    #{
        timeout => 120_000,
        fuel => infinity,
        max_memory_pages => 8192,
        max_host_calls => 10_000_000,
        max_heap_words => 16 * 1024 * 1024
    }.

defaults(_Limits) -> #{runner_min_heap_words => 1_000_000}.

artifact(#{lib := Lib} = Opts) ->
    Entry = maps:get(entry, Opts, undefined),
    case {filelib:is_dir(Lib), Entry =:= undefined orelse is_binary(Entry)} of
        {false, _} ->
            fail(~"the standard library is not there", #{lib => unicode:characters_to_binary(Lib)});
        {_, false} ->
            fail(~"`entry` is not a binary", #{entry => Entry});
        _ ->
            maybe
                {ok, Artifact} ?= wasmtime_reactor:artifact(Opts, ~"a CPython reactor"),
                {ok, Artifact#{lib => unicode:characters_to_binary(Lib), entry => Entry}}
            end
    end;
artifact(_) ->
    fail(~"no `lib` with the standard library", #{}).

fail(Message, Ctx) ->
    {error, wasmtime_worker_error:adapter(adapter_failure, Message, Ctx)}.

requirements(Request, Artifact) when is_map(Request) ->
    Context = wasmtime_script_v1:encode_context(maps:get(context, Request, #{})),
    {Staged, Count} =
        case mode(Request, Artifact) of
            call ->
                {0, 0};
            handle ->
                Source = maps:get(source, Request, ?DEFAULT_SOURCE),
                {byte_size(Source) + byte_size(Context), 2}
        end,
    {ok, #{
        min_timeout => 10_000,
        min_memory_pages => 1024,
        request_bytes => max(Staged, byte_size(Context)),
        staged_bytes => Staged,
        staged_files => Count,
        %% kept when nothing is staged: the image's libc numbered its
        %% preopens at capture, `/` then `/lib`
        mounts => wasmtime_reactor:mounts()
    }};
requirements(_, _) ->
    fail(~"request is not a map", #{}).

%% A worker with an entry calls it for a request without source of its own.
mode(Request, #{entry := Entry}) when is_binary(Entry), not is_map_key(source, Request) ->
    call;
mode(_, _) ->
    handle.

prepare(Request, #{module := Module, lib := Lib} = Artifact, #{stage := Stage} = Env) ->
    Context = wasmtime_script_v1:encode_context(maps:get(context, Request, #{})),
    #{mounts := #{ro := #{host_dir := Dir}}, channels := #{result := Result}} = Env,
    Set = bindings(Dir, Lib, wasmtime_reactor:result_import(Result), Context),
    case mode(Request, Artifact) of
        call ->
            {ok, wasmtime_reactor:spec(Module, Set, ~"call"), #{}};
        handle ->
            Files = wasmtime_reactor:files(~"main.py", Request, ?DEFAULT_SOURCE),
            case wasmtime_script_v1:stage_all(Stage, Files) of
                {error, Error} -> {error, Error, #{}};
                ok -> {ok, wasmtime_reactor:spec(Module, Set, ~"handle"), #{}}
            end
    end.

%% The context comes to the guest through imports, in both modes, so it may be
%% as large as `max_request_bytes` allows.
bindings(Dir, Lib, ResultImport, Context) ->
    Size = byte_size(Context),
    Read = fun(Ctx, [Ptr, Len]) ->
        N = max(0, min(Len, Size)),
        case wasmtime:write_memory(Ctx, Ptr band 16#FFFFFFFF, binary_part(Context, 0, N)) of
            ok -> {ok, [N]};
            {error, _} -> {ok, [-1]}
        end
    end,
    {
        #{
            {~"worker", ~"result"} => ResultImport,
            {~"worker", ~"context_size"} => fun(_, []) -> {ok, [Size]} end,
            {~"worker", ~"context"} => Read
        },
        wasmtime_reactor:wasi(~"python", [{~"/", Dir, read}, {~"/lib", Lib, read}])
    }.

decode(Result, _State) ->
    wasmtime_script_v1:channel_outcome(Result, ~"the interpreter exited").

cleanup(_State) -> ok.

capabilities(_Artifact) -> wasmtime_reactor:capabilities(?VERSION).

%% An entry is in the image, so in the version too: workers with different
%% entries never share one. It runs as /main.py in the trusted capture, from a
%% directory of this user's named by its hash.
snapshot_capability(#{module := Module, lib := Lib, entry := Entry}) ->
    Quiet = wasmtime_reactor:discard(),
    case Entry of
        undefined ->
            Set = bindings(wasmtime_reactor:init_dir(~"python"), Lib, Quiet, ~"null"),
            wasmtime_reactor:snapshot_cap(?VERSION, Module, Set);
        _ ->
            Hash = binary:encode_hex(crypto:hash(sha256, Entry), lowercase),
            Dir = wasmtime_reactor:init_dir(<<"python-entry-", Hash/binary>>),
            ok = put_file(filename:join(Dir, "main.py"), Entry),
            ok = put_file(filename:join(Dir, "context.json"), ~"null"),
            Set = bindings(Dir, Lib, Quiet, ~"null"),
            Cap = wasmtime_reactor:snapshot_cap(
                <<?VERSION/binary, "+entry-", Hash/binary>>, Module, Set
            ),
            #{init := Init, validate := Validate} = Cap,
            Cap#{
                init := Init ++ [{call, ~"handle", []}],
                validate := fun(Inst) -> entry_set(Inst, Validate(Inst)) end
            }
    end.

entry_set(Inst, ok) ->
    case wasmtime:call(Inst, ~"has_entry", []) of
        {ok, [1]} -> ok;
        {ok, _} -> fail(~"the entry did not call worker.set_entry", #{});
        {error, Error} -> {error, wasmtime_worker_error:runtime(Error)}
    end;
entry_set(_, Error) ->
    Error.

put_file(Path, Bytes) ->
    Temporary = iolist_to_binary([Path, $., integer_to_list(erlang:unique_integer([positive]))]),
    ok = file:write_file(Temporary, Bytes),
    file:rename(Temporary, Path).

conformance_fixtures(_Artifact) ->
    #{
        base => #{
            echo => #{
                source => ~"def main(c):\n    return {'answer': c['value'] + 1}\n",
                context => #{~"value" => 41}
            },
            failure => #{source => ~"def main(c):\n    raise ValueError('boom')\n"},
            runaway => #{source => ~"def main(c):\n    while True:\n        pass\n"},
            state_change => #{
                source => ~"n = 0\ndef main(c):\n    global n\n    n += 1\n    return {'n': n}\n"
            }
        },
        by_capability => #{}
    }.

classify(Result, _State) -> wasmtime_reactor:classify(Result).
