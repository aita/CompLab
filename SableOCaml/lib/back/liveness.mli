(** Liveness over machine instructions (Sable/sable/liveness.py). *)

(** Sets of temps. *)
module IS : Set.S with type elt = int and type t = Set.Make(Int).t

(** The instructions that can follow each one: the next, or the labels it jumps to. *)
val successors : Assem.instr array -> int list array

(** The temps live out of every instruction. *)
val liveness : Assem.instr array -> IS.t array
