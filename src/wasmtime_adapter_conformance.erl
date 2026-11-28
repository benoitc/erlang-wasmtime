-module(wasmtime_adapter_conformance).
-moduledoc """
One list of cases to run against any `wasmtime_worker_adapter`: erlang_wasm's
`wasm_adapter_conformance`.

A Common Test suite supplies a context and delegates; it writes no case of its
own:

```erlang
all() -> wasmtime_adapter_conformance:base_cases() ++
             wasmtime_adapter_conformance:capability_cases(my_adapter).

init_per_testcase(_, Config) ->
    Start = fun(Opts) -> wasmtime_script_worker:start_link(my_adapter, Opts) end,
    {ok, Worker} = Start(#{root => scratch}),
    [{kit, #{adapter => my_adapter, worker => Worker, root => Root, start => Start}} | Config].

echo_returns_a_result(Config) ->
    wasmtime_adapter_conformance:echo_returns_a_result(?config(kit, Config)).
```

The context is `#{adapter, worker, root, start}` and, for an adapter whose
`artifact/1` needs options, `artifact_opts`. `root` is the directory the
workers' request directories go under, and the application must be started.

The kit never looks inside a request: it submits what
`conformance_fixtures/1` handed it and asserts what can be observed. The base
cases apply to every adapter. The others apply when the adapter supplies the
fixture under `by_capability`:

- `stage_probe`: a request whose adapter, given `stage_probe => {Mount,
  [{Path, Bytes}]}`, stages each and answers `#{probe => [ok | Kind]}`, and
  given `write_mount => true`, declares a writable mount;
- `cleanup_marker`: the adapter writes the file named by `cleanup_marker` in
  its `cleanup/1`, for any request;
- `framed_stream`: a request whose guest writes more than 64 bytes;
- `classify_stop` and `classify_continue`: the same failing first call, which
  `classify/2` stops on and continues past, so the answers differ;
- `invoke_once` and `invoke_twice`: a guest that exits on its first call,
  with one call and with two, answering the same;
- `empty_invoke`: a request whose execution spec runs nothing.

erlang_wasm's cases about its journal, registered cleanup actions and a
suspended reaper have nothing to check here.
""".

-export([base_cases/0, capability_cases/1, capability_cases/2]).
-export([fixtures/1, fixtures/2, fixture/2, fixture/3, unsupported/2, has_capability/2]).

-export([
    echo_returns_a_result/1,
    a_guest_failure_is_a_worker_error/1,
    the_deadline_stops_a_runaway/1,
    cancel_stops_a_runaway/1,
    a_caller_that_dies_cancels/1,
    no_state_leaks_between_requests/1,
    errors_have_the_same_structure/1,
    a_second_submit_is_busy/1,
    await_after_acknowledgement_is_unknown/1,
    a_second_await_is_already_awaited/1,
    a_finite_await_leaves_the_slot_free/1,
    an_unacknowledged_outcome_survives/1,
    dead_worker_answers_with_a_value/1,
    the_request_directory_is_removed/1,
    repeated_requests_leak_nothing/1,
    the_reaper_finishes_what_a_killed_worker_left/1,
    declared_snapshots_export_the_callback/1,
    an_infinite_timeout_is_accepted/1
]).
-export([
    stage_refuses_an_undeclared_mount/1,
    stage_refuses_a_traversal_path/1,
    stage_refuses_an_absolute_path/1,
    stage_refuses_past_the_byte_bound/1,
    stage_refuses_past_the_file_bound/1,
    a_restage_debits_only_the_delta/1,
    a_writable_mount_needs_a_trusted_worker/1,
    cleanup_runs_after_a_trap/1,
    a_stream_bound_ends_the_request/1,
    the_adapter_decides_the_stop/1,
    an_exit_stops_the_remaining_invocations/1,
    an_empty_invoke_is_an_adapter_error/1
]).

-include_lib("stdlib/include/assert.hrl").

%% between two looks at something that is awaited
-define(TICK, 20).

-type context() :: #{
    adapter := module(),
    worker := pid(),
    root := file:filename_all(),
    start := fun((map()) -> {ok, pid()}),
    artifact_opts => map()
}.

-export_type([context/0]).

-doc "The cases every adapter has to pass.".
-spec base_cases() -> [atom()].
base_cases() ->
    [
        echo_returns_a_result,
        a_guest_failure_is_a_worker_error,
        the_deadline_stops_a_runaway,
        cancel_stops_a_runaway,
        a_caller_that_dies_cancels,
        no_state_leaks_between_requests,
        errors_have_the_same_structure,
        a_second_submit_is_busy,
        await_after_acknowledgement_is_unknown,
        a_second_await_is_already_awaited,
        a_finite_await_leaves_the_slot_free,
        an_unacknowledged_outcome_survives,
        dead_worker_answers_with_a_value,
        the_request_directory_is_removed,
        repeated_requests_leak_nothing,
        the_reaper_finishes_what_a_killed_worker_left,
        declared_snapshots_export_the_callback,
        an_infinite_timeout_is_accepted
    ].

-doc #{equiv => capability_cases(Adapter, #{})}.
-spec capability_cases(module()) -> [atom()].
capability_cases(Adapter) -> capability_cases(Adapter, #{}).

-doc "The cases the adapter's `by_capability` fixtures ask for.".
-spec capability_cases(module(), map()) -> [atom()].
capability_cases(Adapter, Opts) ->
    #{by_capability := By} = fixtures(Adapter, Opts),
    lists:append([cases_for(Key) || Key <- lists:sort(maps:keys(By))]).

cases_for(stage_probe) ->
    [
        stage_refuses_an_undeclared_mount,
        stage_refuses_a_traversal_path,
        stage_refuses_an_absolute_path,
        stage_refuses_past_the_byte_bound,
        stage_refuses_past_the_file_bound,
        a_restage_debits_only_the_delta,
        a_writable_mount_needs_a_trusted_worker
    ];
cases_for(cleanup_marker) ->
    [cleanup_runs_after_a_trap];
cases_for(framed_stream) ->
    [a_stream_bound_ends_the_request];
cases_for(classify_stop) ->
    [the_adapter_decides_the_stop];
cases_for(invoke_twice) ->
    [an_exit_stops_the_remaining_invocations];
cases_for(empty_invoke) ->
    [an_empty_invoke_is_an_adapter_error];
%% an adapter may carry fixtures for its own suite
cases_for(_) ->
    [].

-doc #{equiv => fixtures(Adapter, #{})}.
-spec fixtures(module()) -> wasmtime_worker_adapter:fixtures().
fixtures(Adapter) -> fixtures(Adapter, #{}).

-doc "The adapter's fixtures, for the artifact `Opts` give.".
-spec fixtures(module(), map()) -> wasmtime_worker_adapter:fixtures().
fixtures(Adapter, Opts) ->
    case Adapter:artifact(Opts) of
        {ok, Artifact} -> Adapter:conformance_fixtures(Artifact);
        %% loudly: an empty case list would look like a pass
        {error, Error} -> erlang:error({cannot_build_artifact, Adapter, Error})
    end.

-doc #{equiv => fixture(Adapter, Name, #{})}.
-spec fixture(module(), atom()) -> wasmtime_worker_adapter:request().
fixture(Adapter, Name) -> fixture(Adapter, Name, #{}).

-spec fixture(module(), atom(), map()) -> wasmtime_worker_adapter:request().
fixture(Adapter, Name, Opts) ->
    #{base := Base} = fixtures(Adapter, Opts),
    maps:get(Name, Base).

-doc "Whether the adapter declares the channel `Capability`, with an artifact of no options.".
-spec has_capability(module(), atom()) -> boolean().
has_capability(Adapter, Capability) ->
    {ok, Artifact} = Adapter:artifact(#{}),
    Capabilities = Adapter:capabilities(Artifact),
    lists:member(Capability, maps:get(input_channels, Capabilities, [])) orelse
        lists:member(Capability, maps:get(result_channels, Capabilities, [])).

-doc "Say that a capability the adapter does not declare was not checked.".
-spec unsupported(module(), atom()) -> ok.
unsupported(Adapter, Capability) ->
    logger:notice("~p does not declare ~p: reported, not passed", [Adapter, Capability]).

%% --------------------------------------------------------------------- base

-spec echo_returns_a_result(context()) -> term().
echo_returns_a_result(Ctx) ->
    ?assertMatch({ok, _}, run(Ctx, echo)).

-spec a_guest_failure_is_a_worker_error(context()) -> term().
a_guest_failure_is_a_worker_error(Ctx) ->
    {error, Error} = run(Ctx, failure),
    ?assert(wasmtime_worker_error:is_error(Error)),
    ?assert(lists:member(maps:get(kind, Error), wasmtime_worker_error:kinds())).

%% Twice what the adapter says the request needs, and a second for accepting
%% it, which is inside the deadline too.
-spec the_deadline_stops_a_runaway(context()) -> term().
the_deadline_stops_a_runaway(Ctx) ->
    Timeout = 2 * min_timeout(Ctx, runaway) + 1000,
    Worker = start(Ctx, #{limits => (limits(Ctx))#{timeout => Timeout}}),
    {error, Error} = wasmtime_script_worker:run(Worker, fix(Ctx, runaway)),
    ?assertEqual(timeout, maps:get(kind, Error)),
    ok = wasmtime_script_worker:stop(Worker).

-spec cancel_stops_a_runaway(context()) -> term().
cancel_stops_a_runaway(Ctx) ->
    Worker = patient(Ctx),
    {ok, Ref} = wasmtime_script_worker:submit(Worker, fix(Ctx, runaway)),
    ok = wasmtime_script_worker:cancel(Worker, Ref),
    {error, Error} = wasmtime_script_worker:await(Worker, Ref, patience(Ctx)),
    ?assertEqual(cancelled, maps:get(kind, Error)),
    ok = wasmtime_script_worker:stop(Worker).

-spec a_caller_that_dies_cancels(context()) -> term().
a_caller_that_dies_cancels(Ctx) ->
    Worker = patient(Ctx),
    Self = self(),
    Request = fix(Ctx, runaway),
    {Pid, Monitor} = spawn_monitor(fun() ->
        {ok, _} = wasmtime_script_worker:submit(Worker, Request),
        Self ! {?MODULE, submitted},
        receive
            never -> ok
        after infinity -> ok
        end
    end),
    receive
        {?MODULE, submitted} -> ok
    after 5_000 -> erlang:error(not_submitted)
    end,
    exit(Pid, kill),
    receive
        {'DOWN', Monitor, process, Pid, _} -> ok
    after infinity -> ok
    end,
    Echo = fix(Ctx, echo),
    ?assertMatch({ok, _}, until_free(Worker, Echo, ticks(Ctx))),
    ok = wasmtime_script_worker:stop(Worker).

-spec no_state_leaks_between_requests(context()) -> term().
no_state_leaks_between_requests(Ctx) ->
    ?assertEqual(run(Ctx, state_change), run(Ctx, state_change)).

-spec errors_have_the_same_structure(context()) -> term().
errors_have_the_same_structure(Ctx) ->
    {error, Error} = run(Ctx, failure),
    ?assertEqual([class, ctx, kind, msg], lists:sort(maps:keys(Error))),
    ?assert(wasmtime_worker_error:is_error(Error)).

-spec a_second_submit_is_busy(context()) -> term().
a_second_submit_is_busy(Ctx) ->
    Worker = patient(Ctx),
    {ok, Ref} = wasmtime_script_worker:submit(Worker, fix(Ctx, runaway)),
    {error, Error} = wasmtime_script_worker:submit(Worker, fix(Ctx, echo)),
    ?assertEqual(busy, maps:get(kind, Error)),
    ok = wasmtime_script_worker:cancel(Worker, Ref),
    ok = wasmtime_script_worker:stop(Worker).

-spec await_after_acknowledgement_is_unknown(context()) -> term().
await_after_acknowledgement_is_unknown(#{worker := Worker} = Ctx) ->
    {ok, Ref} = wasmtime_script_worker:submit(Worker, fix(Ctx, echo)),
    {ok, _} = wasmtime_script_worker:await(Worker, Ref, patience(Ctx)),
    {error, Error} = wasmtime_script_worker:await(Worker, Ref, 1_000),
    ?assertEqual(unknown_ref, maps:get(kind, Error)).

-spec a_second_await_is_already_awaited(context()) -> term().
a_second_await_is_already_awaited(Ctx) ->
    Worker = patient(Ctx),
    {ok, Ref} = wasmtime_script_worker:submit(Worker, fix(Ctx, runaway)),
    Self = self(),
    _ = spawn(fun() ->
        Self ! {?MODULE, waiting},
        wasmtime_script_worker:await(Worker, Ref, infinity)
    end),
    receive
        {?MODULE, waiting} -> ok
    after 5_000 -> erlang:error(no_waiter)
    end,
    ?assertEqual(already_awaited, second_await(Worker, Ref, ticks(Ctx))),
    ok = wasmtime_script_worker:cancel(Worker, Ref),
    ok = wasmtime_script_worker:stop(Worker).

-spec a_finite_await_leaves_the_slot_free(context()) -> term().
a_finite_await_leaves_the_slot_free(Ctx) ->
    Worker = patient(Ctx),
    {ok, Ref} = wasmtime_script_worker:submit(Worker, fix(Ctx, runaway)),
    {error, Still} = wasmtime_script_worker:await(Worker, Ref, 200),
    ?assertEqual(still_running, maps:get(kind, Still)),
    ok = wasmtime_script_worker:cancel(Worker, Ref),
    {error, Cancelled} = wasmtime_script_worker:await(Worker, Ref, patience(Ctx)),
    ?assertEqual(cancelled, maps:get(kind, Cancelled)),
    ok = wasmtime_script_worker:stop(Worker).

%% An outcome stays until it is taken, whenever that is.
-spec an_unacknowledged_outcome_survives(context()) -> term().
an_unacknowledged_outcome_survives(#{worker := Worker} = Ctx) ->
    {ok, Ref} = wasmtime_script_worker:submit(Worker, fix(Ctx, echo)),
    timer:sleep(patience(Ctx) div 3 + 500),
    ?assertMatch({ok, _}, wasmtime_script_worker:await(Worker, Ref, patience(Ctx))).

-spec dead_worker_answers_with_a_value(context()) -> term().
dead_worker_answers_with_a_value(Ctx) ->
    Worker = start(Ctx, #{}),
    ok = wasmtime_script_worker:stop(Worker),
    Echo = fix(Ctx, echo),
    ?assertMatch({error, #{kind := no_worker}}, wasmtime_script_worker:submit(Worker, Echo)),
    ?assertMatch({error, #{kind := no_worker}}, wasmtime_script_worker:run(Worker, Echo)),
    ?assertMatch({error, #{kind := no_worker}}, wasmtime_script_worker:cancel(Worker, make_ref())),
    ?assertMatch(
        {error, #{kind := no_worker}}, wasmtime_script_worker:await(Worker, make_ref(), 100)
    ).

-spec the_request_directory_is_removed(context()) -> term().
the_request_directory_is_removed(Ctx) ->
    {ok, _} = run(Ctx, echo),
    ?assertEqual([], swept(Ctx, ticks(Ctx))).

-spec repeated_requests_leak_nothing(context()) -> term().
repeated_requests_leak_nothing(#{worker := Worker} = Ctx) ->
    Echo = fix(Ctx, echo),
    [{ok, _} = wasmtime_script_worker:run(Worker, Echo) || _ <- lists:seq(1, 3)],
    ?assertEqual([], swept(Ctx, ticks(Ctx))),
    ?assertEqual([], until_cleaned(Worker, ticks(Ctx))).

-spec the_reaper_finishes_what_a_killed_worker_left(context()) -> term().
the_reaper_finishes_what_a_killed_worker_left(Ctx) ->
    Trapping = process_flag(trap_exit, true),
    Worker = start(Ctx, #{limits => (limits(Ctx))#{timeout => infinity}}),
    {ok, _} = wasmtime_script_worker:submit(Worker, fix(Ctx, runaway)),
    exit(Worker, kill),
    receive
        {'EXIT', Worker, _} -> ok
    after 5_000 -> erlang:error(still_alive)
    end,
    _ = process_flag(trap_exit, Trapping),
    ?assertEqual([], swept(Ctx, ticks(Ctx))),
    ?assertEqual([], until_cleaned(Worker, ticks(Ctx))).

-spec declared_snapshots_export_the_callback(context()) -> term().
declared_snapshots_export_the_callback(#{adapter := Adapter} = Ctx) ->
    {ok, Artifact} = Adapter:artifact(artifact_opts(Ctx)),
    Declared = maps:get(snapshots, Adapter:capabilities(Artifact)) =/= unsupported,
    ?assertEqual(Declared, erlang:function_exported(Adapter, snapshot_capability, 1)).

-spec an_infinite_timeout_is_accepted(context()) -> term().
an_infinite_timeout_is_accepted(Ctx) ->
    Worker = start(Ctx, #{limits => (limits(Ctx))#{timeout => infinity}}),
    ?assertMatch({ok, _}, wasmtime_script_worker:run(Worker, fix(Ctx, echo))),
    ok = wasmtime_script_worker:stop(Worker).

%% --------------------------------------------------------------- capability

-spec stage_refuses_an_undeclared_mount(context()) -> term().
stage_refuses_an_undeclared_mount(Ctx) ->
    ?assertEqual([bad_stage_path], probe(Ctx, #{}, nosuchmount, [{~"a.txt", ~"x"}])).

-spec stage_refuses_a_traversal_path(context()) -> term().
stage_refuses_a_traversal_path(Ctx) ->
    ?assertEqual([bad_stage_path], probe(Ctx, #{}, ro, [{~"../escape.txt", ~"x"}])),
    ?assertEqual([bad_stage_path], probe(Ctx, #{}, ro, [{~"a/../../b.txt", ~"x"}])).

-spec stage_refuses_an_absolute_path(context()) -> term().
stage_refuses_an_absolute_path(Ctx) ->
    ?assertEqual([bad_stage_path], probe(Ctx, #{}, ro, [{~"/absolute.txt", ~"x"}])).

-spec stage_refuses_past_the_byte_bound(context()) -> term().
stage_refuses_past_the_byte_bound(Ctx) ->
    ?assertEqual(
        [insufficient_limit],
        probe(Ctx, #{max_staged_bytes => 16}, ro, [{~"big.txt", binary:copy(~"x", 64)}])
    ).

-spec stage_refuses_past_the_file_bound(context()) -> term().
stage_refuses_past_the_file_bound(Ctx) ->
    ?assertEqual(
        [ok, insufficient_limit],
        probe(Ctx, #{max_staged_files => 1}, ro, [{~"a.txt", ~"a"}, {~"b.txt", ~"b"}])
    ).

%% Rewriting a file is paid for once.
-spec a_restage_debits_only_the_delta(context()) -> term().
a_restage_debits_only_the_delta(Ctx) ->
    Writes = [{~"a.txt", ~"aaaa"}, {~"a.txt", ~"bbbb"}, {~"a.txt", ~"cccc"}],
    ?assertEqual(
        [ok, ok, ok], probe(Ctx, #{max_staged_bytes => 8, max_staged_files => 1}, ro, Writes)
    ).

-spec a_writable_mount_needs_a_trusted_worker(context()) -> term().
a_writable_mount_needs_a_trusted_worker(Ctx) ->
    Request = (fix(Ctx, echo))#{write_mount => true},
    Untrusted = start(Ctx, #{}),
    {error, Error} = wasmtime_script_worker:run(Untrusted, Request),
    ?assertEqual(insufficient_limit, maps:get(kind, Error)),
    ok = wasmtime_script_worker:stop(Untrusted),
    Trusted = start(Ctx, #{trusted => true}),
    ?assertMatch({ok, _}, wasmtime_script_worker:run(Trusted, Request)),
    ok = wasmtime_script_worker:stop(Trusted).

-spec cleanup_runs_after_a_trap(context()) -> term().
cleanup_runs_after_a_trap(#{worker := Worker, root := Root} = Ctx) ->
    Marker = filename:join(Root, "cleanup-marker"),
    _ = file:delete(Marker),
    Request = (fix(Ctx, failure))#{cleanup_marker => Marker},
    {error, _} = wasmtime_script_worker:run(Worker, Request),
    ?assert(until(fun() -> filelib:is_file(Marker) end, ticks(Ctx))).

-spec a_stream_bound_ends_the_request(context()) -> term().
a_stream_bound_ends_the_request(Ctx) ->
    Worker = start(Ctx, #{limits => (limits(Ctx))#{max_output_bytes => 64}}),
    {error, Error} = wasmtime_script_worker:run(Worker, by(Ctx, framed_stream)),
    ?assertEqual(output_limit, maps:get(kind, Error)),
    ok = wasmtime_script_worker:stop(Worker).

-spec the_adapter_decides_the_stop(context()) -> term().
the_adapter_decides_the_stop(#{worker := Worker} = Ctx) ->
    Stopped = wasmtime_script_worker:run(Worker, by(Ctx, classify_stop)),
    Continued = wasmtime_script_worker:run(Worker, by(Ctx, classify_continue)),
    ?assertNotEqual(Stopped, Continued).

-spec an_exit_stops_the_remaining_invocations(context()) -> term().
an_exit_stops_the_remaining_invocations(#{worker := Worker} = Ctx) ->
    Once = wasmtime_script_worker:run(Worker, by(Ctx, invoke_once)),
    ?assertEqual(Once, wasmtime_script_worker:run(Worker, by(Ctx, invoke_twice))).

-spec an_empty_invoke_is_an_adapter_error(context()) -> term().
an_empty_invoke_is_an_adapter_error(#{worker := Worker} = Ctx) ->
    {error, Error} = wasmtime_script_worker:run(Worker, by(Ctx, empty_invoke)),
    ?assertEqual(adapter_failure, maps:get(kind, Error)).

%% ------------------------------------------------------------------ helpers

run(#{worker := Worker} = Ctx, Name) -> wasmtime_script_worker:run(Worker, fix(Ctx, Name)).

artifact_opts(Ctx) -> maps:get(artifact_opts, Ctx, #{}).

fix(#{adapter := Adapter} = Ctx, Name) -> fixture(Adapter, Name, artifact_opts(Ctx)).

by(#{adapter := Adapter} = Ctx, Name) ->
    #{by_capability := By} = fixtures(Adapter, artifact_opts(Ctx)),
    maps:get(Name, By).

%% The limits the suite's own workers get: the adapter's, when it has them.
limits(Ctx) -> maps:get(limits, artifact_opts(Ctx), #{}).

start(#{start := Start} = Ctx, Opts) ->
    {ok, Worker} = Start(maps:merge(#{limits => limits(Ctx)}, Opts)),
    Worker.

%% A deadline the adapter accepts, long enough that what stops a runaway is
%% what the case is about.
patient(Ctx) -> start(Ctx, #{limits => (limits(Ctx))#{timeout => patience(Ctx)}}).

min_timeout(#{adapter := Adapter} = Ctx, Name) ->
    {ok, Artifact} = Adapter:artifact(artifact_opts(Ctx)),
    {ok, Needs} = Adapter:requirements(fix(Ctx, Name), Artifact),
    maps:get(min_timeout, Needs).

%% How long this adapter's guest plausibly takes, in milliseconds: every wait
%% is a multiple of it.
patience(Ctx) -> max(2_000, 3 * min_timeout(Ctx, echo)).

ticks(Ctx) -> patience(Ctx) div ?TICK + 100.

%% Whether Check holds within Tries looks.
until(_, 0) ->
    false;
until(Check, Tries) ->
    case Check() of
        true ->
            true;
        false ->
            timer:sleep(?TICK),
            until(Check, Tries - 1)
    end.

until_free(_, _, 0) ->
    {error, gave_up};
until_free(Worker, Request, Tries) ->
    case wasmtime_script_worker:run(Worker, Request) of
        {error, #{kind := busy}} ->
            timer:sleep(?TICK),
            until_free(Worker, Request, Tries - 1);
        Outcome ->
            Outcome
    end.

second_await(_, _, 0) ->
    gave_up;
second_await(Worker, Ref, Tries) ->
    case wasmtime_script_worker:await(Worker, Ref, 100) of
        {error, #{kind := already_awaited}} ->
            already_awaited;
        _ ->
            timer:sleep(?TICK),
            second_await(Worker, Ref, Tries - 1)
    end.

%% The request directories under the root, once they are gone or the wait is
%% over. A worker with `restore_ahead` holds one for the next request.
swept(#{root := Root}, Tries) ->
    Left = fun() -> filelib:wildcard("req-*", unicode:characters_to_list(Root)) end,
    case until(fun() -> Left() =:= [] end, Tries) of
        true -> [];
        false -> Left()
    end.

until_cleaned(Worker, Tries) ->
    Mine = fun() ->
        [R || #{guardian := G} = R <- wasmtime_script_worker:cleanup_requests(), G =:= Worker]
    end,
    case until(fun() -> Mine() =:= [] end, Tries) of
        true -> [];
        false -> Mine()
    end.

probe(Ctx, Limits, Mount, Writes) ->
    Worker = start(Ctx, #{limits => maps:merge(limits(Ctx), Limits)}),
    Request = (by(Ctx, stage_probe))#{stage_probe => {Mount, Writes}},
    {ok, #{probe := Outcomes}} = wasmtime_script_worker:run(Worker, Request),
    ok = wasmtime_script_worker:stop(Worker),
    Outcomes.
