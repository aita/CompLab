(** The back end: tidy, SSA and the optimisations (with [optimize]),
    instruction selection, register allocation (IRC or naive) and emission.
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

val compile : optimize:bool -> regalloc:[ `Irc | `Naive ] -> k:int -> Quad.module_ -> output
(** [k] is the number of colours, 9..25 ([Invalid_argument] below 9). *)

val compile_module : optimize:bool -> regalloc:[ `Irc | `Naive ] -> k:int -> Quad.module_ -> string
(** The assembly of a module, without the runtime: [(compile ...).program]. *)

val show_dumps : output -> string list -> string
(** What Python's [--dump a,b] prints: "==== stage ====\n<text>\n\n" for each stage asked for. *)

val show_stats : output -> string
(** The lines Python's [--stats] prints, one per function ("name k=v ..."). *)
