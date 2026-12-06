-module(wasmtime_memory).
-moduledoc """
Host-created WebAssembly linear memories, for modules that import a memory.

Create a memory and pass it in the import map of `wasmtime:instantiate/3`, as
with erlang_wasm's `wasm_memory`:

```erlang
{ok, Mem} = wasmtime_memory:new(2, 8),
{ok, Inst} = wasmtime:instantiate(Mod, #{{~"env", ~"memory"} => Mem}, #{}),
{ok, 2} = wasmtime:memory_size(Inst).
```

Only ordinary (non-shared) memories are supported. In Wasmtime a linear memory
belongs to one store, so a handle can be bound to at most one instance: passing
the same handle to a second instance is refused with `kind => unsupported`.
The memory is allocated inside the instance's store at instantiation time,
under the store's `memory_limit` (or `max_memory_pages`) and any node-wide page
budget.

Read and write the memory through the instance (`wasmtime:read_memory/3`,
`wasmtime:write_memory/3`, `wasmtime:memory_size/1`), which also work when the
module does not re-export the memory it imported.
""".

-export([new/1, new/2, new/3, is_mem/1, is_shared/1, size_pages/1, size_bytes/1, free/1]).
-export([claim/1, unclaim/1, spec/1]).

-export_type([mem/0, options/0]).

-define(PAGE_BYTES, 65536).
%% 4 GiB in 64 KiB pages for 32-bit memories; 64-bit memories follow Wasmtime's
%% 48-bit page ceiling.
-define(MAX_PAGES_32, 65536).
-define(MAX_PAGES_64, (1 bsl 48)).

-define(STATE_UNCLAIMED, 0).
-define(STATE_CLAIMED, 1).
-define(STATE_FREED, 2).

-record(wasm_memory, {
    min :: non_neg_integer(),
    max :: undefined | non_neg_integer(),
    index_type = i32 :: i32 | i64,
    state :: atomics:atomics_ref()
}).

-opaque mem() :: #wasm_memory{}.

-type options() :: #{index_type => i32 | i64}.

-doc "Create a 32-bit linear memory with `Pages` initial 64 KiB pages and no maximum.".
-spec new(non_neg_integer()) -> {ok, mem()} | wasmtime:error().
new(Pages) ->
    new(Pages, undefined, #{}).

-doc """
Create a 32-bit linear memory with `Pages` initial 64 KiB pages and maximum
`Max` (`undefined` for no maximum).
""".
-spec new(non_neg_integer(), undefined | non_neg_integer()) -> {ok, mem()} | wasmtime:error().
new(Pages, Max) ->
    new(Pages, Max, #{}).

-doc """
Create a linear memory with options. `index_type` is `i32` (default) or `i64`
for memory64.
""".
-spec new(non_neg_integer(), undefined | non_neg_integer(), options()) ->
    {ok, mem()} | wasmtime:error().
new(Pages, Max, Opts) when is_map(Opts) ->
    case check_opts(Opts) of
        {ok, IdxType} ->
            Limit = max_pages(IdxType),
            case valid_limits(Pages, Max, Limit) of
                true ->
                    State = atomics:new(1, [{signed, false}]),
                    {ok, #wasm_memory{
                        min = Pages, max = Max, index_type = IdxType, state = State
                    }};
                false ->
                    wasmtime_error:new(
                        link, invalid_limits, ~"invalid memory limits", #{min => Pages, max => Max}
                    )
            end;
        {error, _} = Error ->
            Error
    end.

-doc "Whether a term is a memory handle created by this module.".
-spec is_mem(term()) -> boolean().
is_mem(#wasm_memory{}) -> true;
is_mem(_) -> false.

-doc "Always `false`: shared memories are not supported.".
-spec is_shared(mem()) -> false.
is_shared(#wasm_memory{}) -> false.

-doc "Initial size of the memory in 64 KiB pages.".
-spec size_pages(mem()) -> non_neg_integer().
size_pages(#wasm_memory{min = Min}) -> Min.

-doc "Initial size of the memory in bytes.".
-spec size_bytes(mem()) -> non_neg_integer().
size_bytes(#wasm_memory{min = Min}) -> Min * ?PAGE_BYTES.

-doc """
Release an unclaimed memory handle.

Idempotent. Once the handle has been bound to an instance, `free/1` has no
effect; destroy the instance to release its memory.
""".
-spec free(mem()) -> ok.
free(#wasm_memory{state = S}) ->
    _ = atomics:compare_exchange(S, 1, ?STATE_UNCLAIMED, ?STATE_FREED),
    ok.

-doc false.
-spec claim(mem()) -> ok | {error, already_claimed | gone}.
claim(#wasm_memory{state = S}) ->
    case atomics:compare_exchange(S, 1, ?STATE_UNCLAIMED, ?STATE_CLAIMED) of
        ok -> ok;
        ?STATE_CLAIMED -> {error, already_claimed};
        ?STATE_FREED -> {error, gone}
    end.

-doc false.
-spec unclaim(mem()) -> ok.
unclaim(#wasm_memory{state = S}) ->
    _ = atomics:compare_exchange(S, 1, ?STATE_CLAIMED, ?STATE_UNCLAIMED),
    ok.

-doc false.
-spec spec(mem()) -> {non_neg_integer(), integer(), boolean()}.
spec(#wasm_memory{min = Min, max = Max, index_type = IdxType}) ->
    MaxVal =
        case Max of
            undefined -> -1;
            _ -> Max
        end,
    {Min, MaxVal, IdxType =:= i64}.

check_opts(Opts) ->
    Unknown = maps:keys(maps:without([index_type], Opts)),
    IdxType = maps:get(index_type, Opts, i32),
    case {Unknown, IdxType} of
        {[], T} when T =:= i32; T =:= i64 ->
            {ok, T};
        {[], Other} ->
            wasmtime_error:new(
                link, badarg, ~"index_type must be i32 or i64", #{index_type => Other}
            );
        {Keys, _} ->
            wasmtime_error:new(
                link, unsupported_option, ~"unknown memory option", #{keys => Keys}
            )
    end.

max_pages(i32) -> ?MAX_PAGES_32;
max_pages(i64) -> ?MAX_PAGES_64.

valid_limits(Pages, Max, Limit) when is_integer(Pages), Pages >= 0, Pages =< Limit ->
    case Max of
        undefined -> true;
        M when is_integer(M), M >= Pages, M =< Limit -> true;
        _ -> false
    end;
valid_limits(_, _, _) ->
    false.
