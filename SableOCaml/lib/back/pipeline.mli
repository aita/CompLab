(** The middle end: which passes run, in which order (Sable/sable/pipeline.py). *)

open Sable_ir

(** The scalar passes, repeated (at most 10 times) while any of them changes something. *)
val scalar : Quad.function_ -> unit

(** The loop passes; what each did, by name. *)
val loops : Quad.function_ -> (string * int) list

(** [scalar], [loops], [scalar] and address folding: the statistics of [loops]. *)
val optimize : Quad.function_ -> (string * int) list
