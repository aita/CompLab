(** Scheduling of each basic block: which control step every instruction
    runs in, and when (ns) within the step it starts.

    The scheduler is a resource-constrained list scheduler (Hu 1961; De
    Micheli, ch. 5) with chaining: an operation whose inputs are ready early
    enough in a step may run in the same step, as long as the delays add up
    to no more than the clock period. Priorities come from ALAP: the
    instruction with the least room goes first, ties to the one with more
    successors. Resources are the unit counts of [#pragma tayra resource],
    the memory ports and one handshake per stream and step; a divider is
    busy for its whole latency. Operations on one stream keep their order;
    operations on different streams need not (as in Vivado HLS).

    Phis, constants and parameters are not scheduled (step 0): they are
    registers or wires available from the start of every step. *)

(** Scheduling options. *)
type config = {
  clock : float;                  (** clock period, ns *)
  chaining : bool;                (** may dependent operations share a step? *)
  limits : (string * int) list;   (** unit kind ([add], [cmp], [mul], [div]) to count *)
}

(** Where one instruction runs. [finish] is [start] plus its delay. *)
type slot = { step : int; start : float; finish : float }

(** A modulo schedule of a loop that is one block. [slots.(j).step] is then
    the cycle of instruction [j] within its iteration; a new iteration
    starts every [ii] cycles, and an iteration spans [stages] stages of [ii]
    cycles. *)
type pipe = { ii : int; stages : int; res_mii : int; rec_mii : int; requested : int }

(** One block's schedule; [slots] follow the block's instructions. A
    pipelined block has [ii] kernel states and a drain state:
    [n_steps = ii + 1]. *)
type block = {
  slots : slot array;
  n_steps : int;
  asap : int array;               (** unconstrained earliest steps *)
  alap : int array;               (** latest steps within the ASAP length *)
  pipe : pipe option;
}

(** A function's schedule. *)
type t = { blocks : block array; clock : float }

(** The dependences inside a block: for each instruction, its
    predecessors [(i, distance, chained)]: instruction [j] may start no
    earlier than [distance] steps after [i]; [chained] marks a data
    dependence on a combinational result, which can share a step. *)
val deps : Cdfg.func -> Cdfg.block -> (int * int * bool) list array

(** Whether a value is a constant of the function. *)
val const_table : Cdfg.func -> (int, unit) Hashtbl.t

(** Whether an instruction is left out of scheduling (phi, constant, parameter). *)
val unscheduled : Cdfg.instr -> bool

(** The limit for a resource under the configuration and the memories'
    port counts; [None] when unlimited. *)
val limit : config -> Cdfg.func -> Cost.res -> int option

(** Schedules every block. *)
val schedule : config -> Cdfg.func -> t

(** The default configuration: 10 ns, chaining, the function's directives
    (mul and div default to 1, add and cmp unlimited). *)
val default_config : Cdfg.func -> config
