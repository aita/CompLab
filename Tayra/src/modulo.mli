(** Iterative modulo scheduling (Rau 1994) of loops that are one block
    after rotation.

    Dependences carry a delay (cycles) and a distance (iterations): within
    an iteration, the data, memory and stream orders of [Sched.deps]; across
    iterations, a phi's operand (the next iteration reads it at least a
    cycle after it is ready), a store and a later iteration's load of the
    same address, and the order of stream operations. Addresses that are
    affine in an induction variable give exact distances; any other pair of
    accesses to one memory is assumed dependent at distance 1.

    ResMII is the largest ⌈uses × busy / units⌉ over the resources; RecMII
    the smallest II for which no dependence cycle has a positive weight
    (delay − II × distance), found with Floyd–Warshall longest paths. The
    scheduler starts at max(ResMII, RecMII, the requested II), places the
    operations by height, with a modulo reservation table, evicting what
    conflicts, and raises II when its budget runs out. The loop test must be
    ready within the first II cycles, since it decides whether the next
    iteration starts. *)

(** What a phi of a pipelined loop reads: the value [y] computed in the loop
    (instruction [yi]) [depth] iterations back, and its value [init] before
    the loop. A phi of a phi is one level deeper (a delay line). *)
type root = { y : Cdfg.value; yi : int; depth : int; init : Cdfg.value }

(** The roots of the phis of a loop block, by phi value id, or [Error] when
    some phi has none (a value carried in from outside the loop, a cycle of
    phis, two phis that would need different values at one depth, or a
    delay line read after the loop). *)
val roots : Cdfg.func -> Cdfg.block -> ((int * root) list, string) result

(** A dependence: from, to, delay, distance, and whether it is a chained
    (same-cycle) data dependence. *)
type edge = { src : int; dst : int; delay : int; dist : int; chained : bool }

(** The dependences of a loop block, or [Error] with a reason when it
    cannot be pipelined. *)
val edges : Cdfg.func -> Cdfg.block -> (edge list, string) result

(** ResMII of a loop block under the configuration. *)
val res_mii : Sched.config -> Cdfg.func -> Cdfg.block -> int

(** RecMII of the dependences of [n] instructions. *)
val rec_mii : int -> edge list -> int

(** Replaces the schedule of every block that asks to be pipelined by a
    modulo schedule, when one is found (a warning otherwise, or when the II
    is above the request). *)
val apply : Sched.config -> Cdfg.func -> Sched.t -> Sched.t
