(** Instruction selection: Quad IR to RISC-V instructions over temps
    (Sable/sable/select.py).  The shape of a routine is [Common]'s, shared with AArch64 and
    x86-64; this module is RISC-V's part of it. *)

open Sable_ir

(** Whether n fits a signed 12-bit immediate (-2048..2047). *)
val fits12 : int64 -> bool

(** Whether [li] of these 64 bits is at most two instructions: such a real
    constant is built with li and fmv.d.x rather than read from the pool. *)
val short_li : int64 -> bool

(** [select target f callee_saved tuning]: Appel's shape (see [Common]); short
    conditional branches unless that gives more than 900 instructions.  [target] is RISC-V's
    ([Riscv64.target]), which this module cannot name: it is built from [select]. *)
val select :
  ?fsig:(string * Quad.fsig) list -> Target.t -> Quad.function_ -> int list ->
  Target.tuning option -> Assem.instr list

(** With every conditional branch long. *)
val select_long :
  ?fsig:(string * Quad.fsig) list -> Target.t -> Quad.function_ -> int list ->
  Target.tuning option -> Assem.instr list
