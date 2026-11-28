-module(wasmtime_reactor).
-moduledoc false.
%% What the reactor adapters share (wasmtime_javascript, wasmtime_lua,
%% wasmtime_python): a module exporting `_initialize`, `init`, `ready` and
%% `handle`, one read-only directory with the request, WASI without network
%% and with only the monotonic clock, and a result through `worker.result`.

-export([artifact/2, requirements/4, files/3, spec/3, mounts/0, capabilities/1]).
-export([request_set/2, init_set/2, init_dir/1, wasi/2, result_import/1, discard/0]).
-export([snapshot_cap/3, classify/1]).

-export_type([set/0]).

%% the host functions and WASI options of an instance
-type set() :: {wasmtime:imports(), map()}.

-spec artifact(map(), binary()) -> {ok, map()} | {error, wasmtime_worker_error:worker_error()}.
artifact(#{path := Path} = Opts, _) ->
    maybe
        {ok, Bytes} ?= file:read_file(Path),
        %% loaded, not compiled: a snapshot needs the cache's module
        {ok, Module} ?= wasmtime:load(Bytes, maps:get(compile, Opts, #{})),
        {ok, #{module => Module}}
    else
        {error, #{} = Error} ->
            {error, wasmtime_worker_error:runtime(Error)};
        {error, Reason} ->
            {error,
                wasmtime_worker_error:adapter(adapter_failure, ~"cannot read the interpreter", #{
                    path => unicode:characters_to_binary(Path), reason => Reason
                })}
    end;
artifact(_, What) ->
    {error, wasmtime_worker_error:adapter(adapter_failure, <<"no `path` to ", What/binary>>, #{})}.

-spec requirements(term(), binary(), pos_integer(), pos_integer()) ->
    {ok, wasmtime_worker_adapter:requirements()}
    | {error, wasmtime_worker_error:worker_error()}.
requirements(Request, Default, Timeout, Pages) when is_map(Request) ->
    [{_, Source}, {_, Context}] = files(~"source", Request, Default),
    Staged = byte_size(Source) + byte_size(Context),
    {ok, #{
        min_timeout => Timeout,
        min_memory_pages => Pages,
        request_bytes => Staged,
        staged_bytes => Staged,
        staged_files => 2,
        mounts => mounts()
    }};
requirements(_, _, _, _) ->
    {error, wasmtime_worker_error:adapter(adapter_failure, ~"request is not a map", #{})}.

-spec mounts() -> map().
mounts() -> #{ro => #{guest_path => ~"/", mode => read}}.

-spec files(binary(), map(), binary()) -> [{binary(), binary()}].
files(Name, Request, Default) ->
    Source = maps:get(source, Request, Default),
    Context = wasmtime_script_v1:encode_context(maps:get(context, Request, #{})),
    [{Name, Source}, {~"context.json", Context}].

%% `_initialize` and `init` are in the image, so a request is one call.
-spec spec(wasmtime:module_ref(), set(), binary()) -> wasmtime_worker_adapter:execution_spec().
spec(Module, {Imports, Wasi}, Export) ->
    #{
        mode => reactor,
        module => Module,
        imports => #{bindings => Imports},
        options => #{wasi => Wasi},
        invoke => [{call, Export, []}]
    }.

%% A request's imports and WASI, from the worker's environment.
-spec request_set(binary(), wasmtime_worker_adapter:env()) -> set().
request_set(Name, #{mounts := #{ro := #{host_dir := Dir}}, channels := #{result := Result}}) ->
    {#{{~"worker", ~"result"} => result_import(Result)}, wasi(Name, [{~"/", Dir, read}])}.

%% The capture's: an empty directory, and a result that goes nowhere.
-spec init_set(binary(), binary()) -> set().
init_set(Name, Directory) ->
    {#{{~"worker", ~"result"} => discard()}, wasi(Name, [{~"/", init_dir(Directory), read}])}.

%% An empty directory so the preopen exists. In this user's cache, where no
%% other user can put a file the trusted capture would read.
-spec init_dir(binary()) -> binary().
init_dir(Name) ->
    Dir = filename:join([filename:basedir(user_cache, "erlang_wasmtime"), "reactor_init", Name]),
    ok = filelib:ensure_path(Dir),
    unicode:characters_to_binary(Dir).

-spec wasi(binary(), [{binary(), binary(), read}]) -> map().
wasi(Name, Dirs) ->
    #{args => [Name], env => [], dirs => Dirs, clocks => monotonic}.

-spec result_import(wasmtime_worker_adapter:channel()) -> wasmtime:host_fun().
result_import(Channel) ->
    fun(Ctx, [Ptr, Len]) ->
        case wasmtime:read_memory(Ctx, Ptr band 16#FFFFFFFF, Len band 16#FFFFFFFF) of
            {ok, Bytes} -> ok = wasmtime_script_worker:channel_write(Channel, Bytes);
            {error, _} -> ok
        end,
        {ok, []}
    end.

-spec discard() -> wasmtime:host_fun().
discard() -> fun(_, [_, _]) -> {ok, []} end.

%% `ready` says whether the runtime came up: `init`'s own result is not read.
-spec snapshot_cap(binary(), wasmtime:module_ref(), set()) ->
    wasmtime_worker_adapter:snapshot_cap().
snapshot_cap(Version, Module, {Imports, Wasi}) ->
    #{
        version => Version,
        module => Module,
        imports => #{bindings => Imports},
        options => #{wasi => Wasi},
        init => [{call, ~"_initialize", []}, {call, ~"init", []}],
        validate => fun ready/1,
        post_restore => fun(_, _) -> ok end
    }.

ready(Inst) ->
    case wasmtime:call(Inst, ~"ready", []) of
        {ok, [1]} ->
            ok;
        {ok, Other} ->
            {error,
                wasmtime_worker_error:adapter(adapter_failure, ~"the runtime did not come up", #{
                    ready => Other
                })};
        {error, Error} ->
            {error, wasmtime_worker_error:runtime(Error)}
    end.

-spec capabilities(binary()) -> wasmtime_worker_adapter:capabilities().
capabilities(Version) ->
    #{
        execution => reactor,
        input_channels => [files],
        result_channels => [custom_import],
        snapshots => #{version => Version},
        wasi => true
    }.

%% `handle` returns rather than exiting, so a failure is a trap.
-spec classify({ok, term()} | {error, map()}) -> continue | {stop, trapped}.
classify({ok, _}) -> continue;
classify({error, _}) -> {stop, trapped}.
