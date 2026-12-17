(** The AArch64 and x86-64 assembler: assembly text to a relocatable object.

    Python counterpart: Sable/sable/asm/twopass.py.
    Book: Sable/doc/13-asm.md, Sable/doc/18-targets.md. *)

(** [assemble text machine] reads, lays out (growing x86-64 jumps until none
    grows) and encodes [text]; every reference to a symbol becomes a
    relocation. Raises [Assembler.Error] on a bad line. *)
val assemble : string -> Sable_ir.Machine.t -> Assembler.obj
