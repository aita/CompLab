(** RISC-V RV64IM, the first target (Sable/sable/target/riscv64.py): the
    registers are [Assem]'s, the selector [Select]'s, the emitter [Emit]'s. *)

(** The RISC-V target: registers, calling convention, selector and emitter. *)
val target : Target.t
