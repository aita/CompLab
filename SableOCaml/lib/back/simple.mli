(** Copy propagation, dominator-based value numbering, dead-code
    elimination and address folding (Sable/sable/opt/simple.py).  Each
    returns whether it changed anything. *)

open Sable_ir

val copyprop : Quad.function_ -> bool
val dvnt : Quad.function_ -> bool
val dce : Quad.function_ -> bool

(** A load or store at [t + c] whose [t] is [base + k] uses [base] and [c + k]
    when that fits 12 bits. *)
val addrfold : Quad.function_ -> bool
