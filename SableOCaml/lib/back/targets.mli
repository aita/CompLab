(** The targets by machine, and by name (Sable/sable/target/__init__.py: get). *)

open Sable_ir

(** The target of a machine. *)
val of_machine : Machine.t -> Target.t

(** The target --target names; [Invalid_argument] for another name. *)
val get : string -> Target.t
