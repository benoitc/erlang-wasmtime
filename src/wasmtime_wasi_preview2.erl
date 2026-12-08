-module(wasmtime_wasi_preview2).
-moduledoc """
Run a `wasi:cli/command` component, bytes in and bytes out: erlang_wasm's
`wasi_preview2:run_command`.

```erlang
{ok, Component} = file:read_file("upper.wasm"),
{ok, #{stdout := ~"HELLO", exit_code := 0}} =
    wasmtime_wasi_preview2:run_command(Component, ~"hello").
```

The component may use WASI 0.2 or 0.3. It is given what you name in the
options and nothing else.
""".

-export([run_command/2, run_command/3, run_serve/3]).
%% for wasmtime_http_serve
-export([with_instance/4]).

%% wasmtime_wasi_nn's default, and Wasmtime's own transfer limit
-define(MAX_TENSOR_BYTES, 16 * 1024 * 1024).
-define(TRANSFER_LIMIT, 128 * 1024 * 1024).

-export_type([command_options/0, command_result/0, serve_request/0, serve_result/0]).

-doc """
- `args`, `env`: what the program sees.
- `preopen => Dir` (read-only unless `writable => true`) mounts one directory
  at `/`; `preopens => [{Guest, Dir, Writable}]` names several.
- `network`: `all`, or a grant as the `wasi` option's: sockets, and
  `wasi:http` requests to the addresses its `connect` rules allow, on a
  library that has it.
- `initial_cwd`, `resource_limit`.
- `http_transport`, `http_tls`: as the `wasi` option's.
- `http_max_body_bytes`: the bound on a request's body and a response's,
  8 MiB when left out.
- `nn`: a `t:wasmtime_wasi_nn:grant/0`, giving the component `wasi:nn`; for
  `run_command/3` only. Without it a component importing `wasi:nn` is
  refused. See [wasi:nn](wasi-nn.md).
- `config`: a `t:wasmtime_wasi_config:values/0` map, giving the component
  `wasi:config/store`.
- `timeout`, `fuel`, `max_memory_pages`: the limits of `wasmtime_limits`.
- `compile => true`: do not keep the component in the module cache.

erlang_wasm's `stdout_limit` and `stdin_dir` are refused with
`kind => unsupported_option`.
""".
-type command_options() :: #{
    args => [binary()],
    env => [{binary(), binary()}],
    preopen => file:filename_all(),
    writable => boolean(),
    preopens => [{binary(), file:filename_all(), boolean()}],
    network => all | map(),
    initial_cwd => binary(),
    http_max_body_bytes => pos_integer(),
    resource_limit => non_neg_integer() | infinity,
    http_transport => module(),
    http_tls => list(),
    nn => wasmtime_wasi_nn:grant(),
    config => wasmtime_wasi_config:values(),
    compile => boolean(),
    timeout => timeout(),
    fuel => pos_integer() | infinity,
    max_memory_pages => non_neg_integer() | infinity
}.

-type command_result() ::
    {ok, #{stdout := binary(), stderr := binary(), exit_code := integer()}}
    | {error, no_run_export | wasmtime_error:error()}.

-type serve_request() :: #{
    method := binary(),
    path := binary(),
    scheme => binary(),
    authority => binary(),
    headers => [{binary(), binary()}],
    body => iodata(),
    trailers => [{binary(), binary()}]
}.

-type serve_result() ::
    {ok, 0..65535, [{binary(), binary()}], binary()}
    | {ok, 0..65535, [{binary(), binary()}], binary(), [{binary(), binary()}]}
    | {error, no_incoming_handler | no_response | term()}.

-doc #{equiv => run_command(Component, Stdin, #{})}.
-spec run_command(binary() | wasmtime_component:prepared(), binary()) -> command_result().
run_command(Component, Stdin) -> run_command(Component, Stdin, #{}).

-doc """
Run the component with `Stdin` on its standard input and answer what it wrote
and its exit status. WASI 0.2 reports success or failure only, so a failing
program's status is 1.
""".
-spec run_command(binary() | wasmtime_component:prepared(), binary(), command_options()) ->
    command_result().
run_command(Component, Stdin, Options) when is_binary(Stdin), is_map(Options) ->
    Captured = fun(Wasi) ->
        Wasi#{stdin => {binary, Stdin}, stdout => capture, stderr => capture}
    end,
    {Imports, Limits} = nn(Options),
    with_instance(Component, maps:remove(nn, Options), Captured, Imports, Limits, fun(_, Inst) ->
        Result = wasmtime:run(Inst),
        {ok, {Out, Err, _Dropped}} = wasmtime:read_output(Inst),
        outcome(Result, #{stdout => Out, stderr => Err})
    end).

-doc """
Give the component one request through its `wasi:http` handler, and answer the
response: `{ok, Status, Headers, Body}`, with the trailers as a fifth element
when a WASI 0.3 handler sets some. Each call instantiates the component and
destroys the instance.

`Request` has `method` and `path`, and may have `scheme` (`~"http"`),
`authority` (`~"localhost"`), `headers`, `body` and `trailers`. `Options` are
those of `run_command/3`; without `network` the handler's own requests are
refused. `http_max_body_bytes` also bounds the response body, 8 MiB when left
out.

`{error, no_incoming_handler}` when the component exports no handler,
`{error, no_response}` when it returns, or a 0.2 one traps, without a
response, and `{error, {Code, Payload}}` for a `wasi:http` error code. A
library without this project's patches (`wasmtime:features/0`,
`wasi_http_serve`) answers `kind => unavailable`.
""".
-spec run_serve(
    binary() | wasmtime_component:prepared(), serve_request(), command_options()
) -> serve_result().
run_serve(Component, Request, Options) when is_map(Request), is_map(Options) ->
    wasmtime_http_serve:run(Component, Request, Options).

%% Check the options of a run, instantiate the component with the WASI they
%% describe, as Adjust leaves it, call Use, and destroy the instance.
-doc false.
-spec with_instance(
    binary() | wasmtime_component:prepared(),
    map(),
    fun((map()) -> map()),
    fun((wasmtime:module_ref(), wasmtime:instance()) -> Result)
) -> Result | wasmtime:error().
with_instance(Component, Options, Adjust, Use) ->
    with_instance(Component, Options, Adjust, #{}, #{}, Use).

with_instance(Component, Options0, Adjust, Imports0, Extra, Use) ->
    {ConfigImports, Options} = config_imports(Options0),
    Imports = maps:merge(ConfigImports, Imports0),
    Known =
        [args, env, preopen, writable, preopens, network, initial_cwd, compile] ++
            [http_max_body_bytes, http_transport, http_tls],
    Limits = [timeout, fuel, max_memory_pages, resource_limit],
    case maps:keys(maps:without(Known ++ Limits, Options)) of
        [] ->
            Wasi = Adjust(wasi(Options)),
            Opts = maps:merge(Extra, (maps:with(Limits, Options))#{wasi => Wasi}),
            instantiated(Component, Options, Imports, Opts, Use);
        Keys ->
            unsupported(Keys)
    end.

config_imports(#{config := Values} = Options) ->
    {wasmtime_wasi_config:imports(Values), maps:remove(config, Options)};
config_imports(Options) ->
    {#{}, Options}.

unsupported(Keys) ->
    wasmtime_error:new(link, unsupported_option, ~"this runtime does not support the option", #{
        keys => Keys
    }).

wasi(Options) ->
    Grant = maps:get(network, Options, none),
    (maps:with([initial_cwd, http_max_body_bytes, http_transport, http_tls], Options))#{
        args => maps:get(args, Options, []),
        env => maps:get(env, Options, []),
        dirs => mounts(Options),
        network => Grant,
        http => http(Grant)
    }.

%% The imports of the `nn` grant, and room for its tensors to cross: a list of
%% bytes counts about 32 per byte against `transfer_limit`.
nn(#{nn := Grant}) ->
    Tensors = maps:get(max_tensor_bytes, Grant, ?MAX_TENSOR_BYTES),
    Room =
        case wasmtime:features() of
            #{wasi_limits := true} -> #{transfer_limit => ?TRANSFER_LIMIT + 40 * Tensors};
            %% such a library keeps Wasmtime's own
            #{wasi_limits := false} -> #{}
        end,
    {wasmtime_wasi_nn:imports(Grant), Room};
nn(#{}) ->
    {#{}, #{}}.

%% What the run's host calls keep in this process goes with the instance:
%% each resource made during it that the component did not drop.
closing(Imports, Run) when map_size(Imports) =:= 0 ->
    Run();
closing(_, Run) ->
    Before = wasmtime_component:host_live(),
    try
        Run()
    after
        lists:foreach(fun close/1, wasmtime_component:host_live() -- Before)
    end.

close(Handle) ->
    {ok, Resource} = wasmtime_component:host_get(Handle),
    ok = wasmtime_wasi_nn:close_resource(Resource),
    ok = wasmtime_component:host_drop(Handle).

instantiated(Component, Options, Imports, Opts, Use) ->
    maybe
        {ok, Module} ?= module(Component, Options),
        %% the cache claim goes back however the run ends
        try
            closing(Imports, fun() -> run_once(Module, Imports, Opts, Use) end)
        after
            ok = release(Component, Options, Module)
        end
    end.

run_once(Module, Imports, Opts, Use) ->
    case wasmtime:instantiate(Module, Imports, Opts) of
        {ok, Inst} ->
            try
                Use(Module, Inst)
            after
                ok = wasmtime:destroy(Inst)
            end;
        {error, _} = Error ->
            Error
    end.

outcome(ok, Output) ->
    {ok, Output#{exit_code => 0}};
outcome({error, #{ctx := #{wasi_exit := Code}}}, Output) ->
    {ok, Output#{exit_code => Code}};
outcome({error, #{kind := unknown_export}}, _) ->
    {error, no_run_export};
outcome({error, _} = Error, _) ->
    Error.

%% A network grant covers HTTP too, where the library can send requests.
http(Grant) ->
    case wasmtime:features() of
        #{wasi_http := true} -> Grant;
        #{wasi_http := false} -> none
    end.

mounts(#{preopens := Mounts}) ->
    [{Guest, Dir, access(Writable)} || {Guest, Dir, Writable} <- Mounts];
mounts(#{preopen := Dir} = Options) ->
    [{~"/", Dir, access(maps:get(writable, Options, false))}];
mounts(_) ->
    [].

access(true) -> write;
access(false) -> read.

%% Cached while the application runs, so the same bytes compile once.
module({prepared, Module}, _) ->
    {ok, Module};
module(Bytes, Options) ->
    case cached(Options) of
        true -> wasmtime:load(Bytes);
        false -> wasmtime:compile(Bytes)
    end.

release({prepared, _}, _, _) ->
    ok;
release(_, Options, Module) ->
    case cached(Options) of
        true -> wasmtime:unload(Module);
        false -> ok
    end.

cached(Options) ->
    not maps:get(compile, Options, false) andalso whereis(wasmtime_module_cache) =/= undefined.
