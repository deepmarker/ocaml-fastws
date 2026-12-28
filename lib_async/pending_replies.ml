open Core

(* The writer counts every byte, including sends made outside the callbacks.
   Remember just the ranges occupied by replies, so that partial writes and
   gaps between replies cannot make an independent send block the reader. *)
type range =
  { mutable start : Int63.t
  ; mutable stop : Int63.t
  }

type t =
  { ranges : range Queue.t
  ; reusable : range
  ; mutable bytes : int
  }

let create () =
  { ranges = Queue.create ()
  ; reusable = { start = Int63.zero; stop = Int63.zero }
  ; bytes = 0
  }
;;

let rec drain t written =
  if not (Queue.is_empty t.ranges)
  then (
    let r = Queue.peek_exn t.ranges in
    if Int63.(written > r.start)
    then (
      let stop = Int63.min written r.stop in
      t.bytes <- t.bytes - Int63.to_int_exn Int63.(stop - r.start);
      r.start <- stop;
      if Int63.equal stop r.stop
      then (
        ignore (Queue.dequeue_exn t.ranges : range);
        drain t written)))
;;

(* [before] and [after] are Writer.bytes_received on either side of a
   synchronous decoder call. Only disjoint outstanding replies need new ranges. *)
let update t ~before ~after ~written =
  drain t written;
  let before = Int63.max written before in
  if Int63.(after > before)
  then (
    t.bytes <- t.bytes + Int63.to_int_exn Int63.(after - before);
    if Queue.is_empty t.ranges
    then (
      t.reusable.start <- before;
      t.reusable.stop <- after;
      Queue.enqueue t.ranges t.reusable)
    else (
      let last = Queue.last_exn t.ranges in
      if Int63.equal last.stop before
      then last.stop <- after
      else Queue.enqueue t.ranges { start = before; stop = after }));
  t.bytes
;;
