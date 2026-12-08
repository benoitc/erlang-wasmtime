%% Cooperative core-module fibers: start_fiber, resume_fiber, drop_fiber.
-module(wasmtime_fiber_SUITE).
-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").
-import(wasmtime_test, [compile/1]).

-export([all/0, groups/0, init_per_suite/1, end_per_suite/1]).
-export([init_per_group/2, end_per_group/2]).
-export([
    fiber_complete_without_suspend/1,
    fiber_suspend_and_resume/1,
    fiber_ping_pong_many_stacks/1,
    fiber_normal_host_call_inside/1,
    fiber_drop_unwinds_cleanly/1,
    fiber_resume_trap_and_guest_trap/1,
    fiber_timeout_fuel_and_interrupt/1,
    fiber_destroy_with_parked/1,
    fiber_limit_enforced/1,
    fiber_errors_and_refusals/1,
    fiber_unkernel_switch_pattern/1,
    unavailable_without_patches/1
]).

all() ->
    [{group, fibers}, unavailable_without_patches].

groups() ->
    [
        {fibers, [parallel], [
            fiber_complete_without_suspend,
            fiber_suspend_and_resume,
            fiber_ping_pong_many_stacks,
            fiber_normal_host_call_inside,
            fiber_drop_unwinds_cleanly,
            fiber_resume_trap_and_guest_trap,
            fiber_timeout_fuel_and_interrupt,
            fiber_destroy_with_parked,
            fiber_limit_enforced,
            fiber_errors_and_refusals,
            fiber_unkernel_switch_pattern
        ]}
    ].

init_per_suite(Config) -> wasmtime_test:needs([compiler, wat], Config).
end_per_suite(_) -> ok.

init_per_group(fibers, Config) ->
    case wasmtime:features() of
        #{core_fibers := true} -> Config;
        _ -> {skip, "this library does not support cooperative core fibers"}
    end;
init_per_group(_, Config) ->
    Config.

end_per_group(_, _) -> ok.

fiber_complete_without_suspend(_) ->
    Mod = compile(
        ~"(module (func (export \"add\") (param i32 i32) (result i32) local.get 0 local.get 1 i32.add))"
    ),
    {ok, Inst} = wasmtime:instantiate(Mod),
    {ok, [7]} = wasmtime:start_fiber(Inst, ~"add", [3, 4]),
    ok = wasmtime:destroy(Inst),
    ok.

fiber_suspend_and_resume(_) ->
    Wat =
        ~"""
        (module
          (import "env" "yield" (func $yield (param i32) (result i32)))
          (memory (export "memory") 1)
          (func (export "run") (param $a i32) (result i32)
            (local $b i32)
            (i32.store (i32.const 0) (local.get $a))
            (local.set $b (call $yield (local.get $a)))
            (i32.add (i32.load (i32.const 0)) (local.get $b))))
        """,
    Mod = compile(Wat),
    Imports = #{{~"env", ~"yield"} => fun(_Ctx, [X]) -> {suspend, {yielded, X}} end},
    {ok, Inst} = wasmtime:instantiate(Mod, Imports, #{}),
    {suspended, Fiber, {yielded, 10}} = wasmtime:start_fiber(Inst, ~"run", [10]),
    %% Store is idle while suspended: Erlang can read and write memory.
    {ok, <<10:32/little>>} = wasmtime:read_memory(Inst, 0, 4),
    ok = wasmtime:write_memory(Inst, 0, <<100:32/little>>),
    {ok, [123]} = wasmtime:resume_fiber(Inst, Fiber, {ok, [23]}),
    %% Finished fiber cannot be resumed again.
    {error, #{class := link, kind := bad_fiber}} = wasmtime:resume_fiber(Inst, Fiber, {ok, [0]}),
    ok = wasmtime:destroy(Inst),
    ok.

fiber_ping_pong_many_stacks(_) ->
    %% Recursive function keeps frames and locals on its own Wasm stack across
    %% yields while incrementing a shared counter in linear memory.
    Wat =
        ~"""
        (module
          (import "env" "yield" (func $yield (param i32 i32) (result i32)))
          (memory (export "memory") 1)
          (func $rec (export "rec") (param $id i32) (param $depth i32) (result i32)
            (local $r i32)
            (if (result i32) (i32.eqz (local.get $depth))
              (then (local.get $id))
              (else
                (i32.store (i32.const 0) (i32.add (i32.load (i32.const 0)) (i32.const 1)))
                (local.set $r (call $yield (local.get $id) (local.get $depth)))
                (i32.add (local.get $r)
                         (call $rec (local.get $id) (i32.sub (local.get $depth) (i32.const 1))))))))
        """,
    Mod = compile(Wat),
    Imports = #{{~"env", ~"yield"} => fun(_Ctx, [Id, D]) -> {suspend, {Id, D}} end},
    {ok, Inst} = wasmtime:instantiate(Mod, Imports, #{}),
    N = 16,
    Depth = 5,
    Started = [
        begin
            {suspended, F, {Id, Depth}} = wasmtime:start_fiber(Inst, ~"rec", [Id, Depth]),
            {Id, F}
        end
     || Id <- lists:seq(1, N)
    ],
    Results = round_robin(Inst, Started, #{}),
    %% Each fiber sums Depth copies of (Id * 10) plus its base Id.
    Expected = #{Id => Id + Depth * (Id * 10) || Id <- lists:seq(1, N)},
    ?assertEqual(Expected, Results),
    {ok, <<Total:32/little>>} = wasmtime:read_memory(Inst, 0, 4),
    ?assertEqual(N * Depth, Total),
    ok = wasmtime:destroy(Inst),
    ok.

round_robin(_Inst, [], Done) ->
    Done;
round_robin(Inst, [{Id, F} | Rest], Done) ->
    case wasmtime:resume_fiber(Inst, F, {ok, [Id * 10]}) of
        {suspended, F2, {Id, _}} ->
            round_robin(Inst, Rest ++ [{Id, F2}], Done);
        {ok, [Val]} ->
            round_robin(Inst, Rest, Done#{Id => Val})
    end.

fiber_normal_host_call_inside(_) ->
    Wat =
        ~"""
        (module
          (import "env" "add" (func $add (param i32) (result i32)))
          (import "env" "yield" (func $yield (param i32) (result i32)))
          (memory (export "memory") 1)
          (func (export "f") (param i32) (result i32)
            (local $x i32)
            (local.set $x (call $add (local.get 0)))
            (local.set $x (call $yield (local.get $x)))
            (call $add (local.get $x))))
        """,
    Mod = compile(Wat),
    Imports = #{
        {~"env", ~"add"} => fun(Ctx, [X]) ->
            ok = wasmtime:write_memory(Ctx, 0, <<X:32/little>>),
            {ok, <<Y:32/little>>} = wasmtime:read_memory(Ctx, 0, 4),
            {ok, [Y + 1]}
        end,
        {~"env", ~"yield"} => fun(_Ctx, [X]) -> {suspend, X} end
    },
    {ok, Inst} = wasmtime:instantiate(Mod, Imports, #{}),
    {suspended, F, 11} = wasmtime:start_fiber(Inst, ~"f", [10]),
    {ok, [21]} = wasmtime:resume_fiber(Inst, F, {ok, [20]}),
    ok = wasmtime:destroy(Inst),
    ok.

fiber_drop_unwinds_cleanly(_) ->
    Wat =
        ~"""
        (module
          (import "env" "yield" (func $yield (param i32) (result i32)))
          (func (export "f") (param i32) (result i32)
            (i32.add (local.get 0) (call $yield (local.get 0)))))
        """,
    Mod = compile(Wat),
    Imports = #{{~"env", ~"yield"} => fun(_Ctx, [X]) -> {suspend, X} end},
    {ok, Inst} = wasmtime:instantiate(Mod, Imports, #{}),
    {suspended, F1, 1} = wasmtime:start_fiber(Inst, ~"f", [1]),
    {suspended, F2, 2} = wasmtime:start_fiber(Inst, ~"f", [2]),
    ok = wasmtime:drop_fiber(Inst, F1),
    {error, #{class := link, kind := bad_fiber}} = wasmtime:drop_fiber(Inst, F1),
    {error, #{class := link, kind := bad_fiber}} = wasmtime:resume_fiber(Inst, F1, {ok, [0]}),
    %% Dropping F1 must not disturb F2 or the store.
    {ok, [12]} = wasmtime:resume_fiber(Inst, F2, {ok, [10]}),
    ok = wasmtime:destroy(Inst),
    ok.

fiber_resume_trap_and_guest_trap(_) ->
    Wat =
        ~"""
        (module
          (import "env" "yield" (func $yield (result i32)))
          (func (export "f") (result i32)
            (if (i32.eqz (call $yield))
              (then unreachable))
            (i32.const 99)))
        """,
    Mod = compile(Wat),
    Imports = #{{~"env", ~"yield"} => fun(_Ctx, []) -> {suspend, wait} end},
    {ok, Inst} = wasmtime:instantiate(Mod, Imports, #{}),
    %% Resume with {trap, Reason}
    {suspended, F1, wait} = wasmtime:start_fiber(Inst, ~"f", []),
    {error, #{class := trap, kind := host_error, ctx := #{reason := cancelled}}} =
        wasmtime:resume_fiber(Inst, F1, {trap, cancelled}),
    {error, #{class := link, kind := bad_fiber}} = wasmtime:resume_fiber(Inst, F1, {ok, [1]}),
    %% Guest unreachable trap after resume
    {suspended, F2, wait} = wasmtime:start_fiber(Inst, ~"f", []),
    {error, #{class := trap, kind := unreachable, ctx := #{trace := [_ | _]}}} =
        wasmtime:resume_fiber(Inst, F2, {ok, [0]}),
    %% Store remains usable after traps
    {suspended, F3, wait} = wasmtime:start_fiber(Inst, ~"f", []),
    {ok, [99]} = wasmtime:resume_fiber(Inst, F3, {ok, [1]}),
    ok = wasmtime:destroy(Inst),
    ok.

fiber_timeout_fuel_and_interrupt(_) ->
    Wat =
        ~"""
        (module
          (import "env" "yield" (func $yield))
          (func (export "spin")
            (call $yield)
            (loop $l (br $l))))
        """,
    {ok, Mod} = wasmtime:compile({wat, Wat}, #{fuel => true}),
    Imports = #{{~"env", ~"yield"} => fun(_Ctx, []) -> {suspend, go} end},
    {ok, Inst} = wasmtime:instantiate(Mod, Imports, #{}),
    %% Fuel exhaustion on resume
    {suspended, F1, go} = wasmtime:start_fiber(Inst, ~"spin", [], #{fuel => 10_000}),
    {error, #{class := exhaustion, kind := out_of_fuel}} =
        wasmtime:resume_fiber(Inst, F1, {ok, []}, #{fuel => 100}),
    %% Timeout on resume
    {suspended, F2, go} = wasmtime:start_fiber(Inst, ~"spin", [], #{fuel => infinity}),
    {error, #{class := exhaustion, kind := timeout}} =
        wasmtime:resume_fiber(Inst, F2, {ok, []}, #{timeout => 50, fuel => infinity}),
    %% Interrupt from another process
    {suspended, F3, go} = wasmtime:start_fiber(Inst, ~"spin", [], #{fuel => infinity}),
    spawn(fun() ->
        timer:sleep(30),
        _ = wasmtime:interrupt(Inst)
    end),
    {error, #{class := trap, kind := interrupt}} =
        wasmtime:resume_fiber(Inst, F3, {ok, []}, #{fuel => infinity}),
    ok = wasmtime:destroy(Inst),
    ok.

fiber_destroy_with_parked(_) ->
    Wat = ~"(module (import \"env\" \"y\" (func $y)) (func (export \"f\") (call $y)))",
    Mod = compile(Wat),
    Imports = #{{~"env", ~"y"} => fun(_Ctx, []) -> {suspend, ok} end},
    {ok, Inst} = wasmtime:instantiate(Mod, Imports, #{}),
    _ = [{suspended, _, ok} = wasmtime:start_fiber(Inst, ~"f", []) || _ <- lists:seq(1, 20)],
    ok = wasmtime:destroy(Inst),
    %% Also test GC teardown without explicit destroy/1
    {ok, Inst2} = wasmtime:instantiate(Mod, Imports, #{}),
    _ = [{suspended, _, ok} = wasmtime:start_fiber(Inst2, ~"f", []) || _ <- lists:seq(1, 5)],
    ok.

fiber_limit_enforced(_) ->
    Wat = ~"(module (import \"env\" \"y\" (func $y)) (func (export \"f\") (call $y)))",
    Mod = compile(Wat),
    Imports = #{{~"env", ~"y"} => fun(_Ctx, []) -> {suspend, ok} end},
    {ok, Inst} = wasmtime:instantiate(Mod, Imports, #{max_fibers => 3}),
    {suspended, F1, ok} = wasmtime:start_fiber(Inst, ~"f", []),
    {suspended, F2, ok} = wasmtime:start_fiber(Inst, ~"f", []),
    {suspended, F3, ok} = wasmtime:start_fiber(Inst, ~"f", []),
    {error, #{class := exhaustion, kind := fiber_limit}} =
        wasmtime:start_fiber(Inst, ~"f", []),
    ok = wasmtime:drop_fiber(Inst, F1),
    {suspended, F4, ok} = wasmtime:start_fiber(Inst, ~"f", []),
    ok = wasmtime:drop_fiber(Inst, F2),
    ok = wasmtime:drop_fiber(Inst, F3),
    ok = wasmtime:drop_fiber(Inst, F4),
    ok = wasmtime:destroy(Inst),
    ok.

fiber_errors_and_refusals(_) ->
    Wat =
        ~"(module (import \"env\" \"y\" (func $y (result i32))) (func (export \"f\") (result i32) (call $y)))",
    Mod = compile(Wat),
    Imports = #{{~"env", ~"y"} => fun(_Ctx, []) -> {suspend, nope} end},
    {ok, Inst1} = wasmtime:instantiate(Mod, Imports, #{}),
    {ok, Inst2} = wasmtime:instantiate(Mod, Imports, #{}),
    %% {suspend, _} outside a fiber (plain call/3) is refused
    {error, #{class := trap, kind := host_error, ctx := #{reason := bad_reply}}} =
        wasmtime:call(Inst1, ~"f", []),
    %% Fiber from Inst1 rejected by Inst2
    {suspended, F1, nope} = wasmtime:start_fiber(Inst1, ~"f", []),
    {error, #{class := link, kind := bad_fiber}} = wasmtime:resume_fiber(Inst2, F1, {ok, [1]}),
    {error, #{class := link, kind := bad_fiber}} = wasmtime:drop_fiber(Inst2, F1),
    %% Bad reply term rejected
    {error, #{class := link, kind := badarg}} = wasmtime:resume_fiber(Inst1, F1, bad_reply),
    ok = wasmtime:drop_fiber(Inst1, F1),
    %% Reference-typed export refused on start_fiber
    RefMod = compile(
        ~"(module (func (export \"id\") (param externref) (result externref) local.get 0))"
    ),
    {ok, RefInst} = wasmtime:instantiate(RefMod),
    {error, #{class := link, kind := unsupported_type}} =
        wasmtime:start_fiber(RefInst, ~"id", [null]),
    %% Component refused
    case wasmtime:features() of
        #{components := true} ->
            {ok, Comp} = wasmtime:compile({wat, ~"(component)"}),
            {ok, CInst} = wasmtime:instantiate(Comp),
            {error, #{class := link, kind := unsupported}} =
                wasmtime:start_fiber(CInst, ~"f", []),
            ok = wasmtime:destroy(CInst);
        _ ->
            ok
    end,
    ok = wasmtime:destroy(Inst1),
    ok = wasmtime:destroy(Inst2),
    ok = wasmtime:destroy(RefInst),
    ok.

fiber_unkernel_switch_pattern(_) ->
    %% Mirrors unkernel's _start / ret_from_fork / wasm_switch_to cooperative
    %% scheduler: task 1 forks task 2, switches to it, task 2 writes to shared
    %% memory and exits with PrevDead=1 switching back to task 1.
    Wat =
        ~"""
        (module
          (import "unkernel" "wasm_switch_to"
            (func $switch (param i32 i32 i32 i32) (result i32)))
          (memory (export "memory") 1)
          (func (export "_start") (result i32)
            (local $from i32)
            (i32.store (i32.const 0) (i32.const 1))
            ;; switch(prev=1, next=2, is_new=1, prev_dead=0) -> returns 2
            (local.set $from (call $switch (i32.const 1) (i32.const 2) (i32.const 1) (i32.const 0)))
            (i32.add (local.get $from) (i32.load (i32.const 0))))
          (func (export "ret_from_fork") (param $prev i32) (param $self i32)
            (i32.store (i32.const 0) (i32.add (i32.load (i32.const 0)) (i32.const 40)))
            ;; dead task switches back to prev=1: prev_dead=1
            (drop (call $switch (local.get $self) (local.get $prev) (i32.const 0) (i32.const 1)))
            unreachable))
        """,
    Mod = compile(Wat),
    Imports = #{
        {~"unkernel", ~"wasm_switch_to"} =>
            fun(_Ctx, [Prev, Next, IsNew, PrevDead]) ->
                {suspend, {switch, Prev, Next, IsNew =/= 0, PrevDead =/= 0}}
            end
    },
    {ok, Inst} = wasmtime:instantiate(Mod, Imports, #{}),
    {ok, [43]} = run_scheduler(Inst, wasmtime:start_fiber(Inst, ~"_start", []), #{}),
    ok = wasmtime:destroy(Inst),
    ok.

run_scheduler(_Inst, {ok, Results}, _Parked) ->
    {ok, Results};
run_scheduler(Inst, {suspended, Fiber, {switch, Prev, Next, IsNew, PrevDead}}, Parked0) ->
    Parked1 =
        case PrevDead of
            true ->
                ok = wasmtime:drop_fiber(Inst, Fiber),
                Parked0;
            false ->
                Parked0#{Prev => Fiber}
        end,
    {Outcome, Parked2} =
        case IsNew of
            true ->
                {wasmtime:start_fiber(Inst, ~"ret_from_fork", [Prev, Next]), Parked1};
            false ->
                {NextFiber, P2} = maps:take(Next, Parked1),
                {wasmtime:resume_fiber(Inst, NextFiber, {ok, [Prev]}), P2}
        end,
    run_scheduler(Inst, Outcome, Parked2).

unavailable_without_patches(_) ->
    case wasmtime:features() of
        #{core_fibers := true} ->
            {skip, "this library supports cooperative core fibers"};
        #{core_fibers := false} ->
            Mod = compile(~"(module (func (export \"f\")))"),
            {ok, Inst} = wasmtime:instantiate(Mod),
            {error, #{class := link, kind := unavailable}} = wasmtime:start_fiber(Inst, ~"f", []),
            ok
    end.
