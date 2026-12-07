%% Host functions: imports backed by Erlang funs, served by the caller or
%% by a dedicated process.
-module(wasmtime_host_SUITE).
-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").
-import(wasmtime_test, [compile/1, instance/1, instance/2, host_wat/0, handler/1]).

-export([all/0, groups/0, init_per_suite/1, end_per_suite/1]).
-export([
    linker_shared_per_shape/1,
    linker_many_shapes/1,
    linker_error_not_cached/1,
    imports_several_functions/1,
    imports_same_name_different_module/1,
    imports_extra_keys_ignored/1,
    imports_non_function_refused/1,
    imports_host_calls_other_instance/1,
    imports_called_many_times/1,
    imports_host_reads_and_writes_memory/1,
    imports_no_result_host/1,
    imports_multi_result_host/1,
    host_process_serves_calls/1,
    host_process_reentrancy_refused/1,
    host_process_gone/1,
    extern_links_two_instances/1,
    extern_refusals/1
]).

all() ->
    [{group, G} || {G, _, _} <- groups()].

groups() ->
    [
        {imports, [parallel], [
            linker_shared_per_shape,
            linker_many_shapes,
            linker_error_not_cached,
            imports_several_functions,
            imports_same_name_different_module,
            imports_extra_keys_ignored,
            imports_non_function_refused,
            imports_host_calls_other_instance,
            imports_called_many_times,
            imports_host_reads_and_writes_memory,
            imports_no_result_host,
            imports_multi_result_host,
            extern_links_two_instances,
            extern_refusals
        ]},
        {host_process, [parallel], [
            host_process_serves_calls,
            host_process_reentrancy_refused,
            host_process_gone
        ]}
    ].

init_per_suite(Config) -> wasmtime_test:needs([compiler, wat], Config).

end_per_suite(_) -> ok.

imports_several_functions(_) ->
    Wat =
        ~"""
        (module
          (import "math" "add" (func $add (param i32 i32) (result i32)))
          (import "math" "mul" (func $mul (param i32 i32) (result i32)))
          (import "io" "emit" (func $emit (param i32)))
          (func (export "run") (param i32 i32) (result i32)
            local.get 0 local.get 1 call $add
            local.get 0 local.get 1 call $mul
            call $add
            (call $emit (i32.const 99))))
        """,
    Self = self(),
    Inst = instance(Wat, #{
        imports => #{
            {~"math", ~"add"} => fun(_, [A, B]) -> {ok, [A + B]} end,
            {~"math", ~"mul"} => fun(_, [A, B]) -> {ok, [A * B]} end,
            {~"io", ~"emit"} => fun(_, [X]) ->
                Self ! {emit, X},
                {ok, []}
            end
        }
    }),
    %% (3+4) + (3*4) = 19; the result is left on the stack after emit
    {ok, [19]} = wasmtime:call(Inst, ~"run", [3, 4]),
    receive
        {emit, 99} -> ok
    after 1000 -> ct:fail(no_emit)
    end,
    ok.

imports_same_name_different_module(_) ->
    Wat =
        ~"""
        (module
          (import "a" "f" (func $af (result i32)))
          (import "b" "f" (func $bf (result i32)))
          (func (export "a") (result i32) call $af)
          (func (export "b") (result i32) call $bf))
        """,
    Inst = instance(Wat, #{
        imports => #{
            {~"a", ~"f"} => fun(_, []) -> {ok, [1]} end,
            {~"b", ~"f"} => fun(_, []) -> {ok, [2]} end
        }
    }),
    {ok, [1]} = wasmtime:call(Inst, ~"a", []),
    {ok, [2]} = wasmtime:call(Inst, ~"b", []),
    ok.

imports_extra_keys_ignored(_) ->
    Wat =
        ~"(module (import \"a\" \"f\" (func $f (result i32))) (func (export \"g\") (result i32) call $f))",
    Shared = #{
        {~"a", ~"f"} => fun(_, []) -> {ok, [1]} end,
        {~"unused", ~"x"} => fun(_, _) -> {ok, []} end
    },
    Inst = instance(Wat, #{imports => Shared}),
    {ok, [1]} = wasmtime:call(Inst, ~"g", []),
    ok.

imports_non_function_refused(_) ->
    Mod = compile(~"(module (import \"env\" \"mem\" (memory 1)))"),
    {error, #{class := link, kind := incompatible_import_type}} =
        wasmtime:instantiate(Mod, #{imports => #{{~"env", ~"mem"} => fun(_, _) -> {ok, []} end}}),
    Mod2 = compile(~"(module (import \"env\" \"g\" (global i32)))"),
    {error, #{class := link, kind := unsupported_import}} =
        wasmtime:instantiate(Mod2, #{imports => #{{~"env", ~"g"} => fun(_, _) -> {ok, []} end}}),
    Mod3 = compile(~"(module (import \"env\" \"t\" (table 1 funcref)))"),
    {error, #{class := link, kind := unsupported_import}} =
        wasmtime:instantiate(Mod3, #{imports => #{{~"env", ~"t"} => fun(_, _) -> {ok, []} end}}),
    ok.

imports_host_calls_other_instance(_) ->
    %% A host function may call into a different instance: the two do not
    %% share a thread, so nothing deadlocks.
    Inner = instance(
        ~"(module (func (export \"sq\") (param i32) (result i32) local.get 0 local.get 0 i32.mul))"
    ),
    Outer = instance(
        ~"(module (import \"env\" \"sq\" (func $sq (param i32) (result i32))) (func (export \"f\") (param i32) (result i32) local.get 0 call $sq i32.const 1 i32.add))",
        #{imports => #{{~"env", ~"sq"} => fun(_, [X]) -> wasmtime:call(Inner, ~"sq", [X]) end}}
    ),
    {ok, [26]} = wasmtime:call(Outer, ~"f", [5]),
    ok.

imports_called_many_times(_) ->
    Wat =
        ~"""
        (module
          (import "env" "tick" (func $tick (param i32) (result i32)))
          (func (export "loop") (param i32) (result i32) (local i32)
            (block
              (loop
                local.get 0 i32.eqz br_if 1
                local.get 1 call $tick local.set 1
                local.get 0 i32.const 1 i32.sub local.set 0
                br 0))
            local.get 1))
        """,
    Inst = instance(Wat, #{imports => #{{~"env", ~"tick"} => fun(_, [N]) -> {ok, [N + 1]} end}}),
    {ok, [10000]} = wasmtime:call(Inst, ~"loop", [10000]),
    ok.

imports_host_reads_and_writes_memory(_) ->
    Wat =
        ~"""
        (module
          (import "env" "upper" (func $upper (param i32 i32)))
          (memory (export "memory") 1)
          (data (i32.const 0) "hello")
          (func (export "run") (call $upper (i32.const 0) (i32.const 5))))
        """,
    Upper = fun(Ctx, [Ptr, Len]) ->
        {ok, S} = wasmtime:read_memory(Ctx, Ptr, Len),
        ok = wasmtime:write_memory(Ctx, Ptr, string:uppercase(S)),
        {ok, []}
    end,
    Inst = instance(Wat, #{imports => #{{~"env", ~"upper"} => Upper}}),
    {ok, []} = wasmtime:call(Inst, ~"run", []),
    {ok, ~"HELLO"} = wasmtime:read_memory(Inst, 0, 5),
    ok.

imports_no_result_host(_) ->
    Wat = ~"(module (import \"env\" \"f\" (func $f)) (func (export \"g\") call $f))",
    Inst = instance(Wat, #{imports => #{{~"env", ~"f"} => fun(_, []) -> {ok, []} end}}),
    {ok, []} = wasmtime:call(Inst, ~"g", []),
    Bad = instance(Wat, #{imports => #{{~"env", ~"f"} => fun(_, []) -> {ok, [1]} end}}),
    {error, #{class := trap}} = wasmtime:call(Bad, ~"g", []),
    ok.

imports_multi_result_host(_) ->
    Wat =
        ~"""
        (module
          (import "env" "divmod" (func $divmod (param i32 i32) (result i32 i32)))
          (func (export "run") (param i32 i32) (result i32 i32)
            local.get 0 local.get 1 call $divmod))
        """,
    Inst = instance(Wat, #{
        imports => #{{~"env", ~"divmod"} => fun(_, [A, B]) -> {ok, [A div B, A rem B]} end}
    }),
    {ok, [3, 1]} = wasmtime:call(Inst, ~"run", [10, 3]),
    ok.

%% ------------------------------------------------------------------ wasi

host_process_serves_calls(_) ->
    Self = self(),
    Handler = spawn_link(fun() -> handler(Self) end),
    Twice = fun(_, [X]) ->
        Self ! {ran_in, self()},
        {ok, [X * 2]}
    end,
    {ok, Inst} = wasmtime:instantiate(compile(host_wat()), #{
        host => Handler, imports => #{{~"env", ~"twice"} => Twice}
    }),
    Handler ! {inst, Inst},
    {ok, [42]} = wasmtime:call(Inst, ~"run", [21]),
    receive
        {ran_in, Pid} -> Handler = Pid
    after 1000 -> ct:fail(not_served)
    end,
    receive
        {served, Handler} -> ok
    after 1000 -> ct:fail(no_ack)
    end,
    %% the caller never saw the host call message
    receive
        {wasmtime_host_call, _, _, _, _} = M -> ct:fail({leaked_to_caller, M})
    after 0 -> ok
    end,
    ignore = wasmtime:handle_host_call(Inst, something_else),
    Handler ! stop,
    ok.

host_process_reentrancy_refused(_) ->
    %% the handler calling the instance from inside a host fun is refused,
    %% the same as a caller would be
    Self = self(),
    Handler = spawn_link(fun() -> handler(Self) end),
    Twice = fun(Ctx, [X]) ->
        Self ! {inner, wasmtime:call(maps:get(instance, Ctx), ~"run", [1])},
        {ok, [X]}
    end,
    {ok, Inst} = wasmtime:instantiate(compile(host_wat()), #{
        host => Handler, imports => #{{~"env", ~"twice"} => Twice}
    }),
    Handler ! {inst, Inst},
    {ok, [5]} = wasmtime:call(Inst, ~"run", [5]),
    receive
        {inner, {error, #{kind := reentrant}}} -> ok
    after 1000 -> ct:fail(no_inner)
    end,
    Handler ! stop,
    ok.

host_process_gone(_) ->
    %% a dead handler fails the guest at once instead of waiting host_timeout
    Handler = spawn(fun() -> ok end),
    timer:sleep(20),
    {ok, Inst} = wasmtime:instantiate(compile(host_wat()), #{
        host => Handler,
        host_timeout => 60000,
        imports => #{{~"env", ~"twice"} => fun(_, [X]) -> {ok, [X]} end}
    }),
    T0 = erlang:monotonic_time(millisecond),
    {error, #{class := trap, kind := host_error, ctx := #{reason := host_gone}}} =
        wasmtime:call(Inst, ~"run", [1]),
    ?assert(erlang:monotonic_time(millisecond) - T0 < 1000),
    ok.

%% ----------------------------------------------------------------- async

%% Instances of one module with the same imports share a linker; each still
%% calls its own funs and runs in its own store.
linker_shared_per_shape(_) ->
    Mod = compile(
        ~"""
    (module
      (import "env" "f" (func $f (param i32) (result i32)))
      (global $g (mut i32) (i32.const 0))
      (func (export "run") (param i32) (result i32)
        (global.set $g (i32.add (global.get $g) (i32.const 1)))
        (call $f (local.get 0))))
    """
    ),
    Insts = [
        begin
            {ok, I} = wasmtime:instantiate(Mod, #{
                imports => #{{~"env", ~"f"} => fun(_, [X]) -> {ok, [X * N]} end}
            }),
            {N, I}
        end
     || N <- lists:seq(1, 8)
    ],
    Self = self(),
    [spawn_link(fun() -> Self ! {N, wasmtime:call(I, ~"run", [10])} end) || {N, I} <- Insts],
    [
        receive
            {N, {ok, [R]}} -> R = 10 * N
        end
     || {N, _} <- Insts
    ],
    ok.

%% More import shapes than a module keeps linkers for: the rest get their own.
linker_many_shapes(_) ->
    Mod = compile(
        ~"""
    (module
      (import "env" "f" (func $f (result i32)))
      (func (export "run") (result i32) (call $f)))
    """
    ),
    [
        begin
            Extra = maps:from_list([
                {{~"other", integer_to_binary(K)}, fun(_, []) -> {ok, []} end}
             || K <- lists:seq(1, N)
            ]),
            {ok, I} = wasmtime:instantiate(Mod, #{
                imports => Extra#{{~"env", ~"f"} => fun(_, []) -> {ok, [N]} end}
            }),
            {ok, [N]} = wasmtime:call(I, ~"run", []),
            ok = wasmtime:destroy(I)
        end
     || N <- lists:seq(0, 40)
    ],
    ok.

%% A shape that does not link is refused each time, not remembered.
linker_error_not_cached(_) ->
    Mod = compile(~"(module (import \"env\" \"f\" (func)))"),
    {error, #{class := link}} = wasmtime:instantiate(Mod),
    {error, #{class := link}} = wasmtime:instantiate(Mod),
    {ok, _} = wasmtime:instantiate(Mod, #{
        imports => #{{~"env", ~"f"} => fun(_, []) -> {ok, []} end}
    }),
    ok.

library() ->
    ~"""
    (module
      (memory (export "memory") 1)
      (global (export "g") i32 (i32.const 1))
      (func (export "add") (param i32 i32) (result i32) local.get 0 local.get 1 i32.add)
      (func (export "boom") unreachable))
    """.

user() ->
    ~"""
    (module
      (import "lib" "add" (func $add (param i32 i32) (result i32)))
      (import "lib" "boom" (func $boom))
      (func (export "twice") (param i32) (result i32) local.get 0 local.get 0 call $add)
      (func (export "go") call $boom))
    """.

%% erlang_wasm's extern/2: an export of one instance as another's import.
extern_links_two_instances(_) ->
    Library = instance(library()),
    {ok, Add} = wasmtime:extern(Library, ~"add"),
    {ok, Boom} = wasmtime:extern(Library, ~"boom"),
    {ok, Inst} = wasmtime:instantiate(
        compile(user()), #{{~"lib", ~"add"} => Add, {~"lib", ~"boom"} => Boom}, #{}
    ),
    {ok, [42]} = wasmtime:call(Inst, ~"twice", [21]),
    %% the callee's error is the call's
    {error, #{class := trap, kind := unreachable}} = wasmtime:call(Inst, ~"go", []),
    ok = wasmtime:destroy(Library),
    {error, #{class := link, kind := stopped}} = wasmtime:call(Inst, ~"twice", [1]),
    ok.

extern_refusals(_) ->
    Library = instance(library()),
    {error, #{class := link, kind := unknown_export}} = wasmtime:extern(Library, ~"nope"),
    [
        {error, #{class := link, kind := unsupported_extern}} = wasmtime:extern(Library, Name)
     || Name <- [~"memory", ~"g"]
    ],
    {ok, Boom} = wasmtime:extern(Library, ~"boom"),
    {error, #{class := link, kind := incompatible_import_type, ctx := Ctx}} =
        wasmtime:instantiate(
            compile(user()), #{{~"lib", ~"add"} => Boom, {~"lib", ~"boom"} => Boom}, #{}
        ),
    #{where := {~"lib", ~"add"}, declared := {[i32, i32], [i32]}, provided := {[], []}} = Ctx,
    ok.
