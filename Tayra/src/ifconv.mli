(** If-conversion (predication): a branch whose arms are small, loop-free
    blocks that meet again becomes straight-line code.

    The head [H] ends with [branch c, T, E]. A diamond has [T] and [E] each
    with [H] as their only predecessor and both jumping to the same join
    [J]; a triangle has one arm jumping straight to the join. The arms'
    instructions move into [H]: pure ones run whether or not their arm is
    taken (in hardware nothing traps, so speculation is safe), and stores,
    sends and receives get [c] or [!c] as a predicate (and-ed with any
    predicate they had). In [J], the two phi operands from the arms become
    one operand from [H]: [mux c, then, else]. Inner branches go first, so
    nested ifs collapse from the inside out. *)

(** Converts every eligible branch whose arms together hold at most
    [limit] instructions (default 64); returns whether anything changed.
    Run [Opt.run] afterwards to merge the blocks. *)
val run : ?limit:int -> Cdfg.func -> bool
