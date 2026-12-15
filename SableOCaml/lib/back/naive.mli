(** The allocator that does not allocate: every temp lives in the frame
    (Sable/sable/naive.py). *)

open Sable_ir

(** A new 8-byte slot of the frame, numbered from a counter for the whole
    process, as Python's. *)
val new_spill_slot : Quad.function_ -> int

(** Before each instruction its virtual sources are loaded into the target's
    scratch registers, after it its virtual destination is stored back from
    the first. *)
val allocate : ?target:Target.t -> Quad.function_ -> Assem.instr list -> Assem.instr list
