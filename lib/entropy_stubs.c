#include <errno.h>
#include <string.h>
#include <sys/random.h>
#include <unistd.h>

#include <caml/fail.h>
#include <caml/mlvalues.h>

/* The kernel's generator, which has no state here to seed, to leak or to share
   with a forked child. [len] is at most 256, the most getentropy(3) gives. */
static void fail_errno(int err) {
  char msg[128];
#if defined(__GLIBC__) && (defined(_GNU_SOURCE) || ((_POSIX_C_SOURCE < 200112L) && (_XOPEN_SOURCE < 600)))
  caml_failwith(strerror_r(err, msg, sizeof(msg)));
#else
  if (strerror_r(err, msg, sizeof(msg)) != 0)
    caml_failwith("getentropy failed");
  caml_failwith(msg);
#endif
}

CAMLprim value fastws_getentropy(value buf, value pos, value len) {
  if (getentropy(Bytes_val(buf) + Long_val(pos), Long_val(len)) != 0)
    fail_errno(errno);
  return Val_unit;
}
