-module(wasmtime_nif).
-moduledoc false.

-export([
    compile/3,
    wat2wasm/1,
    validate/2,
    module_options/1,
    module_kind/1,
    module_imports/1,
    module_exports/1,
    module_func_types/1,
    module_import_types/1,
    component_describe/1,
    serialize/1,
    deserialize/2,
    instantiate/4,
    call/5,
    global_get/2,
    global_set/3,
    table_size/2,
    table_get/3,
    table_set/4,
    table_grow/4,
    ref_info/1,
    externref/2,
    externref_data/1,
    struct_get/2,
    struct_set/3,
    array_len/1,
    array_get/2,
    array_set/3,
    gc/1,
    fuel_remaining/1,
    host_reply/3,
    http_reply/2,
    send/2,
    close/1,
    interrupt/1,
    cancel/2,
    read_memory/4,
    write_memory/4,
    memory_size/2,
    read_output/1,
    destroy/2,
    preinit_memory/2,
    preinit_global/2,
    preinit_table/2,
    features/0,
    set_page_limit/1,
    page_usage/0,
    version/0
]).
-nifs([
    compile/3,
    wat2wasm/1,
    validate/2,
    module_options/1,
    module_kind/1,
    module_imports/1,
    module_exports/1,
    module_func_types/1,
    module_import_types/1,
    component_describe/1,
    serialize/1,
    deserialize/2,
    instantiate/4,
    call/5,
    global_get/2,
    global_set/3,
    table_size/2,
    table_get/3,
    table_set/4,
    table_grow/4,
    ref_info/1,
    externref/2,
    externref_data/1,
    struct_get/2,
    struct_set/3,
    array_len/1,
    array_get/2,
    array_set/3,
    gc/1,
    fuel_remaining/1,
    host_reply/3,
    http_reply/2,
    send/2,
    close/1,
    interrupt/1,
    cancel/2,
    read_memory/4,
    write_memory/4,
    memory_size/2,
    read_output/1,
    destroy/2,
    preinit_memory/2,
    preinit_global/2,
    preinit_table/2,
    features/0,
    set_page_limit/1,
    page_usage/0,
    version/0
]).
-on_load(init/0).

init() ->
    Priv =
        case code:priv_dir(erlang_wasmtime) of
            {error, bad_name} ->
                filename:join(filename:dirname(filename:dirname(code:which(?MODULE))), "priv");
            Dir ->
                Dir
        end,
    erlang:load_nif(filename:join(Priv, "wasmtime_nif"), 0).

compile(_Bin, _IsWat, _Key) -> erlang:nif_error(not_loaded).
wat2wasm(_Text) -> erlang:nif_error(not_loaded).
validate(_Bin, _Key) -> erlang:nif_error(not_loaded).
module_options(_Mod) -> erlang:nif_error(not_loaded).
module_kind(_Mod) -> erlang:nif_error(not_loaded).
module_imports(_Mod) -> erlang:nif_error(not_loaded).
module_exports(_Mod) -> erlang:nif_error(not_loaded).
module_func_types(_Mod) -> erlang:nif_error(not_loaded).
module_import_types(_Mod) -> erlang:nif_error(not_loaded).
component_describe(_Mod) -> erlang:nif_error(not_loaded).
serialize(_Mod) -> erlang:nif_error(not_loaded).
deserialize(_Bin, _Key) -> erlang:nif_error(not_loaded).
instantiate(_Mod, _Opts, _Ref, _Id) -> erlang:nif_error(not_loaded).
call(_Handle, _Name, _Args, _Id, _Fuel) -> erlang:nif_error(not_loaded).
global_get(_Handle, _Name) -> erlang:nif_error(not_loaded).
global_set(_Handle, _Name, _Value) -> erlang:nif_error(not_loaded).
table_size(_Handle, _Name) -> erlang:nif_error(not_loaded).
table_get(_Handle, _Name, _Index) -> erlang:nif_error(not_loaded).
table_set(_Handle, _Name, _Index, _Value) -> erlang:nif_error(not_loaded).
table_grow(_Handle, _Name, _Delta, _Init) -> erlang:nif_error(not_loaded).
ref_info(_Ref) -> erlang:nif_error(not_loaded).
externref(_Handle, _Term) -> erlang:nif_error(not_loaded).
externref_data(_Ref) -> erlang:nif_error(not_loaded).
struct_get(_Ref, _Index) -> erlang:nif_error(not_loaded).
struct_set(_Ref, _Index, _Value) -> erlang:nif_error(not_loaded).
array_len(_Ref) -> erlang:nif_error(not_loaded).
array_get(_Ref, _Index) -> erlang:nif_error(not_loaded).
array_set(_Ref, _Index, _Value) -> erlang:nif_error(not_loaded).
gc(_Handle) -> erlang:nif_error(not_loaded).
fuel_remaining(_Handle) -> erlang:nif_error(not_loaded).
host_reply(_Handle, _Id, _Reply) -> erlang:nif_error(not_loaded).
http_reply(_Reply, _Answer) -> erlang:nif_error(not_loaded).
send(_Handle, _Bytes) -> erlang:nif_error(not_loaded).
close(_Handle) -> erlang:nif_error(not_loaded).
interrupt(_Handle) -> erlang:nif_error(not_loaded).
cancel(_Handle, _Id) -> erlang:nif_error(not_loaded).
read_memory(_Handle, _Name, _Ptr, _Len) -> erlang:nif_error(not_loaded).
write_memory(_Handle, _Name, _Ptr, _Bin) -> erlang:nif_error(not_loaded).
memory_size(_Handle, _Name) -> erlang:nif_error(not_loaded).
read_output(_Handle) -> erlang:nif_error(not_loaded).
destroy(_Handle, _Id) -> erlang:nif_error(not_loaded).
preinit_memory(_Handle, _Name) -> erlang:nif_error(not_loaded).
preinit_global(_Handle, _Name) -> erlang:nif_error(not_loaded).
preinit_table(_Handle, _Name) -> erlang:nif_error(not_loaded).
features() -> erlang:nif_error(not_loaded).
set_page_limit(_Pages) -> erlang:nif_error(not_loaded).
page_usage() -> erlang:nif_error(not_loaded).
version() -> erlang:nif_error(not_loaded).
