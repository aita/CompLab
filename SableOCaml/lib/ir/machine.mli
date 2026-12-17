(** The machines Sable compiles for: RISC-V RV64IM, AArch64 and x86-64. *)

(** A target machine. *)
type t = Riscv64 | Aarch64 | X86_64

(** Every machine, in the order --target lists them. *)
val all : t list

(** The machine's name as --target spells it: "riscv64", "aarch64", "x86_64". *)
val name : t -> string

(** The machine --target names, if it is one. *)
val of_name : string -> t option
