(** The peephole optimiser (-O only; doc/21-backopt.md §17).

    Python counterpart: Sable/sable/peephole.py. *)

(** [peephole code colour target spills] merges away the moves whose two ends
    were given one colour, then rewrites one- and two-instruction windows of
    the allocated [code] by the target's rules. [spills] are the temps that
    live in stack slots. Returns the new code and the number of rewrites. *)
val peephole :
  Assem.instr list -> (int, int) Hashtbl.t -> Target.t -> int list ->
  Assem.instr list * int
