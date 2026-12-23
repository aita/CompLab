(** Test vectors, written in the example itself as comment lines:

    {v //! test a=48 b=18
//! test a=rand(-100,100) b=iota xs=rand*16 v}

    A value is an integer, [rand] (uniform over the type), [rand(lo,hi)],
    [iota] (0, 1, 2, ...), or a list [[1,2,3]]. For a stream, [*n] gives the
    length; for an array, the value fills every element. A parameter left out
    is 0, an array of zeros, or an empty stream. Random values come from a
    generator seeded by the test's number, so every run sees the same ones. *)

(** One test: parameter name to value text. *)
type spec = (string * string) list

(** The tests in a source text, in order. *)
val parse : string -> spec list

(** The inputs of one test for the function's parameters. [seed] picks the
    random values. *)
val inputs : Tast.func -> seed:int -> spec -> Interp.input list
