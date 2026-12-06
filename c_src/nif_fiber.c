/*
 * nif_fiber.c: Cooperative core-module fibers on one Wasmtime store.
 *
 * A core export starts on a Wasmtime StoreFiber (`start_fiber/3,4`). Inside a
 * raw host function, returning `{suspend, Payload}` suspends the fiber and
 * returns `{suspended, FiberId, Payload}` to Erlang while leaving the store
 * idle for memory access, other fibers, or `resume_fiber/3,4`. `drop_fiber/2`
 * and instance teardown unwind parked fibers cleanly via `StoreFiber::dispose`.
 *
 * Runs on the instance worker thread.
 */
#include "nif.h"

int fibers_available(void) {
  return wasmtime_core_fiber_start != NULL;
}

static void fiber_meta_free_all(instance_t *inst) {
  while (inst->fiber.live) {
    fiber_meta_t *fm = inst->fiber.live;
    inst->fiber.live = fm->next;
    enif_free(fm);
  }
}

static fiber_meta_t *fiber_meta_find(instance_t *inst, uint64_t id) {
  for (fiber_meta_t *fm = inst->fiber.live; fm; fm = fm->next)
    if (fm->id == id) return fm;
  return NULL;
}

static fiber_meta_t *fiber_meta_take(instance_t *inst, uint64_t id) {
  fiber_meta_t **pp = &inst->fiber.live;
  while (*pp) {
    if ((*pp)->id == id) {
      fiber_meta_t *fm = *pp;
      *pp = fm->next;
      fm->next = NULL;
      return fm;
    }
    pp = &(*pp)->next;
  }
  return NULL;
}

/* Unwind and free every suspended fiber before deleting the store. */
void fibers_free(instance_t *inst) {
  if (inst->wasm.ctx && fibers_available()) wasmtime_core_fiber_drop_all(inst->wasm.ctx);
  fiber_meta_free_all(inst);
}

static ERL_NIF_TERM raw_results_term(ErlNifEnv *out, const uint8_t *kinds, size_t nresults,
                                     const wasmtime_val_raw_t *vals) {
  ERL_NIF_TERM list = enif_make_list(out, 0);
  for (size_t i = nresults; i > 0; i--)
    list = enif_make_list_cell(out, raw_to_term(out, kinds[i - 1], &vals[i - 1]), list);
  return enif_make_tuple2(out, atom_ok, list);
}

static ERL_NIF_TERM suspended_term(instance_t *inst, ErlNifEnv *out, uint64_t fiber_id) {
  return enif_make_tuple3(out, mk_atom(out, "suspended"), enif_make_uint64(out, fiber_id),
                          enif_make_copy(out, inst->fiber.yield_val));
}

static ERL_NIF_TERM apply_call_fuel(instance_t *inst, ErlNifEnv *env, ERL_NIF_TERM fuel_term,
                                    ErlNifEnv *out) {
  ErlNifUInt64 fuel;
  if (fuel_of(env, fuel_term, inst->wasm.mod->engine, &fuel)) {
    wasmtime_error_t *fe = wasmtime_context_set_fuel(inst->wasm.ctx, fuel);
    if (fe) {
      wasmtime_error_delete(fe);
      return mk_error_s(
          out, "link", "fuel_disabled",
          "the module was not compiled with fuel metering: compile with fuel => true");
    }
  }
  wasmtime_context_set_epoch_deadline(inst->wasm.ctx, 1);
  return 0;
}

static ERL_NIF_TERM do_fiber_start(instance_t *inst, req_t *req, ERL_NIF_TERM name_term,
                                   ErlNifEnv *out) {
  ErlNifEnv *env = req->env;
  ErlNifBinary name;
  wasmtime_func_t func;
  ref_t *r;
  if (enif_get_resource(env, name_term, ref_type, (void **)&r)) {
    if (r->inst != inst) return conv_error(out, "wrong_instance", "badarg");
    if (r->kind != REF_FUNC) return mk_error_s(out, "link", "badarg", "not a funcref");
    func = r->of.func;
  } else {
    if (!enif_inspect_iolist_as_binary(env, name_term, &name))
      return mk_error_s(out, "link", "badarg", "export name must be a binary");
    wasmtime_extern_t ext;
    if (!wasmtime_instance_export_get(inst->wasm.ctx, &inst->wasm.instance, (const char *)name.data,
                                      name.size, &ext))
      return mk_name_error(out, "link", "unknown_export", "unknown export", name.data, name.size);
    if (ext.kind != WASMTIME_EXTERN_FUNC)
      return mk_name_error(out, "link", "not_a_function", "export is not a function", name.data,
                           name.size);
    func = ext.of.func;
  }

  wasm_functype_t *ft = wasmtime_func_type(inst->wasm.ctx, &func);
  const wasm_valtype_vec_t *ps = wasm_functype_params(ft), *rs = wasm_functype_results(ft);
  ERL_NIF_TERM result;
  unsigned nargs;
  if (!enif_get_list_length(env, req->args, &nargs) || nargs != ps->size) {
    result = arity_error(out, ps->size, enif_make_copy(out, req->args));
    goto done;
  }
  if (ps->size > MAX_VALS || rs->size > MAX_VALS) {
    result = mk_error_s(out, "link", "unsupported_type", "too many parameters or results");
    goto done;
  }
  shape_t sh = shape_of(ft);
  if (sh.refs || sh.exn) {
    result = mk_error_s(out, "link", "unsupported_type",
                        "fiber entry points do not support reference types");
    goto done;
  }

  wasmtime_val_raw_t vals[MAX_VALS];
  ERL_NIF_TERM l = req->args, h;
  for (size_t i = 0; enif_get_list_cell(env, l, &h, &l); i++) {
    if (!term_to_raw(env, h, kind_of(ps->data[i]), &vals[i])) {
      result =
          mk_error_s(out, "link", "argument_type", "argument is not a value of the declared type");
      goto done;
    }
  }
  uint8_t result_kinds[MAX_VALS];
  for (size_t i = 0; i < rs->size; i++) result_kinds[i] = kind_of(rs->data[i]);

  if ((result = apply_call_fuel(inst, env, req->opts, out))) goto done;

  uint64_t fiber_id = 0;
  uint8_t status = WASMTIME_FIBER_DONE;
  wasm_trap_t *trap = NULL;
  size_t nvals = ps->size > rs->size ? ps->size : rs->size;

  inst->fiber.active = 1;
  wasmtime_error_t *e =
      wasmtime_core_fiber_start(inst->wasm.ctx, &func, vals, nvals, &fiber_id, &status, &trap);
  inst->fiber.active = 0;

  if (status == WASMTIME_FIBER_SUSPENDED && !e && !trap) {
    fiber_meta_t *fm = enif_alloc(sizeof *fm);
    fm->id = fiber_id;
    fm->nresults = rs->size;
    memcpy(fm->result_kinds, result_kinds, rs->size);
    fm->next = inst->fiber.live;
    inst->fiber.live = fm;
    result = suspended_term(inst, out, fiber_id);
  } else {
    result = outcome(inst, out, e, trap, "call_failed");
    if (enif_is_identical(result, atom_ok))
      result = raw_results_term(out, result_kinds, rs->size, vals);
  }
done:
  wasm_functype_delete(ft);
  return result;
}

static ERL_NIF_TERM do_fiber_resume(instance_t *inst, req_t *req, ERL_NIF_TERM id_term,
                                    ErlNifEnv *out) {
  ErlNifEnv *env = req->env;
  ErlNifUInt64 fiber_id;
  if (!enif_get_uint64(env, id_term, &fiber_id))
    return mk_error_s(out, "link", "bad_fiber", "invalid fiber handle");
  fiber_meta_t *fm = fiber_meta_find(inst, fiber_id);
  if (!fm) return mk_error_s(out, "link", "bad_fiber", "unknown or finished fiber");

  ERL_NIF_TERM reply, tail;
  if (!enif_get_list_cell(env, req->args, &reply, &tail) || !enif_is_empty_list(env, tail))
    return mk_error_s(out, "link", "badarg", "resume_fiber expects one reply");

  ERL_NIF_TERM ferr = apply_call_fuel(inst, env, req->opts, out);
  if (ferr) return ferr;

  enif_clear_env(inst->fiber.reply_env);
  inst->fiber.reply = enif_make_copy(inst->fiber.reply_env, reply);

  wasmtime_val_raw_t vals[MAX_VALS];
  uint8_t status = WASMTIME_FIBER_DONE;
  wasm_trap_t *trap = NULL;

  inst->fiber.active = 1;
  wasmtime_error_t *e =
      wasmtime_core_fiber_resume(inst->wasm.ctx, fiber_id, vals, fm->nresults, &status, &trap);
  inst->fiber.active = 0;

  if (status == WASMTIME_FIBER_SUSPENDED && !e && !trap) return suspended_term(inst, out, fiber_id);

  fiber_meta_t *done = fiber_meta_take(inst, fiber_id);
  ERL_NIF_TERM result = outcome(inst, out, e, trap, "call_failed");
  if (enif_is_identical(result, atom_ok) && done)
    result = raw_results_term(out, done->result_kinds, done->nresults, vals);
  enif_free(done);
  return result;
}

static ERL_NIF_TERM do_fiber_drop(instance_t *inst, req_t *req, ERL_NIF_TERM id_term,
                                  ErlNifEnv *out) {
  ErlNifUInt64 fiber_id;
  if (!enif_get_uint64(req->env, id_term, &fiber_id))
    return mk_error_s(out, "link", "bad_fiber", "invalid fiber handle");
  fiber_meta_t *fm = fiber_meta_take(inst, fiber_id);
  if (!fm) return mk_error_s(out, "link", "bad_fiber", "unknown or finished fiber");
  enif_free(fm);
  wasmtime_core_fiber_drop(inst->wasm.ctx, fiber_id);
  return atom_ok;
}

ERL_NIF_TERM do_fiber_request(instance_t *inst, req_t *req, ErlNifEnv *out) {
  if (!fibers_available())
    return mk_error_s(out, "link", "unavailable",
                      "this library does not support cooperative core fibers");
  const ERL_NIF_TERM *tup;
  int arity;
  if (!enif_get_tuple(req->env, req->name, &arity, &tup) || arity != 2)
    return mk_error_s(out, "link", "badarg", "malformed fiber request");
  if (enif_is_identical(tup[0], mk_atom(req->env, "fiber_start")))
    return do_fiber_start(inst, req, tup[1], out);
  if (enif_is_identical(tup[0], mk_atom(req->env, "fiber_resume")))
    return do_fiber_resume(inst, req, tup[1], out);
  if (enif_is_identical(tup[0], mk_atom(req->env, "fiber_drop")))
    return do_fiber_drop(inst, req, tup[1], out);
  return mk_error_s(out, "link", "badarg", "unknown fiber request");
}
