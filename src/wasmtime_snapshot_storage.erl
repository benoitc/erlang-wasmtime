-module(wasmtime_snapshot_storage).
-moduledoc """
Where snapshot images are kept between node restarts: a behaviour, so you can
keep them in a database, an object store or anywhere else, as erlang_wasm's
`wasm_snapshot_storage`.

A script worker that captures an image files it under a key, and the next
worker started for the same guest and options, on this node or after a restart,
reads it instead of running initialization again. Choose a backend with the
`snapshot_storage` application setting:

```erlang
%% sys.config
[{erlang_wasmtime, [{snapshot_storage, {my_image_store, #{table => images}}}]}].
```

`wasmtime_snapshot_storage_file` keeps images as files and is the default.
`none` keeps nothing.

## Callbacks

`Opts` is the second element of the setting, handed over as it is.

- `get(Key, Opts)` answers `{ok, Bytes}` or `miss`. Any failure is treated as a
  miss so the caller captures instead.
- `put(Key, Bytes, Opts)` keeps the bytes, replacing what the key held. It may
  answer `{error, Why}`; the caller goes on with the image it has in memory.
- `delete(Key, Opts)` forgets the key, and answers `ok` whether it was there.
- `purge(Opts)` forgets every key.
""".

-export([load/2, store/2, configured/0]).

-callback get(Key :: binary(), Opts :: term()) -> {ok, binary()} | miss.
-callback put(Key :: binary(), Image :: binary(), Opts :: term()) -> ok | {error, term()}.
-callback delete(Key :: binary(), Opts :: term()) -> ok.
-callback purge(Opts :: term()) -> ok.

-doc false.
-spec configured() -> {module(), term()} | none.
configured() ->
    case application:get_env(erlang_wasmtime, snapshot_storage) of
        undefined ->
            {wasmtime_snapshot_storage_file, #{}};
        {ok, none} ->
            none;
        {ok, {Mod, Opts}} when is_atom(Mod) ->
            {Mod, Opts};
        {ok, Other} ->
            warn_once(bad_config, "invalid snapshot_storage setting ~p; disabling persistence", [
                Other
            ]),
            none
    end.

-doc false.
-spec load(binary(), wasmtime:module_ref()) -> {ok, wasmtime:snapshot()} | miss.
load(Key, ModRef) when is_binary(Key) ->
    case configured() of
        none ->
            miss;
        {Mod, Opts} ->
            case safe_get(Mod, Key, Opts) of
                {ok, Bin} ->
                    case wasmtime:decode_snapshot(Bin, ModRef) of
                        {ok, Image} -> {ok, Image};
                        {error, _} -> miss
                    end;
                miss ->
                    miss
            end
    end.

-doc false.
-spec store(binary(), wasmtime:snapshot()) -> ok.
store(Key, Image) when is_binary(Key) ->
    case configured() of
        none ->
            ok;
        {Mod, Opts} ->
            case wasmtime:encode_snapshot(Image) of
                {ok, Bin} ->
                    safe_put(Mod, Key, Bin, Opts);
                {error, _} ->
                    ok
            end
    end.

safe_get(Mod, Key, Opts) ->
    try Mod:get(Key, Opts) of
        {ok, Bin} when is_binary(Bin) -> {ok, Bin};
        miss ->
            miss;
        Other ->
            warn_once({Mod, get}, "snapshot storage ~p:get/2 returned ~p", [Mod, Other]),
            miss
    catch
        Class:Reason ->
            warn_once({Mod, get}, "snapshot storage ~p:get/2 failed: ~p:~p", [Mod, Class, Reason]),
            miss
    end.

safe_put(Mod, Key, Bin, Opts) ->
    try Mod:put(Key, Bin, Opts) of
        ok ->
            ok;
        {error, Reason} ->
            warn_once({Mod, put}, "snapshot storage ~p:put/3 refused: ~p", [Mod, Reason]),
            ok;
        Other ->
            warn_once({Mod, put}, "snapshot storage ~p:put/3 returned ~p", [Mod, Other]),
            ok
    catch
        Class:Reason ->
            warn_once({Mod, put}, "snapshot storage ~p:put/3 failed: ~p:~p", [Mod, Class, Reason]),
            ok
    end.

warn_once(Key, Format, Args) ->
    Tag = {?MODULE, warned, Key},
    case persistent_term:get(Tag, false) of
        true ->
            ok;
        false ->
            persistent_term:put(Tag, true),
            logger:warning(Format, Args)
    end.
