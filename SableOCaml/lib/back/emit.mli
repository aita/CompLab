(** RISC-V assembly output: frames, prologues and epilogues; and the data of
    every target (Sable/sable/emit.py, without the runtime, which is linked
    as separate objects). *)

open Sable_ir

(** Whether n fits a signed 12-bit immediate (-2048..2047). *)
val fits12 : int -> bool

(** [emit_function ~globl ~light f code colour offsets]: the routine's
    lines; [light], -O's frame set up and taken down sp-relative. *)
val emit_function :
  ?globl:bool -> ?light:bool -> Quad.function_ -> Assem.instr list -> Target.colour ->
  (int, int) Hashtbl.t ->
  string list

(** The module's assembly, without the runtime: [target] emits the
    routines; the data is the same on every target. *)
val emit_module :
  ?light:bool -> target:Target.t -> Quad.module_ -> (string, Assem.instr list) Hashtbl.t ->
  (string, Target.colour) Hashtbl.t -> string
