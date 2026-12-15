(** The targets by name (Sable/sable/target/__init__.py: get). *)

(** riscv64, aarch64, x86_64: the choices of --target. *)
val names : string list

(** [Invalid_argument] for another name. *)
val get : string -> Target.t
