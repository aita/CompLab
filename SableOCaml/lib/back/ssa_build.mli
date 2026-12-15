(** SSA construction: pruned φ placement and renaming (Cytron et al.;
    Sable/sable/ssa/build.py).  The sets Python iterates over (definition
    sites, frontiers, parameters) are [Probe_set]s so that the φs come out
    in the same order. *)

open Sable_ir

(** Put a new entry block before an entry that some block jumps to. *)
val ensure_entry_has_no_preds : Quad.function_ -> unit

(** Into strict SSA: a temp live on entry that is not a parameter starts at
    0; the dominators of the result. *)
val build : Quad.function_ -> Dom.t

(** Strict SSA: every temp defined once, every use dominated by its
    definition, φ arguments exactly the predecessors.  Raises [Failure]. *)
val check_ssa : Quad.function_ -> unit
