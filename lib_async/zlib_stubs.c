#include <limits.h>
#include <string.h>
#include <zlib.h>

#include <caml/alloc.h>
#include <caml/bigarray.h>
#include <caml/custom.h>
#include <caml/fail.h>
#include <caml/memory.h>
#include <caml/mlvalues.h>

/* Direct binding to libz for RFC 7692 permessage-deflate. Owns its own
   z_stream custom block with accurate off-heap memory accounting, avoiding
   any dependency on camlzip's internal representation. */

typedef struct {
  z_streamp zs;
  int active;
  int is_deflate;
} fastws_zstream;

#define Zs_val(v) ((fastws_zstream *)Data_custom_val(v))

static void fastws_zstream_release(fastws_zstream *s) {
  if (s->zs != NULL) {
    if (s->active) {
      if (s->is_deflate)
        deflateEnd(s->zs);
      else
        inflateEnd(s->zs);
      s->active = 0;
    }
    caml_stat_free(s->zs);
    s->zs = NULL;
  }
}

static void fastws_zstream_finalize(value v) {
  fastws_zstream_release(Zs_val(v));
}

static struct custom_operations fastws_zstream_ops = {
  "fastws.zstream",
  fastws_zstream_finalize,
  custom_compare_default,
  custom_hash_default,
  custom_serialize_default,
  custom_deserialize_default,
  custom_compare_ext_default,
  custom_fixed_length_default
};

CAMLprim value fastws_zlib_inflate_init(value unit) {
  CAMLparam1(unit);
  CAMLlocal1(v);
  /* Raw inflate allocates ~44 KiB (internal state + 32 KiB sliding window). */
  v = caml_alloc_custom_mem(&fastws_zstream_ops, sizeof(fastws_zstream), 44 * 1024);
  fastws_zstream *s = Zs_val(v);
  s->zs = NULL;
  s->active = 0;
  s->is_deflate = 0;
  z_streamp zs = (z_streamp)caml_stat_alloc(sizeof(z_stream));
  memset(zs, 0, sizeof(*zs));
  int rc = inflateInit2(zs, -15);
  if (rc != Z_OK) {
    const char *msg = zs->msg ? zs->msg : "zlib inflateInit2 failed";
    char buf[128];
    strncpy(buf, msg, sizeof(buf) - 1);
    buf[sizeof(buf) - 1] = '\0';
    caml_stat_free(zs);
    caml_failwith(buf);
  }
  s->zs = zs;
  s->active = 1;
  CAMLreturn(v);
}

CAMLprim value fastws_zlib_deflate_init(value level, value window_bits) {
  CAMLparam2(level, window_bits);
  CAMLlocal1(v);
  int wb = Int_val(window_bits);
  if (wb < 9 || wb > 15)
    caml_invalid_argument("fastws_zlib_deflate_init: invalid window_bits");
  /* Raw deflate with memLevel=8 allocates roughly 4 * 2^wb + 64 KiB. */
  mlsize_t mem = ((mlsize_t)1 << (wb + 2)) + 65536;
  v = caml_alloc_custom_mem(&fastws_zstream_ops, sizeof(fastws_zstream), mem);
  fastws_zstream *s = Zs_val(v);
  s->zs = NULL;
  s->active = 0;
  s->is_deflate = 1;
  z_streamp zs = (z_streamp)caml_stat_alloc(sizeof(z_stream));
  memset(zs, 0, sizeof(*zs));
  int rc = deflateInit2(zs, Int_val(level), Z_DEFLATED, -wb, 8,
                        Z_DEFAULT_STRATEGY);
  if (rc != Z_OK) {
    const char *msg = zs->msg ? zs->msg : "zlib deflateInit2 failed";
    char buf[128];
    strncpy(buf, msg, sizeof(buf) - 1);
    buf[sizeof(buf) - 1] = '\0';
    caml_stat_free(zs);
    caml_failwith(buf);
  }
  s->zs = zs;
  s->active = 1;
  CAMLreturn(v);
}

CAMLprim value fastws_zlib_close(value v) {
  fastws_zstream_release(Zs_val(v));
  return Val_unit;
}

CAMLprim value fastws_zlib_inflate_reset(value v) {
  fastws_zstream *s = Zs_val(v);
  if (!s->active || s->is_deflate || s->zs == NULL)
    caml_failwith("zlib inflate stream is closed");
  if (inflateReset(s->zs) != Z_OK)
    caml_failwith("zlib inflateReset failed");
  return Val_unit;
}

/* Whether inflate() stopped right behind a block: bit 7 of [data_type] says so,
   and the low six count the bits of the last byte it has not used. */
static inline int is_between_blocks_raw(const z_stream *zs) {
  int state = zs->data_type;
  return (state & 128) != 0 && (state & 63) == 0;
}

CAMLprim value fastws_zlib_is_between_blocks(value v) {
  fastws_zstream *s = Zs_val(v);
  if (!s->active || s->is_deflate || s->zs == NULL)
    return Val_false;
  return Val_bool(is_between_blocks_raw(s->zs));
}

/* Core inflate step. Handles consecutive BFINAL blocks via inflateResetKeep
   (RFC 7692, section 7.2.3.4) inside C.
   Returns: 0 = Z_OK, 1 = Z_STREAM_END (final block ended), 2 = Z_BUF_ERROR,
   -1 = corrupt / stream error. */
static int inflate_step_raw(
    fastws_zstream *s,
    const unsigned char *src, size_t src_len,
    unsigned char *dst, size_t dst_len,
    size_t *out_used, size_t *out_produced)
{
  if (!s->active || s->is_deflate || s->zs == NULL) return -1;
  z_streamp zs = s->zs;
  size_t total_used = 0;
  size_t total_produced = 0;
  int last_ended = 0;

  for (;;) {
    size_t rem_in = src_len - total_used;
    size_t rem_out = dst_len - total_produced;
    uInt in_chunk = rem_in > (size_t)UINT_MAX ? UINT_MAX : (uInt)rem_in;
    uInt out_chunk = rem_out > (size_t)UINT_MAX ? UINT_MAX : (uInt)rem_out;

    zs->next_in = (Bytef *)(src + total_used);
    zs->avail_in = in_chunk;
    zs->next_out = (Bytef *)(dst + total_produced);
    zs->avail_out = out_chunk;

    int rc = inflate(zs, Z_SYNC_FLUSH);
    size_t used = (size_t)(in_chunk - zs->avail_in);
    size_t produced = (size_t)(out_chunk - zs->avail_out);
    total_used += used;
    total_produced += produced;

    zs->next_in = Z_NULL;
    zs->next_out = Z_NULL;

    if (rc == Z_STREAM_END) {
      if (inflateResetKeep(zs) != Z_OK) {
        *out_used = total_used;
        *out_produced = total_produced;
        return -1;
      }
      last_ended = 1;
      if (total_used < src_len && total_produced < dst_len)
        continue;
      *out_used = total_used;
      *out_produced = total_produced;
      return 1;
    }
    if (rc == Z_OK) {
      *out_used = total_used;
      *out_produced = total_produced;
      return 0;
    }
    if (rc == Z_BUF_ERROR) {
      *out_used = total_used;
      *out_produced = total_produced;
      return last_ended ? 1 : 2;
    }
    *out_used = total_used;
    *out_produced = total_produced;
    return -1;
  }
}

static const unsigned char flush_marker[4] = { 0x00, 0x00, 0xff, 0xff };

/* Try to inflate a whole RFC 7692 message (input + sync flush marker + block
   boundary check + optional inflateReset) in one C call.
   Returns:
     4 = complete message decoded into dst[0..produced) (and reset if requested)
     0 = partial (dst filled or more input remains; caller continues with step)
     1 = input ended on BFINAL with dst full (caller checks max_size / loops)
     2 = stalled (Z_BUF_ERROR on input before completion)
    -1 = corrupt deflate data
    -2 = block cut short (not between blocks after flush marker) */
static int inflate_one_shot_raw(
    fastws_zstream *s,
    const unsigned char *src, size_t src_len,
    unsigned char *dst, size_t dst_len,
    int reset_inflate,
    size_t *out_used, size_t *out_produced)
{
  size_t u1 = 0, p1 = 0;
  int rc1 = inflate_step_raw(s, src, src_len, dst, dst_len, &u1, &p1);
  if (rc1 < 0) {
    *out_used = u1;
    *out_produced = p1;
    return -1;
  }
  /* If input remains or output filled (not ending on BFINAL), let caller grow
     output / check max_size / validate UTF-8 incrementally. */
  if (u1 < src_len || (p1 == dst_len && rc1 != 1)) {
    *out_used = u1;
    *out_produced = p1;
    return rc1 == 2 && u1 == 0 && p1 == 0 ? 2 : 0;
  }
  if (rc1 == 1) {
    /* Message ended cleanly on a final block. */
    if (reset_inflate && inflateReset(s->zs) != Z_OK) return -1;
    *out_used = u1;
    *out_produced = p1;
    return 4;
  }
  /* All of [src] consumed with room left in [dst]: feed the 4-byte marker. */
  size_t u2 = 0, p2 = 0;
  int rc2 = inflate_step_raw(s, flush_marker, 4, dst + p1, dst_len - p1, &u2, &p2);
  if (rc2 < 0) {
    *out_used = u1;
    *out_produced = p1 + p2;
    return -1;
  }
  if (u2 < 4 || (p1 + p2 == dst_len && rc2 != 1)) {
    /* Rare: the 4-byte flush marker itself filled [dst]. Tell caller input is
       consumed, with [u2] bytes of flush marker already consumed. */
    *out_used = u1 + u2; /* caller knows u1 == src_len so marker_pos = out_used - src_len */
    *out_produced = p1 + p2;
    return 3;
  }
  int is_whole = (rc2 == 1) || is_between_blocks_raw(s->zs);
  if (!is_whole) {
    *out_used = u1;
    *out_produced = p1 + p2;
    return -2;
  }
  if (reset_inflate && inflateReset(s->zs) != Z_OK) return -1;
  *out_used = u1;
  *out_produced = p1 + p2;
  return 4;
}

static int deflate_step_raw(
    fastws_zstream *s,
    const unsigned char *src, size_t src_len,
    unsigned char *dst, size_t dst_len,
    int reset_deflate,
    size_t *out_used, size_t *out_produced)
{
  if (!s->active || !s->is_deflate || s->zs == NULL) return -1;
  z_streamp zs = s->zs;
  uInt in_chunk = src_len > (size_t)UINT_MAX ? UINT_MAX : (uInt)src_len;
  uInt out_chunk = dst_len > (size_t)UINT_MAX ? UINT_MAX : (uInt)dst_len;

  zs->next_in = (Bytef *)src;
  zs->avail_in = in_chunk;
  zs->next_out = (Bytef *)dst;
  zs->avail_out = out_chunk;

  int rc = deflate(zs, Z_SYNC_FLUSH);
  size_t used = (size_t)(in_chunk - zs->avail_in);
  size_t produced = (size_t)(out_chunk - zs->avail_out);
  zs->next_in = Z_NULL;
  zs->next_out = Z_NULL;

  *out_used = used;
  *out_produced = produced;

  if (rc == Z_OK) {
    if (used == src_len && produced < dst_len) {
      if (reset_deflate && deflateReset(zs) != Z_OK) return -1;
      return 1; /* complete */
    }
    return 0; /* more room needed */
  }
  if (rc == Z_BUF_ERROR) return 0;
  return -1;
}

/* [@@noalloc] native stubs: write [used; produced] as immediate ints into
   a caller-owned 2-element [int array] and return status as immediate int. */

CAMLprim value fastws_zlib_inflate_str_to_bytes(
    value v_stream, value v_src, value v_src_pos, value v_src_len,
    value v_dst, value v_dst_pos, value v_dst_len, value v_counts)
{
  size_t used = 0, produced = 0;
  int rc = inflate_step_raw(
      Zs_val(v_stream),
      (const unsigned char *)String_val(v_src) + Long_val(v_src_pos),
      (size_t)Long_val(v_src_len),
      (unsigned char *)Bytes_val(v_dst) + Long_val(v_dst_pos),
      (size_t)Long_val(v_dst_len),
      &used, &produced);
  Field(v_counts, 0) = Val_long(used);
  Field(v_counts, 1) = Val_long(produced);
  return Val_int(rc);
}

CAMLprim value fastws_zlib_inflate_str_to_bytes_bc(value *argv, int argn) {
  (void)argn;
  return fastws_zlib_inflate_str_to_bytes(
      argv[0], argv[1], argv[2], argv[3], argv[4], argv[5], argv[6], argv[7]);
}

CAMLprim value fastws_zlib_inflate_oneshot_str_to_bytes(
    value v_stream, value v_src, value v_src_pos, value v_src_len,
    value v_dst, value v_dst_pos, value v_dst_len,
    value v_reset, value v_counts)
{
  size_t used = 0, produced = 0;
  int rc = inflate_one_shot_raw(
      Zs_val(v_stream),
      (const unsigned char *)String_val(v_src) + Long_val(v_src_pos),
      (size_t)Long_val(v_src_len),
      (unsigned char *)Bytes_val(v_dst) + Long_val(v_dst_pos),
      (size_t)Long_val(v_dst_len),
      Bool_val(v_reset),
      &used, &produced);
  Field(v_counts, 0) = Val_long(used);
  Field(v_counts, 1) = Val_long(produced);
  return Val_int(rc);
}

CAMLprim value fastws_zlib_inflate_oneshot_str_to_bytes_bc(value *argv, int argn) {
  (void)argn;
  return fastws_zlib_inflate_oneshot_str_to_bytes(
      argv[0], argv[1], argv[2], argv[3], argv[4], argv[5], argv[6], argv[7], argv[8]);
}

CAMLprim value fastws_zlib_inflate_bs_to_bytes(
    value v_stream, value v_src, value v_src_pos, value v_src_len,
    value v_dst, value v_dst_pos, value v_dst_len, value v_counts)
{
  size_t used = 0, produced = 0;
  int rc = inflate_step_raw(
      Zs_val(v_stream),
      (const unsigned char *)Caml_ba_data_val(v_src) + Long_val(v_src_pos),
      (size_t)Long_val(v_src_len),
      (unsigned char *)Bytes_val(v_dst) + Long_val(v_dst_pos),
      (size_t)Long_val(v_dst_len),
      &used, &produced);
  Field(v_counts, 0) = Val_long(used);
  Field(v_counts, 1) = Val_long(produced);
  return Val_int(rc);
}

CAMLprim value fastws_zlib_inflate_bs_to_bytes_bc(value *argv, int argn) {
  (void)argn;
  return fastws_zlib_inflate_bs_to_bytes(
      argv[0], argv[1], argv[2], argv[3], argv[4], argv[5], argv[6], argv[7]);
}

CAMLprim value fastws_zlib_inflate_oneshot_bs_to_bytes(
    value v_stream, value v_src, value v_src_pos, value v_src_len,
    value v_dst, value v_dst_pos, value v_dst_len,
    value v_reset, value v_counts)
{
  size_t used = 0, produced = 0;
  int rc = inflate_one_shot_raw(
      Zs_val(v_stream),
      (const unsigned char *)Caml_ba_data_val(v_src) + Long_val(v_src_pos),
      (size_t)Long_val(v_src_len),
      (unsigned char *)Bytes_val(v_dst) + Long_val(v_dst_pos),
      (size_t)Long_val(v_dst_len),
      Bool_val(v_reset),
      &used, &produced);
  Field(v_counts, 0) = Val_long(used);
  Field(v_counts, 1) = Val_long(produced);
  return Val_int(rc);
}

CAMLprim value fastws_zlib_inflate_oneshot_bs_to_bytes_bc(value *argv, int argn) {
  (void)argn;
  return fastws_zlib_inflate_oneshot_bs_to_bytes(
      argv[0], argv[1], argv[2], argv[3], argv[4], argv[5], argv[6], argv[7], argv[8]);
}

CAMLprim value fastws_zlib_inflate_str_to_bs(
    value v_stream, value v_src, value v_src_pos, value v_src_len,
    value v_dst, value v_dst_pos, value v_dst_len, value v_counts)
{
  size_t used = 0, produced = 0;
  int rc = inflate_step_raw(
      Zs_val(v_stream),
      (const unsigned char *)String_val(v_src) + Long_val(v_src_pos),
      (size_t)Long_val(v_src_len),
      (unsigned char *)Caml_ba_data_val(v_dst) + Long_val(v_dst_pos),
      (size_t)Long_val(v_dst_len),
      &used, &produced);
  Field(v_counts, 0) = Val_long(used);
  Field(v_counts, 1) = Val_long(produced);
  return Val_int(rc);
}

CAMLprim value fastws_zlib_inflate_str_to_bs_bc(value *argv, int argn) {
  (void)argn;
  return fastws_zlib_inflate_str_to_bs(
      argv[0], argv[1], argv[2], argv[3], argv[4], argv[5], argv[6], argv[7]);
}

CAMLprim value fastws_zlib_inflate_bs_to_bs(
    value v_stream, value v_src, value v_src_pos, value v_src_len,
    value v_dst, value v_dst_pos, value v_dst_len, value v_counts)
{
  size_t used = 0, produced = 0;
  int rc = inflate_step_raw(
      Zs_val(v_stream),
      (const unsigned char *)Caml_ba_data_val(v_src) + Long_val(v_src_pos),
      (size_t)Long_val(v_src_len),
      (unsigned char *)Caml_ba_data_val(v_dst) + Long_val(v_dst_pos),
      (size_t)Long_val(v_dst_len),
      &used, &produced);
  Field(v_counts, 0) = Val_long(used);
  Field(v_counts, 1) = Val_long(produced);
  return Val_int(rc);
}

CAMLprim value fastws_zlib_inflate_bs_to_bs_bc(value *argv, int argn) {
  (void)argn;
  return fastws_zlib_inflate_bs_to_bs(
      argv[0], argv[1], argv[2], argv[3], argv[4], argv[5], argv[6], argv[7]);
}

CAMLprim value fastws_zlib_inflate_oneshot_bs_to_bs(
    value v_stream, value v_src, value v_src_pos, value v_src_len,
    value v_dst, value v_dst_pos, value v_dst_len,
    value v_reset, value v_counts)
{
  size_t used = 0, produced = 0;
  int rc = inflate_one_shot_raw(
      Zs_val(v_stream),
      (const unsigned char *)Caml_ba_data_val(v_src) + Long_val(v_src_pos),
      (size_t)Long_val(v_src_len),
      (unsigned char *)Caml_ba_data_val(v_dst) + Long_val(v_dst_pos),
      (size_t)Long_val(v_dst_len),
      Bool_val(v_reset),
      &used, &produced);
  Field(v_counts, 0) = Val_long(used);
  Field(v_counts, 1) = Val_long(produced);
  return Val_int(rc);
}

CAMLprim value fastws_zlib_inflate_oneshot_bs_to_bs_bc(value *argv, int argn) {
  (void)argn;
  return fastws_zlib_inflate_oneshot_bs_to_bs(
      argv[0], argv[1], argv[2], argv[3], argv[4], argv[5], argv[6], argv[7], argv[8]);
}

CAMLprim value fastws_zlib_deflate_str_to_bytes(
    value v_stream, value v_src, value v_src_pos, value v_src_len,
    value v_dst, value v_dst_pos, value v_dst_len,
    value v_reset, value v_counts)
{
  size_t used = 0, produced = 0;
  int rc = deflate_step_raw(
      Zs_val(v_stream),
      (const unsigned char *)String_val(v_src) + Long_val(v_src_pos),
      (size_t)Long_val(v_src_len),
      (unsigned char *)Bytes_val(v_dst) + Long_val(v_dst_pos),
      (size_t)Long_val(v_dst_len),
      Bool_val(v_reset),
      &used, &produced);
  Field(v_counts, 0) = Val_long(used);
  Field(v_counts, 1) = Val_long(produced);
  return Val_int(rc);
}

CAMLprim value fastws_zlib_deflate_str_to_bytes_bc(value *argv, int argn) {
  (void)argn;
  return fastws_zlib_deflate_str_to_bytes(
      argv[0], argv[1], argv[2], argv[3], argv[4], argv[5], argv[6], argv[7], argv[8]);
}

CAMLprim value fastws_zlib_deflate_bs_to_bytes(
    value v_stream, value v_src, value v_src_pos, value v_src_len,
    value v_dst, value v_dst_pos, value v_dst_len,
    value v_reset, value v_counts)
{
  size_t used = 0, produced = 0;
  int rc = deflate_step_raw(
      Zs_val(v_stream),
      (const unsigned char *)Caml_ba_data_val(v_src) + Long_val(v_src_pos),
      (size_t)Long_val(v_src_len),
      (unsigned char *)Bytes_val(v_dst) + Long_val(v_dst_pos),
      (size_t)Long_val(v_dst_len),
      Bool_val(v_reset),
      &used, &produced);
  Field(v_counts, 0) = Val_long(used);
  Field(v_counts, 1) = Val_long(produced);
  return Val_int(rc);
}

CAMLprim value fastws_zlib_deflate_bs_to_bytes_bc(value *argv, int argn) {
  (void)argn;
  return fastws_zlib_deflate_bs_to_bytes(
      argv[0], argv[1], argv[2], argv[3], argv[4], argv[5], argv[6], argv[7], argv[8]);
}
