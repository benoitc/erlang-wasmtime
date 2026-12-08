-module(wasmtime_component).
-moduledoc """
erlang_wasm's `wasm_component`: instantiate and call components, and keep the
host resources they use.

```erlang
{ok, Bin} = file:read_file("greeter.wasm"),
{ok, Inst} = wasmtime_component:instantiate(Bin, #{}),
{ok, ~"hello you"} =
    wasmtime_component:call(Inst, ~"greet", {[string], string}, [~"you"]).
```

## Host resources

A component that imports an interface with a `resource` gets handles to
objects the host owns. A host function makes one with `host_new/2` and
returns the handle where the interface says `own<R>`; the guest passes it
back as `borrow<R>` or `own<R>`, and the host function reads it with
`host_get/1`.

```erlang
Imports = #{
    {~"example:kv/store", ~"[constructor]bucket"} => fun(_Inst, [Name]) ->
        {ok, [wasmtime_component:host_new(bucket, #{name => Name, items => []})]}
    end,
    {~"example:kv/store", ~"[method]bucket.put"} => fun(_Inst, [Handle, Item]) ->
        {ok, {bucket, #{items := Items} = B}} = wasmtime_component:host_get(Handle),
        ok = wasmtime_component:host_update(Handle, B#{items := [Item | Items]}),
        {ok, []}
    end
}.
```

The table belongs to the process that serves the host calls: the caller of
`wasmtime:call/3`, or the `host` process. When the guest drops its handle
the entry is removed for you. To be told, put a fun under `{Interface,
~"[resource-drop]<name>"}` in the import map: it gets `[Handle]` and does
the `host_drop/1` itself.

A handle is a positive integer, the resource's representation: the guest
cannot forge or read it.
""".

-export([host_new/2, host_new/3, host_get/1, host_update/2, host_drop/1, host_live/0]).
-export([host_limit/1]).
-export([decode/1, prepare/1, instantiate/1, instantiate/2, instantiate/3]).
-export([call/4, call_async/4, call_async/5, start_async/4, start_async/5, pump/2]).
-export([destroy/1, destroy/2, exports/1, custom_sections/1, describe/1, check/2]).
-export([drop_resource/3, import_fun/2]).

-export_type([prepared/0]).

-doc "A component compiled once, for many instantiations or runs.".
-opaque prepared() :: {prepared, wasmtime:module_ref()}.

-doc """
Compile a component's bytes. erlang_wasm's `wasm_component:decode/1`: what it
answers is what `prepare/1` answers.
""".
-spec decode(binary()) -> {ok, prepared()} | {error, not_a_component | wasmtime_error:error()}.
decode(Bytes) when is_binary(Bytes) -> prepare(Bytes).

-doc """
Compile a component once, for many instantiations. `{error,
not_a_component}` for a core module.
""".
-spec prepare(binary() | prepared()) ->
    {ok, prepared()} | {error, not_a_component | wasmtime_error:error()}.
prepare({prepared, _} = Prepared) ->
    {ok, Prepared};
prepare(Bytes) when is_binary(Bytes) ->
    maybe
        {ok, Module} ?= load(Bytes),
        component ?= wasmtime:module_kind(Module),
        {ok, {prepared, Module}}
    else
        module -> {error, not_a_component};
        {error, _} = Error -> Error
    end.

%% Cached while the application runs, so the same bytes compile once.
load(Bytes) ->
    case whereis(wasmtime_module_cache) of
        undefined -> wasmtime:compile(Bytes);
        _ -> wasmtime:load(Bytes)
    end.

-doc #{equiv => instantiate(Component, #{})}.
-spec instantiate(binary() | prepared()) -> {ok, wasmtime:instance()} | {error, term()}.
instantiate(Component) -> instantiate(Component, #{}).

-doc #{equiv => instantiate(Component, Imports, #{})}.
-spec instantiate(binary() | prepared(), wasmtime:imports()) ->
    {ok, wasmtime:instance()} | {error, term()}.
instantiate(Component, Imports) -> instantiate(Component, Imports, #{}).

-doc """
Instantiate a component, as erlang_wasm's `wasm_component:instantiate/3`.

`Imports` maps `{Interface, Function}` to a host fun; `Opts` are those of
`wasmtime:instantiate/3`. What comes back is a `wasmtime:instance()`: the
functions here and those of `wasmtime` both take it.

erlang_wasm's `resource_closer` and `resource_predrop` are refused with
`kind => unsupported_option`; `loader` is `load` or `compile`.
""".
-spec instantiate(binary() | prepared(), wasmtime:imports(), map()) ->
    {ok, wasmtime:instance()} | {error, term()}.
instantiate(Component, Imports, Opts0) when is_map(Imports), is_map(Opts0) ->
    {Loader, Opts} =
        case maps:take(loader, Opts0) of
            error -> {load, Opts0};
            Taken -> Taken
        end,
    case maps:keys(maps:with([resource_closer, resource_predrop], Opts)) of
        [] ->
            maybe
                {ok, {prepared, Module}} ?= prepare_with(Loader, Component),
                wasmtime:instantiate(Module, Imports, Opts)
            end;
        Keys ->
            unsupported_options(Keys)
    end.

prepare_with(compile, Bytes) when is_binary(Bytes) ->
    maybe
        {ok, Module} ?= wasmtime:compile(Bytes),
        component ?= wasmtime:module_kind(Module),
        {ok, {prepared, Module}}
    else
        module -> {error, not_a_component};
        {error, _} = Error -> Error
    end;
prepare_with(Loader, Component) when Loader =:= load; Loader =:= compile ->
    prepare(Component).

-doc """
Call an export, as erlang_wasm's `wasm_component:call/4`. The signature is
read from the component, so `Sig` is not needed; an async export is called the
same way.
""".
-spec call(wasmtime:instance(), iodata(), {term(), term()}, [term()]) ->
    {ok, term()} | wasmtime:error().
call(Inst, Export, {_Params, _Result}, Args) -> wasmtime:call(Inst, Export, Args).

-doc #{equiv => call(Inst, Export, Sig, Args)}.
-spec call_async(wasmtime:instance(), iodata(), {term(), term()}, [term()]) ->
    {ok, term()} | wasmtime:error().
call_async(Inst, Export, Sig, Args) -> call_async(Inst, Export, Sig, Args, #{}).

-doc """
erlang_wasm's `call_async/5`, for an `async func` export. A `stream<u8>`
argument is a binary, another stream a list and a future its value, and a
result stream or future comes back the same way (see the components guide).
`Opts` take `timeout` and `fuel`; erlang_wasm's `wait_hook` is refused, and
so are its `{producer, Fun}` and `{ready_before, Value}` arguments.
""".
-spec call_async(wasmtime:instance(), iodata(), {term(), term()}, [term()], map()) ->
    {ok, term()} | wasmtime:error().
call_async(Inst, Export, {_Params, _Result}, Args, Opts) ->
    case maps:keys(maps:without([timeout, fuel], Opts)) of
        [] ->
            wasmtime:call(Inst, Export, Args, Opts);
        Keys ->
            wasmtime_error:new(
                link, unsupported_option, ~"this runtime does not support the option", #{
                    keys => Keys
                }
            )
    end.

-doc #{equiv => start_async(Inst, Export, Sig, Args, #{})}.
-spec start_async(wasmtime:instance(), iodata(), {term(), term()}, [term()]) ->
    {ok, term()} | wasmtime:error().
start_async(Inst, Export, Sig, Args) -> start_async(Inst, Export, Sig, Args, #{}).

-doc """
erlang_wasm's `start_async/5`: call an export and return as soon as it has its
result. A `stream` or `future` result is your end of it, read with
`wasmtime_async` while the guest writes; what the guest has left to do runs
then. Arguments are as for `call_async/5`, given whole. `Opts` take
`timeout` and `fuel`.
""".
-spec start_async(wasmtime:instance(), iodata(), {term(), term()}, [term()], map()) ->
    {ok, term()} | wasmtime:error().
start_async(Inst, Export, {_Params, _Result}, Args, Opts) when is_list(Args) ->
    case maps:keys(maps:without([timeout, fuel], Opts)) of
        [] ->
            Request = {start, iolist_to_binary(Export)},
            case wasmtime:component_request(Inst, Request, Args, Opts) of
                {ok, {wasmtime_end, Id, Kind}} ->
                    {ok, wasmtime_async:new_end(Inst, Id, Kind)};
                Other ->
                    Other
            end;
        Keys ->
            unsupported_options(Keys)
    end.

-doc """
erlang_wasm's `pump/2`: run what the instance's tasks have left to do, serving
sinks (`wasmtime_async:host_sink/2`), for at most `Timeout` milliseconds.

`{finished, 0}` when no task is left; `{idle, N}` when nothing more happens
until you act, `N` being the ends of yours the guest waits on (erlang_wasm
counts the tasks); `{timeout, N}`. A guest that traps, or is still computing
one second past the timeout and is interrupted, answers `{error, Error}`.
""".
-spec pump(wasmtime:instance(), timeout()) ->
    {finished | idle | timeout, non_neg_integer()} | wasmtime:error().
pump(Inst, Timeout) -> wasmtime_async:pump(Inst, Timeout).

-doc #{equiv => destroy(Inst, fun(_) -> ok end)}.
-spec destroy(wasmtime:instance()) -> ok.
destroy(Inst) -> destroy(Inst, fun(_Resource) -> ok end).

-doc """
Destroy an instance, handing `Closer` each host resource still live first.

The host resource table belongs to the process, as in erlang_wasm: keep one
live instance per process and destroy it from there.
""".
-spec destroy(wasmtime:instance(), fun(({atom(), term()}) -> term())) -> ok.
destroy(Inst, Closer) when is_function(Closer, 1) ->
    ok = wasmtime:destroy(Inst),
    ok = wasmtime_async:destroyed(Inst),
    lists:foreach(
        fun(Handle) ->
            case host_get(Handle) of
                {ok, Resource} -> _ = Closer(Resource);
                error -> ok
            end,
            host_drop(Handle)
        end,
        host_live()
    ).

-doc """
The names an instance exports: functions and interfaces. An interface's
functions are called as `Interface#Function`.
""".
-spec exports(wasmtime:instance()) -> [binary()].
exports(Inst) ->
    lists:sort([
        Name
     || Name := _ <- wasmtime:exports(Inst), binary:match(Name, ~"#") =:= nomatch
    ]).

-doc """
Top-level custom sections of a component, in binary order, as `{Name, Payload}`,
matching erlang_wasm's `wasm_component:custom_sections/1`.

Accepts raw component bytes or a `t:prepared/0` handle from `prepare/1` /
`decode/1` (when the module cache is running).
""".
-spec custom_sections(binary() | prepared()) ->
    {ok, [{binary(), binary()}]} | wasmtime:error().
custom_sections(Bytes) when is_binary(Bytes) ->
    wasmtime_preinit:component_custom_sections(Bytes);
custom_sections({prepared, Mod}) ->
    case wasmtime_module_cache:source(Mod) of
        {ok, Bytes, _Opts} ->
            wasmtime_preinit:component_custom_sections(Bytes);
        error ->
            wasmtime_error:new(
                invalid,
                module_not_loaded,
                ~"custom sections require bytes or a cached component"
            )
    end.

-doc """
What a component exports and imports, with the WIT type of every function,
read without instantiating it, as erlang_wasm's `wasm_component:describe/1`.

Accepts raw component bytes or a `t:prepared/0` handle.
""".
-spec describe(binary() | prepared()) ->
    {ok, #{exports := [map()], imports := [map()]}} | wasmtime:error().
describe(<<0, "asm", 16#01, 16#00, 16#00, 16#00, _/binary>>) ->
    wasmtime_error:new(malformed, not_a_component, ~"a core module, not a component");
describe(Bytes) when is_binary(Bytes) ->
    case Bytes of
        <<0, "asm", _/binary>> ->
            case prepare(Bytes) of
                {ok, Prepared} ->
                    describe(Prepared);
                {error, not_a_component} ->
                    wasmtime_error:new(
                        malformed, not_a_component, ~"a core module, not a component"
                    );
                {error, _} = Err ->
                    Err
            end;
        _ ->
            wasmtime_error:new(malformed, not_wasm, ~"not a WebAssembly binary")
    end;
describe({prepared, Mod}) ->
    case wasmtime_nif:component_describe(Mod) of
        {ok, {RawExports, RawImports}} ->
            {ok, #{
                exports => [format_export(E) || E <- RawExports],
                imports => [format_import(I) || I <- RawImports]
            }};
        {error, _} = Err ->
            Err
    end.

format_export({Iface, RawName, Params, Result, Async}) ->
    FullName =
        case Iface of
            none -> RawName;
            _ -> <<Iface/binary, "#", RawName/binary>>
        end,
    Base = #{
        name => FullName,
        interface => Iface,
        params => Params,
        result => Result,
        async => Async
    },
    maps:merge(Base, func_kind(RawName)).

func_kind(<<"[constructor]", Res/binary>>) ->
    #{kind => constructor, func => Res, resource => Res};
func_kind(<<"[method]", Rest/binary>>) ->
    case binary:split(Rest, ~".") of
        [Res, Func] -> #{kind => method, func => Func, resource => Res};
        _ -> #{kind => func, func => Rest}
    end;
func_kind(<<"[static]", Rest/binary>>) ->
    case binary:split(Rest, ~".") of
        [Res, Func] -> #{kind => static, func => Func, resource => Res};
        _ -> #{kind => func, func => Rest}
    end;
func_kind(Name) ->
    #{kind => func, func => Name}.

format_import({interface, Iface, Funcs}) ->
    #{name => Iface, kind => interface, funcs => [format_import_func(F) || F <- Funcs]};
format_import({func, Name, FuncTuple}) ->
    #{name => Name, kind => func, funcs => [format_import_func(FuncTuple)]}.

format_import_func({_Iface, FName, Params, Result, Async}) ->
    #{func => FName, params => Params, result => Result, async => Async}.

-doc """
Check `Args` against a WIT function signature `{Params, Result}` without
calling a component, as erlang_wasm's `wasm_component:check/2`.
""".
-spec check({[term()], term()}, [term()]) -> ok | wasmtime:error().
check({Params, _Result}, Args) ->
    wasmtime_wit_check:check(Params, Args).

-doc #{equiv => wasmtime:drop_resource(Inst, DtorExport, Handle)}.
-spec drop_resource(wasmtime:instance(), iodata(), non_neg_integer()) -> ok | wasmtime:error().
drop_resource(Inst, DtorExport, Handle) -> wasmtime:drop_resource(Inst, DtorExport, Handle).

-doc #{equiv => wasmtime:import_fun(Sig, Fun)}.
-spec import_fun(term(), fun(([term()]) -> term())) -> fun(([term()]) -> term()).
import_fun(Sig, Fun) -> wasmtime:import_fun(Sig, Fun).

-define(HOST, '$wasmtime_host_resources').
-define(NEXT, '$wasmtime_host_next').
-define(LIMIT, '$wasmtime_host_limit').

%% The `resource_limit` of the instance whose host call runs next in this
%% process.
-doc false.
-spec host_limit(non_neg_integer() | infinity) -> ok.
host_limit(Limit) ->
    _ = put(?LIMIT, Limit),
    ok.

-doc "Keep `State` under a new handle. `Tag` names the kind of object, for `host_get/1`.".
-spec host_new(atom(), term()) -> pos_integer().
host_new(Tag, State) when is_atom(Tag) ->
    ok = room(get(?LIMIT)),
    Handle =
        case get(?NEXT) of
            undefined -> 1;
            N -> N
        end,
    put(?NEXT, Handle + 1),
    put(?HOST, (host_table())#{Handle => {Tag, State}}),
    Handle.

%% `infinity`, or no instance's host call at all, bounds nothing.
room(Limit) when is_integer(Limit) ->
    case map_size(host_table()) >= Limit of
        true ->
            wasmtime_error:trap(resource_limit_reached, #{limit => Limit});
        false ->
            ok
    end;
room(_) ->
    ok.

-doc """
As `host_new/2`, with where the entry came from. erlang_wasm keeps the
origin to rebuild the object after a snapshot; here it is accepted and not
kept, since a snapshot does not cover components.
""".
-spec host_new(atom(), term(), term()) -> pos_integer().
host_new(Tag, State, _Origin) -> host_new(Tag, State).

-doc "The tag and state behind a handle, or `error` if it is not live.".
-spec host_get(pos_integer()) -> {ok, {atom(), term()}} | error.
host_get(Handle) -> maps:find(Handle, host_table()).

-doc "Replace the state behind a live handle, keeping its tag. A miss changes nothing.".
-spec host_update(pos_integer(), term()) -> ok.
host_update(Handle, State) ->
    case host_table() of
        #{Handle := {Tag, _Old}} = Table ->
            put(?HOST, Table#{Handle := {Tag, State}}),
            ok;
        _ ->
            ok
    end.

-doc "Drop a handle. A miss (double drop, unknown handle) changes nothing.".
-spec host_drop(pos_integer()) -> ok.
host_drop(Handle) ->
    put(?HOST, maps:remove(Handle, host_table())),
    ok.

-doc "The live handles of this process, sorted: for tests and teardown checks.".
-spec host_live() -> [pos_integer()].
host_live() -> lists:sort(maps:keys(host_table())).

host_table() ->
    case get(?HOST) of
        undefined -> #{};
        Table -> Table
    end.

unsupported_options(Keys) ->
    wasmtime_error:new(
        link, unsupported_option, ~"this runtime does not support the option", #{keys => Keys}
    ).
