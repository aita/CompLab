(** Dominators (Cooper, Harvey and Kennedy), the dominator tree and
    dominance frontiers (Sable/sable/ssa/dom.py).  Frontiers are
    [Probe_set]s, built in Python's order, because SSA construction iterates
    over them. *)

open Sable_ir

(** The dominator information of a function's reachable blocks. *)
type t = {
  rpo : Quad.block_id list;  (** the reachable blocks, in reverse postorder *)
  idom : (Quad.block_id, Quad.block_id) Hashtbl.t;  (** the entry maps to itself *)
  children : (Quad.block_id, Quad.block_id list) Hashtbl.t;  (** in the dominator tree, in rpo *)
  frontier : (Quad.block_id, Probe_set.t) Hashtbl.t;
  preds : (Quad.block_id, Quad.block_id list) Hashtbl.t;  (** the reachable predecessors *)
  entry : Quad.block_id;
  pre : (Quad.block_id, int) Hashtbl.t;  (** preorder number in the dominator tree *)
  size : (Quad.block_id, int) Hashtbl.t;  (** number of blocks in the subtree *)
}

(** Dominators, dominator tree and frontiers of a function's reachable blocks. *)
val dominators : Quad.function_ -> t

(** The immediate dominator of each node of any graph, given its nodes in
    reverse postorder from [entry] and each node's predecessors; the entry
    maps to itself (Cooper, Harvey and Kennedy). *)
val immediate_dominators :
  'a list -> ('a, 'a list) Hashtbl.t -> 'a -> ('a, 'a) Hashtbl.t

(** [dominates d a b]: every path from the entry to [b] passes through [a]
    (in constant time, by preorder numbers). *)
val dominates : t -> Quad.block_id -> Quad.block_id -> bool

(** [a] dominates [b] and is not [b]. *)
val strictly_dominates : t -> Quad.block_id -> Quad.block_id -> bool

(** The blocks [b] immediately dominates, in reverse postorder. *)
val children : t -> Quad.block_id -> Quad.block_id list

(** The reachable predecessors of a block. *)
val preds : t -> Quad.block_id -> Quad.block_id list
