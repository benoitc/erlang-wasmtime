-module(wasmtime_worker_capture).
-moduledoc false.
%% Starts an adapter's runtime once and takes the snapshot every request of a
%% script worker restores (wasmtime_worker_adapter:snapshot_capability/1).

-export([capture/3]).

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
