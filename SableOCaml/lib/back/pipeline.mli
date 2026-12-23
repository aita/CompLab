(** The -O passes: which run, in which order, at which level (Sable/sable/pipeline.py).
    [Back] runs each list where the compiler gets to its level:

    {v
    module_passes ─ selection ─ each routine: before_ssa ─ SSA built ─ ssa
    ─ out of SSA ─ out_of_ssa ─ selection (with selection's choices) ─ IRC
    ─ after_allocation; then emit
    v}

    Adding a pass is a value here (its name, level, description and
    function) and a place in one of the lists. *)

open Sable_ir

(** One routine not in SSA (level [Quad]), and what its passes decide. *)
type routine = {
  f : Quad.function_;
  promotion : Promote.t option;  (** the module's facts, for promote *)
  frame : bool;  (** whether the frame may move (shrink-wrapping: IRC only) *)
  mutable wrap : (Quad.block_id * Layout.snapshot) option;
      (** the block that sets up the frame, and the routine before shrink_wrap *)
}

(** The loop forest of a routine in SSA, with preheaders, and its dominators. *)
type loops = { fn : Quad.function_; forest : Forest.loop list; dom : Dom.t }

(** What -O asks of instruction selection and the emitter ([Target.tuning]):
    the [selection] passes turn these on. *)
type choices = {
  m : Quad.module_;
  mutable rotate : bool;
  mutable hoist : bool;
  mutable near : string list;
  mutable light : bool;
}

(** One routine's allocated code, and what its passes need to know. *)
type code = {
  mutable code : Assem.instr list;
  colour : (int, int) Hashtbl.t;
  target : Target.t;
  spills : int list;  (** the allocator's spill slots *)
}

(** In-place updates, tidy, tail recursion, Sin/Cos pairing, inlining. *)
val module_passes : Quad.module_ Passes.step list

(** Promotion. *)
val before_ssa : routine Passes.step list

(** The scalar passes to a fixpoint, the loop passes, the scalar passes
    again, address folding and dead code. *)
val ssa : Quad.function_ Passes.step list

(** Latch copies merged, shrink-wrapping. *)
val out_of_ssa : routine Passes.step list

(** The routines a RISC-V call reaches with jal at -O (compiler.py's
    near_routines). *)
val near_routines : Quad.module_ -> string list

(** Near calls, loop rotation, hoisted constants, light frames. *)
val selection : choices Passes.step list

(** The peephole optimiser, then scheduling. *)
val after_allocation : code Passes.step list

(** Every pass and nest, in the order they run (for --list-passes). *)
val infos : Passes.info list

(** Their names (what --skip may name). *)
val names : string list

(** The scalar passes, repeated (at most 10 times) while any of them changes something. *)
val scalar : Quad.function_ -> unit

(** The loop passes; what each did, by name. *)
val loops : Quad.function_ -> (string * int) list

(** [ssa], leaving out [skip], with [after] called after each pass: the
    statistics of the loop passes. *)
val optimize :
  ?skip:string list -> ?after:(string -> Quad.function_ -> unit) -> Quad.function_ ->
  (string * int) list
