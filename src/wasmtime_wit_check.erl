-module(wasmtime_wit_check).
-moduledoc false.
%% Pure-Erlang WIT argument validator for `wasmtime_component:check/2`,
%% matching erlang_wasm's `wasm_canon:check/2`.

-export([check/2]).

-spec check([term()], [term()]) -> ok | wasmtime:error().
check(Descs, Values) when is_list(Descs), is_list(Values) ->
    case length(Descs) =:= length(Values) of
        false ->
            wasmtime_error:new(
                invalid,
                bad_argument,
                ~"wrong number of arguments",
                #{path => [], expected => length(Descs), got => length(Values)}
            );
        true ->
            check_params(Descs, Values, 0)
    end;
check(Descs, Values) ->
    wasmtime_error:new(
        invalid,
        bad_argument,
        ~"the arguments are not a list",
        #{path => [], expected => length(Descs), got => Values}
    ).

check_params([D | Ds], [V | Vs], Idx) ->
    case valid(D, V) of
        true ->
            check_params(Ds, Vs, Idx + 1);
        false ->
            wasmtime_error:new(
                invalid,
                bad_argument,
                ~"argument does not fit the declared WIT type",
                #{path => [Idx], expected => D, got => V}
            )
    end;
check_params([], [], _Idx) ->
    ok.

valid(u8, V) ->
    in_range(V, 0, 16#FF);
valid(u16, V) ->
    in_range(V, 0, 16#FFFF);
valid(u32, V) ->
    in_range(V, 0, 16#FFFFFFFF);
valid(u64, V) ->
    in_range(V, 0, 16#FFFFFFFFFFFFFFFF);
valid(s8, V) ->
    in_range(V, -16#80, 16#7F);
valid(s16, V) ->
    in_range(V, -16#8000, 16#7FFF);
valid(s32, V) ->
    in_range(V, -16#80000000, 16#7FFFFFFF);
valid(s64, V) ->
    in_range(V, -16#8000000000000000, 16#7FFFFFFFFFFFFFFF);
valid(f32, V) ->
    valid_float(V, 16#7FFFFF);
valid(f64, V) ->
    valid_float(V, 16#FFFFFFFFFFFFF);
valid(bool, V) ->
    is_boolean(V);
valid(char, V) ->
    is_integer(V) andalso scalar(V);
valid(string, V) ->
    is_binary(V) andalso is_binary(unicode:characters_to_binary(V, utf8, utf8));
valid(D, V) ->
    valid_compound(D, V).

valid_compound({list, u8}, V) ->
    is_binary(V);
valid_compound({list, D}, V) ->
    is_list(V) andalso lists:all(fun(E) -> valid(D, E) end, V);
valid_compound({record, Fields}, V) ->
    is_map(V) andalso map_size(V) =:= length(Fields) andalso valid_fields(Fields, V);
valid_compound({tuple, Ds}, V) ->
    is_tuple(V) andalso tuple_size(V) =:= length(Ds) andalso valid_tuple(Ds, V, 1);
valid_compound({enum, Names}, V) ->
    is_binary(V) andalso lists:member(V, Names);
valid_compound({flags, Names}, V) ->
    is_list(V) andalso lists:all(fun(F) -> is_binary(F) andalso lists:member(F, Names) end, V);
valid_compound({variant, Cases}, {Name, P}) when is_binary(Name) ->
    valid_variant(Cases, Name, P);
valid_compound({option, _}, none) ->
    true;
valid_compound({option, D}, {some, V}) ->
    valid(D, V);
valid_compound({result, Ok, _}, {ok, V}) ->
    valid_arm(Ok, V);
valid_compound({result, _, Err}, {error, V}) ->
    valid_arm(Err, V);
valid_compound(D, V) when D =:= handle; D =:= error_context ->
    handle(V);
valid_compound({K, _}, V) when K =:= own; K =:= borrow; K =:= stream; K =:= future ->
    handle(V);
valid_compound(_D, _V) ->
    false.

valid_variant(Cases, Name, P) ->
    case lists:keyfind(Name, 1, Cases) of
        {_, CaseD} -> valid_arm(CaseD, P);
        false -> false
    end.

in_range(V, Lo, Hi) ->
    is_integer(V) andalso V >= Lo andalso V =< Hi.

valid_arm(none, V) -> V =:= undefined orelse V =:= none;
valid_arm(D, V) -> valid(D, V).

valid_float(V, _Mantissa) when is_float(V) -> true;
valid_float(nan, _Mantissa) ->
    true;
valid_float(infinity, _Mantissa) ->
    true;
valid_float(neg_infinity, _Mantissa) ->
    true;
valid_float({nan, S, P}, Mantissa) ->
    (S =:= 0 orelse S =:= 1) andalso is_integer(P) andalso P > 0 andalso P =< Mantissa;
valid_float(_V, _Mantissa) ->
    false.

scalar(V) ->
    (V >= 0 andalso V =< 16#D7FF) orelse (V >= 16#E000 andalso V =< 16#10FFFF).

handle(V) -> is_integer(V) andalso V >= 0 andalso V =< 16#FFFFFFFF.

valid_fields([{N, D} | Fs], M) ->
    case M of
        #{N := V} -> valid(D, V) andalso valid_fields(Fs, M);
        _ -> false
    end;
valid_fields([], _M) ->
    true.

valid_tuple([D | Ds], T, I) ->
    valid(D, element(I, T)) andalso valid_tuple(Ds, T, I + 1);
valid_tuple([], _T, _I) ->
    true.
