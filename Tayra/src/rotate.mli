(** Loop rotation for pipelining: a [for] loop with [#pragma tayra pipeline]
    becomes one block that loops to itself.

    Before: the header [H] computes the test from its phis and branches to
    the body [B] (one block after if-conversion) or the exit [X]; [B] jumps
    back. After: a guard [G] computes the test on the initial values and
    enters [L] or skips to [X]; [L] runs the body, then the header's code
    for the next iteration, and branches to itself or to [X]. Every value of
    [H] that the body or the code after the loop reads gets a phi: in [L]
    (first iteration from [G], later ones from [L]) and in [X].

    A loop that does not have this shape (a body with inner loops or
    branches left after if-conversion, a test with side effects, an exit
    shared with other paths) is not pipelined: a warning says why. *)

(** Rotates every loop that asks for pipelining; the loops that cannot be
    rotated lose the request. *)
val run : Cdfg.func -> unit
