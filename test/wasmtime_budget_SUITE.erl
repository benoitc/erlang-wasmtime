%% The node-wide memory page budget (wasmtime_engine). The counter is the
%% node's, so the cases run one at a time and measure from what is held when
%% they start.
-module(wasmtime_budget_SUITE).
-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([all/0, init_per_suite/1, end_per_suite/1, init_per_testcase/2, end_per_testcase/2]).
-export([
    pages_are_counted/1,
    growth_past_the_limit/1,
    instantiation_past_the_limit/1,
    limit_below_use/1,
    other_refusals_cost_nothing/1,
    collected_instances_give_back/1,
    heaps_and_components_count/1,
    concurrent_growth_stays_under/1,
    values_and_stats/1,
    configured_at_start/1,
    unavailable_without_patches/1
]).

all() ->
    [
        pages_are_counted,
        growth_past_the_limit,
        instantiation_past_the_limit,
        limit_below_use,
        other_refusals_cost_nothing,
        collected_instances_give_back,
        heaps_and_components_count,
        concurrent_growth_stays_under,
        values_and_stats,
        configured_at_start,
        unavailable_without_patches
    ].

init_per_suite(Config) -> wasmtime_test:needs([compiler, wat], Config).

end_per_suite(_) -> ok.

init_per_testcase(Case, Config) ->
    case {wasmtime:features(), Case} of
        {#{memory_budget := true}, unavailable_without_patches} ->
            {skip, "this library counts memory"};
        {#{memory_budget := false}, unavailable_without_patches} ->
            Config;
        {#{memory_budget := false}, _} ->
            {skip, "this library cannot count the node's memory"};
        _ ->
            [{held, settled()} | Config]
    end.

end_per_testcase(_, _) ->
    _ = wasmtime_engine:set_page_limit(infinity),
    ok.

%% What is held once instances earlier cases left behind are collected.
settled() ->
    _ = [erlang:garbage_collect(P) || P <- processes()],
    settled(wasmtime_engine:pages_in_use(), 0).

settled(Pages, 20) ->
    Pages;
settled(Pages, Same) ->
    timer:sleep(10),
    case wasmtime_engine:pages_in_use() of
        Pages -> settled(Pages, Same + 1);
        Other -> settled(Other, 0)
    end.

held(Config) -> wasmtime_engine:pages_in_use() - ?config(held, Config).

limit(Config, More) ->
    ok = wasmtime_engine:set_page_limit(?config(held, Config) + More).

grower(Declared) ->
    {ok, Mod} = wasmtime:compile(
        {wat, [
            "(module (memory ",
            Declared,
            ")",
            "(func (export \"grow\") (param i32) (result i32)",
            "  (memory.grow (local.get 0)))",
            "(func (export \"size\") (result i32) (memory.size)))"
        ]}
    ),
    Mod.

instance(Declared) ->
    {ok, Inst} = wasmtime:instantiate(grower(Declared)),
    Inst.

grow(Inst, N) ->
    {ok, [Old]} = wasmtime:call(Inst, ~"grow", [N]),
    Old.

pages_are_counted(Config) ->
    A = instance("2"),
    2 = held(Config),
    2 = grow(A, 3),
    5 = held(Config),
    B = instance("1"),
    6 = held(Config),
    ok = wasmtime:destroy(A),
    1 = held(Config),
    ok = wasmtime:destroy(B),
    ok = wasmtime:destroy(B),
    0 = held(Config).

growth_past_the_limit(Config) ->
    ok = limit(Config, 4),
    Inst = instance("2"),
    2 = grow(Inst, 2),
    %% as the specification has it: -1, not a trap
    -1 = grow(Inst, 1),
    {ok, [4]} = wasmtime:call(Inst, ~"size", []),
    4 = held(Config),
    4 = grow(Inst, 0),
    ok = limit(Config, 5),
    4 = grow(Inst, 1),
    ok = wasmtime:destroy(Inst).

instantiation_past_the_limit(Config) ->
    ok = limit(Config, 3),
    First = instance("2"),
    {error, #{class := exhaustion, kind := page_limit}} = wasmtime:instantiate(grower("2")),
    2 = held(Config),
    %% a module with a memory that fits and one that does not gives both back
    {ok, Two} = wasmtime:compile({wat, ~"(module (memory 1) (memory 1))"}),
    {error, #{class := exhaustion, kind := page_limit}} = wasmtime:instantiate(Two),
    2 = held(Config),
    ok = wasmtime:destroy(First),
    {ok, Inst} = wasmtime:instantiate(Two),
    2 = held(Config),
    ok = wasmtime:destroy(Inst).

limit_below_use(Config) ->
    Inst = instance("3"),
    ok = limit(Config, 1),
    -1 = grow(Inst, 1),
    {error, #{kind := page_limit}} = wasmtime:instantiate(grower("1")),
    %% a module without a memory needs none
    {ok, Empty} = wasmtime:compile({wat, ~"(module)"}),
    {ok, _} = wasmtime:instantiate(Empty),
    ok = wasmtime:destroy(Inst).

%% A growth another limit refuses is not counted, and gives nothing back that
%% was not taken.
other_refusals_cost_nothing(Config) ->
    {ok, Capped} = wasmtime:instantiate(grower("1"), #{memory_limit => 2 * 65536}),
    1 = grow(Capped, 1),
    -1 = grow(Capped, 1),
    2 = held(Config),
    Declared = instance("1 3"),
    1 = grow(Declared, 1),
    [-1 = grow(Declared, N) || N <- [5, 100_000, -1]],
    4 = held(Config),
    {error, _} = wasmtime:instantiate(grower("5"), #{memory_limit => 65536}),
    4 = held(Config),
    ok = wasmtime:destroy(Capped),
    ok = wasmtime:destroy(Declared),
    0 = held(Config).

collected_instances_give_back(Config) ->
    {Pid, Ref} = spawn_monitor(fun() ->
        Inst = instance("4"),
        4 = grow(Inst, 1)
    end),
    receive
        {'DOWN', Ref, process, Pid, Reason} -> ?assertEqual(normal, Reason)
    after 5000 -> ct:fail(timeout)
    end,
    ?assertEqual(?config(held, Config), settled()).

heaps_and_components_count(Config) ->
    {ok, Gc} = wasmtime:compile(
        {wat,
            ~"""
        (module
          (type $a (array (mut i8)))
          (global $g (mut (ref null $a)) (ref.null $a))
          (func (export "keep") (global.set $g (array.new_default $a (i32.const 1000000)))))
        """}
    ),
    {ok, Heap} = wasmtime:instantiate(Gc),
    {ok, []} = wasmtime:call(Heap, ~"keep", []),
    true = held(Config) >= 15,
    ok = wasmtime:destroy(Heap),
    0 = held(Config),
    {ok, Component} = wasmtime:compile(
        {wat,
            ~"""
        (component
          (core module $m (memory 3))
          (core instance (instantiate $m))
          (core instance (instantiate $m)))
        """}
    ),
    {ok, C} = wasmtime:instantiate(Component),
    6 = held(Config),
    ok = limit(Config, 8),
    {error, #{class := exhaustion, kind := page_limit}} = wasmtime:instantiate(Component),
    6 = held(Config),
    ok = wasmtime:destroy(C),
    0 = held(Config).

concurrent_growth_stays_under(Config) ->
    ok = limit(Config, 100),
    Self = self(),
    Pids = [
        spawn_link(fun() ->
            Got =
                case wasmtime:instantiate(grower("1")) of
                    {ok, Inst} ->
                        Grown = length([ok || _ <- lists:seq(1, 40), grow(Inst, 1) =/= -1]),
                        {Inst, Grown + 1};
                    {error, #{kind := page_limit}} ->
                        {none, 0}
                end,
            Self ! {self(), Got},
            receive
                done -> ok
            end
        end)
     || _ <- lists:seq(1, 16)
    ],
    Held = lists:sum([
        receive
            {P, {_, N}} -> N
        after 20000 -> ct:fail(timeout)
        end
     || P <- Pids
    ]),
    100 = Held,
    100 = held(Config),
    [P ! done || P <- Pids],
    ?assertEqual(?config(held, Config), settled()).

values_and_stats(Config) ->
    infinity = wasmtime_engine:page_limit(),
    ok = wasmtime_engine:set_page_limit(16384),
    #{page_limit := 16384, pages_in_use := Pages, bytes_in_use := Bytes} = wasmtime_engine:stats(),
    ?assertEqual(?config(held, Config), Pages),
    ?assertEqual(Pages * 65536, Bytes),
    %% a limit past what bytes can count is none
    ok = wasmtime_engine:set_page_limit(1 bsl 60),
    infinity = wasmtime_engine:page_limit(),
    ok = wasmtime_engine:set_page_limit(0),
    0 = wasmtime_engine:page_limit(),
    ?assertError(badarg, wasmtime_engine:set_page_limit(-1)),
    ?assertError(badarg, wasmtime_engine:set_page_limit(lots)),
    ok.

configured_at_start(_) ->
    _ = application:stop(erlang_wasmtime),
    ok = application:set_env(erlang_wasmtime, page_limit, 321),
    try
        {ok, _} = application:ensure_all_started(erlang_wasmtime),
        321 = wasmtime_engine:page_limit()
    after
        application:unset_env(erlang_wasmtime, page_limit),
        application:stop(erlang_wasmtime)
    end.

unavailable_without_patches(_) ->
    {error, #{class := link, kind := unavailable}} = wasmtime_engine:set_page_limit(1),
    0 = wasmtime_engine:pages_in_use(),
    infinity = wasmtime_engine:page_limit(),
    ok.
