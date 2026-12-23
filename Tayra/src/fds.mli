(** Force-directed scheduling (Paulin and Knight 1989), for comparison with
    list scheduling: it fixes the number of steps and spreads operations to
    need as few units as possible.

    Both schedulers here work without chaining: an operation that needs a
    unit (adder, comparator, multiplier) is ready one step after it starts
    (a multiplier after its latency), and operations without a unit are
    free wiring. The list scheduler without limits is then ASAP, and its
    unit count is the largest number of operations of a kind in one step.
    Force-directed scheduling keeps the same number of steps; each round it
    fixes the operation and step with the least force against the
    distribution graphs of the operations' probabilities, then tightens the
    ranges of the others. *)

(** The comparison for one function: steps (summed over blocks) and the
    units of each kind (the largest over blocks) of the two schedules. *)
type result = {
  steps : int;
  list_units : (string * int) list;
  fds_units : (string * int) list;
}

(** Compares the two on every block that is not pipelined. *)
val compare : Cdfg.func -> result
