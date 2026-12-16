(** Instruction selection: Quad IR to RISC-V instructions over temps
    (Sable/sable/select.py).  AArch64 and x86-64 share theirs in [Common]. *)

open Sable_ir

(** Whether n fits a signed 12-bit immediate (-2048..2047). *)
val fits12 : int64 -> bool

(** [select f callee_saved tuning]: Appel's shape (see [Common]); short
    conditional branches unless that gives more than 900 instructions. *)
val select : Quad.function_ -> int list -> Target.tuning option -> Assem.instr list

(** With every conditional branch long. *)
val select_long : Quad.function_ -> int list -> Target.tuning option -> Assem.instr list
