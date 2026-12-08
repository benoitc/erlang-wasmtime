-module(wasmtime_snapshot_storage_file).
-moduledoc """
The default `wasmtime_snapshot_storage`: snapshot images as files in one
directory, one file per key, bounded by total size, as erlang_wasm's
`wasm_snapshot_storage_file`.

```erlang
%% sys.config
[{erlang_wasmtime, [{snapshot_storage, {wasmtime_snapshot_storage_file,
                                        #{dir => "/var/cache/wasmtime/images"}}}]}].
```

The directory is `dir` in the options, else the `snapshot_dir` setting, else
`images` in this user's cache directory,
`filename:basedir(user_cache, "erlang_wasmtime")`. Files are written to a
temporary file and renamed atomically, readable by this node's user only; past
`max_snapshot_dir_bytes` (512 MiB), or `max_bytes` in the options, the least
recently used go first at `put/3`.
""".

-behaviour(wasmtime_snapshot_storage).

-include_lib("kernel/include/file.hrl").

-export([get/2, put/3, delete/2, purge/1]).
-export([dir/1, max_bytes/1]).

-define(SUFFIX, ".img").
-define(TMP_PREFIX, ".tmp-").
-define(MAX_BYTES, 512 * 1024 * 1024).

-doc "The image filed under `Key`, or `miss`.".
-spec get(binary(), map()) -> {ok, binary()} | miss.
get(Key, Opts) when is_binary(Key), is_map(Opts) ->
    case usable(Opts) of
        {ok, Dir} ->
            Path = path(Dir, Key),
            case file:read_file(Path) of
                {ok, Bin} ->
                    _ = touch(Path),
                    {ok, Bin};
                {error, _} ->
                    miss
            end;
        refused ->
            miss
    end.

-doc """
File `Bin` under `Key`, then drop the oldest files past the size cap. The file
just written is kept whatever its age.
""".
-spec put(binary(), binary(), map()) -> ok | {error, term()}.
put(Key, Bin, Opts) when is_binary(Key), is_binary(Bin), is_map(Opts) ->
    case usable(Opts) of
        {ok, Dir} ->
            Path = path(Dir, Key),
            case write_atomic(Dir, Path, Bin) of
                ok ->
                    evict(Dir, max_bytes(Opts), filename:basename(Path)),
                    ok;
                {error, _} = Error ->
                    Error
            end;
        refused ->
            {error, no_directory}
    end.

-doc "Forget `Key`.".
-spec delete(binary(), map()) -> ok.
delete(Key, Opts) when is_binary(Key), is_map(Opts) ->
    case usable(Opts) of
        {ok, Dir} ->
            _ = file:delete(path(Dir, Key)),
            ok;
        refused ->
            ok
    end.

-doc """
Remove every image and every half-written file. A directory that does not exist
is left so: emptying it does not create it.
""".
-spec purge(map()) -> ok.
purge(Opts) when is_map(Opts) ->
    case dir(Opts) of
        undefined ->
            ok;
        Dir ->
            case filelib:is_dir(Dir) andalso usable(Opts) of
                {ok, D} ->
                    purge_files(D);
                _ ->
                    ok
            end
    end.

-doc """
The directory these options name, absolute: `dir`, else the `snapshot_dir`
setting, else the default. `undefined` for a value that cannot be a path.
""".
-spec dir(map()) -> file:filename() | undefined.
dir(Opts) when is_map(Opts) ->
    case where(Opts) of
        {Dir, _Rule} -> Dir;
        undefined -> undefined
    end.

-doc """
Total byte cap for the directory: `max_bytes` in `Opts`, else
`max_snapshot_dir_bytes` in application env, else 512 MiB.
""".
-spec max_bytes(map()) -> pos_integer().
max_bytes(Opts) when is_map(Opts) ->
    Raw =
        case maps:find(max_bytes, Opts) of
            {ok, V} -> V;
            error -> application:get_env(erlang_wasmtime, max_snapshot_dir_bytes, ?MAX_BYTES)
        end,
    case is_integer(Raw) andalso Raw > 0 of
        true -> Raw;
        false -> ?MAX_BYTES
    end.

where(#{dir := D}) ->
    path_entry(D, named);
where(_) ->
    case application:get_env(erlang_wasmtime, snapshot_dir) of
        {ok, D} ->
            path_entry(D, named);
        undefined ->
            Base = filename:basedir(user_cache, "erlang_wasmtime"),
            {filename:absname(filename:join(Base, "images")), private}
    end.

path_entry(D, Rule) when is_list(D); is_binary(D) ->
    case unicode:characters_to_list(D) of
        S when is_list(S), S =/= "" -> {filename:absname(S), Rule};
        _ -> undefined
    end;
path_entry(_, _) ->
    undefined.

usable(Opts) ->
    case where(Opts) of
        {Dir, Rule} -> ensure_dir(Dir, Rule);
        undefined -> refused
    end.

ensure_dir(Dir, Rule) ->
    case filelib:is_dir(Dir) of
        true ->
            check_dir(Dir, Rule);
        false ->
            case filelib:ensure_path(Dir) of
                ok ->
                    _ = file:change_mode(Dir, 8#700),
                    check_dir(Dir, Rule);
                {error, _} ->
                    refused
            end
    end.

check_dir(Dir, Rule) ->
    case file:read_link_info(Dir) of
        {ok, #file_info{type = directory, mode = Mode}} ->
            Mask =
                case Rule of
                    private -> 8#077;
                    named -> 8#022
                end,
            case Mode band Mask of
                0 -> {ok, Dir};
                _ -> refused
            end;
        _ ->
            refused
    end.

path(Dir, Key) ->
    Name = binary_to_list(binary:encode_hex(crypto:hash(sha256, Key), lowercase)) ++ ?SUFFIX,
    filename:join(Dir, Name).

write_atomic(Dir, Path, Bin) ->
    TmpName = ?TMP_PREFIX ++ integer_to_list(erlang:unique_integer([positive])),
    Tmp = filename:join(Dir, TmpName),
    maybe
        ok ?= file:write_file(Tmp, Bin),
        _ = file:change_mode(Tmp, 8#600),
        ok ?= file:rename(Tmp, Path)
    else
        {error, Reason} ->
            _ = file:delete(Tmp),
            {error, Reason}
    end.

touch(Path) ->
    Now = calendar:universal_time(),
    file:write_file_info(Path, #file_info{mtime = Now}, [{time, universal}]).

evict(Dir, Cap, KeepName) ->
    case file:list_dir(Dir) of
        {ok, Names} ->
            Entries = lists:filtermap(fun(N) -> img_entry(Dir, N) end, Names),
            Total = lists:sum([Size || {_, Size, _} <- Entries]),
            evict_oldest(Dir, Total, Cap, KeepName, lists:sort(Entries));
        {error, _} ->
            ok
    end.

img_entry(Dir, Name) ->
    case lists:suffix(?SUFFIX, Name) of
        true ->
            Path = filename:join(Dir, Name),
            case file:read_link_info(Path, [{time, posix}]) of
                {ok, #file_info{type = regular, size = Size, mtime = Mtime}} ->
                    {true, {Mtime, Size, Name}};
                _ ->
                    false
            end;
        false ->
            false
    end.

evict_oldest(_Dir, Total, Cap, _Keep, _Entries) when Total =< Cap ->
    ok;
evict_oldest(_Dir, _Total, _Cap, _Keep, []) ->
    ok;
evict_oldest(Dir, Total, Cap, Keep, [{_, _Size, Keep} | Rest]) ->
    evict_oldest(Dir, Total, Cap, Keep, Rest);
evict_oldest(Dir, Total, Cap, Keep, [{_, Size, Name} | Rest]) ->
    _ = file:delete(filename:join(Dir, Name)),
    evict_oldest(Dir, Total - Size, Cap, Keep, Rest).

purge_files(Dir) ->
    case file:list_dir(Dir) of
        {ok, Names} ->
            _ = [
                file:delete(filename:join(Dir, N))
             || N <- Names, lists:suffix(?SUFFIX, N) orelse lists:prefix(?TMP_PREFIX, N)
            ],
            ok;
        {error, _} ->
            ok
    end.
