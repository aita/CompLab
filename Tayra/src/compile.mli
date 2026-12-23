(** The middle of the compiler as one call each. *)

(** The cleaned-up CDFG of a checked program: unroll, lower (inlining),
    clean up. *)
val cdfg : Tast.program -> Cdfg.func
