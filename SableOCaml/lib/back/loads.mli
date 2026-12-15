(** Redundant loads: value numbering of memory (Sable/sable/opt/loads.py,
    doc/21-backopt.md §10). *)

open Sable_ir

(** Replace each load whose location holds a value already known (an earlier
    load or store, with no store that may overlap and no call in between) by a
    copy of that value. *)
val loadvn : Quad.function_ -> bool
