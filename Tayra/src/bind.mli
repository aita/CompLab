(** Binding: which functional unit runs each operation, and which register
    holds each value that must outlive the step it is computed in.

    A value computed in step [s] (available in step [s + latency]) is a
    wire in that step. It needs a register when it is used in any other
    step or block, by a phi copy or a terminator elsewhere, and always when
    it is a phi or a parameter. *)

(** A functional unit: the resource kind, its width, and its latency. *)
type fu = { kind : Cost.res; width : int; latency : int }

(** A register. [name] is a hint for listings and Verilog. *)
type reg = { rwidth : int; name : string }

(** Where a value is defined: block, instruction index, the step it is
    available in. Phis and parameters are available from step 0 of their
    block; constants everywhere. *)
type def = { dblock : int; dindex : int; avail : int }

(** The binding. Instructions are named by (block, index). *)
type t = {
  fus : fu array;
  fu_of : (int * int, int) Hashtbl.t;
  regs : reg array;
  reg_of : (int, int) Hashtbl.t;           (** value id to register *)
  plans : Pipe.plan list;                  (** the registers of pipelined loops *)
}

(** Every value's definition site. *)
val defs : Cdfg.func -> Sched.t -> (int, def) Hashtbl.t

(** Every use of every value, as (block, step); a terminator's or a phi
    copy's use is at the predecessor's last step. A use of an extension
    away from where it is computed is also a use of its operand there: an
    extension is wiring, so it is recomputed rather than stored. *)
val uses : Cdfg.func -> Sched.t -> (int, (int * int) list) Hashtbl.t

(** Whether an instruction is recomputed where it is used instead of being
    kept in a register (a widening extension outside a pipelined loop). *)
val remat : Sched.t -> int -> Cdfg.instr -> bool

(** The values that need a register. *)
val needs_reg : Cdfg.func -> Sched.t -> Cdfg.value list

(** Whether an instruction runs on a functional unit (rather than inline
    logic). With [share_alu = false], adders and comparators are inline. *)
val on_unit : share_alu:bool -> Cdfg.instr -> bool

(** The unit width an instruction needs: the result for add and mul, the
    operands plus a sign bit for comparators and dividers. *)
val unit_width : Cdfg.instr -> int

(** The simplest binding: a register per value that needs one, a unit per
    multiplication and division; adders and comparators inline. *)
val trivial : Cdfg.func -> Sched.t -> t

(** The binding with sharing.

    Units: within each block, operations are taken in order of their issue
    step and put on a unit of the same kind and latency that is free for
    their whole busy time; among the free units the one whose operations
    already read the same values at the same inputs wins (fewer
    multiplexer inputs, after Huang et al. 1990), else a new unit. That is
    the left-edge algorithm on busy intervals, so the number of units is
    the largest number in use at once. Adders and comparators are shared
    only when [#pragma tayra resource] limits them; otherwise they stay
    inline logic.

    Registers: the left-edge algorithm (Kurdahi and Parker 1987) on
    lifetimes. A lifetime is the set of points (the start and the end of
    each state) where the value's register must hold it, from a liveness
    analysis of the state graph; its interval is the hull of those points
    in the order of the states. Values whose intervals do not overlap share
    a register as wide as the widest of them. *)
val share : Sched.config -> Cdfg.func -> Sched.t -> t

(** The occupied points of every value that needs a register, as sorted
    point lists (point [2k] is the start of the k-th state, [2k+1] its end;
    state 0 is IDLE). For the checker and the book. *)
val lifetimes : Cdfg.func -> Sched.t -> (Cdfg.value * int list) list
