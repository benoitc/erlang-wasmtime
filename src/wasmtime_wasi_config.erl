-module(wasmtime_wasi_config).
-moduledoc """
The `wasi:config/store` host: configuration values a component may read, as
erlang_wasm's `wasi_config`.

A component that imports `wasi:config/store` asks the host for named
configuration values, such as an API endpoint or a token, instead of reading
them from its environment. `imports/1` takes a map of UTF-8 keys to UTF-8
values and answers `get` and `get-all` from it. Nothing else is reachable
through the interface, so a key you leave out reads as `none`.

`wasmtime_wasi_preview2` and `wasmtime_wasi_preview3` build these imports from
their `config` option. Without it, a component that imports
`wasi:config/store` is refused at instantiation.
""".

-export([imports/1]).
-export_type([values/0]).

-doc "The values a guest may read: UTF-8 keys to UTF-8 values.".
-type values() :: #{binary() => binary()}.

-define(STORE, ~"wasi:config/store").
-define(ERROR, {variant, [{~"upstream", string}, {~"io", string}]}).

-doc """
The `wasi:config/store` imports, answering from `Values`.

`get` answers `{some, Value}` for a key in the map and `none` for any other.
`get-all` answers every pair, sorted by key. A key or value that is not a
UTF-8 binary raises `badarg`.
""".
-spec imports(values()) -> #{{binary(), binary()} => fun()}.
imports(Values) when is_map(Values) ->
    lists:all(fun utf8/1, maps:keys(Values) ++ maps:values(Values)) orelse
        erlang:error(badarg, [Values]),
    Pairs = lists:sort(maps:to_list(Values)),
    #{
        {?STORE, ~"get"} => wasmtime_component:import_fun(
            {[string], {result, {option, string}, ?ERROR}},
            fun([Key]) ->
                case Values of
                    #{Key := Value} -> {ok, {some, Value}};
                    #{} -> {ok, none}
                end
            end
        ),
        {?STORE, ~"get-all"} => wasmtime_component:import_fun(
            {[], {result, {list, {tuple, [string, string]}}, ?ERROR}},
            fun([]) -> {ok, Pairs} end
        )
    };
imports(Other) ->
    erlang:error(badarg, [Other]).

utf8(Bin) when is_binary(Bin) ->
    unicode:characters_to_binary(Bin, utf8, utf8) =:= Bin;
utf8(_) ->
    false.
