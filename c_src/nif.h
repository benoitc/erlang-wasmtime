/*
 * wasmtime_nif.c: Wasmtime bindings for Erlang.
 *
 * Shape of the runtime, borrowed from erlang-python:
 *
 *   - One OS thread per instance owns the Wasmtime store. Wasmtime stores are
 *     single-threaded, so a thread that never shares its store needs no locks
 *     around execution.
 *   - Erlang never blocks inside a NIF while a guest runs. `call` enqueues a
 *     request and returns; the worker thread replies with enif_send:
 *         {wasmtime_result, Ref, Id, {ok, Results} | {error, Map}}
 *   - A host function (an import provided by an Erlang fun) sends
 *         {wasmtime_host_call, Ref, HostId, {Module, Name}, Args}
 *     to the calling process and waits, bounded, for host_reply/3.
 *   - A guest that runs for long exchanges bytes without stopping: send/2
 *     queues a message in the instance inbox, read by the guest through
 *     `stdin => stream` or the `erlang.recv` import; guest writes to a
 *     `stream` stdout/stderr or `erlang.send` arrive as
 *         {wasmtime_stream, Ref, stdout | stderr | channel, Bytes}
 *   - Interruption uses Wasmtime epochs. One ticker thread bumps the engine
 *     epoch every 10 ms, and stop_current bumps it at once; each store's
 *     deadline callback checks the instance's interrupt flag and either
 *     extends the deadline or fails the call.
 *
 * Ownership. Two resource types:
 *   - handle_t is what Erlang holds. Its destructor only tells the instance
 *     to stop; it never blocks.
 *   - instance_t is internal. It is kept alive by the handle and by its own
 *     worker thread (one reference each). The thread is detached and drops
 *     its reference as its last act, so the instance destructor never runs
 *     while the thread can still touch the instance, and never joins.
 *   Messages carry an Erlang reference (`Ref`, created by the Erlang side),
 *   not a resource term, so a worker thread never resurrects a resource.
 *
 * Sections: atoms and errors, values, instance state, host calls, streams,
 * worker thread, resources, NIF entry points, load/unload.
 */
/* clock_gettime, nanosleep and pthread_cond_timedwait under -std=c11 */
#ifndef WASMTIME_NIF_H
#define WASMTIME_NIF_H

#define _POSIX_C_SOURCE 200809L
#define _DEFAULT_SOURCE

#include <erl_nif.h>
#include <wasi.h>
#include <wasm.h>
#include <wasmtime.h>

/* What the linked library can do. build-nif.sh probes the archive and passes
 * these; a plain `cc` against a full tree gets them from conf.h. The NIF
 * table is the same in every build; absent features answer
 * {error, #{kind => unavailable}}. */
#ifndef NIF_HAVE_COMPILER
#if defined(WASMTIME_FEATURE_CRANELIFT) || defined(WASMTIME_FEATURE_WINCH)
#define NIF_HAVE_COMPILER 1
#else
#define NIF_HAVE_COMPILER 0
#endif
#endif
#ifndef NIF_HAVE_WAT
#ifdef WASMTIME_FEATURE_WAT
#define NIF_HAVE_WAT 1
#else
#define NIF_HAVE_WAT 0
#endif
#endif
#ifndef NIF_HAVE_WASI
#ifdef WASMTIME_FEATURE_WASI
#define NIF_HAVE_WASI 1
#else
#define NIF_HAVE_WASI 0
#endif
#endif
#if NIF_HAVE_COMPILER && !defined(WASMTIME_FEATURE_CRANELIFT) && !defined(WASMTIME_FEATURE_WINCH)
#error "the library has a compiler but the headers do not declare one: include/ and lib/ differ"
#endif
#if NIF_HAVE_WAT && !defined(WASMTIME_FEATURE_WAT)
#error "the library reads WAT but the headers do not declare it: include/ and lib/ differ"
#endif
#if NIF_HAVE_WASI && !defined(WASMTIME_FEATURE_WASI)
#error "the library has WASI but the headers do not declare it: include/ and lib/ differ"
#endif

#include <errno.h>
#include <math.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

/* Components run on Wasmtime's async path when the library has this
 * project's blocking calls (scripts/wasmtime-patches). They are declared
 * weak here, so an unpatched library links and keeps the synchronous path:
 * test async_available() before any use. docs/design.md, "Components". */
#if defined(WASMTIME_FEATURE_COMPONENT_MODEL_ASYNC) && NIF_HAVE_WASI
#define NIF_HAVE_ASYNC_API 1
typedef struct wasmtime_cancel_t wasmtime_cancel_t;
__attribute__((weak)) wasmtime_cancel_t *wasmtime_cancel_new(void);
__attribute__((weak)) void wasmtime_cancel_fire(const wasmtime_cancel_t *cancel);
__attribute__((weak)) void wasmtime_cancel_delete(wasmtime_cancel_t *cancel);
__attribute__((weak)) wasmtime_error_t *wasmtime_component_linker_instantiate_blocking(
    const wasmtime_component_linker_t *linker, wasmtime_context_t *context,
    const wasmtime_component_t *component, const wasmtime_cancel_t *cancel,
    wasmtime_component_instance_t *instance_out);
__attribute__((weak)) wasmtime_error_t *wasmtime_component_func_call_blocking(
    const wasmtime_component_func_t *func, wasmtime_context_t *context,
    const wasmtime_component_val_t *args, size_t args_size, wasmtime_component_val_t *results,
    size_t results_size, const wasmtime_cancel_t *cancel);
__attribute__((weak)) wasmtime_error_t *wasmtime_component_func_call_streams_blocking(
    const wasmtime_component_func_t *func, wasmtime_context_t *context,
    const wasmtime_component_val_t *args, size_t args_size, wasmtime_component_val_t *results,
    size_t results_size, size_t limit, bool *over_limit, const wasmtime_cancel_t *cancel);
typedef struct wasmtime_component_channels_t wasmtime_component_channels_t;
typedef struct wasmtime_component_channel_t wasmtime_component_channel_t;
#ifndef WASMTIME_CHANNELS_READY
/* as in the patched wasmtime/component/streams.h */
#define WASMTIME_CHANNELS_READY 0
#define WASMTIME_CHANNELS_IDLE 1
#define WASMTIME_CHANNELS_TIMEOUT 2
#define WASMTIME_CHANNELS_FINISHED 3
#define WASMTIME_CHANNEL_DATA 0
#define WASMTIME_CHANNEL_END 1
#define WASMTIME_CHANNEL_EMPTY 2
#endif
__attribute__((weak)) wasmtime_component_channels_t *wasmtime_component_channels_new(void);
__attribute__((weak)) void
wasmtime_component_channels_delete(wasmtime_component_channels_t *channels);
__attribute__((weak)) size_t
wasmtime_component_channels_parked(const wasmtime_component_channels_t *channels);
__attribute__((weak)) void wasmtime_component_channel_delete(wasmtime_component_channel_t *channel);
__attribute__((weak)) wasmtime_error_t *wasmtime_component_func_start_blocking(
    const wasmtime_component_func_t *func, wasmtime_context_t *context,
    const wasmtime_component_channels_t *channels, const wasmtime_component_val_t *args,
    size_t args_size, wasmtime_component_val_t *results, size_t results_size,
    wasmtime_component_channel_t **channel_out, bool *stuck, const wasmtime_cancel_t *cancel);
__attribute__((weak)) wasmtime_error_t *wasmtime_component_channels_wait_blocking(
    wasmtime_context_t *context, const wasmtime_component_channels_t *channels,
    const wasmtime_component_channel_t *const *waited, size_t waited_len, int64_t timeout_ms,
    uint8_t *outcome, size_t *index, const wasmtime_cancel_t *cancel);
__attribute__((weak)) uint8_t
wasmtime_component_channel_take(const wasmtime_component_channel_t *channel, bool is_future,
                                size_t max, wasmtime_component_val_t *out);
/* A guest's stream or future handed to a host function, and the functions of
 * host functions that take or return one. */
typedef struct wasmtime_component_end_t wasmtime_component_end_t;
#ifndef WASMTIME_CHANNEL_PUT_DONE
#define WASMTIME_CHANNEL_PUT_DONE 0
#define WASMTIME_CHANNEL_PUT_FULL 1
#define WASMTIME_CHANNEL_PUT_DROPPED 2
#endif
typedef wasmtime_error_t *(*nif_streams_callback_t)(
    void *data, wasmtime_context_t *context, const wasmtime_component_func_type_t *type,
    wasmtime_component_val_t *args, size_t nargs, wasmtime_component_val_t *results,
    size_t nresults, wasmtime_component_end_t **ends, wasmtime_component_channel_t **result_writer);
__attribute__((weak)) wasmtime_error_t *wasmtime_component_linker_instance_add_func_streams(
    wasmtime_component_linker_instance_t *linker_instance, const char *name, size_t name_len,
    bool is_async, nif_streams_callback_t callback, void *data, void (*finalizer)(void *));
__attribute__((weak)) void wasmtime_component_end_delete(wasmtime_component_end_t *end);
__attribute__((weak)) wasmtime_error_t *wasmtime_component_channel_from_end(
    wasmtime_context_t *context, const wasmtime_component_channels_t *channels,
    wasmtime_component_end_t *end, wasmtime_component_channel_t **channel_out);
__attribute__((weak)) wasmtime_component_channel_t *
wasmtime_component_channels_writer(const wasmtime_component_channels_t *channels);
__attribute__((weak)) wasmtime_component_channel_t *
wasmtime_component_channel_share(const wasmtime_component_channel_t *channel);
__attribute__((weak)) void
wasmtime_component_channel_finish(const wasmtime_component_channel_t *channel);
__attribute__((weak)) uint8_t
wasmtime_component_channel_put(const wasmtime_component_channel_t *channel, bool is_future,
                               const wasmtime_component_val_t *value);
__attribute__((weak)) wasmtime_error_t *
wasmtime_component_resource_any_drop_blocking(wasmtime_context_t *context,
                                              const wasmtime_component_resource_any_t *resource,
                                              const wasmtime_cancel_t *cancel);
__attribute__((weak)) wasmtime_error_t *
wasmtime_component_linker_instance_add_func_concurrent_blocking(
    wasmtime_component_linker_instance_t *linker_instance, const char *name, size_t name_len,
    wasmtime_component_func_callback_t callback, void *data, void (*finalizer)(void *));
__attribute__((weak)) wasmtime_error_t *
wasmtime_component_linker_add_wasip3(wasmtime_component_linker_t *linker);
__attribute__((weak)) wasmtime_error_t *
wasmtime_component_linker_add_wasi_http_p3(wasmtime_component_linker_t *linker);
#else
#define NIF_HAVE_ASYNC_API 0
#endif

/* The memory hook of this project's patches: weak, so an unpatched library
 * links and has no node budget (budget_available()). */
__attribute__((weak)) void
wasmtime_store_memory_hook(wasmtime_store_t *store,
                           bool (*growing)(void *data, size_t current, size_t desired),
                           void (*failed)(void *data, size_t bytes), void *data);

/* Cooperative core-module fibers (scripts/wasmtime-patches, 0012): weak, so
 * an unpatched library links and answers `unavailable` (fibers_available()). */
#ifndef WASMTIME_FIBER_DONE
#define WASMTIME_FIBER_DONE 0
#define WASMTIME_FIBER_SUSPENDED 1
#endif
__attribute__((weak)) void wasmtime_store_set_max_fibers(wasmtime_context_t *store,
                                                         uint32_t max_fibers);
__attribute__((weak)) wasmtime_error_t *
wasmtime_core_fiber_start(wasmtime_context_t *store, const wasmtime_func_t *func,
                          wasmtime_val_raw_t *vals, size_t nvals, uint64_t *fiber_id_out,
                          uint8_t *status_out, wasm_trap_t **trap_out);
__attribute__((weak)) wasmtime_error_t *
wasmtime_core_fiber_resume(wasmtime_context_t *store, uint64_t fiber_id, wasmtime_val_raw_t *vals,
                           size_t nvals, uint8_t *status_out, wasm_trap_t **trap_out);
__attribute__((weak)) bool wasmtime_core_fiber_suspend(wasmtime_context_t *store);
__attribute__((weak)) bool wasmtime_core_fiber_drop(wasmtime_context_t *store, uint64_t fiber_id);
__attribute__((weak)) void wasmtime_core_fiber_drop_all(wasmtime_context_t *store);

#define EPOCH_TICK_NS (10 * 1000 * 1000) /* 10 ms */
/* Fuel for instantiating a metered module when none is given, beside the
 * unit per byte of memory (nif_instantiate.c, give_init_fuel). */
#define INIT_FUEL 10000000
#define MAX_VALS 32

/* -------------------------------------------------------------- atoms -- */
extern ERL_NIF_TERM atom_ok, atom_error, atom_true, atom_false, atom_compiler, atom_wat, atom_wasi,
    atom_none, atom_capture, atom_binary, atom_trace, atom_func_index, atom_func_offset,
    atom_func_name, atom_module_name, atom_immutable, atom_undefined, atom_inherit, atom_file,
    atom_read, atom_write, atom_nan, atom_infinity, atom_neg_infinity, atom_class, atom_kind,
    atom_msg, atom_ctx, atom_not_running, atom_func, atom_global, atom_table, atom_memory, atom_tag,
    atom_wasmtime_result, atom_wasmtime_host_call, atom_no_pending_host_call, atom_enqueued,
    atom_stream, atom_wasmtime_stream, atom_stdout, atom_stderr, atom_channel, atom_null, atom_i31,
    atom_externref, atom_funcref, atom_struct, atom_array, atom_anyref, atom_instance, atom_imports,
    atom_wasi, atom_memory_limit, atom_max_tables, atom_max_table_elements, atom_max_instances,
    atom_host_timeout, atom_host, atom_inbox_limit, atom_shim, atom_args, atom_env, atom_dirs,
    atom_stdin, atom_output_limit, atom_clocks, atom_monotonic, atom_all, atom_detail, atom_name,
    atom_reason, atom_wasi_exit, atom_module, atom_fuel, atom_caller;

/* The host's end of a stream or future (nif_channel.c): one it reads, or one
 * it writes, which also keeps the payload's type to convert what is
 * written. */
typedef struct end {
  uint64_t id;
  struct wasmtime_component_channel_t *channel;
  int is_future;
  int writer;
#ifdef WASMTIME_FEATURE_COMPONENT_MODEL
  wasmtime_component_valtype_t payload; /* a writer's, owned */
#endif
} end_t;

/* -------------------------------------------------------------- types -- */
/* wasm_valtype_kind aborts the process on v128 and on non-nullable references
 * (a TODO in Wasmtime's C API); wasmtime_valtype_new classifies every type. */
/* A value type as the boundary sees it: the kind, and for references the
 * family that decides which Erlang terms are accepted and which
 * wasmtime_val_t kind carries them. wasm_valtype_kind aborts the process on
 * GC and non-nullable types, so everything goes through wasmtime_valtype_t. */
enum { FAM_NUM, FAM_EXTERN, FAM_FUNC, FAM_ANY, FAM_EXN };
typedef struct {
  uint8_t kind; /* WASMTIME_VALTYPE_KIND_* */
  uint8_t fam;
  uint8_t nullable;
} vtype_t;
/* How a function type crosses: the raw path carries numbers and v128, the
 * typed path carries references (and checks them). Both at once, or an
 * exception reference, cannot cross. */
typedef struct {
  int refs, v128, exn;
} shape_t;
struct engine_entry;
struct linker_entry;
typedef struct {
  wasmtime_module_t *mod; /* NULL for a component */
#ifdef WASMTIME_FEATURE_COMPONENT_MODEL
  wasmtime_component_t *comp; /* NULL for a core module */
#endif
  struct engine_entry *engine; /* the engine it was compiled or loaded with */
  /* Linkers built for this module, one per distinct import and WASI shape
   * (nif_instantiate.c), freed with the module. */
  pthread_mutex_t mu;
  struct linker_entry *linkers;
  int nlinkers;
} module_res_t;
enum req_kind { REQ_INSTANTIATE, REQ_CALL };
typedef struct req {
  enum req_kind kind;
  ErlNifUInt64 id;
  ErlNifPid caller;
  ErlNifEnv *env; /* owns name, args, opts */
  ERL_NIF_TERM name, args, opts;
  ErlNifMonitor mon;
  int monitored;
  int cancelled; /* caller died or gave up: run nothing, send nothing */
  struct req *next;
} req_t;
typedef struct {
  char *module, *name;
  wasm_functype_t *type;
  int typed; /* references in the signature: the checked callback serves it */
  /* not an import: a part of an HTTP response (nif_http.c), served by the
   * request's caller and waited for as long as the request lasts */
  int event;
} hostfn_t;
/* A linker and its InstancePre for one module and one shape of imports and
 * WASI (key). Nothing in it refers to a store or an instance: callbacks
 * find their instance through the store's data (caller_inst) and a host
 * function's env is its index in `hostfns`. Shared by every instance with
 * that shape, read-only once built. */
typedef struct linker_entry {
  ErlNifEnv *key_env;
  ERL_NIF_TERM key;
  wasmtime_linker_t *linker; /* core modules */
  wasmtime_instance_pre_t *pre;
#ifdef WASMTIME_FEATURE_COMPONENT_MODEL
  wasmtime_component_linker_t *clinker; /* components: no InstancePre in the C API */
#endif
  hostfn_t *hostfns;
  size_t nhostfns;
  /* host-defined resource types of a component: their ids are 0..nhostres-1
   * (wasmtime_component_resource_type_new_host) */
  uint32_t nhostres;
  struct linker_entry *next;
} linker_entry_t;
enum state { ST_IDLE, ST_RUNNING, ST_IN_HOST };
typedef struct chunk {
  unsigned char *data;
  size_t len, off; /* off: what stdin already consumed */
  struct chunk *next;
} chunk_t;
/* Result metadata for one suspended core fiber (worker thread only). */
typedef struct fiber_meta {
  uint64_t id;
  uint8_t result_kinds[MAX_VALS];
  size_t nresults;
  struct fiber_meta *next;
} fiber_meta_t;
/* One guest instance. `mu` guards every field below unless a comment says
 * otherwise; `cv` is the one condition variable, broadcast whenever a
 * waiter's condition may have changed (a request queued, a host reply,
 * inbox bytes, a stop). The store (`wasm`) is used by the worker thread
 * while queue.state == ST_RUNNING and by whoever holds `mu` otherwise. */
typedef struct instance {
  pthread_mutex_t mu;
  pthread_cond_t cv;

  ErlNifEnv *ref_env; /* owns ref, the Erlang reference carried by messages */
  ERL_NIF_TERM ref;

  /* Requests, served one at a time by the worker thread. */
  struct {
    req_t *head, *tail;
    req_t *current;
    enum state state;
    int stopping;   /* no request starts again; the worker exits when drained */
    int exited;     /* the worker is gone and has freed the store */
    req_t *destroy; /* destroy/1's caller, answered once the store is freed */
  } queue;

  /* The host call in flight (queue.state == ST_IN_HOST) and how the running
   * request ended. */
  struct {
    ErlNifUInt64 id, seq;
    int has_reply;
    int abort;     /* end the running request: set by stop_current */
    ErlNifPid pid; /* serves host calls for REQ_CALL when has_pid */
    int has_pid;
    ErlNifPid target; /* who the in-flight host call was sent to */
    ErlNifEnv *reply_env;
    ERL_NIF_TERM reply;
    unsigned timeout_ms;
    int failed;           /* worker only: a host function failed the request */
    ErlNifEnv *error_env; /* worker only: holds error */
    ERL_NIF_TERM error;   /* worker only: what the request answers with */
  } host;

  /* Bytes sent to the guest with send/2, one chunk per call, read by the
   * guest through stdin (`stdin => stream`) or the `erlang.recv` import. */
  struct {
    struct chunk *head, *tail;
    size_t bytes, limit;
    int closed;
    ErlNifPid stream_pid; /* receives {wasmtime_stream, Ref, Kind, Bytes} */
    int to_caller;        /* ... unless set: the running request's caller does */
    int stdin;            /* stdin => stream: Wasmtime reads a pipe the pump fills */
    int pipe_w;           /* the pipe's write end, -1 when none; the pump owns it */
    int pump_abort;       /* atomic: close the pipe now, drop what is queued */
    int tty_mask;         /* bit fd: a `stream` stdout/stderr reports itself a terminal */
    wasmtime_func_t real_fd_read, real_fdstat; /* Wasmtime's own, taken before shadowing */
    wasmtime_func_t shim_fd_read, shim_fdstat; /* the shim in front of them */
    int has_shim;
  } inbox;

  /* WASI stdout/stderr captured in memory (stdio option `capture`). */
  struct {
    struct {
      unsigned char *data;
      size_t len, cap;
    } buf[2];
    size_t limit; /* bytes kept per stream; the rest is counted */
    size_t dropped[2];
  } capture;

  /* Set under mu by interrupt/cancel/down, read by the epoch callback
   * without it. */
  volatile int interrupt;
  int interrupted_fired; /* worker only: the interrupt flag ended the request */
  int clock_refused;     /* worker only: the guest read a clock `clocks` refuses */

  /* Cooperative core-module fibers (nif_fiber.c, worker thread only except
   * envs freed in instance_dtor). */
  struct {
    int active;           /* 1 while running on a core fiber */
    ErlNifEnv *yield_env; /* holds Payload of {suspend, Payload} */
    ERL_NIF_TERM yield_val;
    ErlNifEnv *reply_env; /* holds Reply passed to resume_fiber */
    ERL_NIF_TERM reply;
    fiber_meta_t *live; /* suspended fibers' result signatures */
  } fiber;

  /* The Wasmtime objects. Worker thread while running, mu holder otherwise. */
  struct {
    wasmtime_store_t *store; /* its data is this instance: caller_inst */
    wasmtime_context_t *ctx;
    wasmtime_instance_t instance;
    int instantiated;
    module_res_t *mod;
    int has_memory;
    wasmtime_memory_t memory;
    linker_entry_t *entry; /* the module's, or this instance's own */
    int owns_entry;        /* the module's cache was full */
    int component;         /* a component instance: cinst, not instance */
    int cancelled;         /* an async operation was dropped: no more guest code */
    uint64_t charged;      /* bytes of the node budget the store holds */
    int over_budget;       /* a growth was refused for the node budget */
    /* bytes the result streams and futures of one call may bring in, -1:
     * unlimited (nif_component.c) */
    ErlNifSInt64 stream_limit;
#if NIF_HAVE_ASYNC_API
    /* The result streams and futures the host reads as they are written
     * (nif_channel.c). Owned: deleted with the store. */
    struct wasmtime_component_channels_t *channels;
    struct end *ends;
    uint32_t nends, capends;
    uint64_t last_end;
#endif
    /* Where outgoing HTTP requests go (nif_http.c), NULL without a
     * transport. Owned by the store: gone when the store is. */
    struct http_channel *transport;
#if NIF_HAVE_ASYNC_API
    /* The running request's, under mu: stop_current fires it. */
    wasmtime_cancel_t *cancel;
#endif
#ifdef WASMTIME_FEATURE_COMPONENT_MODEL
    wasmtime_component_instance_t cinst;
    /* Resources the guest handed out, as integer handles: handle N is
     * res[N - 1]. A slot is NULL once dropped. Owned: deleted with the
     * store. */
    wasmtime_component_resource_any_t **res;
    uint32_t nres, capres;
#endif
  } wasm;
} instance_t;
typedef struct {
  instance_t *inst;
} handle_t;
/* The instance a callback runs for: every store's data is its instance. */
static inline instance_t *caller_inst(wasmtime_caller_t *caller) {
  return (instance_t *)wasmtime_context_get_data(wasmtime_caller_context(caller));
}
/* A reference the guest handed out, as an Erlang term. externref and anyref
 * are owned GC roots (wasmtime_*_unroot takes no context and only drops a
 * liveness Arc, so the destructor may run on any thread, even after the
 * store is gone); funcref is a store-bound handle with nothing to release.
 * The resource keeps its instance alive so the store outlives the term. */
enum { REF_EXTERN, REF_FUNC, REF_ANY };
typedef struct {
  instance_t *inst;
  uint8_t kind;
  union {
    wasmtime_func_t func;
#ifdef WASMTIME_FEATURE_GC
    wasmtime_externref_t ext;
    wasmtime_anyref_t any;
#endif
  } of;
} ref_t;
/* One engine per distinct set of compile options. Fuel metering and the
 * optimization level change code generation and are part of a precompiled
 * module's compatibility check; proposal toggles change validation. Engines
 * are created on first use, never freed, and capped. The ticker bumps every
 * engine's epoch. */
#define NPROPOSALS 15
#define MAX_ENGINES 32
typedef struct engine_entry {
  wasm_engine_t *engine;
  int fuel;
  int opt_level;               /* 0 none, 1 speed, 2 speed_and_size */
  uint32_t set_mask, val_mask; /* proposal overrides: which, and to what */
  /* Allocator: on demand, or a pool of `pool_instances` slots of
   * `pool_max_memory` bytes each. Checked by pooling_key/4 in wasmtime_options.erl:
   * Wasmtime aborts the process on a pool it cannot build. */
  int pooling;
  uint32_t pool_instances;
  ErlNifUInt64 pool_max_memory, pool_keep_resident;
  /* Slots for what an instance is made of: a component holds several core
   * instances, memories and tables. Equal to pool_instances by default. */
  uint32_t pool_core_instances, pool_memories, pool_tables;
  wasmtime_module_t *shim; /* the stdin stream forwarder, compiled on first use */
  wasmtime_linker_t *wasi; /* WASI alone: where Wasmtime's own fd_read is found */
  struct engine_entry *next;
} engine_t;

extern ErlNifResourceType *module_type, *instance_type, *handle_type, *ref_type;
extern ErlNifResourceType *reply_type;

#if NIF_HAVE_WASI
/* Env of a custom stdout/stderr callback (capture or stream). */
typedef struct {
  instance_t *inst;
  int which; /* 0 stdout, 1 stderr */
} capture_env_t;
#endif

/* ------------------------------------------- shared between the files -- */
ERL_NIF_TERM mk_atom(ErlNifEnv *env, const char *s);
ERL_NIF_TERM mk_binary(ErlNifEnv *env, const void *data, size_t len);
ERL_NIF_TERM mk_error(ErlNifEnv *env, const char *cls, const char *kind, const char *msg,
                      size_t len);
ERL_NIF_TERM mk_error_ctx(ErlNifEnv *env, const char *cls, const char *kind, const char *msg,
                          size_t len, ERL_NIF_TERM ctx);
ERL_NIF_TERM mk_name_error(ErlNifEnv *env, const char *cls, const char *kind, const char *msg,
                           const void *name, size_t len);
ERL_NIF_TERM arity_error(ErlNifEnv *env, size_t expected, ERL_NIF_TERM args);
ERL_NIF_TERM mk_error_s(ErlNifEnv *env, const char *cls, const char *kind, const char *msg);
ERL_NIF_TERM trap_to_term(ErlNifEnv *env, wasm_trap_t *trap);
ERL_NIF_TERM error_to_term(ErlNifEnv *env, wasmtime_error_t *err, const char *hint);
void vtype_of(const wasm_valtype_t *vt, vtype_t *t);
uint8_t kind_of(const wasm_valtype_t *vt);
shape_t shape_of(const wasm_functype_t *ft);
ERL_NIF_TERM double_to_term(ErlNifEnv *env, double d);
int term_to_double(ErlNifEnv *env, ERL_NIF_TERM t, double *d);
ERL_NIF_TERM raw_to_term(ErlNifEnv *env, uint8_t kind, const wasmtime_val_raw_t *v);
int term_to_raw(ErlNifEnv *env, ERL_NIF_TERM t, uint8_t kind, wasmtime_val_raw_t *v);
ERL_NIF_TERM val_to_term(ErlNifEnv *env, instance_t *inst, wasmtime_val_t *v);
const char *term_to_val(ErlNifEnv *env, instance_t *inst, ERL_NIF_TERM term, const vtype_t *t,
                        wasmtime_val_t *v);
void unroot_vals(wasmtime_val_t *vals, size_t n);
ERL_NIF_TERM conv_error(ErlNifEnv *env, const char *kind, const char *badarg);
ERL_NIF_TERM term_or_unsupported(ErlNifEnv *env, ERL_NIF_TERM t);
engine_t *engine_for(ErlNifEnv *env, ERL_NIF_TERM key, ERL_NIF_TERM *err);
int fuel_of(ErlNifEnv *env, ERL_NIF_TERM term, const engine_t *engine, ErlNifUInt64 *fuel);
ERL_NIF_TERM key_term(ErlNifEnv *env, const engine_t *e);
ERL_NIF_TERM plain_key(ErlNifEnv *env, int fuel);
int pool_fits(unsigned memories, unsigned core_instances);
#ifdef WASMTIME_FEATURE_COMPONENT_MODEL
/* nif_cvalues.c */
const char *term_to_cval(ErlNifEnv *env, instance_t *inst, ERL_NIF_TERM t,
                         const wasmtime_component_valtype_t *ty, wasmtime_component_val_t *out);
ERL_NIF_TERM cval_to_term(ErlNifEnv *env, instance_t *inst, const wasmtime_component_val_t *v,
                          const wasmtime_component_valtype_t *ty);
void resources_free(instance_t *inst);
/* nif_component.c */
ERL_NIF_TERM component_instantiate(instance_t *inst, ErlNifEnv *env, ERL_NIF_TERM imports, int wasi,
                                   int monotonic, ErlNifEnv *out);
ERL_NIF_TERM component_call(instance_t *inst, req_t *req, ErlNifEnv *out);
ERL_NIF_TERM component_arm(instance_t *inst, req_t *req, ErlNifEnv *out);
#if NIF_HAVE_ASYNC_API
wasmtime_component_channels_t *instance_channels(instance_t *inst);
ERL_NIF_TERM end_add(instance_t *inst, ErlNifEnv *out, wasmtime_component_channel_t *channel,
                     int is_future);
ERL_NIF_TERM end_request(instance_t *inst, req_t *req, const ERL_NIF_TERM *name, int arity,
                         ErlNifEnv *out);
const char *give_writer(instance_t *inst, ErlNifEnv *env, ERL_NIF_TERM value,
                        const wasmtime_component_valtype_t *ty, wasmtime_component_channel_t **out);
void ends_free(instance_t *inst);
#endif
void note_cancel(instance_t *inst, const wasmtime_error_t *e);
ERL_NIF_TERM serve_component(instance_t *inst, req_t *req, ERL_NIF_TERM request, ErlNifEnv *out);
ERL_NIF_TERM component_items(ErlNifEnv *env, module_res_t *m, int exports);
ERL_NIF_TERM component_describe(ErlNifEnv *env, module_res_t *m);
wasmtime_error_t *component_host_callback(void *envp, wasmtime_context_t *ctx,
                                          const wasmtime_component_func_type_t *ty,
                                          wasmtime_component_val_t *args, size_t nargs,
                                          wasmtime_component_val_t *results, size_t nresults);
#endif
int is_component_binary(const uint8_t *data, size_t size);
/* nif_net.c */
enum { NET_NONE, NET_ALL, NET_RULES };
typedef struct {
  int kind, tcp, udp, resolve;
  void *rules; /* wasi_net_rule_t[len] */
  size_t len;
} net_grant_t;
int sockets_available(void);
int limits_available(void);
int limit_component_store(wasmtime_context_t *ctx, int wasi, int64_t resources, int64_t transfer);
#if NIF_HAVE_WASI
int net_grant(ErlNifEnv *env, ERL_NIF_TERM term, net_grant_t *g);
void net_grant_free(net_grant_t *g);
void net_grant_sockets(wasi_config_t *cfg, const net_grant_t *g);
int initial_cwd(wasi_config_t *cfg, const char *path);
int limit_http(wasmtime_context_t *ctx, const net_grant_t *g, uint64_t max_field_bytes,
               uint64_t max_body_bytes);
#endif
int async_available(void);
int wasi3_available(void);
int serve_available(void);
int streams_available(void);
int channels_available(void);
int budget_available(void);
void budget_attach(instance_t *inst);
void budget_release(instance_t *inst);
int fibers_available(void);
void fibers_free(instance_t *inst);
ERL_NIF_TERM do_fiber_request(instance_t *inst, req_t *req, ErlNifEnv *out);
ERL_NIF_TERM nif_set_page_limit(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]);
ERL_NIF_TERM nif_page_usage(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]);
int host_streams_available(void);
int transport_available(void);
int set_transport(instance_t *inst, const ErlNifPid *target);
void transport_target(instance_t *inst, const ErlNifPid *target);
void reply_dtor(ErlNifEnv *env, void *obj);
ERL_NIF_TERM nif_http_reply(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]);
void cvalues_init(ErlNifEnv *env);
#ifdef WASMTIME_FEATURE_COMPONENT_MODEL
#define NOT_CROSSING "this type cannot cross yet (stream, future, error-context)"
int ctype_crosses(const wasmtime_component_valtype_t *ty);
/* A stream or future as a parameter or result crosses as a whole value when
 * its payload is a boolean, number, char or string: 1 and *payload (to be
 * deleted) then, -1 for any other stream or future, 0 for any other type. */
int cstream_type(const wasmtime_component_valtype_t *ty, wasmtime_component_valtype_t *payload);
const char *term_to_cstream(ErlNifEnv *env, instance_t *inst, ERL_NIF_TERM t,
                            const wasmtime_component_valtype_t *ty,
                            const wasmtime_component_valtype_t *payload,
                            wasmtime_component_val_t *out);
#endif
int private_fifo(char *path, size_t len, int *writer);
void private_fifo_remove(char *path);
wasmtime_module_t *engine_shim(engine_t *e, ErlNifEnv *env, ERL_NIF_TERM shim, const char **why);
wasmtime_error_t *epoch_callback(const wasmtime_context_t *ctx, void *data, uint64_t *delta,
                                 wasmtime_update_deadline_kind_t *kind);
void *worker_main(void *arg);
void module_dtor(ErlNifEnv *env, void *obj);
void instance_dtor(ErlNifEnv *env, void *obj);
void stop_current(instance_t *inst);
void handle_dtor(ErlNifEnv *env, void *obj);
void instance_down(ErlNifEnv *env, void *obj, ErlNifPid *pid, ErlNifMonitor *mon);
int get_handle(ErlNifEnv *env, ERL_NIF_TERM t, instance_t **out);
ERL_NIF_TERM nif_destroy(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]);
ERL_NIF_TERM enqueue(ErlNifEnv *env, instance_t *inst, enum req_kind kind, ERL_NIF_TERM id,
                     ERL_NIF_TERM name, ERL_NIF_TERM args, ERL_NIF_TERM opts);
ERL_NIF_TERM with_export(ErlNifEnv *env, ERL_NIF_TERM handle, ERL_NIF_TERM name,
                         wasmtime_extern_kind_t kind, const char *what, instance_t **out,
                         wasmtime_extern_t *ext);
ERL_NIF_TERM with_ref(ErlNifEnv *env, ERL_NIF_TERM term, ref_t **out);
ERL_NIF_TERM with_memory(ErlNifEnv *env, ERL_NIF_TERM handle, ERL_NIF_TERM name, instance_t **out,
                         wasmtime_memory_t *mem);
ERL_NIF_TERM do_instantiate(instance_t *inst, req_t *req, ErlNifEnv *out);
ERL_NIF_TERM do_call(instance_t *inst, req_t *req, ErlNifEnv *out);
ERL_NIF_TERM outcome(instance_t *inst, ErlNifEnv *out, wasmtime_error_t *e, wasm_trap_t *trap,
                     const char *cls);
enum host_status { HOST_OK, HOST_INTERRUPTED, HOST_FAILED, HOST_FIBER_ABORT };
enum host_status host_exchange(instance_t *inst, hostfn_t *fn, ErlNifEnv *menv, ERL_NIF_TERM args,
                               ERL_NIF_TERM *results, const char **fail);
wasm_trap_t *host_outcome(instance_t *inst, const hostfn_t *fn, enum host_status st,
                          const char *fail, const char *detail);
wasm_trap_t *host_callback(void *envp, wasmtime_caller_t *caller, wasmtime_val_raw_t *vals,
                           size_t nvals);
wasm_trap_t *host_callback_typed(void *envp, wasmtime_caller_t *caller, const wasmtime_val_t *args,
                                 size_t nargs, wasmtime_val_t *results, size_t nresults);
void inbox_drop_head(instance_t *inst);
ERL_NIF_TERM shadow_wasi(wasmtime_linker_t *linker, int tty_mask, ErlNifEnv *out);
#if NIF_HAVE_WASI
const char *stdin_pipe_open(instance_t *inst, wasi_config_t *cfg);
#endif
int stdin_pump_start(instance_t *inst);
void stdin_abort(instance_t *inst);
ERL_NIF_TERM restrict_clocks(wasmtime_linker_t *linker, ErlNifEnv *out);
ERL_NIF_TERM take_real_wasi(instance_t *inst, ErlNifEnv *out);
wasmtime_linker_t *engine_wasi_linker(engine_t *e);
module_res_t *module_res_new(wasmtime_module_t *mod, engine_t *eng);
void linker_entry_free(linker_entry_t *e);
ERL_NIF_TERM nif_preinit_memory(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]);
ERL_NIF_TERM nif_preinit_global(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]);
ERL_NIF_TERM nif_preinit_table(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]);
ERL_NIF_TERM link_wasi_shim(instance_t *inst, ErlNifEnv *env, ERL_NIF_TERM shim_bytes,
                            ErlNifEnv *out);
ERL_NIF_TERM define_erlang_imports(wasmtime_linker_t *linker, ErlNifEnv *out,
                                   const wasm_importtype_vec_t *imports);
ptrdiff_t capture_write(void *envp, const unsigned char *data, size_t len);
ptrdiff_t stream_write(void *envp, const unsigned char *data, size_t len);
ERL_NIF_TERM nif_send(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]);
ERL_NIF_TERM nif_close(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]);
void ref_dtor(ErlNifEnv *env, void *obj);
ERL_NIF_TERM mk_ref(ErlNifEnv *env, instance_t *inst, const ref_t *src);
ERL_NIF_TERM nif_ref_info(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]);
ERL_NIF_TERM nif_externref(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]);
ERL_NIF_TERM nif_externref_data(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]);
ERL_NIF_TERM nif_struct_get(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]);
ERL_NIF_TERM nif_struct_set(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]);
ERL_NIF_TERM nif_array_len(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]);
ERL_NIF_TERM nif_array_get(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]);
ERL_NIF_TERM nif_array_set(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]);
ERL_NIF_TERM nif_gc(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]);
int ticker_start(void);
void ticker_shutdown(void);
void engines_free_all(void);
#ifndef WASMTIME_FEATURE_GC
/* Without GC support every reference entry point but funcref answers
 * `unavailable`; nif_refs.c defines nif_no_gc. */
#define nif_externref nif_no_gc
#define nif_externref_data nif_no_gc
#define nif_struct_get nif_no_gc
#define nif_struct_set nif_no_gc
#define nif_array_len nif_no_gc
#define nif_array_get nif_no_gc
#define nif_array_set nif_no_gc
#define nif_gc nif_no_gc
#endif

#endif /* WASMTIME_NIF_H */
