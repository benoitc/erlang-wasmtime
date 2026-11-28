/*
 * nif_channel.c: The host's ends of a component's result streams and
 * futures, read while the guest writes them, and the requests on them. All of
 * it runs on the instance thread, which owns the table of ends.
 * docs/design.md, "Components".
 */
#include "nif.h"

#ifdef WASMTIME_FEATURE_COMPONENT_MODEL

#if NIF_HAVE_ASYNC_API

static void end_remove(instance_t *inst, uint32_t i) {
  wasmtime_component_channel_delete(inst->wasm.ends[i].channel);
  inst->wasm.ends[i] = inst->wasm.ends[--inst->wasm.nends];
}

void ends_free(instance_t *inst) {
  while (inst->wasm.nends) end_remove(inst, 0);
  enif_free(inst->wasm.ends);
  inst->wasm.ends = NULL;
  inst->wasm.capends = 0;
  if (inst->wasm.channels) wasmtime_component_channels_delete(inst->wasm.channels);
  inst->wasm.channels = NULL;
}

wasmtime_component_channels_t *instance_channels(instance_t *inst) {
  if (!inst->wasm.channels) inst->wasm.channels = wasmtime_component_channels_new();
  return inst->wasm.channels;
}

/* {wasmtime_end, Id, stream | future}: the end now belongs to the table. Ids
 * are never reused, so a stale one names nothing. */
ERL_NIF_TERM end_add(instance_t *inst, ErlNifEnv *out, wasmtime_component_channel_t *channel,
                     int is_future) {
  if (inst->wasm.nends == inst->wasm.capends) {
    inst->wasm.capends = inst->wasm.capends ? inst->wasm.capends * 2 : 4;
    inst->wasm.ends = enif_realloc(inst->wasm.ends, inst->wasm.capends * sizeof *inst->wasm.ends);
  }
  end_t *end = &inst->wasm.ends[inst->wasm.nends++];
  end->id = ++inst->wasm.last_end;
  end->channel = channel;
  end->is_future = is_future;
  return enif_make_tuple3(out, mk_atom(out, "wasmtime_end"), enif_make_uint64(out, end->id),
                          mk_atom(out, is_future ? "future" : "stream"));
}

static int end_find(instance_t *inst, ErlNifEnv *env, ERL_NIF_TERM id, uint32_t *at) {
  ErlNifUInt64 n;
  if (!enif_get_uint64(env, id, &n)) return 0;
  for (uint32_t i = 0; i < inst->wasm.nends; i++)
    if (inst->wasm.ends[i].id == n) {
      *at = i;
      return 1;
    }
  return 0;
}

static ERL_NIF_TERM answer(ErlNifEnv *out, const char *what) {
  return enif_make_tuple2(out, atom_ok, mk_atom(out, what));
}

/* {read, Id, Max, TimeoutMs}: take what the end holds, running the guest
 * until it holds something. {ok, {data, Value} | eof | timeout | idle |
 * unknown_end}; a negative TimeoutMs is no timeout. */
static ERL_NIF_TERM read_end(instance_t *inst, req_t *req, const ERL_NIF_TERM *args,
                             ErlNifEnv *out) {
  ErlNifEnv *env = req->env;
  ErlNifUInt64 max;
  ErlNifSInt64 timeout;
  uint32_t at;
  if (!enif_get_uint64(env, args[1], &max) || max == 0 || !enif_get_int64(env, args[2], &timeout))
    return mk_error_s(out, "link", "badarg", "a read takes a positive count and a timeout");
  if (!end_find(inst, env, args[0], &at)) return answer(out, "unknown_end");
  end_t *end = &inst->wasm.ends[at];
  wasmtime_component_val_t v;
  memset(&v, 0, sizeof v);
  v.kind = WASMTIME_COMPONENT_BOOL;
  uint8_t state = wasmtime_component_channel_take(end->channel, end->is_future, (size_t)max, &v);
  if (state == WASMTIME_CHANNEL_EMPTY) {
    ERL_NIF_TERM err = component_arm(inst, req, out);
    if (err) return err;
    const wasmtime_component_channel_t *waited = end->channel;
    uint8_t outcome_ = WASMTIME_CHANNELS_IDLE;
    size_t index = 0;
    wasmtime_error_t *e =
        wasmtime_component_channels_wait_blocking(inst->wasm.ctx, inst->wasm.channels, &waited, 1,
                                                  timeout, &outcome_, &index, inst->wasm.cancel);
    note_cancel(inst, e);
    ERL_NIF_TERM r = outcome(inst, out, e, NULL, "call_failed");
    if (!enif_is_identical(r, atom_ok)) {
      /* an exit(0) while writing ends the program, and the stream with it */
      const ERL_NIF_TERM *t;
      int arity;
      if (enif_get_tuple(out, r, &arity, &t) && arity == 2 && enif_is_identical(t[0], atom_ok))
        return answer(out, "eof");
      return r;
    }
    if (outcome_ == WASMTIME_CHANNELS_TIMEOUT) return answer(out, "timeout");
    if (outcome_ == WASMTIME_CHANNELS_IDLE) return answer(out, "idle");
    state = wasmtime_component_channel_take(end->channel, end->is_future, (size_t)max, &v);
  }
  if (state == WASMTIME_CHANNEL_END) {
    end_remove(inst, at);
    return answer(out, "eof");
  }
  if (state == WASMTIME_CHANNEL_EMPTY) return answer(out, "idle");
  /* a stream's or future's content converts without its type */
  ERL_NIF_TERM data = cval_to_term(out, inst, &v, NULL);
  wasmtime_component_val_delete(&v);
  /* a future holds one value: the end is spent */
  if (end->is_future) end_remove(inst, at);
  return enif_make_tuple2(out, atom_ok, enif_make_tuple2(out, mk_atom(out, "data"), data));
}

/* The requests on an end: {read, ...} and {close, Id}. 0 for any other
 * request name. */
ERL_NIF_TERM end_request(instance_t *inst, req_t *req, const ERL_NIF_TERM *name, int arity,
                         ErlNifEnv *out) {
  ErlNifEnv *env = req->env;
  if (arity == 4 && enif_is_identical(name[0], mk_atom(env, "read")))
    return read_end(inst, req, name + 1, out);
  if (arity == 2 && enif_is_identical(name[0], mk_atom(env, "close"))) {
    uint32_t at;
    if (end_find(inst, env, name[1], &at)) end_remove(inst, at);
    return enif_make_tuple2(out, atom_ok, atom_undefined);
  }
  return 0;
}

#endif
#endif
