(** An independent check of a schedule and a binding (design §7). It
    derives the constraints again from the CDFG, without the scheduler's
    code, and reports every violation:

    - dependences: data (a result is used no earlier than its latency
      allows; a chained use starts after its producer finishes), memory
      order (a load after a store waits a step, two stores take separate
      steps, a store does not precede an earlier load) and stream order;
    - timing: a chain fits in the clock period (an operation alone may
      exceed it);
    - resources: units per kind and step, memory ports, one stream
      handshake per step, a divider busy for its whole latency;
    - block length: every result is available before the block ends;
    - binding: no unit runs two operations at once, every register value
      has a register at least as wide, and values that share a register
      are never live at the same point. *)

(** The violations, as readable messages (empty when all is well). *)
val check : Sched.config -> Cdfg.func -> Sched.t -> Bind.t -> string list
