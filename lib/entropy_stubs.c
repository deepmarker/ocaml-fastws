#include <errno.h>
#include <string.h>
#include <sys/random.h>
#include <unistd.h>

#include <caml/fail.h>
#include <caml/mlvalues.h>

/* The kernel's generator, which has no state here to seed, to leak or to share
   with a forked child. [len] is at most 256, the most getentropy(3) gives. */
CAMLprim value fastws_getentropy(value buf, value pos, value len) {
  if (getentropy(Bytes_val(buf) + Long_val(pos), Long_val(len)) != 0)
    caml_failwith(strerror(errno));
  return Val_unit;
}
