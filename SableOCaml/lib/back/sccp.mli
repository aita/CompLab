(** Sparse conditional constant propagation (Wegman and Zadeck 1991).

    Python counterpart: Sable/sable/opt/sccp.py.  Book: Sable/doc/05-scalar.md §1. *)

(** Propagate constants through [f] (in SSA form), following only the
    edges that can execute, and rewrite it: constant temps become
    immediates, constant branches jumps, unreachable blocks go.  Whether
    anything changed. *)
val sccp : Sable_ir.Quad.function_ -> bool
