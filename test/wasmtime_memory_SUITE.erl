%% Linear memory from Erlang, store limits and instance lifetime.
-module(wasmtime_memory_SUITE).
-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").
-import(wasmtime_test, [compile/1, instance/1, instance/2]).

-export([all/0, groups/0, init_per_suite/1, end_per_suite/1]).
-export([
    memory_data_segments/1,
    memory_grow_from_guest/1,
    memory_large_read_write/1,
    memory_first_export_used/1,
    memory_size_after_grow/1,
    memory_by_name/1,
    imported_memory_basic/1,
    imported_memory_host_call/1,
    imported_memory_unbounded/1,
    imported_memory_64/1,
    imported_memory_incompatible/1,
    imported_memory_limits/1,
    imported_memory_single_owner_and_free/1,
    imported_memory_shared_refused/1,
    imported_memory_component_refused/1,
    limits_unlimited_memory/1,
    limits_table_elements/1,
    limits_bad_option/1,
    limits_host_timeout_infinity/1,
    lifetime_instances_in_other_processes/1,
    lifetime_module_dropped_before_instance/1,
    lifetime_error_shape/1
]).

all() ->
    [{group, G} || {G, _, _} <- groups()].

groups() ->
    [
        {memory, [parallel], [
            memory_data_segments,
            memory_grow_from_guest,
            memory_large_read_write,
            memory_first_export_used,
            memory_size_after_grow
        ]},
        {memories, [parallel], [
            memory_by_name,
            imported_memory_basic,
            imported_memory_host_call,
            imported_memory_unbounded,
            imported_memory_64,
            imported_memory_incompatible,
            imported_memory_limits,
            imported_memory_single_owner_and_free,
            imported_memory_shared_refused,
            imported_memory_component_refused
        ]},
        {limits, [parallel], [
            limits_unlimited_memory,
            limits_table_elements,
            limits_bad_option,
            limits_host_timeout_infinity
        ]},
        {lifetime, [], [
            lifetime_instances_in_other_processes,
            lifetime_module_dropped_before_instance,
            lifetime_error_shape
        ]}
    ].

init_per_suite(Config) -> wasmtime_test:needs([compiler, wat], Config).

end_per_suite(_) -> ok.

memory_data_segments(_) ->
    Inst = instance(
        ~"""
        (module
          (memory (export "memory") 1)
          (data (i32.const 0) "hello")
          (data (i32.const 100) "\00\ff\7f"))
        """
    ),
    {ok, ~"hello"} = wasmtime:read_memory(Inst, 0, 5),
    {ok, <<0, 255, 127>>} = wasmtime:read_memory(Inst, 100, 3),
    {ok, <<0, 0, 0>>} = wasmtime:read_memory(Inst, 5, 3),
    ok.

memory_grow_from_guest(_) ->
    Inst = instance(
        ~"""
        (module
          (memory (export "memory") 1 4)
          (func (export "grow") (param i32) (result i32) local.get 0 memory.grow)
          (func (export "size") (result i32) memory.size))
        """
    ),
    {ok, [1]} = wasmtime:call(Inst, ~"size", []),
    {ok, [1]} = wasmtime:call(Inst, ~"grow", [2]),
    {ok, [3]} = wasmtime:call(Inst, ~"size", []),
    %% past the declared maximum
    {ok, [-1]} = wasmtime:call(Inst, ~"grow", [2]),
    {ok, [3]} = wasmtime:call(Inst, ~"grow", [1]),
    {ok, [-1]} = wasmtime:call(Inst, ~"grow", [1]),
    {ok, 4} = wasmtime:memory_size(Inst),
    ok.

memory_large_read_write(_) ->
    Inst = instance(~"(module (memory (export \"memory\") 16))"),
    Data = crypto:strong_rand_bytes(1_000_000),
    ok = wasmtime:write_memory(Inst, 4096, Data),
    {ok, Data} = wasmtime:read_memory(Inst, 4096, 1_000_000),
    {ok, 16} = wasmtime:memory_size(Inst),
    ok = wasmtime:write_memory(Inst, 1048576 - 1, <<1>>),
    {error, #{kind := out_of_bounds_memory_access}} = wasmtime:write_memory(
        Inst, 1048576 - 1, <<1, 2>>
    ),
    {error, #{kind := out_of_bounds_memory_access}} = wasmtime:read_memory(Inst, 1048576, 1),
    {error, #{kind := out_of_bounds_memory_access}} = wasmtime:read_memory(
        Inst, 16#FFFFFFFFFFFFFFFF, 1
    ),
    ok.

memory_first_export_used(_) ->
    %% no export named "memory": the first exported memory is used
    Inst = instance(
        ~"""
        (module
          (memory $a 1)
          (memory $b 2)
          (func (export "f"))
          (export "mem_b" (memory $b))
          (export "mem_a" (memory $a)))
        """
    ),
    {ok, 2} = wasmtime:memory_size(Inst),
    ok.

memory_size_after_grow(_) ->
    Inst = instance(
        ~"""
        (module
          (memory (export "memory") 0)
          (func (export "grow") (param i32) (result i32) local.get 0 memory.grow))
        """
    ),
    {ok, 0} = wasmtime:memory_size(Inst),
    {error, #{kind := out_of_bounds_memory_access}} = wasmtime:read_memory(Inst, 0, 1),
    {ok, <<>>} = wasmtime:read_memory(Inst, 0, 0),
    {ok, [0]} = wasmtime:call(Inst, ~"grow", [1]),
    {ok, 1} = wasmtime:memory_size(Inst),
    ok = wasmtime:write_memory(Inst, 0, ~"now"),
    ok.

%% ------------------------------------------------------------------ trap

memory_by_name(_) ->
    Inst = instance(
        ~"""
        (module
          (memory $a 1)
          (memory $b 2)
          (export "memory" (memory $a))
          (export "scratch" (memory $b))
          (data (memory $b) (i32.const 0) "in b"))
        """
    ),
    {ok, 1} = wasmtime:memory_size(Inst),
    {ok, 1} = wasmtime:memory_size(Inst, ~"memory"),
    {ok, 2} = wasmtime:memory_size(Inst, ~"scratch"),
    {ok, ~"in b"} = wasmtime:read_memory(Inst, ~"scratch", 0, 4),
    {ok, <<0, 0, 0, 0>>} = wasmtime:read_memory(Inst, 0, 4),
    ok = wasmtime:write_memory(Inst, ~"scratch", 100, ~"x"),
    ok = wasmtime:write_memory(Inst, "scratch", 101, ~"y"),
    {ok, ~"xy"} = wasmtime:read_memory(Inst, ~"scratch", 100, 2),
    {ok, <<0, 0>>} = wasmtime:read_memory(Inst, ~"memory", 100, 2),
    {error, #{class := link, kind := no_memory}} = wasmtime:read_memory(Inst, ~"nope", 0, 1),
    {error, #{class := trap, kind := out_of_bounds_memory_access}} =
        wasmtime:read_memory(Inst, ~"memory", 131000, 1),
    ok.

imported_memory_basic(_) ->
    {ok, Mem} = wasmtime_memory:new(2, 4),
    true = wasmtime_memory:is_mem(Mem),
    false = wasmtime_memory:is_mem(not_a_mem),
    false = wasmtime_memory:is_shared(Mem),
    2 = wasmtime_memory:size_pages(Mem),
    131072 = wasmtime_memory:size_bytes(Mem),
    %% Module imports memory without re-exporting it.
    Mod = compile(
        ~"""
        (module
          (import "env" "memory" (memory 1 8))
          (data (i32.const 0) "hello")
          (func (export "load") (param i32) (result i32) (i32.load8_u (local.get 0)))
          (func (export "grow") (param i32) (result i32) (memory.grow (local.get 0)))
          (func (export "size") (result i32) (memory.size)))
        """
    ),
    {ok, Inst} = wasmtime:instantiate(Mod, #{{~"env", ~"memory"} => Mem}, #{}),
    {ok, 2} = wasmtime:memory_size(Inst),
    {ok, ~"hello"} = wasmtime:read_memory(Inst, 0, 5),
    ok = wasmtime:write_memory(Inst, 16, <<42>>),
    {ok, [42]} = wasmtime:call(Inst, ~"load", [16]),
    %% Guest can grow up to host memory's max (4), not the import's max (8).
    {ok, [2]} = wasmtime:call(Inst, ~"grow", [2]),
    {ok, [-1]} = wasmtime:call(Inst, ~"grow", [1]),
    {ok, [4]} = wasmtime:call(Inst, ~"size", []),
    {ok, 4} = wasmtime:memory_size(Inst),
    ok = wasmtime:destroy(Inst),
    ok.

imported_memory_host_call(_) ->
    {ok, Mem} = wasmtime_memory:new(1, 2),
    Mod = compile(
        ~"""
        (module
          (import "env" "memory" (memory 1 2))
          (import "env" "bump" (func $bump (param i32)))
          (func (export "run")
            (i32.store (i32.const 0) (i32.const 10))
            (call $bump (i32.const 0)))
          (func (export "get") (result i32) (i32.load (i32.const 0))))
        """
    ),
    Bump = fun(Ctx, [Addr]) ->
        {ok, <<V:32/little>>} = wasmtime:read_memory(Ctx, Addr, 4),
        ok = wasmtime:write_memory(Ctx, Addr, <<(V + 7):32/little>>),
        {ok, []}
    end,
    {ok, Inst} = wasmtime:instantiate(
        Mod, #{{~"env", ~"memory"} => Mem, {~"env", ~"bump"} => Bump}, #{}
    ),
    {ok, []} = wasmtime:call(Inst, ~"run", []),
    {ok, [17]} = wasmtime:call(Inst, ~"get", []),
    ok.

imported_memory_unbounded(_) ->
    {ok, Mem} = wasmtime_memory:new(1),
    Mod = compile(
        ~"""
        (module
          (import "env" "memory" (memory 1))
          (func (export "grow") (param i32) (result i32) (memory.grow (local.get 0))))
        """
    ),
    {ok, Inst} = wasmtime:instantiate(Mod, #{{~"env", ~"memory"} => Mem}),
    {ok, [1]} = wasmtime:call(Inst, ~"grow", [3]),
    {ok, 4} = wasmtime:memory_size(Inst),
    ok.

imported_memory_64(_) ->
    {ok, Mem} = wasmtime_memory:new(1, 2, #{index_type => i64}),
    Mod = compile(
        ~"""
        (module
          (import "env" "memory" (memory i64 1 4))
          (func (export "grow") (param i64) (result i64) (memory.grow (local.get 0))))
        """
    ),
    {ok, Inst} = wasmtime:instantiate(Mod, #{{~"env", ~"memory"} => Mem}, #{}),
    {ok, [1]} = wasmtime:call(Inst, ~"grow", [1]),
    {ok, [-1]} = wasmtime:call(Inst, ~"grow", [1]),
    {ok, 2} = wasmtime:memory_size(Inst),
    ok.

imported_memory_incompatible(_) ->
    Mod = compile(~"(module (import \"env\" \"memory\" (memory 2 4)))"),
    %% min too small; failure must leave Mem unclaimed
    {ok, Small} = wasmtime_memory:new(1, 4),
    {error, #{class := link, kind := incompatible_import_type}} =
        wasmtime:instantiate(Mod, #{{~"env", ~"memory"} => Small}, #{}),
    ModSmall = compile(~"(module (import \"env\" \"memory\" (memory 1 4)))"),
    {ok, Inst} = wasmtime:instantiate(ModSmall, #{{~"env", ~"memory"} => Small}, #{}),
    ok = wasmtime:destroy(Inst),
    %% missing max when import requires one
    {ok, Unbounded} = wasmtime_memory:new(2),
    {error, #{class := link, kind := incompatible_import_type}} =
        wasmtime:instantiate(Mod, #{{~"env", ~"memory"} => Unbounded}, #{}),
    %% max larger than import's max
    {ok, TooBigMax} = wasmtime_memory:new(2, 8),
    {error, #{class := link, kind := incompatible_import_type}} =
        wasmtime:instantiate(Mod, #{{~"env", ~"memory"} => TooBigMax}, #{}),
    %% i32 vs i64 mismatch
    Mod64 = compile(~"(module (import \"env\" \"memory\" (memory i64 1 4)))"),
    {ok, M32} = wasmtime_memory:new(1, 4),
    {error, #{class := link, kind := incompatible_import_type}} =
        wasmtime:instantiate(Mod64, #{{~"env", ~"memory"} => M32}, #{}),
    %% memory passed for a function import
    FuncMod = compile(~"(module (import \"env\" \"f\" (func)))"),
    {error, #{class := link, kind := incompatible_import_type}} =
        wasmtime:instantiate(FuncMod, #{{~"env", ~"f"} => M32}, #{}),
    ok.

imported_memory_limits(_) ->
    {error, #{class := link, kind := invalid_limits}} = wasmtime_memory:new(-1),
    {error, #{class := link, kind := invalid_limits}} = wasmtime_memory:new(5, 3),
    {error, #{class := link, kind := invalid_limits}} = wasmtime_memory:new(65537),
    {error, #{class := link, kind := invalid_limits}} = wasmtime_memory:new(1, 65537),
    {error, #{class := link, kind := badarg}} =
        wasmtime_memory:new(1, 2, #{index_type => i128}),
    {error, #{class := link, kind := unsupported_option}} =
        wasmtime_memory:new(1, 2, #{shared => true}),
    %% store memory_limit and max_memory_pages bound imported memories too
    Mod = compile(~"(module (import \"env\" \"memory\" (memory 1)))"),
    {ok, Mem} = wasmtime_memory:new(4, 4),
    {error, #{class := exhaustion, kind := memory_limit}} =
        wasmtime:instantiate(Mod, #{{~"env", ~"memory"} => Mem}, #{memory_limit => 65536}),
    {error, #{class := exhaustion, kind := memory_limit}} =
        wasmtime:instantiate(Mod, #{{~"env", ~"memory"} => Mem}, #{max_memory_pages => 2}),
    %% still unclaimed after failures
    {ok, Inst} = wasmtime:instantiate(Mod, #{{~"env", ~"memory"} => Mem}, #{
        max_memory_pages => 4
    }),
    ok = wasmtime:destroy(Inst),
    ok.

imported_memory_single_owner_and_free(_) ->
    Mod = compile(~"(module (import \"env\" \"memory\" (memory 1 2)))"),
    %% unused memory in a shared import map stays unclaimed
    NoMemMod = compile(~"(module (func (export \"ok\") (result i32) i32.const 1))"),
    {ok, Mem} = wasmtime_memory:new(1, 2),
    {ok, Other} = wasmtime:instantiate(NoMemMod, #{{~"env", ~"memory"} => Mem}, #{}),
    {ok, [1]} = wasmtime:call(Other, ~"ok", []),
    %% bind to first instance
    {ok, Inst} = wasmtime:instantiate(Mod, #{{~"env", ~"memory"} => Mem}, #{}),
    %% second instance cannot share the same memory handle
    {error, #{class := link, kind := unsupported}} =
        wasmtime:instantiate(Mod, #{{~"env", ~"memory"} => Mem}, #{}),
    %% free on a bound handle is a no-op
    ok = wasmtime_memory:free(Mem),
    {ok, 1} = wasmtime:memory_size(Inst),
    ok = wasmtime:destroy(Inst),
    %% same memory passed for two imports of one module is refused
    TwoMemMod = compile(
        ~"(module (import \"env\" \"a\" (memory 1)) (import \"env\" \"b\" (memory 1)))"
    ),
    {ok, M2} = wasmtime_memory:new(1, 2),
    {error, #{class := link, kind := unsupported}} =
        wasmtime:instantiate(TwoMemMod, #{{~"env", ~"a"} => M2, {~"env", ~"b"} => M2}, #{}),
    %% unclaimed after failure, so still usable once
    {ok, Inst2} = wasmtime:instantiate(Mod, #{{~"env", ~"memory"} => M2}, #{}),
    ok = wasmtime:destroy(Inst2),
    %% freed memory cannot be instantiated
    {ok, Freed} = wasmtime_memory:new(1, 2),
    ok = wasmtime_memory:free(Freed),
    ok = wasmtime_memory:free(Freed),
    {error, #{class := link, kind := gone}} =
        wasmtime:instantiate(Mod, #{{~"env", ~"memory"} => Freed}, #{}),
    ok.

imported_memory_shared_refused(_) ->
    {ok, Mod} = wasmtime:compile(
        {wat, ~"(module (import \"env\" \"memory\" (memory 1 2 shared)))"},
        #{proposals => #{threads => true}}
    ),
    {ok, Mem} = wasmtime_memory:new(1, 2),
    {error, #{class := link, kind := unsupported}} =
        wasmtime:instantiate(Mod, #{{~"env", ~"memory"} => Mem}, #{}),
    ok.

imported_memory_component_refused(_) ->
    case wasmtime:features() of
        #{components := true} ->
            {ok, Comp} = wasmtime:compile({wat, ~"(component)"}),
            {ok, Mem} = wasmtime_memory:new(1, 2),
            {error, #{class := link, kind := unsupported_import}} =
                wasmtime:instantiate(Comp, #{{~"env", ~"memory"} => Mem}, #{}),
            ok;
        _ ->
            {skip, "no component model"}
    end.

%% ---------------------------------------------------------- host process

limits_unlimited_memory(_) ->
    Wat =
        ~"""
        (module
          (memory (export "memory") 1)
          (func (export "grow") (param i32) (result i32) local.get 0 memory.grow))
        """,
    Small = instance(Wat, #{memory_limit => 65536}),
    {ok, [-1]} = wasmtime:call(Small, ~"grow", [1]),
    Big = instance(Wat, #{memory_limit => unlimited}),
    {ok, [1]} = wasmtime:call(Big, ~"grow", [100]),
    ok.

limits_table_elements(_) ->
    Wat =
        ~"""
        (module
          (table $t 1 funcref)
          (func (export "grow") (param i32) (result i32)
            ref.null func local.get 0 table.grow $t))
        """,
    Inst = instance(Wat, #{max_table_elements => 5}),
    {ok, [1]} = wasmtime:call(Inst, ~"grow", [4]),
    {ok, [-1]} = wasmtime:call(Inst, ~"grow", [1]),
    ok.

limits_bad_option(_) ->
    Mod = compile(~"(module)"),
    ?assertError({case_clause, 0}, wasmtime:instantiate(Mod, #{memory_limit => 0})),
    ?assertError({case_clause, -5}, wasmtime:instantiate(Mod, #{max_tables => -5})),
    ?assertError(function_clause, wasmtime:instantiate(Mod, [])),
    ok.

limits_host_timeout_infinity(_) ->
    Wat =
        ~"(module (import \"env\" \"f\" (func $f (result i32))) (func (export \"g\") (result i32) call $f))",
    Inst = instance(Wat, #{
        host_timeout => infinity,
        imports => #{
            {~"env", ~"f"} => fun(_, []) ->
                timer:sleep(100),
                {ok, [1]}
            end
        }
    }),
    {ok, [1]} = wasmtime:call(Inst, ~"g", []),
    ok.

%% -------------------------------------------------------------- lifetime

lifetime_instances_in_other_processes(_) ->
    %% an instance created in one process is callable from another
    Mod = compile(
        ~"""
        (module
          (memory (export "memory") 1)
          (func (export "store") (param i32) (i32.store (i32.const 0) (local.get 0)))
          (func (export "load") (result i32) (i32.load (i32.const 0))))
        """
    ),
    {ok, Inst} = wasmtime:instantiate(Mod),
    Self = self(),
    spawn_link(fun() -> Self ! {stored, wasmtime:call(Inst, ~"store", [77])} end),
    receive
        {stored, {ok, []}} -> ok
    after 1000 -> ct:fail(timeout)
    end,
    {ok, [77]} = wasmtime:call(Inst, ~"load", []),
    ok.

lifetime_module_dropped_before_instance(_) ->
    %% the instance keeps the compiled module alive
    Inst = instance(~"(module (func (export \"one\") (result i32) i32.const 1))"),
    erlang:garbage_collect(),
    {ok, [1]} = wasmtime:call(Inst, ~"one", []),
    ok.

lifetime_error_shape(_) ->
    %% every error carries the same three keys
    Errors = [
        wasmtime:compile(<<"x">>),
        wasmtime:instantiate(compile(~"(module (import \"a\" \"b\" (func)))")),
        wasmtime:call(instance(~"(module (func (export \"f\") unreachable))"), ~"f", []),
        wasmtime:call(instance(~"(module)"), ~"missing", []),
        wasmtime:read_memory(instance(~"(module)"), 0, 1)
    ],
    lists:foreach(
        fun({error, #{class := C, kind := K, msg := M}}) ->
            true = is_atom(C) andalso is_atom(K) andalso is_binary(M)
        end,
        Errors
    ),
    5 = length(Errors),
    ok.

%% ----------------------------------------------------------- precompiled
