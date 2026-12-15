(** Loop optimisations on SSA: invariant code motion, range-check
    elimination, strength reduction, and induction variables as pointers with
    linear-function test replacement (Sable/sable/loop/opts.py;
    doc/21-backopt.md §4).  The loops are [Forest]'s, with preheaders. *)

open Sable_ir

(** Instructions moved to a preheader. *)
val licm : Quad.function_ -> Forest.loop list -> int

(** Range checks removed: those an induction variable bounded by its exit
    test always passes. *)
val checkelim : Quad.function_ -> Forest.loop list -> Dom.t -> int

(** Products of a basic induction variable by a constant, made induction
    variables of their own. *)
val strength_reduce : Quad.function_ -> Forest.loop list -> Dom.t -> int

(** (Sums made pointers, exit tests rewritten to compare them.) *)
val ivpointers : Quad.function_ -> Forest.loop list -> Dom.t -> int * int
