(** The registers of a pipelined loop and how they move (design §4.3).

    Every stage has a valid flag; an operation of stage [s] acts (writes a
    register, a memory or a stream) only when flag [s] is set. At the end of
    the last kernel cycle the flags shift: stage 0 takes the loop test of
    the iteration in stage 0, the others take their predecessor's flag. When
    all flags would be clear, the machine leaves through a drain state.

    A value [v] of the loop, ready in cycle [ta] of its iteration, is a wire
    in that cycle. A later reader in cycle [t] of the same iteration reads
    [R_v[(t - ta - 1) / II]], a chain of registers: [R_v[0]] is written in
    cycle [ta] (when its stage is valid) and [R_v[k]] takes [R_v[k-1]] every
    II cycles (modulo variable expansion as a shift register). A phi of the
    loop rooted at [v] with depth [d] reads [v] from [d] iterations back,
    i.e. as if it read in cycle [t + d * II]. After the loop, [R_v[0]] holds
    the last iteration's value.

    The iterations before the first one do not exist, but phis read their
    values: the initial values. For a root [v] whose [ta] lies in stage
    [s >= 1], a queue of [s] registers ([iq]) holds the initial values for
    depths [s .. 1]; while stage [s] is not yet valid, [R_v[0]] takes them
    in turn. Deeper initial values are loaded straight into the chain. *)

(** The registers of one loop value. *)
type chain = {
  v : Cdfg.value;
  ta : int;                       (** cycle (in its iteration) it is ready *)
  regs : int array;               (** R_v[0..K-1] *)
  iq : (int * int) array;         (** (value, flag) registers of the queue *)
}

(** The plan of one pipelined block. *)
type plan = {
  block : int;
  ii : int;
  stages : int;
  valid : int array;              (** flag registers, one per stage *)
  chains : (int * chain) list;    (** by value id *)
  roots : (int * Modulo.root) list;
}

(** Plans every pipelined block. New registers are numbered from [first];
    returns the plans and the new registers (width, name) in order. *)
val plan : Cdfg.func -> Sched.t -> first:int -> plan list * (int * string) list

(** The plan of a block, if it is pipelined. *)
val find : plan list -> int -> plan option

(** Whether value [id] is computed in (or is a phi of) a pipelined block. *)
val in_pipe : plan list -> Cdfg.func -> int -> bool
