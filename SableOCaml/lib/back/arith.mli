(** Division by constants and division-by-zero checks (Sable/sable/opt/arith.py,
    doc/21-backopt.md §11, §12). *)

open Sable_ir

(** I: [x * 2^k] to a shift, [x div 2^k] and [x mod 2^k] to shifts and masks
    that round toward zero (a single shift or mask when x is known to be
    non-negative, or when the remainder is only compared with 0). *)
val divconst : Quad.function_ -> bool

(** J: remove [check200 x <> 0] where x cannot be 0 (a dominating branch, an
    interval without 0, [x or c]). *)
val divchecks : Quad.function_ -> bool

(** [magic d] = (M, s, correction) for [x div d] by a multiplication by a
    reciprocal (Hacker's Delight §10-4), 2 <= |d| < 2^63, d not a power of
    two: the x86-64 selector's at -O. *)
val magic : int64 -> int64 * int * int
