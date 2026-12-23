(** Bit-width reduction (design §4.1).

    Forward, every value gets an interval of possible values: constants are
    exact, arithmetic follows interval arithmetic (and falls back to the
    whole type when it may wrap), and the operand a phi receives along a
    branch edge is narrowed by the branch's comparison with a constant
    (after [i_next < 64] on the back edge, [i_next <= 63]). Loops are
    iterated to a fixed point, widening a growing bound to the next constant
    the function compares with (widening with thresholds), so that [i] in
    [for (int i = 0; i < 64; i++)] gets [[0, 64]]. Backward, every value
    gets the number of low bits its users need (Budiu et al.'s BitValue,
    simplified): an addition needs only as many low bits of its operands as
    of its result.

    An addition, subtraction, multiplication, bit operation, left shift,
    multiplexer or phi whose interval fits in [k] bits, or of which only [k]
    low bits are needed, is then computed in [k] bits and extended back for
    its users; a comparison whose operands both fit in [k] bits compares [k]
    bits. Run [Opt.run] afterwards to fold the extensions. *)

(** An interval. *)
type itv = { lo : int; hi : int }

(** The intervals of a function's values, by value id. *)
val ranges : Cdfg.func -> (int, itv) Hashtbl.t

(** Narrows the function in place; returns whether anything changed. *)
val run : Cdfg.func -> bool
