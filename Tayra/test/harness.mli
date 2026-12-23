(** Small helpers shared by the tests: checks that count failures, and the
    examples with their test inputs. *)

(** Records one check: prints [ok]/[FAIL] with the name, counts failures. *)
val check : string -> bool -> unit

(** Like [check], printing the detail on failure. *)
val check_detail : string -> bool -> string -> unit

(** The number of failed checks so far. *)
val failures : unit -> int

(** The example sources, sorted ([examples/NAME.c]). *)
val examples : unit -> string list

(** The checked program of an example and its test inputs. *)
val load_example : string -> Tayra.Tast.program * Tayra.Tast.func * Tayra.Interp.input list list

(** A fresh scratch directory for one test. *)
val scratch : string -> string

(** The reference interpreter's text for every test, with [== test K] lines. *)
val interp_text : Tayra.Tast.program -> Tayra.Interp.input list list -> string
