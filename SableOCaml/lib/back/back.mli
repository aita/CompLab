(** The back end: tidy, SSA and the optimisations (with [optimize]),
    instruction selection, register allocation (IRC or naive) and emission,
    for RISC-V, AArch64 or x86-64.
    A port of the per-function loop of Sable/sable/compiler.py.  The module
    is changed in place, as in Python. *)

open Sable_ir

val stages : string list
(** The stages that can be dumped: quad, ssa, opt, dessa, asm, alloc. *)

type stat = Int of int | Pair of int * int

type output = {
  program : string;  (** the module's assembly, without the runtime *)
  dumps : (string * string) list;  (** stage -> text, for the stages that ran, in [stages] order *)
  stats : (string * (string * stat) list) list;  (** per function, in Python's order *)
}

val compile : ?target:Target.t -> optimize:bool -> regalloc:[ `Irc | `Naive ] -> k:int -> Quad.module_ -> output
(** For [target] (default RISC-V, see [Targets.get]); [k] is the number of
    colours, from the target's [kmin] to its [kmax] ([Invalid_argument] below).
    A function whose allocated code has a short branch that may not reach
    ([target.out_of_reach]) is selected and allocated again with long branches. *)

val compile_module : ?target:Target.t -> optimize:bool -> regalloc:[ `Irc | `Naive ] -> k:int -> Quad.module_ -> string
(** The assembly of a module, without the runtime: [(compile ...).program]. *)

val show_dumps : output -> string list -> string
(** What Python's [--dump a,b] prints: "==== stage ====\n<text>\n\n" for each stage asked for. *)

val show_stats : output -> string
(** The lines Python's [--stats] prints, one per function ("name k=v ..."). *)
