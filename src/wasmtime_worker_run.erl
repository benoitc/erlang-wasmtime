-module(wasmtime_worker_run).
-moduledoc false.
%% One request of a wasmtime_script_worker, in a process of its own: what the
%% adapter needs is checked and staged, the guest instantiated or restored and
%% called, and what happened handed back to the adapter.

-export([run/3, channel_write/2, timed_out/1]).

-export_type([snapshot/0]).

-type snapshot() :: #{
    image := wasmtime:snapshot(),
    module := wasmtime:module_ref(),
    version := binary(),
    post_restore := fun((wasmtime:instance(), map()) -> ok | {error, map()})
}.

%% the process dictionary key of the result channel
-define(RESULT, '$wasmtime_worker_result').

-spec timed_out(map()) -> wasmtime_worker_error:worker_error().
timed_out(Limits) ->
    wasmtime_worker_error:worker(timeout, ~"the request ran past its deadline", #{
        timeout => maps:get(timeout, Limits)
    }).

%% One request, start to finish, in its own process. It only ever sends
%% `prepared` and `outcome`; cleaning is the worker's, which outlives it.
run(Worker, Ref, Job) ->
    Mon = monitor(process, Worker),
    Outcome =
        try
            execute(Worker, Ref, Job)
        catch
            throw:{outcome, Thrown} -> Thrown
        end,
    receive
        {'DOWN', Mon, process, Worker, _} -> ok
    after 0 -> Worker ! {outcome, Ref, Outcome}
    end.

execute(Worker, Ref, #{adapter := Adapter, artifact := Artifact, request := Request} = Job) ->
    Needs = ok_or_stop(Adapter:requirements(Request, Artifact)),
    ok = admit(Needs, Job),
    Env = environment(Needs, Job),
    Made = Job#{worker => Worker, ref => Ref, mounts => maps:keys(maps:get(mounts, Env))},
    {Spec, AState} =
        case Adapter:prepare(Request, Artifact, Env) of
            {ok, S, A} ->
                prepared_state(Worker, Ref, Job, A),
                {S, A};
            {error, Error, A} ->
                prepared_state(Worker, Ref, Job, A),
                refuse(Error)
        end,
    _ =
        maps:get(invoke, Spec) =:= [] andalso
            refuse(
                wasmtime_worker_error:adapter(adapter_failure, ~"the spec runs nothing", #{})
            ),
    Inst = instantiate(Spec, Made),
    try
        Result = invoke(maps:get(invoke, Spec), Inst, Adapter, AState, Job, []),
        Written = channels(Inst, Spec, Job),
        Adapter:decode(Result#{channels => Written#{result => result_channel(Job)}}, AState)
    after
        wasmtime:destroy(Inst)
    end.

%% What cleanup/1 is to get, to the worker and to the reaper, which has it
%% even if the worker dies.
prepared_state(Worker, Ref, #{adapter := Adapter, dir := Dir}, State) ->
    ok = wasmtime_worker_reaper:prepared(Dir, Adapter, State),
    Worker ! {prepared, Ref, State}.

-spec refuse(term()) -> no_return().
refuse(Error) -> throw({outcome, {error, Error}}).

ok_or_stop({ok, Value}) -> Value;
ok_or_stop({error, Error}) -> refuse(Error).

%% What the request needs against what the worker allows.
admit(Needs, #{limits := Limits, trusted := Trusted}) ->
    Checks = [
        {timeout, maps:get(min_timeout, Needs, 0), min},
        {max_memory_pages, maps:get(min_memory_pages, Needs, 0), min},
        {max_request_bytes, maps:get(request_bytes, Needs, 0), min},
        {max_staged_bytes, maps:get(staged_bytes, Needs, 0), min},
        {max_staged_files, maps:get(staged_files, Needs, 0), min}
    ],
    [
        insufficient(Key, Need, Limit)
     || {Key, Need, min} <- Checks,
        Limit <- [maps:get(Key, Limits, infinity)],
        Limit =/= infinity,
        Need > Limit
    ],
    Writable = [N || N := #{mode := write} <- maps:get(mounts, Needs, #{})],
    _ = Writable =:= [] orelse Trusted orelse insufficient(trusted, Writable, false),
    ok.

-spec insufficient(atom(), term(), term()) -> no_return().
insufficient(Key, Need, Limit) ->
    refuse(
        wasmtime_worker_error:worker(
            insufficient_limit, ~"the request needs more than the worker allows", #{
                limit => Key, needed => Need, allowed => Limit
            }
        )
    ).

%% The mounts, made, and the function that stages a file under one.
environment(Needs, #{dir := Dir, limits := Limits, deadline := Deadline}) ->
    Mounts =
        #{
            Name => M#{host_dir => filename:join(Dir, atom_to_binary(Name))}
         || Name := M <- maps:get(mounts, Needs, #{})
        },
    [ok = filelib:ensure_path(Host) || _ := #{host_dir := Host} <- Mounts],
    put(staged, #{}),
    Bound = maps:get(max_result_bytes, Limits, infinity),
    put(?RESULT, {[], 0}),
    #{
        mounts => Mounts,
        deadline => Deadline,
        limits => Limits,
        channels => #{result => {?RESULT, Bound}},
        stage => fun(Mount, Path, Bytes) -> stage(Mounts, Limits, Mount, Path, Bytes) end
    }.

%% A file rewritten counts once, at its last size.
stage(Mounts, Limits, Mount, Path, Bytes) ->
    Data = iolist_to_binary(Bytes),
    Staged = (get(staged))#{{Mount, Path} => byte_size(Data)},
    Count = map_size(Staged),
    Total = lists:sum(maps:values(Staged)),
    MaxBytes = maps:get(max_staged_bytes, Limits, infinity),
    MaxFiles = maps:get(max_staged_files, Limits, infinity),
    case {Mounts, safe_path(Path)} of
        {#{Mount := #{host_dir := Host}}, true} when Count =< MaxFiles, Total =< MaxBytes ->
            File = filename:join(Host, Path),
            ok = filelib:ensure_dir(File),
            ok = file:write_file(File, Data),
            _ = put(staged, Staged),
            ok;
        {#{Mount := _}, true} ->
            {error,
                wasmtime_worker_error:worker(
                    insufficient_limit, ~"staging past the worker's bound", #{
                        limit => staged, files => Count, bytes => Total
                    }
                )};
        _ ->
            {error,
                wasmtime_worker_error:worker(
                    bad_stage_path, ~"not a path under a declared mount", #{
                        mount => Mount, path => Path
                    }
                )}
    end.

%% Relative, and every component a plain name: nothing leaves the mount.
safe_path(Path) when is_binary(Path), Path =/= <<>> ->
    filename:pathtype(Path) =:= relative andalso
        lists:all(
            fun(Part) -> Part =/= ~".." andalso Part =/= ~"." andalso Part =/= <<>> end,
            binary:split(Path, ~"/", [global])
        );
safe_path(_) ->
    false.

%% A reactor whose module was captured at start is restored from that image;
%% anything else is instantiated. stdout and stderr are the worker's:
%% captured, and bounded.
instantiate(
    #{module := Module, imports := #{bindings := Bindings}} = Spec, #{limits := Limits} = Job
) ->
    Options0 = maps:get(options, Spec, #{}),
    Options1 =
        case Options0 of
            #{wasi := Wasi} ->
                Options0#{
                    wasi := Wasi#{
                        stdout => capture,
                        stderr => capture,
                        output_limit => output_limit(Limits)
                    }
                };
            _ ->
                Options0
        end,
    Options = maps:merge(Options1, maps:with([max_memory_pages, fuel], Limits)),
    %% the request's host calls, its start section's included
    {Counted, _} = wasmtime_host_budget:wrap(
        Bindings, maps:get(max_host_calls, Limits, undefined)
    ),
    case {maps:get(mode, Spec), maps:get(snapshot, Job)} of
        {reactor, #{module := Module} = Snapshot} ->
            restore(Snapshot, Counted, Options, Job);
        _ ->
            ok = discard(Job),
            ok_or_refuse(wasmtime:instantiate(Module, Counted, Options))
    end.

restore(#{image := Image, version := Version, post_restore := Restored}, Imports, Options0, Job) ->
    Options = Options0#{compatibility_key => Version},
    Inst = restored(Image, Imports, Options, Job),
    #{module := Module} = wasmtime:snapshot_info(Image),
    case Restored(Inst, #{module => Module, version => Version}) of
        ok ->
            Inst;
        {error, Error} ->
            ok = wasmtime:destroy(Inst),
            refuse(Error)
    end.

%% The instance restored ahead when it is what this request would restore,
%% else one restored now. With `restore_ahead`, the worker learns what to
%% restore next.
restored(Image, Imports, Options, #{ahead := off}) ->
    ok_or_refuse(wasmtime:restore(Image, Imports, Options));
restored(Image, Imports, Options, #{ahead := Ahead, dir := Dir, mounts := Mounts} = Job) ->
    #{worker := Worker, ref := Ref} = Job,
    Shape = wasmtime_worker_ahead:shape(Options, Imports, Mounts, Dir),
    Worker ! {shape, Ref, Shape},
    case Ahead of
        {ready, Inst, Shape} ->
            ok = wasmtime_worker_ahead:forward(Imports),
            Inst;
        _ ->
            ok = discard(Job),
            ok_or_refuse(wasmtime:restore(Image, Imports, Options))
    end.

%% An instance restored ahead that this request cannot use.
discard(#{ahead := {ready, Inst, _}}) -> wasmtime:destroy(Inst);
discard(_) -> ok.

ok_or_refuse({ok, Inst}) -> Inst;
ok_or_refuse({error, Error}) -> refuse(wasmtime_worker_error:runtime(Error)).

%% The result channel lives in the runner, which serves the guest's host
%% calls. Past its bound nothing more is kept, and the request fails.
channel_write({?RESULT, Bound}, Data) ->
    Bytes = iolist_to_binary(Data),
    _ =
        case get(?RESULT) of
            {overflow, Size} ->
                put(?RESULT, {overflow, Size + byte_size(Bytes)});
            {Kept, Size} when Bound =:= infinity; Size + byte_size(Bytes) =< Bound ->
                put(?RESULT, {[Kept, Bytes], Size + byte_size(Bytes)});
            {_, Size} ->
                put(?RESULT, {overflow, Size + byte_size(Bytes)})
        end,
    ok.

-spec result_channel(map()) -> binary().
result_channel(#{limits := Limits}) ->
    case get(?RESULT) of
        {overflow, Size} ->
            refuse(
                wasmtime_worker_error:worker(
                    result_limit, ~"the guest's result is past its bound", #{
                        limit => maps:get(max_result_bytes, Limits), size => Size
                    }
                )
            );
        {Kept, _} ->
            iolist_to_binary(Kept)
    end.

output_limit(#{max_output_bytes := #{stdout := Out, stderr := Err}}) -> max(Out, Err);
output_limit(#{max_output_bytes := N}) -> N.

%% Each call on the time the request has left. The adapter says what a
%% result means; a timeout is the worker's to name.
invoke([], _Inst, _Adapter, _AState, _Job, Values) ->
    result(returned, Values, undefined, undefined);
invoke([{call, Name, Args} | Rest], Inst, Adapter, AState, #{deadline := Deadline} = Job, _Values) ->
    Result = wasmtime:call(Inst, Name, Args, call_options(Deadline, Job)),
    case {Result, Adapter:classify(Result, AState)} of
        {{error, #{kind := timeout}}, _} ->
            refuse(timed_out(maps:get(limits, Job)));
        {{ok, Values}, continue} ->
            invoke(Rest, Inst, Adapter, AState, Job, Values);
        {{error, _}, continue} ->
            invoke(Rest, Inst, Adapter, AState, Job, []);
        {{ok, Values}, {stop, returned}} ->
            result(returned, Values, undefined, undefined);
        {{error, Error}, {stop, {exited, Code}}} ->
            result(exited, [], Code, Error);
        {{error, Error}, {stop, _}} ->
            result(trapped, [], undefined, Error);
        {{ok, _}, {stop, {exited, Code}}} ->
            result(exited, [], Code, undefined);
        {{ok, _}, {stop, trapped}} ->
            result(trapped, [], undefined, undefined)
    end.

result(Outcome, Values, Exit, Error) ->
    #{outcome => Outcome, values => Values, exit => Exit, error => Error}.

call_options(infinity, _Job) ->
    #{};
call_options(Deadline, #{limits := Limits}) ->
    case Deadline - erlang:monotonic_time(millisecond) of
        Left when Left > 0 -> #{timeout => Left};
        _ -> refuse(timed_out(Limits))
    end.

%% What the guest wrote. Output past the bound was dropped by the capture,
%% and a request that lost output does not get a partial answer.
channels(Inst, #{options := #{wasi := _}}, #{limits := Limits}) ->
    case wasmtime:read_output(Inst) of
        {ok, {Out, Err, {0, 0}}} ->
            #{stdout => Out, stderr => Err};
        {ok, {_, _, {DroppedOut, DroppedErr}}} ->
            refuse(
                wasmtime_worker_error:worker(
                    output_limit, ~"the guest wrote past the output bound", #{
                        limit => maps:get(max_output_bytes, Limits),
                        dropped => #{stdout => DroppedOut, stderr => DroppedErr}
                    }
                )
            )
    end;
channels(_Inst, _Spec, _Job) ->
    #{stdout => <<>>, stderr => <<>>}.
