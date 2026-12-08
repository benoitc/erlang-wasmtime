-module(wasmtime_worker_reaper).
-moduledoc false.
%% Removes what script workers' requests leave: each request's directory, once
%% its adapter's cleanup/1 has run, after the request is answered, a bounded
%% number at a time. A worker that dies leaves its requests to it, and a node
%% that dies leaves directories the next run removes at start, from the
%% configured roots: a directory's name carries the run that made it.

-behaviour(gen_server).

-export([start_link/0, name/0]).
-export([reserve/1, watch/1, prepared/3, clean/2, forget/1, stats/0, requests/0]).
-export([init/1, handle_continue/2, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-define(PREFIX, "req-").
-define(DEFAULTS, #{
    max_cleanup_jobs => 8,
    cleanup_queue_len => 256,
    cleanup_timeout => 30_000
}).

%% how a directory is cleaned: its adapter's state, once prepare/3 answered
-type cleanup() :: none | {module(), term()}.

-record(request, {
    worker :: pid(),
    monitor :: reference(),
    %% counted against the capacity, or only removed if its worker dies
    counted :: boolean(),
    state = live :: live | queued | running,
    cleanup = none :: cleanup()
}).

-record(state, {
    options :: map(),
    roots :: #{atom() => binary()},
    requests = #{} :: #{binary() => #request{}},
    queue = queue:new() :: queue:queue(binary()),
    %% job monitor => {Dir, timer}
    jobs = #{} :: #{reference() => {binary(), pid(), reference()}},
    failed = 0 :: non_neg_integer()
}).

-type state() :: #state{}.

-spec start_link() -> {ok, pid()} | ignore | {error, term()}.
start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% A request directory's name, in Root: `req-<run>-<id>`.
-spec name() -> binary().
name() ->
    Id = binary:encode_hex(crypto:strong_rand_bytes(12), lowercase),
    <<?PREFIX, (run())/binary, $-, Id/binary>>.

%% This run of the node: made once, gone with it.
run() ->
    case persistent_term:get({?MODULE, run}, undefined) of
        undefined ->
            New = binary:encode_hex(crypto:strong_rand_bytes(6), lowercase),
            ok = persistent_term:put({?MODULE, run}, New),
            New;
        Run ->
            Run
    end.

%% Take a request's directory on before it exists. `unavailable` without the
%% application, when the worker cleans up itself.
-spec reserve(binary()) -> ok | unavailable | {error, wasmtime_worker_error:worker_error()}.
reserve(Dir) -> call({reserve, Dir, true}, unavailable).

%% A directory to remove if the calling worker dies, outside the capacity.
-spec watch(binary()) -> ok | unavailable.
watch(Dir) -> call({reserve, Dir, false}, unavailable).

-spec prepared(binary(), module(), term()) -> ok.
prepared(Dir, Adapter, AState) ->
    case whereis(?MODULE) of
        undefined -> ok;
        _ -> gen_server:cast(?MODULE, {prepared, Dir, {Adapter, AState}})
    end.

%% The request is over: run its cleanup and remove its directory.
-spec clean(binary(), cleanup()) -> ok | unavailable.
clean(Dir, Cleanup) ->
    case whereis(?MODULE) of
        undefined -> unavailable;
        _ -> gen_server:cast(?MODULE, {clean, Dir, self(), Cleanup})
    end.

%% A watched directory its worker removed itself, or handed to a request.
-spec forget(binary()) -> ok.
forget(Dir) -> gen_server:cast(?MODULE, {forget, Dir}).

-spec stats() -> map().
stats() -> call(stats, #{}).

-spec requests() -> [map()].
requests() -> call(requests, []).

call(Request, Without) ->
    case whereis(?MODULE) of
        undefined -> Without;
        _ -> gen_server:call(?MODULE, Request, infinity)
    end.

-spec init([]) -> {ok, state(), {continue, sweep}} | {stop, term()}.
init([]) ->
    process_flag(trap_exit, true),
    Given = application:get_env(erlang_wasmtime, reaper_options, #{}),
    case validate_options(Given) of
        {ok, Options} ->
            Roots =
                case application:get_env(erlang_wasmtime, scratch_roots) of
                    {ok, Configured} when is_map(Configured) ->
                        #{K => unicode:characters_to_binary(V) || K := V <- Configured};
                    _ ->
                        #{}
                end,
            {ok, #state{options = Options, roots = Roots}, {continue, sweep}};
        {error, Reason} ->
            {stop, Reason}
    end.

validate_options(Given) when not is_map(Given) ->
    {error, {invalid_reaper_options, Given}};
validate_options(Given) ->
    case maps:keys(maps:without(maps:keys(?DEFAULTS), Given)) of
        [] -> check_option_values(maps:merge(?DEFAULTS, Given));
        Unknown -> {error, {unknown_reaper_option, Unknown}}
    end.

check_option_values(
    #{max_cleanup_jobs := Jobs, cleanup_queue_len := Queue, cleanup_timeout := Timeout} = Options
) ->
    Checks = [
        {max_cleanup_jobs, Jobs, is_integer(Jobs) andalso Jobs > 0},
        {cleanup_queue_len, Queue, is_integer(Queue) andalso Queue >= 0},
        {cleanup_timeout, Timeout, is_integer(Timeout) andalso Timeout > 0}
    ],
    case [{K, V} || {K, V, false} <- Checks] of
        [] -> {ok, Options};
        [{K, V} | _] -> {error, {invalid_reaper_option, K, V}}
    end.

%% What earlier runs left in the configured roots, which only this node may
%% use.
handle_continue(sweep, #state{roots = Roots} = State) ->
    Run = run(),
    _ = spawn(fun() -> [sweep(Root, Run) || Root <- maps:values(Roots)] end),
    {noreply, State}.

sweep(Root, Run) ->
    Current = <<?PREFIX, Run/binary, $->>,
    Size = byte_size(Current),
    Names =
        case file:list_dir(Root) of
            {ok, Listed} -> [unicode:characters_to_binary(N) || N <- Listed];
            {error, _} -> []
        end,
    [
        remove(filename:join(Root, Name))
     || <<?PREFIX, _/binary>> = Name <- Names,
        binary:longest_common_prefix([Name, Current]) < Size
    ].

handle_call({reserve, Dir, Counted}, {Worker, _}, State) ->
    case Counted andalso counted(State) >= capacity(State) of
        true ->
            Error = wasmtime_worker_error:worker(
                cleanup_saturated, ~"too many requests are waiting to be cleaned up", #{
                    capacity => capacity(State)
                }
            ),
            {reply, {error, Error}, State};
        false ->
            {reply, ok, add(Dir, Worker, Counted, State)}
    end;
handle_call(stats, _, State) ->
    {reply, counts(State), State};
handle_call(requests, _, State) ->
    {reply, listed(State), State}.

counts(#state{requests = Requests, failed = Failed} = State) ->
    Zero = #{live => 0, queued => 0, running => 0},
    Counts = maps:fold(
        fun
            (_, #request{counted = true, state = S}, Acc) ->
                maps:update_with(S, fun(N) -> N + 1 end, Acc);
            (_, _, Acc) ->
                Acc
        end,
        Zero,
        Requests
    ),
    Counts#{capacity => capacity(State), failed => Failed}.

listed(#state{requests = Requests}) ->
    [
        #{
            id => filename:basename(Dir),
            state => R#request.state,
            guardian => R#request.worker,
            delivered => R#request.cleanup =/= none,
            actions => 0
        }
     || Dir := #request{counted = true} = R <- Requests
    ].

capacity(#state{options = #{max_cleanup_jobs := Jobs, cleanup_queue_len := Queue}}) ->
    Jobs + Queue.

counted(#state{requests = Requests}) ->
    map_size(maps:filter(fun(_, #request{counted = C}) -> C end, Requests)).

add(Dir, Worker, Counted, #state{requests = Requests} = State) ->
    Request = #request{worker = Worker, monitor = monitor(process, Worker), counted = Counted},
    State#state{requests = Requests#{Dir => Request}}.

handle_cast({prepared, Dir, Cleanup}, #state{requests = Requests} = State) ->
    case Requests of
        #{Dir := Request} ->
            Kept = Request#request{cleanup = Cleanup},
            {noreply, State#state{requests = Requests#{Dir := Kept}}};
        _ ->
            {noreply, State}
    end;
%% a request this reaper did not reserve, after a restart, is taken on now
handle_cast({clean, Dir, Worker, Cleanup}, #state{requests = Requests} = State) ->
    Known =
        case Requests of
            #{Dir := _} -> State;
            _ -> add(Dir, Worker, true, State)
        end,
    {noreply, enqueue(Dir, Cleanup, Known)};
handle_cast({forget, Dir}, #state{requests = Requests} = State) ->
    case maps:take(Dir, Requests) of
        {#request{monitor = Monitor, state = live}, Rest} ->
            demonitor(Monitor, [flush]),
            {noreply, State#state{requests = Rest}};
        _ ->
            {noreply, State}
    end.

enqueue(Dir, Cleanup, #state{requests = Requests, queue = Queue} = State) ->
    case Requests of
        #{Dir := #request{state = live, monitor = Monitor, cleanup = Known} = Request} ->
            demonitor(Monitor, [flush]),
            Chosen =
                case Cleanup of
                    none -> Known;
                    _ -> Cleanup
                end,
            Queued = Request#request{state = queued, counted = true, cleanup = Chosen},
            start(State#state{
                requests = Requests#{Dir := Queued}, queue = queue:in(Dir, Queue)
            });
        _ ->
            State
    end.

start(#state{options = Options, jobs = Jobs, queue = Queue, requests = Requests} = State) ->
    #{max_cleanup_jobs := Most, cleanup_timeout := Timeout} = Options,
    case map_size(Jobs) < Most andalso queue:out(Queue) of
        {{value, Dir}, Rest} ->
            #{Dir := Request} = Requests,
            Cleanup = Request#request.cleanup,
            {Pid, Monitor} = spawn_monitor(fun() -> job(Dir, Cleanup) end),
            Timer = erlang:start_timer(Timeout, self(), {late, Monitor}),
            start(State#state{
                jobs = Jobs#{Monitor => {Dir, Pid, Timer}},
                queue = Rest,
                requests = Requests#{Dir := Request#request{state = running}}
            });
        _ ->
            State
    end.

%% The adapter's cleanup first; the directory goes whatever it does. How it
%% went is the process's exit reason.
-spec job(binary(), cleanup()) -> no_return().
job(Dir, Cleanup) ->
    Cleaned =
        case Cleanup of
            none ->
                ok;
            {Adapter, AState} ->
                try
                    Adapter:cleanup(AState)
                catch
                    Class:Reason ->
                        logger:warning("~p:cleanup/1 failed: ~p:~p", [Adapter, Class, Reason]),
                        failed
                end
        end,
    ok = remove(Dir),
    exit({cleaned, Cleaned =:= ok}).

remove(Dir) ->
    case file:del_dir_r(Dir) of
        ok ->
            ok;
        {error, enoent} ->
            ok;
        {error, Reason} ->
            logger:warning("cannot remove ~ts: ~p", [Dir, Reason]),
            ok
    end.

handle_info({'DOWN', Monitor, process, _, Reason}, #state{jobs = Jobs} = State) ->
    case maps:take(Monitor, Jobs) of
        {{Dir, _, Timer}, Rest} ->
            _ = erlang:cancel_timer(Timer),
            {noreply, start(done(Dir, Reason, State#state{jobs = Rest}))};
        error ->
            {noreply, abandoned(Monitor, State)}
    end;
%% a cleanup past its time is killed, and its directory removed without it
handle_info({timeout, _, {late, Monitor}}, #state{jobs = Jobs, requests = Requests} = State) ->
    case Jobs of
        #{Monitor := {Dir, Pid, _}} ->
            logger:warning("cleanup of ~ts ran past its timeout", [Dir]),
            exit(Pid, kill),
            #{Dir := Request} = Requests,
            Bare = Requests#{Dir := Request#request{cleanup = none}},
            {noreply, State#state{requests = Bare}};
        _ ->
            {noreply, State}
    end;
handle_info(_, State) ->
    {noreply, State}.

done(Dir, {cleaned, true}, #state{requests = Requests} = State) ->
    State#state{requests = maps:remove(Dir, Requests)};
done(Dir, killed, #state{requests = Requests, queue = Queue, failed = Failed} = State) ->
    case Requests of
        #{Dir := #request{cleanup = none} = Request} ->
            Again = Request#request{state = queued},
            State#state{
                requests = Requests#{Dir := Again},
                queue = queue:in(Dir, Queue),
                failed = Failed + 1
            };
        _ ->
            State#state{requests = maps:remove(Dir, Requests), failed = Failed + 1}
    end;
done(Dir, _, #state{requests = Requests, failed = Failed} = State) ->
    State#state{requests = maps:remove(Dir, Requests), failed = Failed + 1}.

%% A worker died with a directory in hand.
abandoned(Monitor, #state{requests = Requests} = State) ->
    case [Dir || Dir := #request{monitor = M, state = live} <- Requests, M =:= Monitor] of
        [Dir] -> enqueue(Dir, none, State);
        [] -> State
    end.

%% What is queued when the node stops cleanly is removed, without cleanup/1.
terminate(_, #state{requests = Requests}) ->
    [remove(Dir) || Dir := #request{state = queued} <- Requests],
    ok.
