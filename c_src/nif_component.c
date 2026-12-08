/*
 * nif_component.c: Components: the linker for one component and import
 * shape (WASI 0.2, the clocks override, Erlang host functions), instantiate
 * and call on the worker thread, host functions served through the same
 * exchange as core imports, and imports/exports for component types.
 * Values cross in nif_cvalues.c.
 */
#include "nif.h"

#ifdef WASMTIME_FEATURE_COMPONENT_MODEL

/* The C API hands out an import or export as an extern, which borrows the
 * type it came from. These take the item's own type and drop the extern at
 * once; the name keeps pointing into the parent type. */
static bool take_item(bool found, wasmtime_component_extern_t *x, wasmtime_component_item_t *item) {
  if (!found) return false;
  wasmtime_component_extern_type(x, item);
  wasmtime_component_extern_delete(x);
  return true;
}

static bool import_nth(const wasmtime_component_type_t *ct, const wasm_engine_t *engine, size_t i,
                       const char **name, size_t *len, wasmtime_component_item_t *item) {
  wasmtime_component_extern_t *x = NULL;
  bool found = wasmtime_component_type_import_nth(ct, engine, i, name, len, &x);
  return take_item(found, x, item);
}

static bool export_nth(const wasmtime_component_type_t *ct, const wasm_engine_t *engine, size_t i,
                       const char **name, size_t *len, wasmtime_component_item_t *item) {
  wasmtime_component_extern_t *x = NULL;
  bool found = wasmtime_component_type_export_nth(ct, engine, i, name, len, &x);
  return take_item(found, x, item);
}

static bool instance_export_nth(const wasmtime_component_instance_type_t *it,
                                const wasm_engine_t *engine, size_t i, const char **name,
                                size_t *len, wasmtime_component_item_t *item) {
  wasmtime_component_extern_t *x = NULL;
  bool found = wasmtime_component_instance_type_export_nth(it, engine, i, name, len, &x);
  return take_item(found, x, item);
}

/* The wall clocks Wasmtime defines, which `clocks => monotonic` replaces:
 * WASI 0.2's and 0.3's, with the name of each one's second function. Tied to
 * the Wasmtime version: a bump must check them (RELEASING.md, "Bump
 * Wasmtime"); wasi_clocks_component and wall_clock_refused in the tests fail if a
 * name no longer shadows Wasmtime's. */
#define WALL_CLOCK "wasi:clocks/wall-clock@0.2.12"
#define SYSTEM_CLOCK "wasi:clocks/system-clock@0.3.0"

static wasmtime_error_t *wall_clock_refused(void *envp, wasmtime_context_t *ctx,
                                            const wasmtime_component_func_type_t *ty,
                                            wasmtime_component_val_t *args, size_t nargs,
                                            wasmtime_component_val_t *results, size_t nresults) {
  (void)envp, (void)ty, (void)args, (void)nargs, (void)results, (void)nresults;
  /* `now` returns a datetime and has no error case: a trap, reported as
   * kind => clock_refused (outcome) */
  instance_t *inst = wasmtime_context_get_data(ctx);
  inst->clock_refused = 1;
  return wasmtime_error_new("clock_refused: the wall clock (clocks => monotonic)");
}

static wasmtime_error_t *refuse_clock(wasmtime_component_linker_t *l, const char *iface,
                                      const char *resolution) {
  wasmtime_component_linker_allow_shadowing(l, true);
  wasmtime_component_linker_instance_t *root = wasmtime_component_linker_root(l), *c = NULL;
  wasmtime_error_t *e =
      wasmtime_component_linker_instance_add_instance(root, iface, strlen(iface), &c);
  if (!e)
    e = wasmtime_component_linker_instance_add_func(c, "now", 3, wall_clock_refused, NULL, NULL);
  if (!e)
    e = wasmtime_component_linker_instance_add_func(c, resolution, strlen(resolution),
                                                    wall_clock_refused, NULL, NULL);
  if (c) wasmtime_component_linker_instance_delete(c);
  wasmtime_component_linker_instance_delete(root);
  wasmtime_component_linker_allow_shadowing(l, false);
  return e;
}

/* The async hosts for a library that runs components asynchronously: only
 * those let a call waiting inside WASI be cancelled. */
#if NIF_HAVE_WASI
static wasmtime_error_t *add_wasip2(wasmtime_component_linker_t *l) {
#if NIF_HAVE_ASYNC_API
  if (async_available()) return wasmtime_component_linker_add_wasip2_async(l);
#endif
  return wasmtime_component_linker_add_wasip2(l);
}

#ifdef WASMTIME_FEATURE_WASI_HTTP
static wasmtime_error_t *add_wasi_http(wasmtime_component_linker_t *l) {
#if NIF_HAVE_ASYNC_API
  if (async_available()) return wasmtime_component_linker_add_wasi_http_async(l);
#endif
  return wasmtime_component_linker_add_wasi_http(l);
}
#endif
#endif

/* The key in `imports` (a list of {Module, Name}) matching an import:
 * Module is the interface with or without its version, "" for a function
 * the component imports at its root. Copies the key's own strings. */
static int match_key(ErlNifEnv *env, ERL_NIF_TERM imports, const char *iface, size_t ilen,
                     const char *fname, size_t flen, char **module, char **name) {
  size_t base = ilen;
  for (size_t i = 0; i < ilen; i++)
    if (iface[i] == '@') {
      base = i;
      break;
    }
  ERL_NIF_TERM h, l = imports;
  while (enif_get_list_cell(env, l, &h, &l)) {
    const ERL_NIF_TERM *mn;
    int ar;
    ErlNifBinary m, n;
    if (!enif_get_tuple(env, h, &ar, &mn) || ar != 2 ||
        !enif_inspect_iolist_as_binary(env, mn[0], &m) ||
        !enif_inspect_iolist_as_binary(env, mn[1], &n))
      continue;
    if (n.size != flen || memcmp(n.data, fname, flen) != 0) continue;
    if (!((m.size == ilen && memcmp(m.data, iface, ilen) == 0) ||
          (m.size == base && memcmp(m.data, iface, base) == 0)))
      continue;
    *module = enif_alloc(m.size + 1);
    memcpy(*module, m.data, m.size);
    (*module)[m.size] = 0;
    *name = enif_alloc(n.size + 1);
    memcpy(*name, n.data, n.size);
    (*name)[n.size] = 0;
    return 1;
  }
  return 0;
}

#if NIF_HAVE_ASYNC_API
static wasmtime_error_t *component_host_streams_callback(
    void *envp, wasmtime_context_t *ctx, const wasmtime_component_func_type_t *ty,
    wasmtime_component_val_t *args, size_t nargs, wasmtime_component_val_t *results,
    size_t nresults, wasmtime_component_end_t **ends, wasmtime_component_channel_t **writer);

/* Whether a parameter or the result is itself a stream or future. */
static int has_streams(const wasmtime_component_func_type_t *ft) {
  size_t n = wasmtime_component_func_type_param_count(ft);
  int found = 0;
  wasmtime_component_valtype_t t;
  for (size_t i = 0; !found && i < n; i++) {
    const char *name;
    size_t len;
    wasmtime_component_func_type_param_nth(ft, i, &name, &len, &t);
    found =
        t.kind == WASMTIME_COMPONENT_VALTYPE_STREAM || t.kind == WASMTIME_COMPONENT_VALTYPE_FUTURE;
    wasmtime_component_valtype_delete(&t);
  }
  if (!found && wasmtime_component_func_type_result(ft, &t)) {
    found =
        t.kind == WASMTIME_COMPONENT_VALTYPE_STREAM || t.kind == WASMTIME_COMPONENT_VALTYPE_FUTURE;
    wasmtime_component_valtype_delete(&t);
  }
  return found;
}
#endif

static wasmtime_error_t *add_host_func(linker_entry_t *le, wasmtime_component_linker_instance_t *li,
                                       const char *fname, size_t flen,
                                       const wasmtime_component_func_type_t *type, char *module,
                                       char *name) {
  size_t idx = le->nhostfns++;
  hostfn_t *fn = &le->hostfns[idx];
  fn->module = module;
  fn->name = name;
  fn->type = NULL; /* the callback gets the component function type itself */
#if NIF_HAVE_ASYNC_API
  if (host_streams_available() && has_streams(type))
    return wasmtime_component_linker_instance_add_func_streams(
        li, fname, flen, wasmtime_component_func_type_async(type), component_host_streams_callback,
        (void *)(uintptr_t)idx, NULL);
  /* an `async func` import takes only a concurrent host function */
  if (async_available() && wasmtime_component_func_type_async(type))
    return wasmtime_component_linker_instance_add_func_concurrent_blocking(
        li, fname, flen, component_host_callback, (void *)(uintptr_t)idx, NULL);
#else
  (void)type;
#endif
  return wasmtime_component_linker_instance_add_func(li, fname, flen, component_host_callback,
                                                     (void *)(uintptr_t)idx, NULL);
}

/* A parameter or result of a host function: a stream or future of a payload
 * that crosses, with a library that can hand it over, or a value that
 * crosses. */
static int end_crosses(const wasmtime_component_valtype_t *t) {
  wasmtime_component_valtype_t payload;
  int s = host_streams_available() ? cstream_type(t, &payload) : 0;
  if (s > 0) wasmtime_component_valtype_delete(&payload);
  return s > 0 || (s == 0 && ctype_crosses(t));
}

/* A host function's arguments come from the guest and cross through the C
 * API before the callback runs: one that cannot cross is refused at link
 * time (ctype_crosses), as is a stream or future result of a payload that
 * cannot. A stream or future that is itself a parameter or the result goes
 * through the streams callback. */
static int params_cross(const wasmtime_component_func_type_t *ft) {
  size_t n = wasmtime_component_func_type_param_count(ft);
  int ok = 1;
  for (size_t i = 0; ok && i < n; i++) {
    const char *name;
    size_t len;
    wasmtime_component_valtype_t t;
    wasmtime_component_func_type_param_nth(ft, i, &name, &len, &t);
    ok = end_crosses(&t);
    wasmtime_component_valtype_delete(&t);
  }
  wasmtime_component_valtype_t r;
  if (ok && host_streams_available() && wasmtime_component_func_type_result(ft, &r)) {
    if (r.kind == WASMTIME_COMPONENT_VALTYPE_STREAM || r.kind == WASMTIME_COMPONENT_VALTYPE_FUTURE)
      ok = end_crosses(&r);
    wasmtime_component_valtype_delete(&r);
  }
  return ok;
}

/* Binds every import the component declares and `imports` provides. */
/* Whether the import map serves the interface `iface` (with or without its
 * version): any key naming it. *module gets the name as the caller wrote it. */
static int iface_served(ErlNifEnv *env, ERL_NIF_TERM imports, const char *iface, size_t ilen,
                        char **module) {
  size_t base = ilen;
  for (size_t i = 0; i < ilen; i++)
    if (iface[i] == '@') {
      base = i;
      break;
    }
  ERL_NIF_TERM h, l = imports;
  while (enif_get_list_cell(env, l, &h, &l)) {
    const ERL_NIF_TERM *mn;
    int ar;
    ErlNifBinary m;
    if (!enif_get_tuple(env, h, &ar, &mn) || ar != 2 ||
        !enif_inspect_iolist_as_binary(env, mn[0], &m))
      continue;
    if (!((m.size == ilen && memcmp(m.data, iface, ilen) == 0) ||
          (m.size == base && memcmp(m.data, iface, base) == 0)))
      continue;
    *module = enif_alloc(m.size + 1);
    memcpy(*module, m.data, m.size);
    (*module)[m.size] = 0;
    return 1;
  }
  return 0;
}

/* The guest dropped its handle on a host resource. The host is told through
 * the same exchange as a host function, under {Interface,
 * "[resource-drop]<name>"} with the rep: wasmtime.erl answers it by
 * dropping the entry (wasmtime_component:host_drop/1) unless the import map
 * has a fun under that key. Runs on the instance thread, inside a call. */
static wasmtime_error_t *host_resource_dropped(void *data, wasmtime_context_t *ctx, uint32_t rep) {
  instance_t *inst = wasmtime_context_get_data(ctx);
  hostfn_t *fn = &inst->wasm.entry->hostfns[(uintptr_t)data];
  const char *fail = NULL;
  ErlNifEnv *menv = enif_alloc_env();
  ERL_NIF_TERM value,
      list = enif_make_list_cell(menv, enif_make_uint(menv, rep), enif_make_list(menv, 0));
  enum host_status st = host_exchange(inst, fn, menv, list, &value, &fail);
  pthread_mutex_unlock(&inst->mu);
  wasm_trap_t *trap = host_outcome(inst, fn, st, fail, NULL);
  if (!trap) return NULL;
  wasm_trap_delete(trap);
  return wasmtime_error_new("host error");
}

/* Defines the resource `rname` of an interface as a host resource: its type
 * id is its rank among the entry's host resources, which nif_cvalues.c
 * uses to tell a host handle from a guest one. A resource an interface `use`s
 * from another has the other's type in the component: it gets the same host
 * type and the same drop. Takes `module`. */
#define MAX_HOST_RESOURCES 32
#define DROP_PREFIX "[resource-drop]"
/* The host resources of the entry being built, by the type the component
 * gives each. */
typedef struct {
  wasmtime_component_resource_type_t *type[MAX_HOST_RESOURCES]; /* owned */
  size_t drop[MAX_HOST_RESOURCES];                              /* index in hostfns */
} defined_t;

static wasmtime_error_t *define_resource(wasmtime_component_linker_instance_t *li,
                                         const char *rname, size_t rlen, uint32_t id, size_t drop) {
  wasmtime_component_resource_type_t *rt = wasmtime_component_resource_type_new_host(id);
  wasmtime_error_t *e = wasmtime_component_linker_instance_add_resource(
      li, rname, rlen, rt, host_resource_dropped, (void *)(uintptr_t)drop, NULL);
  wasmtime_component_resource_type_delete(rt);
  return e;
}

static wasmtime_error_t *add_host_resource(linker_entry_t *le, defined_t *defined,
                                           wasmtime_component_linker_instance_t *li,
                                           const char *rname, size_t rlen,
                                           const wasmtime_component_resource_type_t *type,
                                           char *module) {
  for (uint32_t id = 0; id < le->nhostres; id++)
    if (wasmtime_component_resource_type_equal(defined->type[id], type)) {
      enif_free(module);
      return define_resource(li, rname, rlen, id, defined->drop[id]);
    }
  if (le->nhostres == MAX_HOST_RESOURCES) {
    enif_free(module);
    return wasmtime_error_new("too many host resources in one component");
  }
  size_t idx = le->nhostfns++;
  hostfn_t *fn = &le->hostfns[idx];
  fn->module = module;
  fn->name = enif_alloc(sizeof DROP_PREFIX + rlen);
  memcpy(fn->name, DROP_PREFIX, sizeof DROP_PREFIX - 1);
  memcpy(fn->name + sizeof DROP_PREFIX - 1, rname, rlen);
  fn->name[sizeof DROP_PREFIX - 1 + rlen] = 0;
  fn->type = NULL;
  uint32_t id = le->nhostres++;
  defined->type[id] = wasmtime_component_resource_type_clone(type);
  defined->drop[id] = idx;
  return define_resource(li, rname, rlen, id, idx);
}

static ERL_NIF_TERM bind_component_imports(linker_entry_t *le, module_res_t *m, ErlNifEnv *env,
                                           ERL_NIF_TERM imports, ErlNifEnv *out) {
  unsigned nkeys;
  if (!enif_get_list_length(env, imports, &nkeys))
    return mk_error_s(out, "link", "badarg", "imports must be a list");
  le->hostfns = enif_alloc(sizeof(hostfn_t) * (nkeys + MAX_HOST_RESOURCES + 1));
  memset(le->hostfns, 0, sizeof(hostfn_t) * (nkeys + MAX_HOST_RESOURCES + 1));
  if (nkeys == 0) return 0;
  size_t nfuncs = 0; /* host functions bound; hostfns also holds the resource drops */
  wasm_engine_t *engine = m->engine->engine;
  wasmtime_component_type_t *ct = wasmtime_component_type(m->comp);
  size_t n = wasmtime_component_type_import_count(ct, engine);
  wasmtime_error_t *e = NULL;
  int refused = 0;
  defined_t defined;
  /* every import: an interface may use a resource after the last function the
   * caller serves */
  for (size_t i = 0; i < n && !e && !refused; i++) {
    const char *iname;
    size_t ilen;
    wasmtime_component_item_t item;
    if (!import_nth(ct, engine, i, &iname, &ilen, &item)) continue;
    char *module, *name;
    if (item.kind == WASMTIME_COMPONENT_ITEM_COMPONENT_FUNC) {
      if (nfuncs < nkeys && match_key(env, imports, "", 0, iname, ilen, &module, &name)) {
        if (params_cross(item.of.component_func)) {
          wasmtime_component_linker_instance_t *root = wasmtime_component_linker_root(le->clinker);
          e = add_host_func(le, root, iname, ilen, item.of.component_func, module, name);
          nfuncs++;
          wasmtime_component_linker_instance_delete(root);
        } else {
          refused = 1;
          enif_free(module);
          enif_free(name);
        }
      }
    } else if (item.kind == WASMTIME_COMPONENT_ITEM_COMPONENT_INSTANCE) {
      const wasmtime_component_instance_type_t *it = item.of.component_instance;
      size_t nf = wasmtime_component_instance_type_export_count(it, engine);
      wasmtime_component_linker_instance_t *root = NULL, *li = NULL;
      for (size_t j = 0; j < nf && !e && !refused; j++) {
        const char *fname;
        size_t flen;
        wasmtime_component_item_t fitem;
        if (!instance_export_nth(it, engine, j, &fname, &flen, &fitem)) continue;
        /* A resource the interface declares is the host's to define when
         * the caller serves that interface: an import map key names it. */
        if (fitem.kind == WASMTIME_COMPONENT_ITEM_RESOURCE &&
            iface_served(env, imports, iname, ilen, &module)) {
          if (!li) {
            root = wasmtime_component_linker_root(le->clinker);
            e = wasmtime_component_linker_instance_add_instance(root, iname, ilen, &li);
          }
          if (!e)
            e = add_host_resource(le, &defined, li, fname, flen, fitem.of.resource, module);
          else
            enif_free(module);
        } else if (fitem.kind == WASMTIME_COMPONENT_ITEM_COMPONENT_FUNC && nfuncs < nkeys &&
                   match_key(env, imports, iname, ilen, fname, flen, &module, &name)) {
          if (!li) {
            root = wasmtime_component_linker_root(le->clinker);
            e = wasmtime_component_linker_instance_add_instance(root, iname, ilen, &li);
          }
          if (!e && !params_cross(fitem.of.component_func)) refused = 1;
          if (!e && !refused) {
            e = add_host_func(le, li, fname, flen, fitem.of.component_func, module, name);
            nfuncs++;
          } else {
            enif_free(module);
            enif_free(name);
          }
        }
        wasmtime_component_item_delete(&fitem);
      }
      if (li) wasmtime_component_linker_instance_delete(li);
      if (root) wasmtime_component_linker_instance_delete(root);
    }
    wasmtime_component_item_delete(&item);
  }
  wasmtime_component_type_delete(ct);
  for (uint32_t id = 0; id < le->nhostres; id++)
    wasmtime_component_resource_type_delete(defined.type[id]);
  if (refused) {
    if (e) wasmtime_error_delete(e);
    return mk_error_s(out, "link", "unsupported_type", NOT_CROSSING);
  }
  return e ? error_to_term(out, e, "link") : 0;
}

static linker_entry_t *build_centry(module_res_t *m, ErlNifEnv *env, ERL_NIF_TERM key,
                                    ERL_NIF_TERM imports, int wasi, int monotonic, ErlNifEnv *out,
                                    ERL_NIF_TERM *err) {
  linker_entry_t *le = enif_alloc(sizeof *le);
  memset(le, 0, sizeof *le);
  le->key_env = enif_alloc_env();
  le->key = enif_make_copy(le->key_env, key);
  le->clinker = wasmtime_component_linker_new(m->engine->engine);
  wasmtime_error_t *e = NULL;
  *err = 0;
  if (wasi) {
#if NIF_HAVE_WASI
    e = add_wasip2(le->clinker);
    if (!e && monotonic) e = refuse_clock(le->clinker, WALL_CLOCK, "resolution");
#ifdef WASMTIME_FEATURE_WASI_HTTP
    /* bit 1 of `wasi`: `http => all` was given (WASI_GRANT_HTTP in
     * nif_instantiate.c, which refuses it on a build without wasi:http) */
    if (!e && (wasi & 2)) e = add_wasi_http(le->clinker);
#endif
#if NIF_HAVE_ASYNC_API
    /* WASI 0.3 beside 0.2: a program built for 0.3 imports both */
    if (!e && wasi3_available()) {
      e = wasmtime_component_linker_add_wasip3(le->clinker);
      if (!e && monotonic) e = refuse_clock(le->clinker, SYSTEM_CLOCK, "get-resolution");
#ifdef WASMTIME_FEATURE_WASI_HTTP
      if (!e && (wasi & 2)) e = wasmtime_component_linker_add_wasi_http_p3(le->clinker);
#endif
    }
#endif
    if (e) *err = error_to_term(out, e, "wasi_config");
#else
    (void)monotonic;
    *err = mk_error_s(out, "link", "unavailable", "this build of erlang_wasmtime has no WASI");
#endif
  }
  if (!*err) *err = bind_component_imports(le, m, env, imports, out);
  if (*err) {
    linker_entry_free(le);
    return NULL;
  }
  return le;
}

/* An operation that failed while the request was being stopped was ended by
 * the stop: either the epoch trapped the guest or the cancel dropped the
 * call, possibly with the guest suspended. Report it as an interrupt, and
 * run no more guest code in this store. */
void note_cancel(instance_t *inst, const wasmtime_error_t *e) {
  if (!e || !__atomic_load_n(&inst->interrupt, __ATOMIC_ACQUIRE)) return;
  inst->interrupted_fired = 1;
  inst->wasm.cancelled = 1;
}

#define MAX_LINKERS 16

/* The same cache as core modules (nif_instantiate.c, link_entry); the key
 * starts with `component` so the two never meet. */
ERL_NIF_TERM component_instantiate(instance_t *inst, ErlNifEnv *env, ERL_NIF_TERM imports, int wasi,
                                   int monotonic, ErlNifEnv *out) {
  module_res_t *m = inst->wasm.mod;
  ERL_NIF_TERM key = enif_make_tuple4(env, mk_atom(env, "component"), imports,
                                      enif_make_int(env, wasi), monotonic ? atom_true : atom_false);
  ERL_NIF_TERM err = 0;
  pthread_mutex_lock(&m->mu);
  linker_entry_t *le = m->linkers;
  while (le && !enif_is_identical(le->key, key)) le = le->next;
  if (!le) {
    le = build_centry(m, env, key, imports, wasi, monotonic, out, &err);
    if (le && m->nlinkers < MAX_LINKERS) {
      le->next = m->linkers;
      m->linkers = le;
      m->nlinkers++;
    } else if (le) {
      inst->wasm.owns_entry = 1;
    }
  }
  pthread_mutex_unlock(&m->mu);
  inst->wasm.entry = le;
  if (err) return err;
  wasmtime_error_t *e;
#if NIF_HAVE_ASYNC_API
  if (async_available())
    e = wasmtime_component_linker_instantiate_blocking(le->clinker, inst->wasm.ctx, m->comp,
                                                       inst->wasm.cancel, &inst->wasm.cinst);
  else
#endif
    e = wasmtime_component_linker_instantiate(le->clinker, inst->wasm.ctx, m->comp,
                                              &inst->wasm.cinst);
  note_cancel(inst, e);
  ERL_NIF_TERM r = outcome(inst, out, e, NULL, "link");
  return enif_is_identical(r, atom_ok) ? 0 : r;
}

/* ------------------------------------------------------------- calls */

/* `Export` is erlang_wasm's name: "func" at the root, "iface#func" inside
 * an exported interface. The interface may be given without its version
 * when the component exports only one. */
static wasmtime_component_export_index_t *find_export(instance_t *inst, const char *name,
                                                      size_t len) {
  const wasmtime_component_t *c = inst->wasm.mod->comp;
  const char *hash = memchr(name, '#', len);
  if (!hash) return wasmtime_component_get_export_index(c, NULL, name, len);
  size_t ilen = (size_t)(hash - name);
  wasmtime_component_export_index_t *parent =
      wasmtime_component_get_export_index(c, NULL, name, ilen);
  if (!parent && !memchr(name, '@', ilen)) {
    /* unversioned: the one export named "iface@..." */
    wasm_engine_t *engine = inst->wasm.mod->engine->engine;
    wasmtime_component_type_t *ct = wasmtime_component_type(c);
    size_t n = wasmtime_component_type_export_count(ct, engine);
    for (size_t i = 0; i < n && !parent; i++) {
      const char *en;
      size_t el;
      wasmtime_component_item_t item;
      if (!export_nth(ct, engine, i, &en, &el, &item)) continue;
      if (el > ilen && memcmp(en, name, ilen) == 0 && en[ilen] == '@')
        parent = wasmtime_component_get_export_index(c, NULL, en, el);
      wasmtime_component_item_delete(&item);
    }
    wasmtime_component_type_delete(ct);
  }
  if (!parent) return NULL;
  wasmtime_component_export_index_t *idx =
      wasmtime_component_get_export_index(c, parent, hash + 1, len - ilen - 1);
  wasmtime_component_export_index_delete(parent);
  return idx;
}

/* {drop, Handle}: the guest's destructor runs here, on the worker, since it
 * is guest code; the handle is gone afterwards. */
static ERL_NIF_TERM drop_resource(instance_t *inst, ErlNifEnv *env, ERL_NIF_TERM h,
                                  ErlNifEnv *out) {
  unsigned i;
  if (!enif_get_uint(env, h, &i) || i == 0 || i > inst->wasm.nres || !inst->wasm.res[i - 1])
    return mk_error_s(out, "link", "badarg", "not a live resource handle of this instance");
  wasmtime_component_resource_any_t *r = inst->wasm.res[i - 1];
  wasmtime_context_set_epoch_deadline(inst->wasm.ctx, 1);
  wasmtime_error_t *e;
#if NIF_HAVE_ASYNC_API
  if (async_available())
    e = wasmtime_component_resource_any_drop_blocking(inst->wasm.ctx, r, inst->wasm.cancel);
  else
#endif
    e = wasmtime_component_resource_any_drop(inst->wasm.ctx, r);
  note_cancel(inst, e);
  /* the slot is freed under the mutex: a scheduler may read the table */
  pthread_mutex_lock(&inst->mu);
  inst->wasm.res[i - 1] = NULL;
  pthread_mutex_unlock(&inst->mu);
  wasmtime_component_resource_any_delete(r);
  ERL_NIF_TERM result = outcome(inst, out, e, NULL, "call_failed");
  return enif_is_identical(result, atom_ok) ? enif_make_tuple2(out, atom_ok, atom_undefined)
                                            : result;
}

/* The request's fuel and the epoch deadline, before guest code runs. 0, or
 * the error to answer with. */
ERL_NIF_TERM component_arm(instance_t *inst, req_t *req, ErlNifEnv *out) {
  ErlNifUInt64 fuel;
  if (fuel_of(req->env, req->opts, inst->wasm.mod->engine, &fuel)) {
    wasmtime_error_t *e = wasmtime_context_set_fuel(inst->wasm.ctx, fuel);
    if (e) {
      wasmtime_error_delete(e);
      return mk_error_s(out, "link", "fuel_disabled",
                        "the component was not compiled with fuel metering");
    }
  }
  wasmtime_context_set_epoch_deadline(inst->wasm.ctx, 1);
  return 0;
}

/* {ok, Value}: `undefined` for a function without result, as erlang_wasm. */
ERL_NIF_TERM component_call(instance_t *inst, req_t *req, ErlNifEnv *out) {
  ErlNifEnv *env = req->env;
  ErlNifBinary name;
  const ERL_NIF_TERM *dt;
  int dar;
  if (inst->wasm.cancelled)
    return mk_error_s(out, "link", "interrupted_instance",
                      "the instance was interrupted and cannot be entered again");
  if (enif_get_tuple(env, req->name, &dar, &dt) && dar == 2 &&
      enif_is_identical(dt[0], mk_atom(env, "drop")))
    return drop_resource(inst, env, dt[1], out);
  if (enif_get_tuple(env, req->name, &dar, &dt) && dar == 2 &&
      enif_is_identical(dt[0], mk_atom(env, "serve")))
    return serve_component(inst, req, dt[1], out);
  /* {start, Export}: answer once the function has its result, keeping the
   * host's end of a stream or future it returns */
  ERL_NIF_TERM export_name = req->name;
  int start = 0;
  if (enif_get_tuple(env, req->name, &dar, &dt)) {
    if (!channels_available())
      return mk_error_s(out, "link", "unavailable",
                        "this library cannot keep a stream or future open");
#if NIF_HAVE_ASYNC_API
    ERL_NIF_TERM r = end_request(inst, req, dt, dar, out);
    if (r) return r;
#endif
    if (dar == 2 && enif_is_identical(dt[0], mk_atom(env, "start"))) {
      start = 1;
      export_name = dt[1];
    }
  }
  if (!enif_inspect_iolist_as_binary(env, export_name, &name))
    return mk_error_s(out, "link", "badarg", "export name must be a binary");
  wasmtime_component_export_index_t *idx = find_export(inst, (const char *)name.data, name.size);
  wasmtime_component_func_t func;
  int found =
      idx && wasmtime_component_instance_get_func(&inst->wasm.cinst, inst->wasm.ctx, idx, &func);
  if (idx) wasmtime_component_export_index_delete(idx);
  if (!found)
    return mk_name_error(out, "link", "unknown_export", "unknown export", name.data, name.size);

  wasmtime_component_func_type_t *ft = wasmtime_component_func_type(&func, inst->wasm.ctx);
  size_t np = wasmtime_component_func_type_param_count(ft);
  wasmtime_component_valtype_t rt;
  int has_result = wasmtime_component_func_type_result(ft, &rt);
  unsigned nargs;
  ERL_NIF_TERM result = 0;
  wasmtime_component_val_t *args = NULL;
  size_t built = 0;
  if (!enif_get_list_length(env, req->args, &nargs) || nargs != np) {
    result = arity_error(out, np, enif_make_copy(out, req->args));
    goto done;
  }
  /* A function whose parameters or result are streams or futures goes
   * through the streams call. Converting any other stream, future or
   * error-context result panics inside the C API: refuse by type, before the
   * call. */
  int streamed = 0;
  if (has_result) {
    wasmtime_component_valtype_t payload;
    int s = streams_available() ? cstream_type(&rt, &payload) : 0;
    if (s > 0) wasmtime_component_valtype_delete(&payload);
    if (s < 0 || (s == 0 && !ctype_crosses(&rt))) {
      result = mk_error_s(out, "link", "unsupported_type", NOT_CROSSING);
      goto done;
    }
    streamed = s > 0;
  }
  args = enif_alloc((np ? np : 1) * sizeof *args);
  ERL_NIF_TERM h, l = req->args;
  for (; built < np && enif_get_list_cell(env, l, &h, &l); built++) {
    const char *pn;
    size_t pl;
    wasmtime_component_valtype_t pt;
    wasmtime_component_func_type_param_nth(ft, built, &pn, &pl, &pt);
    wasmtime_component_valtype_t payload;
    int s = streams_available() ? cstream_type(&pt, &payload) : 0;
    const char *why = NOT_CROSSING;
    memset(&args[built], 0, sizeof args[built]);
    args[built].kind = WASMTIME_COMPONENT_BOOL;
    if (s > 0) {
      streamed = 1;
      why = term_to_cstream(env, inst, h, &pt, &payload, &args[built]);
      wasmtime_component_valtype_delete(&payload);
    } else if (s == 0) {
      why = term_to_cval(env, inst, h, &pt, &args[built]);
    }
    wasmtime_component_valtype_delete(&pt);
    if (why) {
      built++;
      result = mk_error_s(out, "link",
                          strcmp(why, NOT_CROSSING) ? "argument_type" : "unsupported_type", why);
      goto done;
    }
  }
  if ((result = component_arm(inst, req, out))) goto done;
  wasmtime_component_val_t res;
  memset(&res, 0, sizeof res);
  res.kind = WASMTIME_COMPONENT_BOOL;
  wasmtime_error_t *e;
  bool over_limit = false, stuck = false;
#if NIF_HAVE_ASYNC_API
  wasmtime_component_channel_t *channel = NULL;
  if (start)
    e = wasmtime_component_func_start_blocking(&func, inst->wasm.ctx, instance_channels(inst), args,
                                               np, &res, has_result ? 1 : 0, &channel, &stuck,
                                               inst->wasm.cancel);
  else if (streamed)
    e = wasmtime_component_func_call_streams_blocking(
        &func, inst->wasm.ctx, args, np, &res, has_result ? 1 : 0,
        inst->wasm.stream_limit < 0 ? SIZE_MAX : (size_t)inst->wasm.stream_limit, &over_limit,
        inst->wasm.cancel);
  else if (async_available())
    e = wasmtime_component_func_call_blocking(&func, inst->wasm.ctx, args, np, &res,
                                              has_result ? 1 : 0, inst->wasm.cancel);
  else
#endif
    e = wasmtime_component_func_call(&func, inst->wasm.ctx, args, np, &res, has_result ? 1 : 0);
  note_cancel(inst, e);
  /* a start dropped before the function had its result: no more guest code */
  if (stuck) inst->wasm.cancelled = 1;
  if (over_limit) {
    if (e) wasmtime_error_delete(e);
    result = mk_error_s(out, "exhaustion", "stream_limit",
                        "the result streams hold more than stream_limit bytes");
    goto answered;
  }
  result = outcome(inst, out, e, NULL, "call_failed");
  const ERL_NIF_TERM *rt2;
  int rar;
  if (enif_get_tuple(out, result, &rar, &rt2) && rar == 2 && enif_is_identical(rt2[0], atom_ok)) {
    /* the guest called exit(0): the program ended normally, no result */
    result = enif_make_tuple2(out, atom_ok, atom_undefined);
  } else if (enif_is_identical(result, atom_ok)) {
    /* a stream's or future's value converts without its type */
    ERL_NIF_TERM v = has_result ? cval_to_term(out, inst, &res,
                                               rt.kind == WASMTIME_COMPONENT_VALTYPE_STREAM ||
                                                       rt.kind == WASMTIME_COMPONENT_VALTYPE_FUTURE
                                                   ? NULL
                                                   : &rt)
                                : atom_undefined;
#if NIF_HAVE_ASYNC_API
    if (channel) {
      v = end_add(inst, out, channel, rt.kind == WASMTIME_COMPONENT_VALTYPE_FUTURE);
      channel = NULL;
    }
#endif
    e = wasmtime_component_func_post_return(&func, inst->wasm.ctx);
    result = e ? outcome(inst, out, e, NULL, "call_failed") : enif_make_tuple2(out, atom_ok, v);
  }
#if NIF_HAVE_ASYNC_API
  if (channel) wasmtime_component_channel_delete(channel);
#endif
answered:
  if (has_result) wasmtime_component_val_delete(&res);
done:
  for (size_t i = 0; i < built; i++) wasmtime_component_val_delete(&args[i]);
  enif_free(args);
  if (has_result) wasmtime_component_valtype_delete(&rt);
  wasmtime_component_func_type_delete(ft);
  return result;
}

/* Runs on the instance thread inside a component call: the same exchange
 * as a core import, with WIT values. The Erlang side answers {ok, Value}. */
static wasmtime_error_t *serve_host_call(void *envp, wasmtime_context_t *ctx,
                                         const wasmtime_component_func_type_t *ty,
                                         wasmtime_component_val_t *args, size_t nargs,
                                         wasmtime_component_val_t *results, size_t nresults,
                                         struct wasmtime_component_end_t **ends,
                                         struct wasmtime_component_channel_t **writer) {
  instance_t *inst = wasmtime_context_get_data(ctx);
  hostfn_t *fn = &inst->wasm.entry->hostfns[(uintptr_t)envp];
  const char *fail = NULL;
  ErlNifEnv *menv = enif_alloc_env();
  ERL_NIF_TERM list = enif_make_list(menv, 0);
  for (size_t i = nargs; i > 0; i--) {
    const char *pn;
    size_t pl;
    wasmtime_component_valtype_t pt;
    int has = wasmtime_component_func_type_param_nth(ty, i - 1, &pn, &pl, &pt);
    ERL_NIF_TERM arg;
#if NIF_HAVE_ASYNC_API
    if (ends && ends[i - 1]) {
      /* the host's end of it, which the fun is given */
      wasmtime_component_channel_t *channel = NULL;
      wasmtime_error_t *e =
          wasmtime_component_channel_from_end(ctx, instance_channels(inst), ends[i - 1], &channel);
      ends[i - 1] = NULL;
      if (e) {
        for (size_t k = 0; k + 1 < i; k++)
          if (ends[k]) wasmtime_component_end_delete(ends[k]);
        if (has) wasmtime_component_valtype_delete(&pt);
        enif_free_env(menv);
        return e;
      }
      arg = end_add(inst, menv, channel, has && pt.kind == WASMTIME_COMPONENT_VALTYPE_FUTURE);
    } else
#endif
      arg = cval_to_term(menv, inst, &args[i - 1], has ? &pt : NULL);
    list = enif_make_list_cell(menv, arg, list);
    if (has) wasmtime_component_valtype_delete(&pt);
  }
  ERL_NIF_TERM value;
  const char *why = NULL;
  enum host_status st = host_exchange(inst, fn, menv, list, &value, &fail);
  if (st == HOST_OK && nresults == 1) {
    wasmtime_component_valtype_t rt;
    if (wasmtime_component_func_type_result(ty, &rt)) {
#if NIF_HAVE_ASYNC_API
      if (writer && (rt.kind == WASMTIME_COMPONENT_VALTYPE_STREAM ||
                     rt.kind == WASMTIME_COMPONENT_VALTYPE_FUTURE))
        why = give_writer(inst, inst->host.reply_env, value, &rt, writer);
      else
#endif
        why = term_to_cval(inst->host.reply_env, inst, value, &rt, &results[0]);
      if (why) fail = "result_type";
      wasmtime_component_valtype_delete(&rt);
    }
  }
  pthread_mutex_unlock(&inst->mu);
  wasm_trap_t *trap = host_outcome(inst, fn, st, fail, why);
  if (!trap) return NULL;
  wasm_trap_delete(trap);
  return wasmtime_error_new("host error");
}

wasmtime_error_t *component_host_callback(void *envp, wasmtime_context_t *ctx,
                                          const wasmtime_component_func_type_t *ty,
                                          wasmtime_component_val_t *args, size_t nargs,
                                          wasmtime_component_val_t *results, size_t nresults) {
  return serve_host_call(envp, ctx, ty, args, nargs, results, nresults, NULL, NULL);
}

#if NIF_HAVE_ASYNC_API
static wasmtime_error_t *component_host_streams_callback(
    void *envp, wasmtime_context_t *ctx, const wasmtime_component_func_type_t *ty,
    wasmtime_component_val_t *args, size_t nargs, wasmtime_component_val_t *results,
    size_t nresults, wasmtime_component_end_t **ends, wasmtime_component_channel_t **writer) {
  return serve_host_call(envp, ctx, ty, args, nargs, results, nresults, ends, writer);
}
#endif

/* --------------------------------------------------- imports, exports */

/* [{Name, func | instance | module | resource | type | component}], with
 * each function of an interface listed again as "iface#func", the name
 * call/3 takes. */
static ERL_NIF_TERM item_kind(ErlNifEnv *env, wasmtime_component_item_kind_t k) {
  switch (k) {
  case WASMTIME_COMPONENT_ITEM_COMPONENT: return mk_atom(env, "component");
  case WASMTIME_COMPONENT_ITEM_COMPONENT_INSTANCE: return mk_atom(env, "instance");
  case WASMTIME_COMPONENT_ITEM_MODULE: return mk_atom(env, "module");
  case WASMTIME_COMPONENT_ITEM_COMPONENT_FUNC: return atom_func;
  case WASMTIME_COMPONENT_ITEM_RESOURCE: return mk_atom(env, "resource");
  case WASMTIME_COMPONENT_ITEM_CORE_FUNC: return mk_atom(env, "core_func");
  default: return mk_atom(env, "type");
  }
}

ERL_NIF_TERM component_items(ErlNifEnv *env, module_res_t *m, int exports) {
  wasm_engine_t *engine = m->engine->engine;
  wasmtime_component_type_t *ct = wasmtime_component_type(m->comp);
  size_t n = exports ? wasmtime_component_type_export_count(ct, engine)
                     : wasmtime_component_type_import_count(ct, engine);
  ERL_NIF_TERM list = enif_make_list(env, 0);
  for (size_t i = n; i > 0; i--) {
    const char *name;
    size_t len;
    wasmtime_component_item_t item;
    bool ok = exports ? export_nth(ct, engine, i - 1, &name, &len, &item)
                      : import_nth(ct, engine, i - 1, &name, &len, &item);
    if (!ok) continue;
    if (item.kind == WASMTIME_COMPONENT_ITEM_COMPONENT_INSTANCE) {
      const wasmtime_component_instance_type_t *it = item.of.component_instance;
      size_t nf = wasmtime_component_instance_type_export_count(it, engine);
      for (size_t j = nf; j > 0; j--) {
        const char *fname;
        size_t flen;
        wasmtime_component_item_t fitem;
        if (!instance_export_nth(it, engine, j - 1, &fname, &flen, &fitem)) continue;
        if (fitem.kind == WASMTIME_COMPONENT_ITEM_COMPONENT_FUNC) {
          ERL_NIF_TERM full;
          unsigned char *p = enif_make_new_binary(env, len + 1 + flen, &full);
          memcpy(p, name, len);
          p[len] = '#';
          memcpy(p + len + 1, fname, flen);
          list = enif_make_list_cell(env, enif_make_tuple2(env, full, atom_func), list);
        }
        wasmtime_component_item_delete(&fitem);
      }
    }
    list = enif_make_list_cell(
        env, enif_make_tuple2(env, mk_binary(env, name, len), item_kind(env, item.kind)), list);
    wasmtime_component_item_delete(&item);
  }
  wasmtime_component_type_delete(ct);
  return list;
}

/* Guard against deeply nested WIT types in untrusted component binaries. */
#define DESCRIBE_MAX_DEPTH 64

typedef struct {
  wasmtime_component_resource_type_t **items;
  size_t len, cap;
} res_map_t;

static void res_map_free(res_map_t *rm) {
  for (size_t i = 0; i < rm->len; i++) wasmtime_component_resource_type_delete(rm->items[i]);
  enif_free(rm->items);
}

static size_t res_map_index(res_map_t *rm, const wasmtime_component_resource_type_t *r) {
  for (size_t i = 0; i < rm->len; i++)
    if (wasmtime_component_resource_type_equal(rm->items[i], r)) return i;
  if (rm->len == rm->cap) {
    size_t ncap = rm->cap ? rm->cap * 2 : 8;
    wasmtime_component_resource_type_t **ni = enif_alloc(ncap * sizeof *ni);
    if (rm->len) memcpy(ni, rm->items, rm->len * sizeof *ni);
    enif_free(rm->items);
    rm->items = ni;
    rm->cap = ncap;
  }
  rm->items[rm->len] = wasmtime_component_resource_type_clone(r);
  return rm->len++;
}

static ERL_NIF_TERM valtype_term(ErlNifEnv *env, res_map_t *rm,
                                 const wasmtime_component_valtype_t *ty, int depth, int *too_deep) {
  if (depth > DESCRIBE_MAX_DEPTH) {
    *too_deep = 1;
    return atom_undefined;
  }
  switch (ty->kind) {
  case WASMTIME_COMPONENT_VALTYPE_BOOL: return enif_make_atom(env, "bool");
  case WASMTIME_COMPONENT_VALTYPE_S8: return enif_make_atom(env, "s8");
  case WASMTIME_COMPONENT_VALTYPE_S16: return enif_make_atom(env, "s16");
  case WASMTIME_COMPONENT_VALTYPE_S32: return enif_make_atom(env, "s32");
  case WASMTIME_COMPONENT_VALTYPE_S64: return enif_make_atom(env, "s64");
  case WASMTIME_COMPONENT_VALTYPE_U8: return enif_make_atom(env, "u8");
  case WASMTIME_COMPONENT_VALTYPE_U16: return enif_make_atom(env, "u16");
  case WASMTIME_COMPONENT_VALTYPE_U32: return enif_make_atom(env, "u32");
  case WASMTIME_COMPONENT_VALTYPE_U64: return enif_make_atom(env, "u64");
  case WASMTIME_COMPONENT_VALTYPE_F32: return enif_make_atom(env, "f32");
  case WASMTIME_COMPONENT_VALTYPE_F64: return enif_make_atom(env, "f64");
  case WASMTIME_COMPONENT_VALTYPE_CHAR: return enif_make_atom(env, "char");
  case WASMTIME_COMPONENT_VALTYPE_STRING: return enif_make_atom(env, "string");
  case WASMTIME_COMPONENT_VALTYPE_ERROR_CONTEXT: return enif_make_atom(env, "error_context");
  case WASMTIME_COMPONENT_VALTYPE_OWN:
    return enif_make_tuple2(env, enif_make_atom(env, "own"),
                            enif_make_uint64(env, res_map_index(rm, ty->of.own)));
  case WASMTIME_COMPONENT_VALTYPE_BORROW:
    return enif_make_tuple2(env, enif_make_atom(env, "borrow"),
                            enif_make_uint64(env, res_map_index(rm, ty->of.borrow)));
  case WASMTIME_COMPONENT_VALTYPE_LIST: {
    wasmtime_component_valtype_t sub;
    wasmtime_component_list_type_element(ty->of.list, &sub);
    ERL_NIF_TERM t = valtype_term(env, rm, &sub, depth + 1, too_deep);
    wasmtime_component_valtype_delete(&sub);
    return enif_make_tuple2(env, enif_make_atom(env, "list"), t);
  }
  case WASMTIME_COMPONENT_VALTYPE_OPTION: {
    wasmtime_component_valtype_t sub;
    wasmtime_component_option_type_ty(ty->of.option, &sub);
    ERL_NIF_TERM t = valtype_term(env, rm, &sub, depth + 1, too_deep);
    wasmtime_component_valtype_delete(&sub);
    return enif_make_tuple2(env, enif_make_atom(env, "option"), t);
  }
  case WASMTIME_COMPONENT_VALTYPE_RESULT: {
    wasmtime_component_valtype_t ok_t, err_t;
    ERL_NIF_TERM ok_term = atom_none, err_term = atom_none;
    if (wasmtime_component_result_type_ok(ty->of.result, &ok_t)) {
      ok_term = valtype_term(env, rm, &ok_t, depth + 1, too_deep);
      wasmtime_component_valtype_delete(&ok_t);
    }
    if (wasmtime_component_result_type_err(ty->of.result, &err_t)) {
      err_term = valtype_term(env, rm, &err_t, depth + 1, too_deep);
      wasmtime_component_valtype_delete(&err_t);
    }
    return enif_make_tuple3(env, enif_make_atom(env, "result"), ok_term, err_term);
  }
  case WASMTIME_COMPONENT_VALTYPE_RECORD: {
    size_t n = wasmtime_component_record_type_field_count(ty->of.record);
    ERL_NIF_TERM fields = enif_make_list(env, 0);
    for (size_t i = n; i > 0; i--) {
      const char *fn;
      size_t fl;
      wasmtime_component_valtype_t ft;
      if (!wasmtime_component_record_type_field_nth(ty->of.record, i - 1, &fn, &fl, &ft)) continue;
      ERL_NIF_TERM vt = valtype_term(env, rm, &ft, depth + 1, too_deep);
      wasmtime_component_valtype_delete(&ft);
      fields = enif_make_list_cell(env, enif_make_tuple2(env, mk_binary(env, fn, fl), vt), fields);
    }
    return enif_make_tuple2(env, enif_make_atom(env, "record"), fields);
  }
  case WASMTIME_COMPONENT_VALTYPE_TUPLE: {
    size_t n = wasmtime_component_tuple_type_types_count(ty->of.tuple);
    ERL_NIF_TERM elems = enif_make_list(env, 0);
    for (size_t i = n; i > 0; i--) {
      wasmtime_component_valtype_t et;
      if (!wasmtime_component_tuple_type_types_nth(ty->of.tuple, i - 1, &et)) continue;
      ERL_NIF_TERM vt = valtype_term(env, rm, &et, depth + 1, too_deep);
      wasmtime_component_valtype_delete(&et);
      elems = enif_make_list_cell(env, vt, elems);
    }
    return enif_make_tuple2(env, enif_make_atom(env, "tuple"), elems);
  }
  case WASMTIME_COMPONENT_VALTYPE_VARIANT: {
    size_t n = wasmtime_component_variant_type_case_count(ty->of.variant);
    ERL_NIF_TERM cases = enif_make_list(env, 0);
    for (size_t i = n; i > 0; i--) {
      const char *cn;
      size_t cl;
      bool has_p = false;
      wasmtime_component_valtype_t pt;
      if (!wasmtime_component_variant_type_case_nth(ty->of.variant, i - 1, &cn, &cl, &has_p, &pt))
        continue;
      ERL_NIF_TERM payload = atom_none;
      if (has_p) {
        payload = valtype_term(env, rm, &pt, depth + 1, too_deep);
        wasmtime_component_valtype_delete(&pt);
      }
      cases =
          enif_make_list_cell(env, enif_make_tuple2(env, mk_binary(env, cn, cl), payload), cases);
    }
    return enif_make_tuple2(env, enif_make_atom(env, "variant"), cases);
  }
  case WASMTIME_COMPONENT_VALTYPE_ENUM: {
    size_t n = wasmtime_component_enum_type_names_count(ty->of.enum_);
    ERL_NIF_TERM names = enif_make_list(env, 0);
    for (size_t i = n; i > 0; i--) {
      const char *en;
      size_t el;
      if (!wasmtime_component_enum_type_names_nth(ty->of.enum_, i - 1, &en, &el)) continue;
      names = enif_make_list_cell(env, mk_binary(env, en, el), names);
    }
    return enif_make_tuple2(env, enif_make_atom(env, "enum"), names);
  }
  case WASMTIME_COMPONENT_VALTYPE_FLAGS: {
    size_t n = wasmtime_component_flags_type_names_count(ty->of.flags);
    ERL_NIF_TERM names = enif_make_list(env, 0);
    for (size_t i = n; i > 0; i--) {
      const char *fn;
      size_t fl;
      if (!wasmtime_component_flags_type_names_nth(ty->of.flags, i - 1, &fn, &fl)) continue;
      names = enif_make_list_cell(env, mk_binary(env, fn, fl), names);
    }
    return enif_make_tuple2(env, enif_make_atom(env, "flags"), names);
  }
  case WASMTIME_COMPONENT_VALTYPE_FUTURE: {
    wasmtime_component_valtype_t sub;
    ERL_NIF_TERM inner = atom_none;
    if (wasmtime_component_future_type_ty(ty->of.future, &sub)) {
      inner = valtype_term(env, rm, &sub, depth + 1, too_deep);
      wasmtime_component_valtype_delete(&sub);
    }
    return enif_make_tuple2(env, enif_make_atom(env, "future"), inner);
  }
  case WASMTIME_COMPONENT_VALTYPE_STREAM: {
    wasmtime_component_valtype_t sub;
    ERL_NIF_TERM inner = atom_none;
    if (wasmtime_component_stream_type_ty(ty->of.stream, &sub)) {
      inner = valtype_term(env, rm, &sub, depth + 1, too_deep);
      wasmtime_component_valtype_delete(&sub);
    }
    return enif_make_tuple2(env, enif_make_atom(env, "stream"), inner);
  }
  case WASMTIME_COMPONENT_VALTYPE_MAP: {
    wasmtime_component_valtype_t kt, vt;
    wasmtime_component_map_type_key(ty->of.map, &kt);
    wasmtime_component_map_type_value(ty->of.map, &vt);
    ERL_NIF_TERM kterm = valtype_term(env, rm, &kt, depth + 1, too_deep);
    ERL_NIF_TERM vterm = valtype_term(env, rm, &vt, depth + 1, too_deep);
    wasmtime_component_valtype_delete(&kt);
    wasmtime_component_valtype_delete(&vt);
    return enif_make_tuple3(env, enif_make_atom(env, "map"), kterm, vterm);
  }
  default: return atom_undefined;
  }
}

static ERL_NIF_TERM functype_tuple(ErlNifEnv *env, res_map_t *rm,
                                   const wasmtime_component_func_type_t *ft, ERL_NIF_TERM iface,
                                   const char *fname, size_t flen, int *too_deep) {
  size_t np = wasmtime_component_func_type_param_count(ft);
  ERL_NIF_TERM params = enif_make_list(env, 0);
  for (size_t i = np; i > 0; i--) {
    const char *pn;
    size_t pl;
    wasmtime_component_valtype_t pt;
    if (!wasmtime_component_func_type_param_nth(ft, i - 1, &pn, &pl, &pt)) continue;
    ERL_NIF_TERM vt = valtype_term(env, rm, &pt, 0, too_deep);
    wasmtime_component_valtype_delete(&pt);
    params = enif_make_list_cell(env, enif_make_tuple2(env, mk_binary(env, pn, pl), vt), params);
  }
  wasmtime_component_valtype_t rt;
  ERL_NIF_TERM res = atom_none;
  if (wasmtime_component_func_type_result(ft, &rt)) {
    res = valtype_term(env, rm, &rt, 0, too_deep);
    wasmtime_component_valtype_delete(&rt);
  }
  ERL_NIF_TERM is_async = wasmtime_component_func_type_async(ft) ? atom_true : atom_false;
  return enif_make_tuple5(env, iface, mk_binary(env, fname, flen), params, res, is_async);
}

ERL_NIF_TERM component_describe(ErlNifEnv *env, module_res_t *m) {
  wasm_engine_t *engine = m->engine->engine;
  wasmtime_component_type_t *ct = wasmtime_component_type(m->comp);
  res_map_t rm = {NULL, 0, 0};
  int too_deep = 0;

  size_t ne = wasmtime_component_type_export_count(ct, engine);
  ERL_NIF_TERM exports = enif_make_list(env, 0);
  for (size_t i = ne; i > 0; i--) {
    const char *name;
    size_t len;
    wasmtime_component_item_t item;
    if (!export_nth(ct, engine, i - 1, &name, &len, &item)) continue;
    if (item.kind == WASMTIME_COMPONENT_ITEM_COMPONENT_FUNC) {
      ERL_NIF_TERM f =
          functype_tuple(env, &rm, item.of.component_func, atom_none, name, len, &too_deep);
      exports = enif_make_list_cell(env, f, exports);
    } else if (item.kind == WASMTIME_COMPONENT_ITEM_COMPONENT_INSTANCE) {
      ERL_NIF_TERM iface = mk_binary(env, name, len);
      const wasmtime_component_instance_type_t *it = item.of.component_instance;
      size_t nf = wasmtime_component_instance_type_export_count(it, engine);
      for (size_t j = nf; j > 0; j--) {
        const char *fname;
        size_t flen;
        wasmtime_component_item_t fitem;
        if (!instance_export_nth(it, engine, j - 1, &fname, &flen, &fitem)) continue;
        if (fitem.kind == WASMTIME_COMPONENT_ITEM_COMPONENT_FUNC) {
          ERL_NIF_TERM f =
              functype_tuple(env, &rm, fitem.of.component_func, iface, fname, flen, &too_deep);
          exports = enif_make_list_cell(env, f, exports);
        }
        wasmtime_component_item_delete(&fitem);
      }
    }
    wasmtime_component_item_delete(&item);
  }

  size_t ni = wasmtime_component_type_import_count(ct, engine);
  ERL_NIF_TERM imports = enif_make_list(env, 0);
  for (size_t i = ni; i > 0; i--) {
    const char *name;
    size_t len;
    wasmtime_component_item_t item;
    if (!import_nth(ct, engine, i - 1, &name, &len, &item)) continue;
    if (item.kind == WASMTIME_COMPONENT_ITEM_COMPONENT_FUNC) {
      ERL_NIF_TERM f =
          functype_tuple(env, &rm, item.of.component_func, atom_none, name, len, &too_deep);
      imports = enif_make_list_cell(
          env, enif_make_tuple3(env, atom_func, mk_binary(env, name, len), f), imports);
    } else if (item.kind == WASMTIME_COMPONENT_ITEM_COMPONENT_INSTANCE) {
      ERL_NIF_TERM iface = mk_binary(env, name, len);
      const wasmtime_component_instance_type_t *it = item.of.component_instance;
      size_t nf = wasmtime_component_instance_type_export_count(it, engine);
      ERL_NIF_TERM funcs = enif_make_list(env, 0);
      for (size_t j = nf; j > 0; j--) {
        const char *fname;
        size_t flen;
        wasmtime_component_item_t fitem;
        if (!instance_export_nth(it, engine, j - 1, &fname, &flen, &fitem)) continue;
        if (fitem.kind == WASMTIME_COMPONENT_ITEM_COMPONENT_FUNC) {
          ERL_NIF_TERM f =
              functype_tuple(env, &rm, fitem.of.component_func, iface, fname, flen, &too_deep);
          funcs = enif_make_list_cell(env, f, funcs);
        }
        wasmtime_component_item_delete(&fitem);
      }
      imports = enif_make_list_cell(
          env, enif_make_tuple3(env, enif_make_atom(env, "interface"), iface, funcs), imports);
    }
    wasmtime_component_item_delete(&item);
  }

  res_map_free(&rm);
  wasmtime_component_type_delete(ct);
  if (too_deep) return mk_error_s(env, "malformed", "type_too_deep", "component type is too deep");
  return enif_make_tuple2(env, atom_ok, enif_make_tuple2(env, exports, imports));
}

#endif
