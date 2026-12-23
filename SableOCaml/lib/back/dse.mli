(** Dead-store elimination (Sable/sable/opt/dse.py, doc/05-scalar.md §9). *)

open Sable_ir

(** Remove the stores to the routine's own slots (whose address goes nowhere
    but to loads and stores) and to globals that are overwritten before
    anything may read them on every path, or (own slots) never read again
    before the return.  Whether any went. *)
val dse : Quad.function_ -> bool
