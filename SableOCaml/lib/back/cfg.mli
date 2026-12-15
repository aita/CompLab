(** Shaping the control-flow graph: unreachable blocks, critical edges,
    order (Sable/sable/cfg.py). *)

open Sable_ir

(** Blocks reachable from the entry, in reverse postorder. *)
val reachable : Quad.function_ -> Quad.block_id list

(** Remove the blocks the entry does not reach (and their φ arguments); the removed ones. *)
val remove_unreachable : Quad.function_ -> Quad.block_id list

(** Put a new block on every edge from a branch to a block with other
    predecessors; (from, to, new block) for each, in the order made. *)
val split_critical_edges : Quad.function_ -> (Quad.block_id * Quad.block_id * Quad.block_id) list

(** Bypass the blocks that are only [jump B] (not the entry, and only
    without φs), then remove the unreachable ones. *)
val tidy : Quad.function_ -> unit

(** An order for the blocks in which as many jumps as possible fall through. *)
val layout : Quad.function_ -> Quad.block_id list
