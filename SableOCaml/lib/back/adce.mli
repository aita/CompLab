(** Aggressive dead-code elimination (Sable/sable/opt/adce.py, doc/05-scalar.md §8). *)

open Sable_ir

(** Remove the quads and φs no live quad depends on, and make the branches no
    live quad is control dependent on jumps to their nearest useful
    post-dominator; a cycle that may not end keeps its branches.  Whether
    anything changed. *)
val adce : Quad.function_ -> bool
