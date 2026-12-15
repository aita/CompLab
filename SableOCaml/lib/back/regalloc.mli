(** Iterated register coalescing (George and Appel; Sable/sable/regalloc.py).

    Python's choices do not depend on how it orders its sets: Simplify takes
    the smallest node, Coalesce the smallest move, Freeze the smallest node,
    and SelectSpill the least (priority, node) from a heap of lower bounds.
    Here the worklists are [Set.Make (Int)]s and the spill heap a [Set] of
    (priority, node), so the same nodes are chosen. *)

type result = {
  code : Assem.instr list;  (** with the spill code of every round *)
  colour : (int, int) Hashtbl.t;  (** virtual temp -> machine register *)
  rounds : int;
  spilled : int list;  (** the temps spilled, round after round *)
  coalesced : int;  (** moves coalesced in the last round *)
}

(** Colour the code with [k] registers of [target] (RISC-V by default),
    spilling and starting again until nothing spills.  Fails after 20 rounds. *)
val allocate : ?target:Target.t -> ?tuned:bool -> Sable_ir.Quad.function_ -> Assem.instr list -> int -> result
