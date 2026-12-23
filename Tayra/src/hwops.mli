(** The meaning of the CDFG's operations, as the generated hardware computes
    them. Unlike [Ops] nothing traps: [x / 0 = 0], [x % 0 = x], and a shift by
    the width or more gives 0 ([<<], and [>>] of a non-negative value) or -1
    ([>>] of a negative value). Values are normalized to their width and
    signedness, as in [Ty.convert]. *)

(** [norm width signed v]: [v] modulo 2^width, read as signed or not. *)
val norm : int -> bool -> int -> int

(** [bin op dst a va vb]: the binary operation, where [dst] is the result's
    value (for its width) and [a] the first operand (for its signedness). *)
val bin : Cdfg.binop -> Cdfg.value -> Cdfg.value -> int -> int -> int

(** [not_ dst va]: the bitwise complement at [dst]'s width. *)
val not_ : Cdfg.value -> int -> int

(** [ext dst va]: the value resized to [dst]. *)
val ext : Cdfg.value -> int -> int
