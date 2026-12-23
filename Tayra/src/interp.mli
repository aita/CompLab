(** The reference interpreter: runs the typed tree directly, with C23's
    meaning. It is the standard every later stage is compared with; it does
    not count cycles.

    What C leaves undefined stops the run with [Error]: division by zero,
    signed overflow in division, a shift out of range, an index out of
    bounds, a read from an empty stream, and (to catch endless loops) more
    loop iterations than the fuel allows. *)

(** The value given for one parameter of the top-level function. *)
type input =
  | Scalar of int
  | Array of int array      (** row-major; copied, not modified *)
  | Stream of int list      (** the values an input stream delivers *)

(** What a run produces: the return value, the final contents of every
    non-const array argument, and what every output stream received, in
    parameter order. *)
type output = {
  ret : int option;
  arrays : (string * int array) list;
  streams : (string * int list) list;
}

(** A run stopped: where, and why. *)
exception Error of Diag.loc * string

(** Runs the top-level function on the inputs (one per parameter). *)
val run : ?fuel:int -> Tast.program -> input list -> output

(** The output as text: [return V], then one line per array and output
    stream, [NAME: v0 v1 ...]. Every simulator prints the same text. *)
val show_output : output -> string

(** The flattened index of [a] at the index values, or [Error] when one is
    out of bounds. *)
val flat_index : Diag.loc -> Tast.arr -> int list -> int
