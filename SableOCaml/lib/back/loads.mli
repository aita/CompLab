(** Redundant loads: value numbering of memory (Sable/sable/opt/loads.py,
    doc/21-backopt.md §10). *)

open Sable_ir

(** What a location is relative to: a pointer temp (its anchor), a global, or
    a slot of a frame (with the frame's base, -1 for our own). *)
type obj = OTemp of Quad.temp | OAddr of string | OFrame of Quad.slot_id * Quad.temp

(** A location: bytes [offset, offset + width) of an object. *)
type loc = { obj : obj; offset : int64; width : int }

(** Whether an offset is small enough to be told apart from others (±2^31). *)
val inside : int64 -> bool

(** The quad that defines each temp (φs aside). *)
val defining_quads : Quad.function_ -> (Quad.temp, Quad.quad) Hashtbl.t

(** [location defs base off width]: the location [base + off], its base
    followed back through copies and additions of a constant to its anchor
    (loads.py's locator). *)
val location : (Quad.temp, Quad.quad) Hashtbl.t -> Quad.temp -> int64 -> int -> loc

(** Replace each load whose location holds a value already known (an earlier
    load or store, with no store that may overlap and no call in between) by a
    copy of that value. *)
val loadvn : Quad.function_ -> bool

(** Remove the stores to the frame slots that are only stored to, never read
    (a routine that passes its frame pointer keeps them all). *)
val deadslots : Quad.function_ -> bool
