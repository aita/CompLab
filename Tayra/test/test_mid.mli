(** The middle of the compiler under test, and helpers shared with the
    back-end tests. *)

(** The checked program, its top function and its test inputs. *)
val outputs_of : string -> Tayra.Tast.program * Tayra.Tast.func * Tayra.Interp.input list list

(** Saves a program under the scratch regression directory; the path. *)
val save : string -> string -> string

(** Runs a QCheck property over random programs and records the result. *)
val qcheck : string -> int -> Progen.features -> (string -> bool) -> unit

(** Runs the middle's tests. *)
val run : unit -> unit
