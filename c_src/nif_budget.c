/*
 * nif_budget.c: The node-wide budget of guest memory: what every store's
 * linear memories hold together, GC heaps included, and the limit a growth
 * is refused past (scripts/wasmtime-patches, the memory hook).
 * docs/design.md, "Node memory budget".
 */
#include "nif.h"

#define PAGE_BYTES 65536u

static uint64_t node_bytes;              /* held by all stores */
static uint64_t node_limit = UINT64_MAX; /* in bytes */

int budget_available(void) {
  return wasmtime_store_memory_hook != NULL;
}

/* On the thread running the store: count the growth, or refuse it. */
static bool growing(void *data, size_t current, size_t desired) {
  instance_t *inst = data;
  uint64_t more = desired > current ? desired - current : 0;
  uint64_t held = __atomic_load_n(&node_bytes, __ATOMIC_RELAXED);
  do {
    uint64_t limit = __atomic_load_n(&node_limit, __ATOMIC_RELAXED);
    if (more && (more > limit || held > limit - more)) {
      inst->wasm.over_budget = 1;
      return false;
    }
  } while (!__atomic_compare_exchange_n(&node_bytes, &held, held + more, true, __ATOMIC_RELAXED,
                                        __ATOMIC_RELAXED));
  inst->wasm.charged += more;
  return true;
}

static void grow_failed(void *data, size_t bytes) {
  instance_t *inst = data;
  inst->wasm.charged -= bytes;
  __atomic_sub_fetch(&node_bytes, bytes, __ATOMIC_RELAXED);
}

void budget_attach(instance_t *inst) {
  if (budget_available()) wasmtime_store_memory_hook(inst->wasm.store, growing, grow_failed, inst);
}

/* The store is gone: give back what it held. */
void budget_release(instance_t *inst) {
  __atomic_sub_fetch(&node_bytes, inst->wasm.charged, __ATOMIC_RELAXED);
  inst->wasm.charged = 0;
}

/* set_page_limit(Pages | infinity) -> ok | unavailable */
ERL_NIF_TERM nif_set_page_limit(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
  ErlNifUInt64 pages;
  uint64_t bytes = UINT64_MAX;
  if (enif_get_uint64(env, argv[0], &pages)) {
    if (pages < UINT64_MAX / PAGE_BYTES) bytes = pages * PAGE_BYTES;
  } else if (!enif_is_identical(argv[0], atom_infinity)) {
    return enif_make_badarg(env);
  }
  if (!budget_available()) return mk_atom(env, "unavailable");
  __atomic_store_n(&node_limit, bytes, __ATOMIC_RELAXED);
  return atom_ok;
}

/* page_usage() -> {BytesInUse, LimitInPages | infinity} */
ERL_NIF_TERM nif_page_usage(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
  uint64_t limit = __atomic_load_n(&node_limit, __ATOMIC_RELAXED);
  return enif_make_tuple2(
      env, enif_make_uint64(env, __atomic_load_n(&node_bytes, __ATOMIC_RELAXED)),
      limit == UINT64_MAX ? atom_infinity : enif_make_uint64(env, limit / PAGE_BYTES));
}
