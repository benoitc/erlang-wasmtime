%% wasmtime_adapter_conformance against the test adapter and the snapshot
%% adapters this repository can run.
-module(wasmtime_conformance_SUITE).
-include_lib("common_test/include/ct.hrl").

-export([all/0, groups/0, init_per_suite/1, end_per_suite/1]).
-export([init_per_group/2, end_per_group/2, init_per_testcase/2, end_per_testcase/2]).
-export([kit/1]).

-define(KIT, wasmtime_adapter_conformance).

all() -> [{group, test_adapter}, {group, lua}, {group, javascript}, {group, lua_ahead}].

groups() -> [{Group, [], [kit]} || Group <- [test_adapter, lua, javascript, lua_ahead]].

init_per_suite(Config) ->
    case wasmtime_test:needs([compiler, wat, wasi], Config) of
        {skip, _} = Skip ->
            Skip;
        _ ->
            _ = application:stop(erlang_wasmtime),
            _ = application:load(erlang_wasmtime),
            Root = filename:join(?config(priv_dir, Config), "scratch"),
            ok = application:set_env(erlang_wasmtime, scratch_roots, #{scratch => Root}),
            {ok, _} = application:ensure_all_started(erlang_wasmtime),
            [{root, Root} | Config]
    end.

end_per_suite(_) ->
    _ = application:stop(erlang_wasmtime),
    application:unset_env(erlang_wasmtime, scratch_roots).

init_per_group(test_adapter, Config) ->
    [{adapter, wasmtime_test_adapter}, {opts, #{}} | Config];
init_per_group(lua, Config) ->
    [{adapter, wasmtime_lua}, {opts, reactor(Config, "lua_reactor.wasm")} | Config];
init_per_group(javascript, Config) ->
    [{adapter, wasmtime_javascript}, {opts, reactor(Config, "qjs_reactor.wasm")} | Config];
init_per_group(lua_ahead, Config) ->
    Opts = reactor(Config, "lua_reactor.wasm"),
    [{adapter, wasmtime_lua}, {opts, Opts#{restore_ahead => true}} | Config].

end_per_group(_, _) -> ok.

reactor(Config, Name) ->
    Dir = string:replace(?config(data_dir, Config), "conformance_SUITE", "reactor_SUITE"),
    #{path => filename:join(unicode:characters_to_list(Dir), Name)}.

init_per_testcase(_, Config) -> Config.

end_per_testcase(_, _) -> ok.

%% Every case the kit has for the adapter, each with a worker of its own.
kit(Config) ->
    Adapter = ?config(adapter, Config),
    Opts = ?config(opts, Config),
    Start = fun(Extra) ->
        wasmtime_script_worker:start_link(Adapter, maps:merge(Opts, Extra))
    end,
    Cases = ?KIT:base_cases() ++ ?KIT:capability_cases(Adapter, Opts),
    %% a worker restoring ahead keeps a directory for its next request
    Run =
        case Opts of
            #{restore_ahead := true} ->
                Cases --
                    [
                        the_request_directory_is_removed,
                        repeated_requests_leak_nothing,
                        the_reaper_finishes_what_a_killed_worker_left
                    ];
            _ ->
                Cases
        end,
    Failed = [
        {Case, Why}
     || Case <- Run,
        Why <- [attempt(Case, Adapter, Opts, Start, Config)],
        Why =/= ok
    ],
    ct:log("~p: ~b cases", [Adapter, length(Run)]),
    [] = Failed,
    ok.

attempt(Case, Adapter, Opts, Start, Config) ->
    {Pid, Monitor} = spawn_monitor(fun() ->
        {ok, Worker} = Start(#{}),
        Context = #{
            adapter => Adapter,
            worker => Worker,
            root => ?config(root, Config),
            start => Start,
            artifact_opts => maps:without([restore_ahead], Opts)
        },
        _ = ?KIT:Case(Context),
        ok = wasmtime_script_worker:stop(Worker),
        exit({passed, Case})
    end),
    receive
        {'DOWN', Monitor, process, Pid, {passed, Case}} -> ok;
        {'DOWN', Monitor, process, Pid, Reason} -> Reason
    after 120_000 ->
        exit(Pid, kill),
        timeout
    end.
