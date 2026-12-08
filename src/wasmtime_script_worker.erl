-module(wasmtime_script_worker).
-moduledoc """
Runs requests through an adapter, one at a time, each in a fresh instance
with its own directory, a deadline and bounded output. erlang_wasm's
`wasm_script_worker`, for this runtime.

```erlang
{ok, W} = wasmtime_script_worker:start_link(wasmtime_javascript_command, #{path => "qjs.wasm"}),
{ok, #{result := #{~"answer" := 42}}} =
    wasmtime_script_worker:run(W, ~"export function main(c) { return {answer: c.value + 1}; }", #{
        ~"value" => 41
    }).
```

`run/2,3` waits for the answer. `submit/2,3`, `await/3` and `cancel/2` do
the same work without your process waiting. A worker holds one request at
a time: a second `submit` answers `kind => busy`. Run a pool for
parallelism.

Each request runs in a process of its own, the runner, which makes the
instance, calls the guest and decodes what happened. The worker holds the
deadline: a runner still alive after it is killed, which interrupts the
guest. Whatever happens to the runner, the request's directory is removed
and the adapter's `cleanup/1` runs.

See [scripting](scripting.md) for the options and what is not here.
""".

-behaviour(gen_server).

-export([start_link/2, start_link/3, stop/1]).
-export([submit/2, submit/3, await/3, cancel/2, run/2, run/3]).
-export([default_limits/0, roots/0, channel_write/2]).
-export([cleanup_stats/0, cleanup_requests/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

%% The ceilings a worker starts with, over wasmtime_limits:untrusted/0.
%% docs/scripting.md lists them; docs/design.md says why.
-define(WORKER_LIMITS, #{
    timeout => 5_000,
    max_output_bytes => 1_048_576,
    max_request_bytes => 1_048_576,
    max_staged_bytes => 8_388_608,
    max_staged_files => 64,
    max_result_bytes => 1_048_576
}).
%% one adapter artifact load, at start; bounds a hanging artifact/1 callback
-define(ARTIFACT_TIMEOUT, 30_000).
%% one snapshot capture, at start; CPython needs more and its caller says so
-define(CAPTURE_TIMEOUT, 60_000).
%% How long past the deadline the worker waits for the runner, which
%% interrupts the guest at the deadline itself, before killing it.
-define(KILL_GRACE, 500).

-record(state, {
    adapter :: module(),
    artifact :: term(),
    limits :: map(),
    trusted :: boolean(),
    root :: binary(),
    %% what every request restores, for an adapter that captures one
    snapshot = none :: none | map(),
    %% the heap floor of a request's runner, 0 for none
    floor = 0 :: non_neg_integer(),
    %% `restore_ahead`: off, or what to restore, learned from the last
    %% request, and the instance restored while idle with its directory
    shape = off :: off | unknown | map(),
    ahead = none ::
        none
        | {building, reference(), pid(), reference(), binary()}
        | {ready, wasmtime:instance(), map(), binary()},
    %% in flight, at most one
    ref :: undefined | reference(),
    runner :: undefined | pid(),
    rmon :: undefined | reference(),
    smon :: undefined | reference(),
    timer :: undefined | reference(),
    dir :: undefined | binary(),
    %% what cleanup/1 gets, once prepare/3 has answered
    astate = none :: none | {state, term()},
    %% completed, kept until its waiter has it
    done_ref :: undefined | reference(),
    done_outcome :: term(),
    %% at most one waiter
    waiter :: undefined | {gen_server:from() | replied, reference()},
    discarded = 0 :: non_neg_integer()
}).

-type state() :: #state{}.
-type outcome() :: wasmtime_worker_adapter:outcome().
-type worker_error() :: wasmtime_worker_error:worker_error().

%% --------------------------------------------------------------------- api

-doc """
Start a worker for one adapter.

`Opts` takes `root` (a key of `scratch_roots`, `scratch` when left out),
`trusted` (whether a writable mount is allowed, `false` by default) and a
`limits` map merged over `default_limits/0`. All of it is also handed to
`Adapter:artifact/1`, which is where an adapter finds its `path`.

An adapter with a snapshot capability starts its runtime here, once, and each
request restores that image; workers with the same adapter and options share
it. `artifact_timeout` (30 s) bounds `Adapter:artifact/1`, and `capture_timeout`
(60 s) bounds the capture. `runner_min_heap_words` and
`capture_min_heap_words` set a heap floor for a request's runner and for the
capture, the adapter's own when left out; a floor over half of
`max_heap_words` is not applied. `compiled => true` is refused: Wasmtime
always compiles.

`restore_ahead => true`, for an adapter with a snapshot, restores the next
request's instance while the worker is idle, into the directory that request
will use. What to restore is learned from the request before, so the first
request, and one that needs another configuration, restore as usual. An idle
worker then holds an instance.

Refused with `{error, {unknown_root, Root, Known}}` for a root the node
does not have, `{error, {invalid_limits, Keys}}` for limits that cannot
apply, `{error, {bad_option, Option, Value}}` for an option it cannot take,
`{error, {artifact_failed, Error}}` when the adapter cannot load what it
runs, and `{error, {capture_failed, Error}}` when its snapshot cannot be
taken.
""".
-spec start_link(module(), map()) -> {ok, pid()} | {error, term()}.
start_link(Adapter, Opts) when is_atom(Adapter), is_map(Opts) ->
    gen_server:start_link(?MODULE, {Adapter, Opts}, []).

-spec start_link(gen_server:server_name(), module(), map()) -> {ok, pid()} | {error, term()}.
start_link(Name, Adapter, Opts) when is_atom(Adapter), is_map(Opts) ->
    gen_server:start_link(Name, ?MODULE, {Adapter, Opts}, []).

-spec stop(gen_server:server_ref()) -> ok.
stop(W) -> gen_server:stop(W).

-doc "Accept a request. Answers once its runner is started; `kind => busy` while another runs.".
-spec submit(gen_server:server_ref(), term()) -> {ok, reference()} | {error, worker_error()}.
submit(W, Request) -> guard(W, {submit, Request, self()}).

-doc "`submit/2` with `#{source => Source, context => Context}`, the request every shipped adapter takes.".
-spec submit(gen_server:server_ref(), binary(), term()) ->
    {ok, reference()} | {error, worker_error()}.
submit(W, Source, Context) -> submit(W, #{source => Source, context => Context}).

-doc """
Wait for an outcome.

`AwaitTimeout` bounds your wait and nothing else: the request keeps running
under its own deadline and `kind => still_running` says so. `cancel/2` is
what stops it. One process waits for a request at a time (`already_awaited`
otherwise), and an outcome is given once (`unknown_ref` afterwards).
""".
-spec await(gen_server:server_ref(), reference(), timeout()) -> outcome().
await(W, Ref, AwaitTimeout) ->
    Token = make_ref(),
    try gen_server:call(W, {await, Ref, Token}, AwaitTimeout) of
        {outcome, Outcome} ->
            gen_server:cast(W, {consumed, Ref, Token}),
            Outcome;
        {error, _} = Error ->
            Error
    catch
        exit:{timeout, _} ->
            %% The worker may have answered just as this caller gave up.
            case guard(W, {withdraw, Ref, Token}) of
                {ok, Outcome} ->
                    gen_server:cast(W, {consumed, Ref, Token}),
                    Outcome;
                _ ->
                    {error,
                        wasmtime_worker_error:worker(still_running, ~"gave up waiting", #{
                            waited => AwaitTimeout
                        })}
            end;
        exit:{noproc, _} ->
            {error, no_worker()};
        exit:{Reason, _} ->
            {error, worker_died(Reason)}
    end.

-doc "Stop a request. Its outcome is `kind => cancelled`.".
-spec cancel(gen_server:server_ref(), reference()) -> ok | {error, worker_error()}.
cancel(W, Ref) -> guard(W, {cancel, Ref}).

-doc """
Submit and wait. There is no timeout argument: the worker holds the
request's deadline, `timeout` in its limits.
""".
-spec run(gen_server:server_ref(), term()) -> outcome().
run(W, Request) ->
    case submit(W, Request) of
        {ok, Ref} -> await(W, Ref, infinity);
        {error, _} = Error -> Error
    end.

-doc "`run/2` with `#{source => Source, context => Context}`.".
-spec run(gen_server:server_ref(), binary(), term()) -> outcome().
run(W, Source, Context) -> run(W, #{source => Source, context => Context}).

-doc "The limits a worker starts with, over `wasmtime_limits:untrusted/0`.".
-spec default_limits() -> map().
default_limits() -> maps:merge(wasmtime_limits:untrusted(), ?WORKER_LIMITS).

-doc """
Append to a request's result channel, from a host function the adapter binds:
`channels.result` of its environment. A result past `max_result_bytes` fails
the request with `kind => result_limit`.
""".
-spec channel_write(wasmtime_worker_adapter:channel(), iodata()) -> ok.
channel_write(Channel, Data) -> wasmtime_worker_run:channel_write(Channel, Data).

-doc """
How many requests the node is running or still has to clean up, `live`,
`queued` and `running`, the `capacity` past which `submit` answers
`cleanup_saturated`, and how many cleanups `failed`. Empty without the
application.
""".
-spec cleanup_stats() -> map().
cleanup_stats() -> wasmtime_worker_reaper:stats().

-doc "Each request not yet cleaned up, with its directory's name and worker.".
-spec cleanup_requests() -> [map()].
cleanup_requests() -> wasmtime_worker_reaper:requests().

-doc """
The directories request files go under, by name: `scratch_roots` from the
application environment, or one directory in the user cache that only this
node uses.
""".
-spec roots() -> #{atom() => binary()}.
roots() ->
    case application:get_env(erlang_wasmtime, scratch_roots) of
        {ok, Roots} when is_map(Roots) ->
            #{K => unicode:characters_to_binary(V) || K := V <- Roots};
        _ ->
            Name = lists:concat(["scratch-", node(), "-", os:getpid()]),
            Dir = filename:join(filename:basedir(user_cache, "erlang_wasmtime"), Name),
            #{scratch => unicode:characters_to_binary(Dir)}
    end.

guard(W, Request) ->
    try
        gen_server:call(W, Request, infinity)
    catch
        exit:{noproc, _} -> {error, no_worker()};
        exit:{Reason, _} -> {error, worker_died(Reason)}
    end.

no_worker() -> wasmtime_worker_error:worker(no_worker, ~"worker is gone", #{}).

worker_died(Reason) ->
    wasmtime_worker_error:worker(worker_died, ~"worker died", #{reason => Reason}).

%% --------------------------------------------------------------- callbacks

-spec init({module(), map()}) -> {ok, state()} | {stop, term()}.
init({Adapter, Opts}) ->
    process_flag(trap_exit, true),
    proc_lib:set_label({wasmtime_script_worker, Adapter}),
    Limits = maps:merge(default_limits(), maps:get(limits, Opts, #{})),
    Root = maps:get(root, Opts, scratch),
    maybe
        ok ?= options(Opts),
        ok ?= wasmtime_limits:validate(Limits),
        #{Root := Dir} ?= roots(),
        ok ?= filelib:ensure_path(Dir),
        {ok, Artifact} ?= load_artifact(Adapter, Opts),
        Floors = floors(Adapter, Opts, Limits),
        {ok, Snapshot} ?= snapshot(Adapter, Artifact, Opts, Limits, Floors),
        {ok, #state{
            adapter = Adapter,
            artifact = Artifact,
            limits = Limits,
            trusted = trusted(Opts),
            root = Dir,
            snapshot = Snapshot,
            floor = maps:get(runner_min_heap_words, Floors),
            shape = ahead_of(Adapter, Opts, Snapshot)
        }}
    else
        {error, {invalid_limits, _} = Bad} -> {stop, Bad};
        {error, {bad_option, _, _} = Bad} -> {stop, Bad};
        {error, {capture_failed, _} = Bad} -> {stop, Bad};
        {error, #{} = Error} -> {stop, {artifact_failed, Error}};
        {error, Posix} -> {stop, {scratch_root, Posix}};
        Roots when is_map(Roots) -> {stop, {unknown_root, Root, maps:keys(Roots)}}
    end.

ahead_of(Adapter, #{restore_ahead := true}, none) ->
    logger:warning("~p: restore_ahead needs an adapter with a snapshot", [Adapter]),
    off;
ahead_of(_, #{restore_ahead := true}, _) ->
    unknown;
ahead_of(_, _, _) ->
    off.

load_artifact(Adapter, Opts) ->
    Timeout = maps:get(artifact_timeout, Opts, ?ARTIFACT_TIMEOUT),
    wasmtime_worker_capture:artifact(fun() -> Adapter:artifact(Opts) end, Timeout).

options(Opts) ->
    Words = fun(N) -> is_integer(N) andalso N >= 0 end,
    PosTimeout = fun(T) -> T =:= infinity orelse (is_integer(T) andalso T > 0) end,
    Checks = [
        {compiled, fun
            (false) -> true;
            (_) -> false
        end},
        {restore_ahead, fun is_boolean/1},
        {artifact_timeout, PosTimeout},
        {capture_timeout, PosTimeout},
        {runner_min_heap_words, Words},
        {capture_min_heap_words, Words}
    ],
    Bad = [
        {Key, Value}
     || {Key, Valid} <- Checks, #{Key := Value} <- [Opts], not Valid(Value)
    ],
    case Bad of
        [] -> ok;
        [{Key, Value} | _] -> {error, {bad_option, Key, Value}}
    end.

%% The caller's heap floors, over the adapter's. One that leaves no room to
%% grow under max_heap_words is not applied.
floors(Adapter, Opts, Limits) ->
    Defaults =
        case exports(Adapter, defaults, 1) of
            true -> Adapter:defaults(Limits);
            false -> #{}
        end,
    Wanted = maps:merge(
        maps:merge(#{runner_min_heap_words => 0, capture_min_heap_words => 0}, Defaults),
        maps:with([runner_min_heap_words, capture_min_heap_words], Opts)
    ),
    Max = maps:get(max_heap_words, Limits, infinity),
    maps:map(
        fun
            (_, Floor) when Max =:= infinity; Floor * 2 =< Max ->
                Floor;
            (Key, Floor) ->
                logger:warning("~p: ~p of ~b words does not fit under max_heap_words", [
                    Adapter, Key, Floor
                ]),
                0
        end,
        maps:with([runner_min_heap_words, capture_min_heap_words], Wanted)
    ).

exports(Module, Function, Arity) ->
    _ = code:ensure_loaded(Module),
    erlang:function_exported(Module, Function, Arity).

%% What requests restore: none for an adapter without a snapshot capability.
snapshot(Adapter, Artifact, Opts, Limits, #{capture_min_heap_words := Floor}) ->
    Cap =
        case exports(Adapter, snapshot_capability, 1) of
            true -> Adapter:snapshot_capability(Artifact);
            false -> unsupported
        end,
    case Cap of
        unsupported ->
            {ok, none};
        #{module := Module, version := Version, post_restore := Restored} ->
            Timeout = maps:get(capture_timeout, Opts, ?CAPTURE_TIMEOUT),
            Spawn = heap(Floor, Limits),
            StorageKey = storage_key(Module, Adapter, Opts, Version),
            Build = fun() ->
                capture_or_load(StorageKey, Module, Cap, Limits, #{
                    timeout => Timeout, spawn => Spawn
                })
            end,
            case wasmtime_worker_images:share({Adapter, Opts, Version}, Timeout, Build) of
                {ok, Image} ->
                    {ok, #{
                        image => Image,
                        module => Module,
                        version => Version,
                        post_restore => Restored
                    }};
                {error, Error} ->
                    {error, {capture_failed, Error}}
            end
    end.

storage_key(Module, Adapter, Opts, Version) ->
    ModHash =
        case wasmtime_module_cache:source(Module) of
            {ok, Bytes, CompileOpts} ->
                crypto:hash(sha256, term_to_binary({Bytes, CompileOpts}));
            error ->
                Module
        end,
    crypto:hash(sha256, term_to_binary({ModHash, Adapter, Opts, Version, wasmtime:version()})).

capture_or_load(Key, Module, Cap, Limits, CaptureOpts) ->
    case wasmtime_snapshot_storage:load(Key, Module) of
        {ok, Image} ->
            {ok, Image};
        miss ->
            case wasmtime_worker_capture:capture(Cap, Limits, CaptureOpts) of
                {ok, Image} ->
                    ok = wasmtime_snapshot_storage:store(Key, Image),
                    {ok, Image};
                {error, _} = Error ->
                    Error
            end
    end.

%% `max_heap_words` bounds the Erlang heap of the process, a floor starts it
%% large enough not to be collected over and over.
heap(Floor, Limits) ->
    [{min_heap_size, Floor} || Floor > 0] ++
        [
            {max_heap_size, #{size => Words, kill => true, error_logger => true}}
         || #{max_heap_words := Words} <- [Limits]
        ].

trusted(#{trusted := true}) -> true;
trusted(_Opts) -> false.

handle_call({submit, _Request, _Pid}, _From, #state{ref = Ref} = W) when Ref =/= undefined ->
    {reply, {error, wasmtime_worker_error:worker(busy, ~"a request is running", #{})}, W};
handle_call({submit, Request, Pid}, _From, W) ->
    start_request(Request, Pid, W);
handle_call({await, Ref, Token}, _From, #state{done_ref = Ref, waiter = undefined} = W) ->
    {reply, {outcome, W#state.done_outcome}, W#state{waiter = {replied, Token}}};
handle_call({await, Ref, Token}, From, #state{ref = Ref, waiter = undefined} = W) ->
    {noreply, W#state{waiter = {From, Token}}};
handle_call({await, Ref, _Token}, _From, #state{ref = R, done_ref = D} = W) when
    Ref =:= R; Ref =:= D
->
    Error = wasmtime_worker_error:worker(already_awaited, ~"another process awaits it", #{}),
    {reply, {error, Error}, W};
handle_call({await, _Ref, _Token}, _From, W) ->
    {reply, {error, unknown_ref()}, W};
handle_call({withdraw, Ref, Token}, _From, #state{done_ref = Ref, waiter = {_, Token}} = W) ->
    {reply, {ok, W#state.done_outcome}, W};
handle_call({withdraw, Ref, Token}, _From, #state{ref = Ref, waiter = {_, Token}} = W) ->
    {reply, still_running, W#state{waiter = undefined}};
handle_call({withdraw, _Ref, _Token}, _From, W) ->
    {reply, {error, unknown_ref()}, W};
handle_call({cancel, Ref}, _From, #state{ref = Ref} = W) ->
    Cancelled = wasmtime_worker_error:worker(cancelled, ~"the request was cancelled", #{}),
    {reply, ok, finish({error, Cancelled}, stop_runner(W))};
handle_call({cancel, _Ref}, _From, W) ->
    {reply, {error, unknown_ref()}, W};
handle_call(_Request, _From, W) ->
    {reply, {error, unknown_call}, W}.

handle_cast({consumed, Ref, Token}, #state{done_ref = Ref, waiter = {_, Token}} = W) ->
    {noreply, W#state{done_ref = undefined, done_outcome = undefined, waiter = undefined}};
handle_cast(_Msg, W) ->
    {noreply, W}.

handle_info({shape, Ref, Shape}, #state{ref = Ref} = W) ->
    {noreply, W#state{shape = Shape}};
handle_info({ahead, Token, Result}, #state{ahead = {building, Token, _, Mon, Dir}} = W) ->
    demonitor(Mon, [flush]),
    {noreply, ready(Result, Dir, W)};
handle_info({'DOWN', Mon, process, _, Reason}, #state{ahead = {building, _, _, Mon, Dir}} = W) ->
    {noreply, ready({error, Reason}, Dir, W)};
handle_info({prepared, Ref, AState}, #state{ref = Ref} = W) ->
    {noreply, W#state{astate = {state, AState}}};
handle_info({outcome, Ref, Outcome}, #state{ref = Ref} = W) ->
    {noreply, finish(Outcome, stop_runner(W))};
handle_info({timeout, Timer, deadline}, #state{timer = Timer, limits = Limits} = W) ->
    {noreply, finish({error, timed_out(Limits)}, stop_runner(W))};
handle_info({'DOWN', Mon, process, _, Reason}, #state{rmon = Mon} = W) ->
    %% The runner died without an outcome: a crash in the adapter or a kill.
    Crashed = wasmtime_worker_error:worker(crashed, ~"the request's runner died", #{
        reason => Reason
    }),
    {noreply, finish({error, Crashed}, W#state{runner = undefined, rmon = undefined})};
handle_info({'DOWN', Mon, process, _, _}, #state{smon = Mon, ref = Ref} = W) when
    Ref =/= undefined
->
    %% Whoever submitted is gone: nobody decided the work should go on.
    Cancelled = wasmtime_worker_error:worker(cancelled, ~"the submitter died", #{}),
    {noreply, finish({error, Cancelled}, stop_runner(W))};
handle_info(_Info, W) ->
    {noreply, W}.

terminate(_Reason, #state{ref = undefined} = W) ->
    _ = drop_ahead(W),
    ok;
terminate(_Reason, W) ->
    _ = drop_ahead(clean(stop_runner(W))),
    ok.

%% ----------------------------------------------------------------- request

unknown_ref() -> wasmtime_worker_error:worker(unknown_ref, ~"no such request", #{}).

timed_out(Limits) -> wasmtime_worker_run:timed_out(Limits).

%% An outcome nobody awaited is dropped when the next request comes.
start_request(Request, Pid, W0) ->
    W = forget_done(W0),
    {Dir, Ahead, W1} = next(W),
    case wasmtime_worker_reaper:reserve(Dir) of
        {error, _} = Error ->
            _ = discard(Ahead, Dir),
            {reply, Error, W1};
        _ ->
            run_request(Request, Pid, Dir, Ahead, W1)
    end.

discard({ready, Inst, _}, Dir) ->
    ok = wasmtime:destroy(Inst),
    file:del_dir_r(Dir);
discard(_, _) ->
    ok.

run_request(
    Request, Pid, Dir, Ahead, #state{adapter = Adapter, artifact = Artifact, limits = Limits} = W
) ->
    Ref = make_ref(),
    {Deadline, Timer} = deadline(maps:get(timeout, Limits)),
    Worker = self(),
    Job = #{
        adapter => Adapter,
        artifact => Artifact,
        request => Request,
        limits => Limits,
        trusted => W#state.trusted,
        dir => Dir,
        deadline => Deadline,
        snapshot => W#state.snapshot,
        ahead => Ahead
    },
    {Runner, RMon} = spawn_opt(
        fun() -> wasmtime_worker_run:run(Worker, Ref, Job) end,
        %% linked: a killed worker takes its runner with it
        [link, monitor | heap(W#state.floor, Limits)]
    ),
    {reply, {ok, Ref}, W#state{
        ref = Ref,
        runner = Runner,
        rmon = RMon,
        smon = monitor(process, Pid),
        timer = Timer,
        dir = Dir,
        astate = none
    }}.

%% The next request's directory, and what was restored into it ahead: off
%% without `restore_ahead`, none when nothing is ready.
next(#state{shape = off} = W) ->
    {request_dir(W), off, W};
next(#state{ahead = {ready, Inst, Shape, Dir}} = W) ->
    %% the request's now
    ok = wasmtime_worker_reaper:forget(Dir),
    {Dir, {ready, Inst, Shape}, W#state{ahead = none}};
next(W) ->
    Idle = drop_ahead(W),
    {request_dir(Idle), none, Idle}.

request_dir(#state{root = Root}) ->
    filename:join(Root, wasmtime_worker_reaper:name()).

%% Restore the next request's instance, once the shape of one is known.
restore_next(#state{shape = Shape, ahead = none, snapshot = #{image := Image}} = W) when
    is_map(Shape)
->
    Token = make_ref(),
    Dir = request_dir(W),
    _ = wasmtime_worker_reaper:watch(Dir),
    {Pid, Mon} = wasmtime_worker_ahead:build(Token, Image, Shape, Dir),
    W#state{ahead = {building, Token, Pid, Mon, Dir}};
restore_next(W) ->
    W.

ready({ok, Inst}, Dir, #state{shape = Shape} = W) ->
    W#state{ahead = {ready, Inst, Shape, Dir}};
ready({error, Reason}, Dir, W) ->
    %% the next request restores as usual and says why, if it fails too
    logger:warning("restore_ahead failed: ~0P", [Reason, 20]),
    _ = file:del_dir_r(Dir),
    ok = wasmtime_worker_reaper:forget(Dir),
    W#state{ahead = none}.

%% Give up what was restored, or is being, and remove its directory.
drop_ahead(#state{ahead = none} = W) ->
    W;
drop_ahead(#state{ahead = {building, _, Pid, Mon, Dir}} = W) ->
    exit(Pid, kill),
    receive
        {'DOWN', Mon, process, Pid, _} -> ok
    end,
    _ = file:del_dir_r(Dir),
    ok = wasmtime_worker_reaper:forget(Dir),
    W#state{ahead = none};
drop_ahead(#state{ahead = {ready, Inst, _, Dir}} = W) ->
    ok = wasmtime:destroy(Inst),
    _ = file:del_dir_r(Dir),
    ok = wasmtime_worker_reaper:forget(Dir),
    W#state{ahead = none}.

forget_done(#state{done_ref = undefined} = W) ->
    W;
forget_done(#state{discarded = N} = W) ->
    W#state{done_ref = undefined, done_outcome = undefined, waiter = undefined, discarded = N + 1}.

%% The runner interrupts the guest at the deadline; the timer is for a
%% runner that did not.
deadline(infinity) ->
    {infinity, undefined};
deadline(Ms) ->
    {
        erlang:monotonic_time(millisecond) + Ms,
        erlang:start_timer(Ms + ?KILL_GRACE, self(), deadline)
    }.

%% The runner is stopped and gone before the request's files are: a kill
%% drops its instance, which interrupts the guest.
stop_runner(#state{runner = undefined} = W) ->
    W;
stop_runner(#state{runner = Runner, rmon = Mon} = W) ->
    exit(Runner, kill),
    receive
        {'DOWN', Mon, process, Runner, _} -> ok
    end,
    W#state{runner = undefined, rmon = undefined}.

%% The request is over: clean, then publish. A late message of the runner
%% is ignored, since `ref` no longer names it.
finish(Outcome, #state{ref = Ref, waiter = Waiter} = W0) ->
    W = clean(W0),
    Waiter1 =
        case Waiter of
            {From, Token} when From =/= replied ->
                gen_server:reply(From, {outcome, Outcome}),
                {replied, Token};
            _ ->
                undefined
        end,
    restore_next(W#state{
        ref = undefined, done_ref = Ref, done_outcome = Outcome, waiter = Waiter1
    }).

clean(#state{adapter = Adapter, astate = AState, dir = Dir, timer = Timer, smon = SMon} = W) ->
    _ = Timer =:= undefined orelse erlang:cancel_timer(Timer, [{async, true}, {info, false}]),
    _ = SMon =:= undefined orelse demonitor(SMon, [flush]),
    Cleanup =
        case AState of
            {state, State} -> {Adapter, State};
            none -> none
        end,
    _ = Dir =:= undefined orelse removed(Dir, Cleanup),
    W#state{timer = undefined, smon = undefined, dir = undefined, astate = none}.

%% The reaper's work once the request is answered; this worker's without it.
removed(Dir, Cleanup) ->
    case wasmtime_worker_reaper:clean(Dir, Cleanup) of
        ok ->
            ok;
        unavailable ->
            _ =
                case Cleanup of
                    none ->
                        ok;
                    {Adapter, State} ->
                        try
                            Adapter:cleanup(State)
                        catch
                            Class:Reason ->
                                logger:warning("~p:cleanup/1 failed: ~p:~p", [
                                    Adapter, Class, Reason
                                ])
                        end
                end,
            file:del_dir_r(Dir)
    end.
