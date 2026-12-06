-module(wasmtime_app).
-moduledoc false.
-behaviour(application).

-export([start/2, stop/1]).

start(_Type, _Args) ->
    ok = configure_page_limit(),
    wasmtime_sup:start_link().

stop(_State) -> ok.

%% The `page_limit` environment key, as erlang_wasm's. Left out, there is none.
configure_page_limit() ->
    case application:get_env(erlang_wasmtime, page_limit) of
        undefined -> ok;
        {ok, Pages} -> ok = wasmtime_engine:set_page_limit(Pages)
    end.
