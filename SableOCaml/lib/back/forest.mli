(** Natural loops, the loop-nesting forest, and preheaders
    (Sable/sable/loop/forest.py).  A loop's blocks are a [Probe_set], as in
    Python, because the induction-variable code takes the first exit test
    it finds in that set. *)

open Sable_ir

(** A natural loop: its header, its blocks, and its place in the forest. *)
type loop = {
  header : Quad.block_id;
  blocks : Probe_set.t;
  mutable latches : Quad.block_id list;
  mutable parent : loop option;
  mutable children : loop list;
  mutable preheader : Quad.block_id option;
}

(** All natural loops, innermost first, each with a preheader (a new block
    that alone enters the header from outside); [f.loop_depth] is set.  The
    dominators are those of the graph with the preheaders. *)
val loops_with_preheaders : Quad.function_ -> loop list * Dom.t
