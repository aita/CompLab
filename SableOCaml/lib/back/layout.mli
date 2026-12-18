(** -O: the block order with loops rotated, where constants are built, and
    shrink-wrapping (Sable/sable/cfg.py's natural_loops, rotated_layout,
    hoist_homes, peel_entry and shrink_wrap; doc/21-backopt.md §1-3, §9).
    A module of its own because it needs [Dom], which needs [Cfg]. *)

open Sable_ir

(** Sets of block numbers. *)
module IS : Set.S with type elt = int and type t = Set.Make(Int).t

(** The order of the blocks, and the branches that should branch to their
    else and jump to their then. *)
val rotated_layout : Quad.function_ -> Quad.block_id list * IS.t

(** The temps live at the start and at the end of each block (out of SSA). *)
val liveness : Quad.function_ -> (Quad.block_id, IS.t) Hashtbl.t * (Quad.block_id, IS.t) Hashtbl.t

(** Where a constant used in a loop is built once (doc/21-backopt.md §2): the
    preheader of each loop block; and how many constants each such preheader
    may build ([None]: any number) when [saved] callee-saved registers may
    hold them. *)
val hoist_homes :
  Quad.function_ -> int ->
  (Quad.block_id, Quad.block_id) Hashtbl.t * (Quad.block_id, int option) Hashtbl.t

(** The label where a shrink-wrapped routine sets up its frame. *)
val frame_label : Quad.function_ -> string

(** A copy of a routine's blocks and counters (cfg.py's snapshot), and the
    routine put back as it was then (restore). *)
type snapshot

(** A copy of the routine's blocks, entry and counters as they are now. *)
val snapshot : Quad.function_ -> snapshot

(** Put the routine back as it was when the snapshot was taken. *)
val restore : Quad.function_ -> snapshot -> unit

(** Prepare a routine for shrink-wrapping (cfg.py's shrink_wrap,
    doc/21-backopt.md §3): returns the block that sets up the frame. *)
val shrink_wrap : Quad.function_ -> Quad.block_id option
