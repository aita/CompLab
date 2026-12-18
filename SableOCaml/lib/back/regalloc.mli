(** Iterated register coalescing (George and Appel 1996; Appel, ch. 11).

    Python counterpart: Sable/sable/regalloc/ (irc.py).  Book: Sable/doc/08-regalloc.md.

    Choices are deterministic and the same as Python's: Simplify takes the
    smallest node, Coalesce the smallest move, Freeze the smallest node, and
    SelectSpill the least (priority, node). *)

(** The allocated code and the colouring. *)
type result = {
  code : Assem.instr list;  (** with the spill code of every round *)
  colour : (int, int) Hashtbl.t;  (** virtual temp -> machine register *)
  rounds : int;  (** colouring rounds, 1 when nothing spills *)
  spilled : int list;  (** the temps spilled, round after round *)
  coalesced : int;  (** moves coalesced in the last round *)
}

(** [allocate ~target ~tuned f code k] colours [code], the selected
    instructions of [f], with [k] registers of [target] (RISC-V by default),
    spilling and starting again until nothing spills.  [tuned] (-O) turns on
    the advanced parts (doc/08-regalloc.md §6, §9, §12, §13).  New temps and
    spill slots are allocated in [f].  Fails after 20 rounds. *)
val allocate :
  ?target:Target.t -> ?tuned:bool -> Sable_ir.Quad.function_ -> Assem.instr list -> int -> result
