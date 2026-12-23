(** Reassociation of sums and products of integers, by rank
    (Sable/sable/opt/reassoc.py; Briggs and Cooper 1994).  A tree of [+ -]
    or of [*] whose inner nodes are used once, in the root's block, is
    rebuilt as a chain: the leaves sorted by rank, so the loop-invariant
    ones come first; the constants folded into one, after the leaves of the
    lowest rank (last when all have one rank).  Returns
    whether it changed anything. *)

open Sable_ir

val reassoc : Quad.function_ -> bool
