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
}

(** Every value's definition site. *)
val defs : Cdfg.func -> Sched.t -> (int, def) Hashtbl.t

(** Every use of every value, as (block, step); a terminator's or a phi
    copy's use is at the predecessor's last step. *)
val uses : Cdfg.func -> Sched.t -> (int, (int * int) list) Hashtbl.t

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
