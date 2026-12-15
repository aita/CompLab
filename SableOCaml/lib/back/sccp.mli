(** Sparse conditional constant propagation (Wegman and Zadeck;
    Sable/sable/opt/sccp.py). *)

(** Whether anything changed. *)
val sccp : Sable_ir.Quad.function_ -> bool
