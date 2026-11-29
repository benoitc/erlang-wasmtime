-module(wasmtime_engine).
-moduledoc """
Node-wide memory accounting, as erlang_wasm's `wasm_engine`: cap how much
memory every instance on the node may hold together, and see how much is in
use. Set a cap when you run guests you do not control, since each instance's
`memory_limit` bounds one of them and not their number.

```erlang
ok = wasmtime_engine:set_page_limit(16384),   % 1 GiB
#{pages_in_use := N} = wasmtime_engine:stats().
```

The budget counts the linear memories of every instance, components included,
and their garbage-collected heaps; tables and compiled code are not in it. A
guest growing past the limit gets -1 from `memory.grow`, and an instantiation
that cannot have its initial memory fails with `{exhaustion, page_limit}`.
Memory is given back when an instance is destroyed or garbage collected.

There is no limit unless you set one, here or with the `page_limit`
application environment key: erlang_wasm's default is 16384 pages. It needs a
library with this project's patches (`wasmtime:features/0`,
`memory_budget`); another counts nothing.
""".

-export([page_limit/0, set_page_limit/1, pages_in_use/0, stats/0]).

-define(PAGE_BYTES, 65536).

-doc "The most pages of 64 KiB the node's instances may hold together.".
-spec page_limit() -> non_neg_integer() | infinity.
page_limit() ->
    {_, Limit} = wasmtime_nif:page_usage(),
    Limit.

-doc """
Cap the pages every instance on this node may hold together, or lift the cap
with `infinity`. A limit below what is in use refuses every growth until
enough is given back. `kind => unavailable` on a library that cannot count.
""".
-spec set_page_limit(non_neg_integer() | infinity) -> ok | wasmtime:error().
set_page_limit(Pages) ->
    case wasmtime_nif:set_page_limit(Pages) of
        ok ->
            ok;
        unavailable ->
            wasmtime_error:new(
                link, unavailable, ~"this library cannot count the node's memory"
            )
    end.

-doc "The pages the node's instances hold.".
-spec pages_in_use() -> non_neg_integer().
pages_in_use() ->
    {Bytes, _} = wasmtime_nif:page_usage(),
    pages(Bytes).

-doc "`pages_in_use`, `page_limit` and `bytes_in_use`.".
-spec stats() ->
    #{
        pages_in_use := non_neg_integer(),
        page_limit := non_neg_integer() | infinity,
        bytes_in_use := non_neg_integer()
    }.
stats() ->
    {Bytes, Limit} = wasmtime_nif:page_usage(),
    #{pages_in_use => pages(Bytes), page_limit => Limit, bytes_in_use => Bytes}.

%% A memory of smaller pages (custom-page-sizes) counts for what it holds.
pages(Bytes) -> (Bytes + ?PAGE_BYTES - 1) div ?PAGE_BYTES.
