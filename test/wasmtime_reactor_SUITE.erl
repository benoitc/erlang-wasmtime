%% The snapshot adapters: a worker starts the interpreter once and each request
%% restores that point. QuickJS and Lua run the reactors in this suite's data
%% directory; CPython needs WASMTIME_LANG_DIR with py_reactor.wasm and
%% py_reactor_lib (test/fixtures/lang).
-module(wasmtime_reactor_SUITE).
-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([all/0, groups/0, init_per_suite/1, end_per_suite/1]).
-export([init_per_group/2, end_per_group/2]).
-export([
    answers/1,
    requests_share_no_state/1,
    errors/1,
    output_and_result_are_apart/1,
    result_is_bounded/1,
    deadline_stops_a_script/1,
    missing_reactor/1,
    capture_is_bounded/1,
    failed_capture_stops_the_start/1,
    workers_share_one_image/1,
    bad_options/1,
    heap_floors/1,
    restore_ahead/1,
    ahead_with_another_shape/1,
    python_entry/1
]).

-define(LANGUAGE, [
    answers, requests_share_no_state, errors, deadline_stops_a_script, restore_ahead
]).

all() -> [{group, javascript}, {group, lua}, {group, python}, {group, worker}].

groups() ->
    [
        {javascript, [], ?LANGUAGE},
        {lua, [], ?LANGUAGE},
        {python, [], ?LANGUAGE ++ [python_entry]},
        {worker, [], [
            output_and_result_are_apart,
            result_is_bounded,
            missing_reactor,
            capture_is_bounded,
            failed_capture_stops_the_start,
            workers_share_one_image,
            bad_options,
            heap_floors,
            ahead_with_another_shape
        ]}
    ].

init_per_suite(Config) ->
    case wasmtime_test:needs([compiler, wasi], Config) of
        {skip, _} = Skip ->
            Skip;
        _ ->
            {ok, _} = application:ensure_all_started(erlang_wasmtime),
            Config
    end.

end_per_suite(_) -> ok.

init_per_group(python, Config) ->
    case os:getenv("WASMTIME_LANG_DIR") of
        Unset when Unset =:= false; Unset =:= "" ->
            {skip, "set WASMTIME_LANG_DIR to a directory holding py_reactor.wasm"};
        Dir ->
            Path = filename:join(Dir, "py_reactor.wasm"),
            case filelib:is_regular(Path) of
                true ->
                    Opts = #{
                        path => Path,
                        lib => filename:join(Dir, "py_reactor_lib"),
                        capture_timeout => 300_000,
                        limits => wasmtime_python:limits()
                    },
                    [{adapter, wasmtime_python}, {opts, Opts} | Config];
                false ->
                    {skip, "no py_reactor.wasm in WASMTIME_LANG_DIR"}
            end
    end;
init_per_group(javascript, Config) ->
    [
        {adapter, wasmtime_javascript},
        {opts, #{path => reactor(Config, "qjs_reactor.wasm")}}
        | Config
    ];
init_per_group(lua, Config) ->
    [{adapter, wasmtime_lua}, {opts, #{path => reactor(Config, "lua_reactor.wasm")}} | Config];
init_per_group(worker, Config) ->
    [{adapter, wasmtime_lua}, {opts, #{path => reactor(Config, "lua_reactor.wasm")}} | Config].

end_per_group(_, _) -> ok.

reactor(Config, Name) -> filename:join(?config(data_dir, Config), Name).

start(Config) -> start(Config, #{}).

start(Config, Extra) ->
    wasmtime_script_worker:start_link(
        ?config(adapter, Config), maps:merge(?config(opts, Config), Extra)
    ).

with(Config, Fun) -> with(Config, #{}, Fun).

with(Config, Extra, Fun) ->
    {ok, W} = start(Config, Extra),
    try
        Fun(W)
    after
        wasmtime_script_worker:stop(W)
    end.

fixture(Config, Name) ->
    Adapter = ?config(adapter, Config),
    #{base := #{Name := Request}} = Adapter:conformance_fixtures(#{}),
    Request.

answers(Config) ->
    with(Config, fun(W) ->
        {ok, #{result := #{~"answer" := 42}}} =
            wasmtime_script_worker:run(W, fixture(Config, echo))
    end).

%% A global the script bumps starts over in every restored instance.
requests_share_no_state(Config) ->
    with(Config, fun(W) ->
        [
            {ok, #{result := #{~"n" := 1}}} =
                wasmtime_script_worker:run(W, fixture(Config, state_change))
         || _ <- [1, 2, 3]
        ]
    end).

errors(Config) ->
    with(Config, fun(W) ->
        {error, #{class := adapter, ctx := #{code := ~"exception"}}} =
            wasmtime_script_worker:run(W, fixture(Config, failure)),
        {error, #{class := adapter, ctx := #{code := ~"no_entry_point"}}} =
            wasmtime_script_worker:run(W, #{source => ~""}),
        {ok, _} = wasmtime_script_worker:run(W, fixture(Config, echo))
    end).

deadline_stops_a_script(Config) ->
    Limits = maps:get(limits, ?config(opts, Config), #{}),
    Timeout =
        case ?config(adapter, Config) of
            wasmtime_python -> 11_000;
            _ -> 1000
        end,
    with(Config, #{limits => Limits#{timeout => Timeout}}, fun(W) ->
        {error, #{class := worker, kind := timeout}} =
            wasmtime_script_worker:run(W, fixture(Config, runaway)),
        {ok, _} = wasmtime_script_worker:run(W, fixture(Config, echo))
    end).

%% ------------------------------------------------------------------- worker

output_and_result_are_apart(Config) ->
    with(Config, fun(W) ->
        {ok, #{result := #{~"a" := 1}, stdout := ~"printed\n"}} =
            wasmtime_script_worker:run(W, #{
                source => ~"function main(c) print('printed') return {a = 1} end"
            })
    end).

result_is_bounded(Config) ->
    with(Config, #{limits => #{max_result_bytes => 64}}, fun(W) ->
        {error, #{kind := result_limit, ctx := #{limit := 64}}} =
            wasmtime_script_worker:run(W, #{
                source => ~"function main(c) return {a = string.rep('x', 1000)} end"
            }),
        {ok, #{result := #{~"a" := 1}}} =
            wasmtime_script_worker:run(W, #{source => ~"function main(c) return {a = 1} end"})
    end).

missing_reactor(Config) ->
    process_flag(trap_exit, true),
    {error, {artifact_failed, #{kind := adapter_failure}}} =
        start(Config, #{path => "no-such.wasm"}),
    {error, {artifact_failed, _}} = wasmtime_script_worker:start_link(wasmtime_javascript, #{}),
    ok.

capture_is_bounded(Config) ->
    process_flag(trap_exit, true),
    {error, {capture_failed, #{kind := timeout, ctx := #{capture_timeout := 1}}}} =
        start(Config, #{capture_timeout => 1}),
    ok.

%% A module without the reactor's exports cannot be captured.
failed_capture_stops_the_start(Config) ->
    process_flag(trap_exit, true),
    Path = filename:join(?config(priv_dir, Config), "empty.wasm"),
    ok = file:write_file(Path, <<0, "asm", 1, 0, 0, 0>>),
    {error, {capture_failed, #{kind := runtime_failure}}} = start(Config, #{path => Path}),
    ok.

workers_share_one_image(Config) ->
    {First, {ok, A}} = timer:tc(fun() -> start(Config) end),
    {Second, {ok, B}} = timer:tc(fun() -> start(Config) end),
    ct:log("capture ~b us, shared ~b us", [First, Second]),
    [{ready, _, Holders}] = maps:values(held()),
    ?assertEqual(2, map_size(Holders)),
    ok = wasmtime_script_worker:stop(A),
    {ok, _} = wasmtime_script_worker:run(B, fixture(Config, echo)),
    ok = wasmtime_script_worker:stop(B),
    %% with no worker left, the next one captures anew
    timer:sleep(100),
    ?assertEqual(#{}, held()).

%% the images the node holds, from the state of their keeper
held() ->
    {state, Images} = sys:get_state(wasmtime_worker_images),
    Images.

bad_options(Config) ->
    process_flag(trap_exit, true),
    [
        {error, {bad_option, Key, Value}} = start(Config, #{Key => Value})
     || {Key, Value} <- [
            {compiled, true},
            {capture_timeout, 0},
            {runner_min_heap_words, -1},
            {capture_min_heap_words, lots}
        ]
    ],
    with(Config, #{compiled => false}, fun(_) -> ok end).

%% A floor that fits is the runner's; one that does not is left out.
heap_floors(Config) ->
    with(Config, #{runner_min_heap_words => 100_000, capture_min_heap_words => 100_000}, fun(W) ->
        {ok, _} = wasmtime_script_worker:run(W, fixture(Config, echo))
    end),
    with(
        Config,
        #{runner_min_heap_words => 10_000_000, limits => #{max_heap_words => 4_000_000}},
        fun(W) -> {ok, _} = wasmtime_script_worker:run(W, fixture(Config, echo)) end
    ).

%% After the first request an instance waits for the next, in its directory;
%% each request still starts from the image and sees its own source.
restore_ahead(Config) ->
    with(Config, #{restore_ahead => true}, fun(W) ->
        none = ahead(W),
        State = fixture(Config, state_change),
        {ok, #{result := #{~"n" := 1}}} = wasmtime_script_worker:run(W, State),
        Dir = waiting(W),
        %% the one restore is the next request's: this one used what waited
        ?assertEqual(
            1,
            restores(fun() ->
                {ok, #{result := #{~"n" := 1}}} = wasmtime_script_worker:run(W, State),
                _ = waiting(W)
            end)
        ),
        ?assertNot(filelib:is_dir(Dir)),
        {ok, #{result := #{~"answer" := 42}}} =
            wasmtime_script_worker:run(W, fixture(Config, echo))
    end),
    {ok, W2} = start(Config, #{restore_ahead => true}),
    {ok, _} = wasmtime_script_worker:run(W2, fixture(Config, echo)),
    Left = waiting(W2),
    ok = wasmtime_script_worker:stop(W2),
    ?assertNot(filelib:is_dir(Left)),
    process_flag(trap_exit, true),
    {error, {bad_option, restore_ahead, yes}} = start(Config, #{restore_ahead => yes}),
    ok.

%% An instance that is not what the request would restore is not used.
ahead_with_another_shape(Config) ->
    with(Config, #{restore_ahead => true}, fun(W) ->
        Echo = fixture(Config, echo),
        {ok, _} = wasmtime_script_worker:run(W, Echo),
        _ = waiting(W),
        Index = ahead_index(),
        _ = sys:replace_state(W, fun(State) ->
            {ready, Inst, Shape, Dir} = element(Index, State),
            setelement(Index, State, {ready, Inst, Shape#{imports := []}, Dir})
        end),
        %% a restore for this request, and one for the next
        ?assertEqual(
            2,
            restores(fun() ->
                {ok, #{result := #{~"answer" := 42}}} = wasmtime_script_worker:run(W, Echo),
                _ = waiting(W)
            end)
        )
    end).

%% How many images processes started during Fun restored.
restores(Fun) ->
    1 = erlang:trace_pattern({wasmtime, restore, 3}, true, [global]),
    _ = erlang:trace(new_processes, true, [call]),
    try
        Fun()
    after
        _ = erlang:trace(new_processes, false, [call]),
        erlang:trace_pattern({wasmtime, restore, 3}, false, [global])
    end,
    traced(0).

traced(N) ->
    receive
        {trace, _, call, {wasmtime, restore, _}} -> traced(N + 1)
    after 100 -> N
    end.

%% where the worker's state keeps `ahead`, its ninth field
ahead_index() -> 10.

ahead(W) -> element(ahead_index(), sys:get_state(W)).

%% The directory of the instance restored ahead, once there is one.
waiting(W) ->
    waiting(W, 500).

waiting(_, 0) ->
    ct:fail(nothing_restored_ahead);
waiting(W, Tries) ->
    case ahead(W) of
        {ready, _, _, Dir} ->
            Dir;
        _ ->
            timer:sleep(10),
            waiting(W, Tries - 1)
    end.

%% ------------------------------------------------------------------- python

python_entry(Config) ->
    Entry = ~"import worker\nworker.set_entry(lambda c: {'answer': c['value'] + 1})\n",
    with(Config, #{entry => Entry}, fun(W) ->
        {ok, #{result := #{~"answer" := 42}}} =
            wasmtime_script_worker:run(W, #{context => #{~"value" => 41}}),
        {ok, #{result := #{~"answer" := 8}}} = wasmtime_script_worker:run(W, #{
            source => ~"def main(c):\n    return {'answer': 8}\n"
        })
    end),
    process_flag(trap_exit, true),
    {error, {capture_failed, #{kind := adapter_failure}}} =
        start(Config, #{entry => ~"x = 1\n"}),
    ok.
