(** The back end: tidy, SSA and the optimisations (with [optimize]),
    instruction selection, register allocation (IRC or naive) and emission,
    for RISC-V, AArch64 or x86-64.
    A port of the per-function loop of Sable/sable/compiler.py.  The module
    is changed in place, as in Python. *)

open Sable_ir

(** The stages whose output can be dumped, in the order they run. *)
module Stage : sig
  (** One stage of the back end. *)
  type t = Quad | Ssa | Opt | Dessa | Asm | Alloc | Peep | Sched

  (** Every stage, in order. *)
  val all : t list

  (** The stage's name as --dump spells it: quad, ssa, opt, dessa, asm, alloc, peep, sched. *)
  val name : t -> string

  (** The stage --dump names, if it is one. *)
  val of_name : string -> t option
end

(** A value of --stats: a count, or a pair such as (quads before, quads after). *)
type stat = Int of int | Pair of int * int

(** What compiling one module gives. *)
type output = {
  program : string;  (** the module's assembly, without the runtime *)
  dumps : (Stage.t * string) list;
      (** stage -> text, for the stages that ran, in [Stage.all] order *)
  stats : (string * (string * stat) list) list;  (** per function, in Python's order *)
}

(** The register allocator: iterated register coalescing, or naive (every
    temp in memory). *)
type regalloc = Irc | Naive

val compile :
  ?target:Target.t -> ?skip:string list -> optimize:bool -> regalloc:regalloc -> k:int ->
  Quad.module_ -> output
(** For [target] (default RISC-V, see [Targets.get]), leaving out the -O passes
    named in [skip] (Pipeline.names); [k] is the number of
    colours, from the target's [kmin] to its [kmax] ([Invalid_argument] below).
    A function whose allocated code has a short branch that may not reach
    ([target.out_of_reach]) is selected and allocated again with long branches. *)

val show_dumps : output list -> Stage.t list -> string
(** What Python's [--dump a,b] prints for the modules compiled (a program
    and its units): "==== stage ====\n<text>\n\n" for each stage asked for,
    the modules' texts joined by blank lines. *)

val show_stats : output -> string
(** The lines Python's [--stats] prints, one per function ("name k=v ..."). *)
