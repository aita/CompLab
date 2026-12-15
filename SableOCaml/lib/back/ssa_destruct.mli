(** Leaving SSA: φs become parallel copies on edges, then ordinary moves
    (Sable/sable/ssa/destruct.py). *)

open Sable_ir

(** Put a parallel copy [(d, s)] in sequence; [fresh] breaks the cycles. *)
val sequentialize : (Quad.temp * Quad.operand) list -> Quad.temp -> (Quad.temp * Quad.operand) list

(** Split the critical edges, then replace the φs by copies at the end of
    the predecessors. *)
val destruct : Quad.function_ -> unit

(** Out of SSA at -O (doc/21-backopt.md §10, G): a copy [d := v] at the end
    of a loop's latch, where [v] has one definition and the two never
    interfere, is removed by naming [v] [d] throughout (destruct.py's
    merge_latch_copies); returns how many. *)
val merge_latch_copies : Quad.function_ -> int
