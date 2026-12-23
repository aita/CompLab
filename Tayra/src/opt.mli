(** Clean-up of the CDFG, run to a fixed point: constant folding (with
    [Hwops]), algebraic identities ([x + 0], [x * 1], an extension to the
    same type, [ne (ext b) 0] of a 1-bit [b], ...), trivial phis, branches on
    constants, unreachable and empty blocks, merging a block into its only
    predecessor, value numbering within a block, and dead-code elimination.
    The blocks are renumbered densely at the end. *)

(** Cleans up the function in place. *)
val run : Cdfg.func -> unit

(** Dead-code elimination alone. *)
val dce : Cdfg.func -> unit

(** Renumbers the blocks densely in their current order, from the entry. *)
val renumber : Cdfg.func -> unit

(** Removes the blocks the entry cannot reach. *)
val prune : Cdfg.func -> unit
