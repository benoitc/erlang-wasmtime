%% What removes a script worker's request directories: after the answer,
%% bounded, and after a worker or a node that died.
-module(wasmtime_reaper_SUITE).
-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([all/0, init_per_suite/1, end_per_suite/1, init_per_testcase/2, end_per_testcase/2]).
-export([
    cleaned_after_the_answer/1,
    a_dead_worker_leaves_nothing/1,
    cleanup_is_bounded/1,
    a_cleanup_past_its_time/1,
    earlier_runs_are_swept/1,
    unknown_options_are_refused/1,
    invalid_options_are_refused/1,
    without_the_application/1
]).

-define(W, wasmtime_script_worker).
-define(A, wasmtime_test_adapter).

all() ->
    [
        cleaned_after_the_answer,
        a_dead_worker_leaves_nothing,
        cleanup_is_bounded,
        a_cleanup_past_its_time,
        earlier_runs_are_swept,
        unknown_options_are_refused,
        invalid_options_are_refused,
        without_the_application
    ].

init_per_suite(Config) -> wasmtime_test:needs([compiler, wat, wasi], Config).

end_per_suite(_) -> ok.

init_per_testcase(_, Config) ->
    Root = filename:join(
        ?config(priv_dir, Config), integer_to_list(erlang:unique_integer([positive]))
    ),
    ok = filelib:ensure_path(Root),
    [{root, Root} | Config].

end_per_testcase(_, _) ->
    ok = stop_app(),
    ok.

start_app(Config) -> start_app(Config, #{}).

start_app(Config, Options) ->
    ok = stop_app(),
    _ = application:load(erlang_wasmtime),
    ok = application:set_env(erlang_wasmtime, scratch_roots, #{scratch => ?config(root, Config)}),
    ok = application:set_env(erlang_wasmtime, reaper_options, Options),
    {ok, _} = application:ensure_all_started(erlang_wasmtime),
    ok.

stop_app() ->
    _ = application:stop(erlang_wasmtime),
    application:unset_env(erlang_wasmtime, scratch_roots),
    application:unset_env(erlang_wasmtime, reaper_options).

worker() ->
    {ok, W} = ?W:start_link(?A, #{}),
    W.

request(Extra) -> maps:merge(#{notify => self(), files => [{~"a", ~"x"}]}, Extra).

prepared() ->
    receive
        {prepared, Dir} -> filename:dirname(Dir)
    after 5000 -> ct:fail(not_prepared)
    end.

cleaned() ->
    receive
        {cleaned, _} -> ok
    after 5000 -> ct:fail(not_cleaned)
    end.

until(Check) -> until(Check, 500).

until(_, 0) ->
    ct:fail(never);
until(Check, Tries) ->
    case Check() of
        true ->
            ok;
        false ->
            timer:sleep(10),
            until(Check, Tries - 1)
    end.

gone(Dir) -> until(fun() -> not filelib:is_dir(Dir) end).

%% The answer does not wait for the cleanup.
cleaned_after_the_answer(Config) ->
    ok = start_app(Config),
    W = worker(),
    {ok, _} = ?W:run(W, request(#{cleanup_sleep => 300})),
    Dir = prepared(),
    true = filelib:is_dir(Dir),
    #{running := 1, live := 0, capacity := 264} = ?W:cleanup_stats(),
    [#{state := running, guardian := W, delivered := true, id := Id}] = ?W:cleanup_requests(),
    ?assertEqual(filename:basename(Dir), Id),
    ok = cleaned(),
    ok = gone(Dir),
    ok = until(fun() -> ?W:cleanup_requests() =:= [] end),
    #{running := 0, queued := 0, live := 0, failed := 0} = ?W:cleanup_stats(),
    ok = ?W:stop(W).

a_dead_worker_leaves_nothing(Config) ->
    ok = start_app(Config),
    process_flag(trap_exit, true),
    W = worker(),
    {ok, _} = ?W:submit(W, request(#{call => {~"spin", []}})),
    Dir = prepared(),
    %% once the reaper has what cleanup/1 is to get
    ok = until(fun() -> [true] =:= [D || #{delivered := D} <- ?W:cleanup_requests()] end),
    exit(W, kill),
    ok = cleaned(),
    ok = gone(Dir).

cleanup_is_bounded(Config) ->
    ok = start_app(Config, #{max_cleanup_jobs => 1, cleanup_queue_len => 1}),
    W = worker(),
    Slow = request(#{cleanup_sleep => 400}),
    {ok, _} = ?W:run(W, Slow),
    {ok, _} = ?W:run(W, Slow),
    #{running := 1, queued := 1, capacity := 2} = ?W:cleanup_stats(),
    {error, #{class := worker, kind := cleanup_saturated, ctx := #{capacity := 2}}} =
        ?W:submit(W, Slow),
    ok = cleaned(),
    ok = cleaned(),
    ok = until(fun() -> ?W:cleanup_requests() =:= [] end),
    {ok, _} = ?W:run(W, request(#{})),
    ok = ?W:stop(W).

%% It is killed, and the directory removed without it.
a_cleanup_past_its_time(Config) ->
    ok = start_app(Config, #{cleanup_timeout => 100}),
    W = worker(),
    {ok, _} = ?W:run(W, request(#{cleanup_sleep => 60_000})),
    Dir = prepared(),
    ok = gone(Dir),
    ok = until(fun() -> ?W:cleanup_requests() =:= [] end),
    #{failed := 1} = ?W:cleanup_stats(),
    {ok, _} = ?W:run(W, request(#{raise => cleanup})),
    ok = gone(prepared()),
    ok = until(fun() -> maps:get(failed, ?W:cleanup_stats()) =:= 2 end),
    ok = ?W:stop(W).

earlier_runs_are_swept(Config) ->
    Root = ?config(root, Config),
    Old = filename:join(Root, "req-000000000000-AAAA"),
    Kept = [
        filename:join(Root, "other"),
        filename:join(Root, binary_to_list(wasmtime_worker_reaper:name()))
    ],
    [ok = filelib:ensure_path(filename:join(D, "ro")) || D <- [Old | Kept]],
    ok = start_app(Config),
    ok = gone(Old),
    timer:sleep(100),
    [true = filelib:is_dir(D) || D <- Kept],
    ok.

unknown_options_are_refused(Config) ->
    ok = stop_app(),
    _ = application:load(erlang_wasmtime),
    ok = application:set_env(erlang_wasmtime, scratch_roots, #{scratch => ?config(root, Config)}),
    ok = application:set_env(erlang_wasmtime, reaper_options, #{retries => 3}),
    {error, Reason} = application:ensure_all_started(erlang_wasmtime),
    ?assertNotEqual(
        nomatch, string:find(io_lib:format("~p", [Reason]), "unknown_reaper_option")
    ).

invalid_options_are_refused(Config) ->
    BadCases = [
        {#{max_cleanup_jobs => 0}, "invalid_reaper_option"},
        {#{max_cleanup_jobs => -1}, "invalid_reaper_option"},
        {#{cleanup_queue_len => -1}, "invalid_reaper_option"},
        {#{cleanup_timeout => 0}, "invalid_reaper_option"},
        {#{cleanup_timeout => infinity}, "invalid_reaper_option"},
        {not_a_map, "invalid_reaper_options"}
    ],
    lists:foreach(
        fun({Opts, Expected}) ->
            ok = stop_app(),
            _ = application:load(erlang_wasmtime),
            ok = application:set_env(
                erlang_wasmtime, scratch_roots, #{scratch => ?config(root, Config)}
            ),
            ok = application:set_env(erlang_wasmtime, reaper_options, Opts),
            {error, Reason} = application:ensure_all_started(erlang_wasmtime),
            ?assertNotEqual(nomatch, string:find(io_lib:format("~p", [Reason]), Expected))
        end,
        BadCases
    ),
    %% zero queue length with at least one job is valid
    ok = start_app(Config, #{max_cleanup_jobs => 1, cleanup_queue_len => 0}),
    #{capacity := 1} = ?W:cleanup_stats(),
    ok.

%% The worker cleans up itself, before it answers.
without_the_application(Config) ->
    ok = stop_app(),
    ok = application:set_env(erlang_wasmtime, scratch_roots, #{scratch => ?config(root, Config)}),
    W = worker(),
    {ok, _} = ?W:run(W, request(#{})),
    Dir = prepared(),
    ok = cleaned(),
    false = filelib:is_dir(Dir),
    ?assertEqual(#{}, ?W:cleanup_stats()),
    ?assertEqual([], ?W:cleanup_requests()),
    ok = ?W:stop(W).
