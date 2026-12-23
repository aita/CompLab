(** The front end as one call: read, parse, check. *)

(** The text of a file. *)
val read_file : string -> string

(** The checked program in a source file. [Diag.Error] on any error. *)
val load : ?top:string -> string -> Tast.program

(** The checked program in a source text ([file] names it in messages). *)
val load_string : ?top:string -> file:string -> string -> Tast.program
