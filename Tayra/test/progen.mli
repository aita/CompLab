(** Random Tayra programs for the property tests, as C source text.

    Every program is correct by construction: each assignment casts to the
    target's type, both sides of a comparison are cast to one type, divisors
    are unsigned and odd, shifts are by constants below the width, array
    indices are masked into range, and every loop has a small constant or
    counted trip. Loops may carry [unroll] directives. Each program has two
    [//! test] lines with random inputs. *)

(** What the generator may use. *)
type features = { arrays : bool; loops : bool; directives : bool }

(** A generator of programs. *)
val gen : features -> string QCheck.Gen.t
