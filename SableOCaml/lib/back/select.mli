(** Instruction selection: Quad IR to RISC-V instructions over temps
    (Sable/sable/select.py).  AArch64 and x86-64 share theirs in [Common]. *)

open Sable_ir

(** Whether n fits a signed 12-bit immediate (-2048..2047). *)
val fits12 : int64 -> bool
val pool_prefix : string
val literal : int64 -> string
val short_li : int64 -> bool

(** Each argument's place by its class: [(on_stack, k)], the k-th register of
    its class, or the k-th stack word once the eight of a class are taken. *)
val arg_places : bool list -> (bool * int) list

(** Whether a routine touches the floating-point registers (select.py uses_reals). *)
val uses_reals : Quad.function_ -> (string * Quad.fsig) list -> bool

(** The argument classes of a call of [fn] with [n] arguments, and whether the result is a real. *)
val sig_of : (string * Quad.fsig) list -> string -> int -> bool list * bool

(** Three lists of the same length, element by element. *)
val zip3 : 'a list -> 'b list -> 'c list -> ('a * 'b * 'c) list

(** [select f callee_saved tuning]: Appel's shape (see [Common]); short
    conditional branches unless that gives more than 900 instructions. *)
val select : ?fsig:(string * Quad.fsig) list -> Quad.function_ -> int list -> Target.tuning option -> Assem.instr list

(** With every conditional branch long. *)
val select_long : ?fsig:(string * Quad.fsig) list -> Quad.function_ -> int list -> Target.tuning option -> Assem.instr list
