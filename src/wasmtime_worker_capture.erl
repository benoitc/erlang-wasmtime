-module(wasmtime_worker_capture).
-moduledoc false.
%% Starts an adapter's runtime once and takes the snapshot every request of a
%% script worker restores (wasmtime_worker_adapter:snapshot_capability/1).

-export([capture/3, artifact/2]).

%% Run `Fun` (an adapter's `artifact/1` call) in a linked, monitored child under
%% Timeout so a hanging or crashing adapter cannot wedge worker or supervisor
%% startup. Module cache claims acquired by the child transfer atomically to
%% the worker.
-spec artifact(fun(() -> term()), timeout()) ->
    {ok, term()} | {error, wasmtime_worker_error:worker_error()}.
artifact(Fun, Timeout) ->
    Parent = self(),
    Ref = make_ref(),
    {Pid, Mon} = spawn_opt(
        fun() ->
            Res = Fun(),
            ok = transfer_artifact_claims(Res, Parent),
            Parent ! {Ref, Res}
        end,
        [link, monitor]
    ),
    await_artifact(Pid, Mon, Ref, Timeout).

await_artifact(Pid, Mon, Ref, Timeout) ->
    receive
        {Ref, Res} ->
            clean_artifact_child(Pid, Mon),
            artifact_result(Res);
        {'DOWN', Mon, process, Pid, Reason} ->
            flush_exit(Pid),
            {error,
                wasmtime_worker_error:worker(crashed, ~"artifact callback crashed", #{
                    reason => Reason
                })}
    after Timeout ->
        exit(Pid, kill),
        clean_artifact_child(Pid, Mon),
        {error,
            wasmtime_worker_error:worker(timeout, ~"artifact callback timed out", #{
                artifact_timeout => Timeout
            })}
    end.

transfer_artifact_claims({ok, _}, Parent) ->
    wasmtime_module_cache:transfer_claims(self(), Parent);
transfer_artifact_claims(_, _Parent) ->
    ok.

artifact_result({ok, _} = Ok) ->
    Ok;
artifact_result({error, #{} = Error}) ->
    {error, Error};
artifact_result(Other) ->
    {error,
        wasmtime_worker_error:adapter(
            adapter_failure, ~"artifact/1 returned an unexpected value", #{value => Other}
        )}.

clean_artifact_child(Pid, Mon) ->
    unlink(Pid),
    demonitor(Mon, [flush]),
    flush_exit(Pid).

flush_exit(Pid) ->
    receive
        {'EXIT', Pid, _} -> ok
    after 0 -> ok
    end.

%% In a process of its own, under Timeout: a runtime that never comes up costs
%% that and no more. Spawn are its spawn options, the heap's.
-spec capture(wasmtime_worker_adapter:snapshot_cap(), map(), #{
    timeout := timeout(), spawn := list()
}) -> {ok, wasmtime:snapshot()} | {error, wasmtime_worker_error:worker_error()}.
capture(Cap, Limits, #{timeout := Timeout, spawn := Spawn}) ->
    Parent = self(),
    Ref = make_ref(),
    {Pid, Monitor} = spawn_opt(
        fun() -> Parent ! {Ref, run(Cap, Limits, Timeout)} end, [monitor | Spawn]
    ),
    receive
        {Ref, Result} ->
            demonitor(Monitor, [flush]),
            Result;
        {'DOWN', Monitor, process, Pid, Reason} ->
            {error, wasmtime_worker_error:worker(crashed, ~"the capture died", #{reason => Reason})}
    after Timeout ->
        exit(Pid, kill),
        demonitor(Monitor, [flush]),
        {error,
            wasmtime_worker_error:worker(timeout, ~"the capture did not finish", #{
                capture_timeout => Timeout
            })}
    end.

run(#{module := Module, imports := #{bindings := Bindings}} = Cap, Limits, Timeout) ->
    Options0 = maps:merge(maps:get(options, Cap, #{}), maps:with([max_memory_pages, fuel], Limits)),
    Options = Options0#{snapshotable => true, timeout => Timeout},
    case wasmtime:instantiate(Module, Bindings, Options) of
        {ok, Inst} ->
            try
                initialized(maps:get(init, Cap), Inst, Cap)
            after
                wasmtime:destroy(Inst)
            end;
        {error, Error} ->
            {error, wasmtime_worker_error:runtime(Error)}
    end.

initialized([{call, Name, Args} | Rest], Inst, Cap) ->
    case wasmtime:call(Inst, Name, Args) of
        {ok, _} -> initialized(Rest, Inst, Cap);
        {error, Error} -> {error, wasmtime_worker_error:runtime(Error, #{call => Name})}
    end;
initialized([], Inst, #{validate := Validate, version := Version}) ->
    maybe
        ok ?= Validate(Inst),
        Keys = #{version => Version, compatibility_key => Version},
        case wasmtime:snapshot(Inst, Keys) of
            {ok, Image} -> {ok, Image};
            {error, Error} -> {error, wasmtime_worker_error:runtime(Error)}
        end
    end.
