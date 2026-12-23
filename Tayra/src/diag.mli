(** Source positions and diagnostics, in clang's format:
    [file:line:col: error: message], then an optional [  hint: ...] line. *)

(** A position in a source file; lines and columns count from 1. *)
type loc = { file : string; line : int; col : int }

(** A position for things that have none (built-ins, generated code). *)
val none : loc

(** A diagnostic: where, what, and an optional hint on how to fix it. *)
type t = { loc : loc; msg : string; hint : string option }

(** Raised by every pass at the first error. *)
exception Error of t

(** [error loc fmt ...] raises [Error] with the formatted message. *)
val error : loc -> ('a, unit, string, 'b) format4 -> 'a

(** Like [error], with a hint. *)
val error_hint : loc -> string -> ('a, unit, string, 'b) format4 -> 'a

(** The diagnostic as clang prints it (one or two lines, no final newline). *)
val to_string : t -> string

(** Prints a warning in the same format on standard error. *)
val warn : loc -> ('a, unit, string, unit) format4 -> 'a
