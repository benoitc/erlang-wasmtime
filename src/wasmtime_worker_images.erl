-module(wasmtime_worker_images).
-moduledoc false.
%% One snapshot per kind of worker: script workers started with the same
%% adapter and options share it. The first one's worker captures while the
%% others wait, and the image goes with the last worker holding it.

-behaviour(gen_server).

-export([start_link/0, share/3]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

%% beyond the capture's own bound, before a waiting worker gives up on the
%% shared capture and makes its own
-define(MARGIN, 30_000).

%% Key => {ready, Image, Holders} | {building, Monitor, Waiting}
-record(state, {images = #{} :: map()}).
-type state() :: #state{}.

-spec start_link() -> {ok, pid()} | ignore | {error, term()}.
start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% The image under Key, held by the calling process, built with Build if there
%% is none. Without the application there is nothing to share.
-spec share(term(), timeout(), fun(() -> {ok, term()} | {error, term()})) ->
    {ok, term()} | {error, term()}.
share(Key, Timeout, Build) ->
    case whereis(?MODULE) of
        undefined ->
            Build();
        _ ->
            try
                gen_server:call(?MODULE, {share, Key, Build}, bound(Timeout))
            catch
                exit:{timeout, _} -> Build()
            end
    end.

bound(infinity) -> infinity;
bound(Ms) -> Ms + ?MARGIN.

-spec init([]) -> {ok, state()}.
init([]) -> {ok, #state{}}.

handle_call({share, Key, Build}, {Pid, _} = From, #state{images = Images} = State) ->
    case Images of
        #{Key := {ready, Image, Holders}} ->
            Held = Holders#{monitor(process, Pid) => Pid},
            {reply, {ok, Image}, State#state{images = Images#{Key := {ready, Image, Held}}}};
        #{Key := {building, Builder, Waiting}} ->
            Joined = Images#{Key := {building, Builder, [From | Waiting]}},
            {noreply, State#state{images = Joined}};
        _ ->
            Server = self(),
            {_, Builder} = spawn_monitor(fun() -> Server ! {built, Key, Build()} end),
            {noreply, State#state{images = Images#{Key => {building, Builder, [From]}}}}
    end.

handle_cast(_, State) -> {noreply, State}.

handle_info({built, Key, Built}, #state{images = Images} = State) ->
    case Images of
        #{Key := {building, Builder, Waiting}} ->
            demonitor(Builder, [flush]),
            {noreply, State#state{images = built(Key, Built, Waiting, Images)}};
        _ ->
            {noreply, State}
    end;
handle_info({'DOWN', Monitor, process, _, Reason}, #state{images = Images} = State) ->
    Left = maps:fold(
        fun(Key, Entry, Acc) -> down(Monitor, Reason, Key, Entry, Acc) end, Images, Images
    ),
    {noreply, State#state{images = Left}};
handle_info(_, State) ->
    {noreply, State}.

built(Key, {ok, Image} = Built, Waiting, Images) ->
    Holders = #{monitor(process, Pid) => Pid || {Pid, _} <- Waiting},
    [gen_server:reply(From, Built) || From <- Waiting],
    Images#{Key := {ready, Image, Holders}};
built(Key, Failed, Waiting, Images) ->
    [gen_server:reply(From, Failed) || From <- Waiting],
    maps:remove(Key, Images).

down(Monitor, Reason, Key, {building, Monitor, Waiting}, Images) ->
    Died = {error, wasmtime_worker_error:worker(crashed, ~"the capture died", #{reason => Reason})},
    built(Key, Died, Waiting, Images);
down(Monitor, _, Key, {ready, Image, Holders}, Images) when is_map_key(Monitor, Holders) ->
    case maps:remove(Monitor, Holders) of
        Left when map_size(Left) =:= 0 -> maps:remove(Key, Images);
        Left -> Images#{Key := {ready, Image, Left}}
    end;
down(_, _, _, _, Images) ->
    Images.
