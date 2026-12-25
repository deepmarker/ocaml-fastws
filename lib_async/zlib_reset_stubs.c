#include <zlib.h>

#include <caml/custom.h>
#include <caml/fail.h>
#include <caml/mlvalues.h>

/* camlzip 1.14 stores a [z_stream *] directly in its custom block.  Keep
   these operations it lacks beside the sole caller rather than maintaining a
   second streaming-deflate binding. */
#define ZStream_val(v) (*((z_streamp *)Data_custom_val(v)))

#define WINDOW_SIZE (1 << MAX_WBITS)

CAMLprim value fastws_inflate_reset(value stream) {
  if (inflateReset(ZStream_val(stream)) != Z_OK)
    caml_failwith("zlib inflateReset failed");
  return Val_unit;
}

CAMLprim value fastws_deflate_reset(value stream) {
  if (deflateReset(ZStream_val(stream)) != Z_OK)
    caml_failwith("zlib deflateReset failed");
  return Val_unit;
}

/* Go on after a block marked final. It ends the stream for zlib but not for
   permessage-deflate (RFC 7692, section 7.2.3.4), whose next block may still
   refer to what came before: the window is carried over. */
CAMLprim value fastws_inflate_continue(value stream) {
  z_streamp zs = ZStream_val(stream);
  Bytef window[WINDOW_SIZE];
  uInt len = 0;
  if (inflateGetDictionary(zs, window, &len) != Z_OK ||
      inflateReset(zs) != Z_OK || inflateSetDictionary(zs, window, len) != Z_OK)
    caml_failwith("zlib: cannot continue after a final block");
  return Val_unit;
}

/* Restart a fresh stream with a window of [bits], which camlzip fixes at 15. */
CAMLprim value fastws_deflate_set_window(value stream, value level, value bits) {
  z_streamp zs = ZStream_val(stream);
  deflateEnd(zs);
  if (deflateInit2(zs, Int_val(level), Z_DEFLATED, -Int_val(bits), 8,
                   Z_DEFAULT_STRATEGY) != Z_OK)
    caml_failwith("zlib deflateInit2 failed");
  return Val_unit;
}
