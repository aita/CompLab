(** Redundant loads: value numbering of memory (Sable/sable/opt/loads.py,
    doc/21-backopt.md §10). *)

open Sable_ir

(** Replace each load whose location holds a value already known (an earlier
    load or store, with no store that may overlap and no call in between) by a
    copy of that value. *)
val loadvn : Quad.function_ -> bool

(** Remove the stores to the frame slots that are only stored to, never read
    (a routine that passes its frame pointer keeps them all). *)
val deadslots : Quad.function_ -> bool
