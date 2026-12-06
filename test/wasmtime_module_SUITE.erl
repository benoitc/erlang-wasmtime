%% Modules: compiling, validating, inspecting, precompiling and the engine
%% options behind them.
-module(wasmtime_module_SUITE).
-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").
-import(wasmtime_test, [compile/1, add_wat/0, add_binary/0, simd_binary/0, threads_binary/0]).

-export([all/0, groups/0, init_per_suite/1, end_per_suite/1]).
-export([
    module_from_binary/1,
    module_from_wat/1,
    module_invalid/1,
    module_import_kinds/1,
    module_export_kinds/1,
    module_reuse_across_processes/1,
    module_validation_rejects_bad_types/1,
    serialize_roundtrip/1,
    serialize_rejects_garbage/1,
    opt_levels/1,
    opt_level_precompiled/1,
    proposals_restrict_validation/1,
    proposals_precompiled_loads_on_defaults/1,
    module_options_roundtrip/1,
    bad_compile_options/1,
    pooling_roundtrip/1,
    pooling_limits/1,
    bad_pooling_options/1,
    pool_address_space/1,
    deserialize_file/1,
    engine_cap/1,
    validate_module/1,
    module_func_types/1,
    module_import_types/1,
    module_custom_sections/1,
    cache_shares_a_module/1,
    cache_claims_follow_the_process/1,
    cache_one_compile_for_concurrent_loads/1,
    cache_load_file/1,
    cache_full/1,
    cache_not_started/1,
    names_for_erlang_wasm/1,
    shared_memory_is_refused/1,
    component_threads_are_refused/1
]).

all() ->
    [{group, G} || {G, _, _} <- groups()].

groups() ->
    [
        {module, [parallel], [
            module_from_binary,
            module_from_wat,
            module_invalid,
            module_import_kinds,
            module_export_kinds,
            module_func_types,
            module_import_types,
            module_custom_sections,
            module_reuse_across_processes,
            module_validation_rejects_bad_types,
            shared_memory_is_refused,
            component_threads_are_refused
        ]},
        {precompiled, [parallel], [
            serialize_roundtrip,
            serialize_rejects_garbage
        ]},
        {engine_options, [], [
            opt_levels,
            opt_level_precompiled,
            proposals_restrict_validation,
            proposals_precompiled_loads_on_defaults,
            module_options_roundtrip,
            bad_compile_options,
            pooling_roundtrip,
            pooling_limits,
            bad_pooling_options,
            pool_address_space,
            deserialize_file,
            engine_cap
        ]},
        {validate, [parallel], [
            validate_module
        ]},
        %% one cache for the node: these run alone
        {cache, [], [
            cache_shares_a_module,
            cache_claims_follow_the_process,
            cache_one_compile_for_concurrent_loads,
            cache_load_file,
            cache_full,
            cache_not_started,
            names_for_erlang_wasm
        ]}
    ].

init_per_suite(Config) -> wasmtime_test:needs([compiler, wat], Config).

end_per_suite(_) -> ok.

module_from_binary(_) ->
    %% the smallest valid module: magic + version
    {ok, Mod} = wasmtime:compile(<<0, "asm", 1, 0, 0, 0>>),
    [] = wasmtime:imports(Mod),
    true = wasmtime:exports(Mod) =:= #{},
    {ok, _} = wasmtime:instantiate(Mod),
    ok.

module_from_wat(_) ->
    {ok, _} = wasmtime:compile({wat, ~"(module)"}),
    {ok, _} = wasmtime:compile({wat, "(module)"}),
    {ok, _} = wasmtime:compile({wat, ["(mod", <<"ule)">>]}),
    {error, #{class := malformed, kind := syntax_error, ctx := #{detail := Msg}}} =
        wasmtime:compile({wat, ~"(modul)"}),
    ?assert(byte_size(Msg) > 0),
    ok.

module_invalid(_) ->
    {error, #{class := malformed, kind := unexpected_end}} = wasmtime:compile(<<>>),
    {error, #{class := malformed, kind := unknown_binary_version}} =
        wasmtime:compile(<<0, "asm", 2, 0, 0, 0>>),
    {error, #{class := malformed}} = wasmtime:compile(<<0, "asm", 1, 0, 0, 0, 255>>),
    ?assertError(function_clause, wasmtime:compile(not_a_binary)),
    ok.

module_import_kinds(_) ->
    Mod = compile(
        ~"""
        (module
          (import "a" "f" (func))
          (import "a" "g" (global i32))
          (import "b" "t" (table 1 funcref))
          (import "b" "m" (memory 1))
          (import "c" "e" (tag)))
        """
    ),
    [
        {~"a", ~"f", func},
        {~"a", ~"g", global},
        {~"b", ~"t", table},
        {~"b", ~"m", memory},
        {~"c", ~"e", tag}
    ] = wasmtime:imports(Mod),
    ok.

module_export_kinds(_) ->
    Mod = compile(
        ~"""
        (module
          (func (export "f"))
          (global (export "g") i32 (i32.const 0))
          (table (export "t") 1 funcref)
          (memory (export "m") 1)
          (tag (export "e")))
        """
    ),
    #{
        ~"f" := {func, undefined},
        ~"g" := {global, undefined},
        ~"t" := {table, undefined},
        ~"m" := {mem, undefined},
        ~"e" := {tag, undefined}
    } = wasmtime:exports(Mod),
    ok.

module_reuse_across_processes(_) ->
    Mod = compile(~"(module (func (export \"one\") (result i32) i32.const 1))"),
    Self = self(),
    Pids = [
        spawn_link(fun() ->
            {ok, Inst} = wasmtime:instantiate(Mod),
            Self ! {self(), wasmtime:call(Inst, ~"one", [])}
        end)
     || _ <- lists:seq(1, 10)
    ],
    [
        receive
            {P, R} -> {ok, [1]} = R
        after 5000 -> ct:fail(timeout)
        end
     || P <- Pids
    ],
    ok.

module_validation_rejects_bad_types(_) ->
    {error, #{class := invalid, ctx := #{detail := Msg}}} =
        wasmtime:compile({wat, ~"(module (func (result i32) f32.const 1))"}),
    ?assertMatch({_, _}, binary:match(Msg, ~"type mismatch")),
    ok.

%% ------------------------------------------------------------------ func

serialize_roundtrip(_) ->
    Mod = compile(~"(module (func (export \"one\") (result i32) i32.const 1))"),
    {ok, Bin} = wasmtime:serialize(Mod),
    ?assert(byte_size(Bin) > 0),
    {ok, Mod2} = wasmtime:deserialize(Bin),
    #{~"one" := {func, undefined}} = wasmtime:exports(Mod2),
    {ok, Inst} = wasmtime:instantiate(Mod2),
    {ok, [1]} = wasmtime:call(Inst, ~"one", []),
    %% the precompiled form is not a wasm module and vice versa
    {error, #{class := malformed}} = wasmtime:compile(Bin),
    ok.

serialize_rejects_garbage(_) ->
    {error, #{class := link, kind := incompatible_module}} =
        wasmtime:deserialize(<<"not precompiled">>),
    {error, #{class := link}} = wasmtime:deserialize(<<>>),
    {error, #{class := link}} = wasmtime:deserialize(<<0, "asm", 1, 0, 0, 0>>),
    ok.

%% -------------------------------------------------------------- memories

opt_levels(_) ->
    lists:foreach(
        fun(Level) ->
            {ok, Mod} = wasmtime:compile({wat, add_wat()}, #{opt_level => Level}),
            #{opt_level := Level} = wasmtime:module_options(Mod),
            {ok, Inst} = wasmtime:instantiate(Mod),
            {ok, [3]} = wasmtime:call(Inst, ~"add", [1, 2])
        end,
        [none, speed, speed_and_size]
    ),
    ok.

opt_level_precompiled(_) ->
    %% the optimization level is not part of Wasmtime's compatibility check:
    %% a module compiled at `none` loads on any engine, and then belongs to
    %% the engine that loaded it
    {ok, Mod} = wasmtime:compile({wat, add_wat()}, #{opt_level => none}),
    {ok, Bin} = wasmtime:serialize(Mod),
    {ok, Mod2} = wasmtime:deserialize(Bin),
    #{opt_level := speed} = wasmtime:module_options(Mod2),
    {ok, Mod3} = wasmtime:deserialize(Bin, #{opt_level => speed_and_size}),
    #{opt_level := speed_and_size} = wasmtime:module_options(Mod3),
    {ok, Inst} = wasmtime:instantiate(Mod2),
    {ok, [3]} = wasmtime:call(Inst, ~"add", [1, 2]),
    %% fuel is checked: a metered module needs a metered engine
    {ok, Metered} = wasmtime:compile({wat, add_wat()}, #{fuel => true, opt_level => none}),
    {ok, MBin} = wasmtime:serialize(Metered),
    {error, #{class := link, kind := incompatible_module}} =
        wasmtime:deserialize(MBin, #{opt_level => none}),
    {ok, _} = wasmtime:deserialize(MBin, #{fuel => true}),
    {ok, _} = wasmtime:deserialize(MBin),
    ok.

proposals_restrict_validation(_) ->
    %% validate/2 takes the binary form; these two are hand-assembled
    Simd = simd_binary(),
    {ok, Simd} = wasmtime:validate(Simd),
    {error, #{class := invalid, ctx := #{detail := Msg}}} =
        wasmtime:validate(Simd, #{proposals => #{simd => false}}),
    ?assertMatch({_, _}, binary:match(Msg, ~"SIMD")),
    {error, #{class := invalid}} = wasmtime:compile(Simd, #{proposals => #{simd => false}}),
    {ok, _} = wasmtime:compile(Simd, #{proposals => #{threads => false}}),
    Shared = threads_binary(),
    {ok, _} = wasmtime:compile(Shared),
    {error, #{class := invalid}} = wasmtime:compile(Shared, #{proposals => #{threads => false}}),
    %% a set Wasmtime would refuse is an error here, never an engine abort
    {error, #{class := link, kind := badarg}} =
        wasmtime:compile(Simd, #{proposals => #{simd => false, relaxed_simd => true}}),
    %% disabling SIMD implies disabling relaxed SIMD
    {ok, Mod} = wasmtime:compile(add_binary(), #{proposals => #{simd => false}}),
    #{proposals := #{simd := false, relaxed_simd := false}} = wasmtime:module_options(Mod),
    ok.

proposals_precompiled_loads_on_defaults(_) ->
    %% a module compiled with fewer proposals loads on the default engine:
    %% Wasmtime checks features as a subset
    {ok, Mod} = wasmtime:compile({wat, add_wat()}, #{
        proposals => #{simd => false, threads => false, gc => false}
    }),
    {ok, Bin} = wasmtime:serialize(Mod),
    {ok, Mod2} = wasmtime:deserialize(Bin),
    #{proposals := #{}} = wasmtime:module_options(Mod2),
    {ok, Inst} = wasmtime:instantiate(Mod2),
    {ok, [3]} = wasmtime:call(Inst, ~"add", [1, 2]),
    ok.

module_options_roundtrip(_) ->
    Opts = #{
        fuel => true,
        opt_level => speed_and_size,
        proposals => #{threads => false, memory64 => true},
        allocator => on_demand
    },
    {ok, Mod} = wasmtime:compile({wat, add_wat()}, Opts),
    Opts = wasmtime:module_options(Mod),
    {ok, Plain} = wasmtime:compile({wat, add_wat()}),
    #{fuel := false, opt_level := speed, proposals := #{}} = wasmtime:module_options(Plain),
    %% same options, same engine: a precompiled module from one loads with the other
    {ok, Bin} = wasmtime:serialize(Mod),
    {ok, Again} = wasmtime:deserialize(Bin, Opts),
    Opts = wasmtime:module_options(Again),
    ok.

bad_compile_options(_) ->
    ?assertError({badmatch, false}, wasmtime:compile({wat, add_wat()}, #{opt_level => fast})),
    ?assertError(
        {badmatch, false}, wasmtime:compile({wat, add_wat()}, #{proposals => #{nope => true}})
    ),
    ?assertError(
        {badmatch, false}, wasmtime:compile({wat, add_wat()}, #{proposals => #{simd => 'maybe'}})
    ),
    ?assertError({badmatch, false}, wasmtime:compile({wat, add_wat()}, #{fuel => 1})),
    ok.

pooling_roundtrip(_) ->
    Pool = wasmtime_test:pooling(),
    {ok, Mod} = wasmtime:compile({wat, add_wat()}, Pool),
    #{
        allocator := pooling,
        pooling := #{
            instances := 64,
            max_memory := Max,
            keep_resident := 0,
            core_instances := 64,
            memories := 64,
            tables := 64
        }
    } = wasmtime:module_options(Mod),
    64 bsl 20 = Max,
    {ok, Inst} = wasmtime:instantiate(Mod),
    {ok, [3]} = wasmtime:call(Inst, ~"add", [1, 2]),
    %% the allocator is not part of a precompiled module: either engine loads it
    {ok, Bin} = wasmtime:serialize(Mod),
    {ok, Plain} = wasmtime:deserialize(Bin),
    #{allocator := on_demand} = wasmtime:module_options(Plain),
    {ok, Pooled} = wasmtime:deserialize(Bin, Pool),
    #{allocator := pooling} = wasmtime:module_options(Pooled),
    ok.

pooling_limits(_) ->
    %% a memory bigger than a slot is refused when compiled for the pool
    {error, #{class := exhaustion, kind := pool_limit}} =
        wasmtime:compile({wat, ~"(module (memory 2000))"}, wasmtime_test:pooling()),
    %% a guest growing past the slot fails its grow, like past memory_limit
    {ok, Mod} = wasmtime:compile(
        {wat,
            ~"(module (memory 1) (func (export \"grow\") (param i32) (result i32) local.get 0 memory.grow))"},
        wasmtime_test:pooling()
    ),
    {ok, Inst} = wasmtime:instantiate(Mod, #{memory_limit => unlimited}),
    {ok, [-1]} = wasmtime:call(Inst, ~"grow", [2000]),
    {ok, [1]} = wasmtime:call(Inst, ~"grow", [1]),
    %% the pool has 64 slots: the 65th live instance is refused
    Live = [I || {ok, I} <- [wasmtime:instantiate(Mod) || _ <- lists:seq(1, 64)]],
    {error, #{class := link}} = wasmtime:instantiate(Mod),
    ?assert(length(Live) >= 62),
    ok.

bad_pooling_options(_) ->
    Bad = fun(P) ->
        {error, #{kind := badarg}} =
            wasmtime:compile({wat, add_wat()}, #{allocator => pooling, pooling => P})
    end,
    Bad(#{instances => 0}),
    Bad(#{instances => 10_001}),
    Bad(#{max_memory => 1000}),
    Bad(#{max_memory => 8 bsl 30}),
    Bad(#{keep_resident => -1}),
    Bad(#{max_memory => 1 bsl 20, keep_resident => 2 bsl 20}),
    Bad(#{core_instances => 0}),
    Bad(#{core_instances => 100_001}),
    Bad(#{memories => 10_001}),
    Bad(#{tables => 0}),
    ?assertError({case_clause, _}, wasmtime:compile({wat, add_wat()}, #{allocator => arena})),
    ok.

%% A pool the host cannot reserve is an error, not an abort: a node limited
%% to 64 GB of address space asks for 100 slots of about 4 GB each. Linux
%% only; macOS has no `ulimit -v`.
pool_address_space(_) ->
    Asan = string:find(os:getenv("LD_PRELOAD", ""), "asan") =/= nomatch,
    case os:type() of
        {unix, linux} when Asan ->
            {skip, "the ASan runtime cannot start under ulimit -v"};
        {unix, linux} ->
            Ebin = filename:dirname(code:which(wasmtime)),
            Eval =
                "io:format(\"~p\", [wasmtime:compile(<<0,\"asm\",1,0,0,0>>, "
                "#{allocator => pooling, pooling => #{instances => 100}})]), halt().",
            Out = os:cmd(
                "ulimit -v 67108864 && erl -noshell -pa " ++ Ebin ++ " -eval '" ++ Eval ++ "' 2>&1"
            ),
            ?assertNotEqual(nomatch, string:find(Out, "pool_too_large"), Out);
        _ ->
            {skip, "needs ulimit -v"}
    end.

deserialize_file(Config) ->
    {ok, Mod} = wasmtime:compile({wat, add_wat()}),
    {ok, Bin} = wasmtime:serialize(Mod),
    Path = filename:join(proplists:get_value(priv_dir, Config), "add.cwasm"),
    ok = file:write_file(Path, Bin),
    {ok, M1} = wasmtime:deserialize_file(Path),
    {ok, M2} = wasmtime:deserialize_file(Path, wasmtime_test:pooling()),
    [
        {ok, [3]} = wasmtime:call(I, ~"add", [1, 2])
     || M <- [M1, M2], {ok, I} <- [wasmtime:instantiate(M)]
    ],
    {error, #{class := link, kind := file_error}} = wasmtime:deserialize_file(Path ++ ".missing"),
    ok.

engine_cap(_) ->
    %% the configurations later suites use exist before the cap is reached
    {ok, _} = wasmtime:compile({wat, add_wat()}, wasmtime_test:pooling()),
    %% distinct proposal sets each get an engine; the cap is 32 per VM
    Results = [
        wasmtime:compile({wat, add_wat()}, #{
            proposals => #{
                memory64 => N rem 2 =:= 0,
                multi_memory => N rem 4 < 2,
                wide_arithmetic => N rem 8 < 4,
                custom_page_sizes => N rem 16 < 8,
                tail_call => N rem 32 < 16,
                relaxed_simd => N < 32
            }
        })
     || N <- lists:seq(0, 63)
    ],
    Ok = length([ok || {ok, _} <- Results]),
    Refused = length([r || {error, #{kind := too_many_configurations}} <- Results]),
    ?assert(Ok >= 1),
    ?assert(Refused >= 1),
    64 = Ok + Refused,
    %% existing engines keep working
    {ok, _} = wasmtime:compile({wat, add_wat()}),
    ok.

validate_module(_) ->
    Empty = <<0, "asm", 1, 0, 0, 0>>,
    {ok, Empty} = wasmtime:validate(Empty),
    Compiled = compile(~"(module)"),
    {ok, Compiled} = wasmtime:validate(Compiled),
    {error, #{class := malformed}} = wasmtime:validate(<<"garbage">>),
    %% a type section announcing five entries and holding none
    {error, #{class := malformed, ctx := #{detail := Msg}}} = wasmtime:validate(
        <<0, "asm", 1, 0, 0, 0, 1, 1, 5>>
    ),
    ?assert(byte_size(Msg) > 0),
    ok.

%% erlang_wasm's func_types_of/1 and func_type_of/2: types without an instance.
module_func_types(_) ->
    Wat =
        ~"""
        (module
          (memory (export "memory") 1)
          (func (export "add") (param i32 i64) (result f64) f64.const 0)
          (func (export "none"))
          (func (export "vec") (param v128) (result f32 f32) f32.const 0 f32.const 0)
          (func (export "refs") (param externref (ref func)) (result funcref) ref.null func))
        """,
    Mod = wasmtime_test:compile(Wat),
    {ok, Types} = wasmtime:func_types_of(Mod),
    #{
        ~"add" := {ok, {[i32, i64], [f64]}},
        ~"none" := {ok, {[], []}},
        ~"vec" := {ok, {[v128], [f32, f32]}},
        ~"refs" := {ok, {[{ref, null, extern}, {ref, nonull, func}], [{ref, null, func}]}}
    } = Types,
    4 = map_size(Types),
    {ok, Types} = wasmtime:func_types_of({wat, Wat}),
    {ok, Bin} = wasmtime:wat2wasm(Wat),
    {ok, Types} = wasmtime:func_types_of(Bin),
    {ok, {[i32, i64], [f64]}} = wasmtime:func_type_of(Mod, ~"add"),
    {error, {not_a_func_export, ~"memory"}} = wasmtime:func_type_of(Mod, ~"memory"),
    {error, {not_a_func_export, ~"nope"}} = wasmtime:func_type_of(Mod, ~"nope"),
    {error, {undecodable_core, #{class := malformed}}} = wasmtime:func_types_of(~"not wasm"),
    ok.

%% ------------------------------------------------------------------- cache

started() ->
    {ok, _} = application:ensure_all_started(erlang_wasmtime),
    ok.

wat(N) ->
    {wat, [~"(module (func (export \"f\") (result i32) i32.const ", integer_to_binary(N), ~"))"]}.

cache_shares_a_module(_) ->
    ok = started(),
    Before = wasmtime_module_cache:resident(),
    {ok, Mod} = wasmtime:load(wat(1)),
    {ok, Mod} = wasmtime:load(wat(1)),
    %% other options, another module
    {ok, Metered} = wasmtime:load(wat(1), #{fuel => true}),
    true = Metered =/= Mod,
    {ok, Other} = wasmtime:load(wat(2)),
    true = Other =/= Mod,
    Before = wasmtime_module_cache:resident() - 3,
    {ok, Inst} = wasmtime:instantiate(Mod),
    ok = wasmtime:unload(Mod),
    Before = wasmtime_module_cache:resident() - 3,
    ok = wasmtime:unload(Mod),
    Before = wasmtime_module_cache:resident() - 2,
    %% no claim left: a further unload changes nothing, and the term still works
    ok = wasmtime:unload(Mod),
    {ok, [1]} = wasmtime:call(Inst, ~"f", []),
    {ok, _} = wasmtime:instantiate(Mod),
    ok = wasmtime:unload(Metered),
    ok = wasmtime:unload(Other),
    Before = wasmtime_module_cache:resident(),
    %% a module that was compiled, not loaded
    ok = wasmtime:unload(compile(~"(module)")),
    {error, #{class := malformed}} = wasmtime:load(~"not wasm"),
    Before = wasmtime_module_cache:resident(),
    ok.

cache_claims_follow_the_process(_) ->
    ok = started(),
    Before = wasmtime_module_cache:resident(),
    Self = self(),
    {Pid, Mon} = spawn_monitor(fun() ->
        {ok, M} = wasmtime:load(wat(3)),
        {ok, M} = wasmtime:load(wat(3)),
        Self ! {loaded, M},
        receive
            stop -> ok
        end
    end),
    Mod =
        receive
            {loaded, M} -> M
        end,
    2 = wasmtime_module_cache:claims(Pid),
    %% another process cannot give back a claim it does not hold
    ok = wasmtime:unload(Mod),
    2 = wasmtime_module_cache:claims(Pid),
    Before = wasmtime_module_cache:resident() - 1,
    Pid ! stop,
    receive
        {'DOWN', Mon, process, Pid, _} -> ok
    end,
    0 = wasmtime_module_cache:claims(Pid),
    Before = wasmtime_module_cache:resident(),
    ok.

cache_one_compile_for_concurrent_loads(_) ->
    ok = started(),
    Before = wasmtime_module_cache:resident(),
    Self = self(),
    Pids = [
        spawn_link(fun() ->
            Self ! {self(), wasmtime:load(wat(4))},
            receive
                stop -> ok
            end
        end)
     || _ <- lists:seq(1, 8)
    ],
    [Mod] = lists:usort([
        receive
            {P, {ok, M}} -> M
        end
     || P <- Pids
    ]),
    Before = wasmtime_module_cache:resident() - 1,
    [1 = wasmtime_module_cache:claims(P) || P <- Pids],
    {ok, _} = wasmtime:instantiate(Mod),
    [
        begin
            unlink(P),
            Mon = monitor(process, P),
            P ! stop,
            receive
                {'DOWN', Mon, process, P, _} -> ok
            end
        end
     || P <- Pids
    ],
    Before = wasmtime_module_cache:resident(),
    ok.

cache_load_file(Config) ->
    ok = started(),
    Dir = proplists:get_value(priv_dir, Config),
    {wat, Text} = wat(5),
    {ok, Bin} = wasmtime:wat2wasm(Text),
    Wasm = filename:join(Dir, "five.wasm"),
    Wat = filename:join(Dir, "five.wat"),
    ok = file:write_file(Wasm, Bin),
    ok = file:write_file(Wat, Text),
    {ok, Mod} = wasmtime:load_file(Wasm),
    {ok, Mod} = wasmtime:load(Bin),
    {ok, FromText} = wasmtime:load_file(Wat),
    {ok, Inst} = wasmtime:instantiate(FromText),
    {ok, [5]} = wasmtime:call(Inst, ~"f", []),
    {error, #{class := link, kind := file_error}} =
        wasmtime:load_file(filename:join(Dir, "missing.wasm")),
    ok = wasmtime:unload(Mod),
    ok = wasmtime:unload(Mod),
    ok = wasmtime:unload(FromText),
    ok.

cache_full(_) ->
    ok = application:stop(erlang_wasmtime),
    ok = application:set_env(erlang_wasmtime, max_resident_modules, 2),
    ok = started(),
    try
        {ok, A} = wasmtime:load(wat(6)),
        {ok, B} = wasmtime:load(wat(7)),
        {error, #{class := exhaustion, kind := cache_full}} = wasmtime:load(wat(8)),
        %% a resident module is still found
        {ok, A} = wasmtime:load(wat(6)),
        ok = wasmtime:unload(B),
        {ok, _} = wasmtime:load(wat(8))
    after
        ok = application:stop(erlang_wasmtime),
        ok = application:unset_env(erlang_wasmtime, max_resident_modules),
        ok = started()
    end,
    ok.

cache_not_started(_) ->
    ok = application:stop(erlang_wasmtime),
    try
        {error, #{class := link, kind := not_started}} = wasmtime:load(wat(9)),
        ok = wasmtime:unload(compile(~"(module)")),
        %% everything that is not the cache works without the application
        {ok, Inst} = wasmtime:instantiate(compile(~"(module (func (export \"f\")))")),
        {ok, []} = wasmtime:call(Inst, ~"f", [])
    after
        ok = started()
    end,
    ok.

%% exports/1 on an instance, the pin functions and the profile option: there
%% so code written for erlang_wasm runs.
names_for_erlang_wasm(_) ->
    Mod = compile(~"(module (func (export \"f\")) (memory (export \"m\") 1))"),
    {ok, Inst} = wasmtime:instantiate(Mod, #{}, #{profile => plugin}),
    {ok, _} = wasmtime:instantiate(Mod, #{}, #{profile => script}),
    {error, #{class := link, kind := unknown_profile}} =
        wasmtime:instantiate(Mod, #{}, #{profile => fast}),
    #{~"f" := {func, undefined}, ~"m" := {mem, undefined}} = wasmtime:exports(Inst),
    true = wasmtime:exports(Inst) =:= wasmtime:exports(Mod),
    ok = wasmtime:pin(Inst, some_ref),
    ok = wasmtime:release(Inst, some_ref),
    ok = wasmtime:release_all(Inst),
    ok.

%% A wait on a shared memory cannot be interrupted, so none is instantiated
%% (docs/features.md, "Deferred").
shared_memory_is_refused(_) ->
    {ok, Mod} = wasmtime:compile({wat, ~"(module (memory 1 1 shared))"}),
    {error, #{class := link, kind := unsupported, msg := ~"shared memories are not supported"}} =
        wasmtime:instantiate(Mod),
    %% atomics on an ordinary memory work
    {ok, Plain} = wasmtime:compile(
        {wat,
            ~"""
        (module (memory 1)
          (func (export "f") (result i32)
            (drop (i32.atomic.rmw.add (i32.const 0) (i32.const 5)))
            (i32.atomic.load (i32.const 0))))
        """}
    ),
    {ok, Inst} = wasmtime:instantiate(Plain),
    {ok, [5]} = wasmtime:call(Inst, ~"f", []),
    ok.

component_threads_are_refused(_) ->
    {error, #{class := invalid, kind := invalid_module}} =
        wasmtime:compile({wat, ~"(component (core func (canon thread.index)))"}),
    ok.

module_import_types(_) ->
    Wat =
        ~"""
        (module
          (import "env" "memory" (memory 1))
          (import "env" "g" (global i32))
          (import "env" "add" (func (param i32 i64) (result i32)))
          (import "wasi" "yield" (func)))
        """,
    Mod = compile(Wat),
    Expected = #{
        {~"env", ~"add"} => {[i32, i64], [i32]},
        {~"wasi", ~"yield"} => {[], []}
    },
    {ok, Expected} = wasmtime:import_types(Mod),
    {ok, Expected} = wasmtime:import_types({wat, Wat}),
    {ok, Bin} = wasmtime:wat2wasm(Wat),
    {ok, Expected} = wasmtime:import_types(Bin),
    {error, #{class := malformed}} = wasmtime:import_types(<<"bad">>),
    case wasmtime:features() of
        #{components := true} ->
            {ok, Comp} = wasmtime:compile({wat, ~"(component)"}),
            {ok, #{}} = wasmtime:import_types(Comp);
        _ ->
            ok
    end,
    ok.

module_custom_sections(_) ->
    ok = started(),
    %% Core module with two custom sections
    CoreSec1 = custom_sec(~"unkernel.cmdline", ~"console=hvc0"),
    CoreSec2 = custom_sec(~"unkernel.initrd", <<1, 2, 3, 4>>),
    CoreBin = <<0, "asm", 1, 0, 0, 0, CoreSec1/binary, CoreSec2/binary>>,
    Expected = [{~"unkernel.cmdline", ~"console=hvc0"}, {~"unkernel.initrd", <<1, 2, 3, 4>>}],
    {ok, Expected} = wasmtime:custom_sections(CoreBin),
    {ok, Loaded} = wasmtime:load(CoreBin),
    {ok, Expected} = wasmtime:custom_sections(Loaded),
    ok = wasmtime:unload(Loaded),
    {ok, Uncached} = wasmtime:compile(CoreBin),
    {error, #{class := invalid, kind := module_not_loaded}} = wasmtime:custom_sections(Uncached),
    %% Component binary with a custom section
    CompSec = custom_sec(~"producers", <<0>>),
    CompBin = <<0, "asm", 16#0D, 0, 1, 0, CompSec/binary>>,
    {ok, [{~"producers", <<0>>}]} = wasmtime:custom_sections(CompBin),
    {ok, [{~"producers", <<0>>}]} = wasmtime_component:custom_sections(CompBin),
    case wasmtime:features() of
        #{components := true} ->
            {ok, Prep} = wasmtime_component:prepare(CompBin),
            {ok, [{~"producers", <<0>>}]} = wasmtime_component:custom_sections(Prep);
        _ ->
            ok
    end,
    %% Component reader refuses core modules
    {error, #{class := malformed, kind := not_a_component}} =
        wasmtime_component:custom_sections(CoreBin),
    %% Error paths
    {error, #{class := malformed, kind := not_wasm}} = wasmtime:custom_sections(<<"nope">>),
    {error, #{class := malformed, kind := not_wasm}} =
        wasmtime_component:custom_sections(<<"nope">>),
    {error, #{class := malformed, kind := unknown_binary_version}} =
        wasmtime:custom_sections(<<0, "asm", 99, 0, 0, 0>>),
    {error, #{class := malformed, kind := truncated_section}} =
        wasmtime:custom_sections(<<0, "asm", 1, 0, 0, 0, 0, 10, 1, 2>>),
    BadUtf8 = custom_sec(<<16#FF, 16#FE>>, <<>>),
    {error, #{class := malformed, kind := malformed_custom_section}} =
        wasmtime:custom_sections(<<0, "asm", 1, 0, 0, 0, BadUtf8/binary>>),
    TruncName = <<0, 2, 10, $a>>,
    {error, #{class := malformed, kind := malformed_custom_section}} =
        wasmtime:custom_sections(<<0, "asm", 1, 0, 0, 0, TruncName/binary>>),
    ok.

custom_sec(Name, Data) ->
    Payload = <<(byte_size(Name)), Name/binary, Data/binary>>,
    <<0, (byte_size(Payload)), Payload/binary>>.
