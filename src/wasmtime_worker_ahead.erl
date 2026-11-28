-module(wasmtime_worker_ahead).
-moduledoc false.
%% `restore_ahead`: while a script worker is idle, the next request's instance
%% is restored into the directory that request will use. WASI is fixed at
%% restore, so what a request's instance is made with, its shape, is learned
%% from the request before; a request of another shape is restored as usual.
%% Host functions are bound to forwarders, which run the request's own.

-export([shape/4, build/4, forward/1]).

-export_type([shape/0]).

%% What restore/3 is given, with the request's own directories named relative
%% to the request directory, and the imports by their keys.
-type shape() :: #{options := map(), imports := [{binary(), binary()}], mounts := [atom()]}.

%% the process dictionary key of the running request's host functions
-define(FORWARD, '$wasmtime_worker_forward').

-spec shape(map(), wasmtime:imports(), [atom()], binary()) -> shape().
shape(Options, Imports, Mounts, Dir) ->
    #{
        options => directories(Options, fun(Host) -> relative(Host, Dir) end),
        imports => lists:sort(maps:keys(Imports)),
        mounts => lists:sort(Mounts)
    }.

%% In a process of its own, answering the caller with {ahead, Token, Result},
%% Result being {ok, Instance} or {error, Reason}. Dir is made here.
-spec build(reference(), wasmtime:snapshot(), shape(), binary()) -> {pid(), reference()}.
build(Token, Image, #{options := Options, imports := Keys, mounts := Mounts}, Dir) ->
    Worker = self(),
    spawn_monitor(fun() ->
        [
            ok = filelib:ensure_path(filename:join(Dir, atom_to_binary(Mount)))
         || Mount <- Mounts
        ],
        Imports = #{Key => forwarder(Key) || Key <- Keys},
        Placed = directories(Options, fun(Host) -> placed(Host, Dir) end),
        Worker ! {ahead, Token, wasmtime:restore(Image, Imports, Placed)}
    end).

%% Bind the host functions the forwarders of this process run.
-spec forward(wasmtime:imports()) -> ok.
forward(Imports) ->
    _ = put(?FORWARD, Imports),
    ok.

forwarder(Key) ->
    fun(Context, Args) ->
        case maps:get(Key, get(?FORWARD)) of
            {Module, Function} -> Module:Function(Context, Args);
            Fun -> Fun(Context, Args)
        end
    end.

directories(#{wasi := #{dirs := Dirs} = Wasi} = Options, Map) ->
    Options#{
        wasi := Wasi#{dirs := [{Guest, Map(Host), Mode} || {Guest, Host, Mode} <- Dirs]}
    };
directories(Options, _) ->
    Options.

relative(Host, Dir) ->
    Bytes = unicode:characters_to_binary(Host),
    Prefix = <<(unicode:characters_to_binary(Dir))/binary, $/>>,
    Size = byte_size(Prefix),
    case Bytes of
        <<Prefix:Size/binary, Rest/binary>> -> {request, Rest};
        _ -> Bytes
    end.

placed({request, Rest}, Dir) -> unicode:characters_to_binary(filename:join(Dir, Rest));
placed(Host, _) -> Host.
