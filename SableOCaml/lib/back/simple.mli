(** Copy propagation, dominator-based value numbering, dead-code
    elimination and address folding (Sable/sable/opt/simple.py).  Each
    returns whether it changed anything. *)

open Sable_ir

(** Replace temps defined by copies (and by φs of one value) by their sources. *)
val copyprop : Quad.function_ -> bool

(** Replace a pure quad computed in a dominating block by a copy of that result. *)
val dvnt : Quad.function_ -> bool

(** Pure, or a load: neither has an effect if its result is unused. *)
val removable : Quad.quad -> bool

(** Remove the quads and φs whose results are never used and that have no effect. *)
val dce : Quad.function_ -> bool

(** A load or store at [t + c] whose [t] is [base + k] uses [base] and [c + k]
    when that fits 12 bits. *)
val addrfold : Quad.function_ -> bool
