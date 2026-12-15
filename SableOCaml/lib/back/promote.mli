(** Register promotion of escaped scalars (Sable/sable/opt/promote.py;
    Sable/doc/19-promote.md).

    A variable that a nested routine uses lives in a frame slot of its
    owner.  At -O, before SSA, the owner gets a temp for each promotable
    slot: its loads and stores of the slot become copies, and memory is
    brought up to date only around the calls that may touch the slot.  The
    same algorithm as Python's, step for step, so that the output is the
    same. *)

open Sable_ir

(** The module-wide facts: which slots may be promoted, what each routine may
    read and write through calls. *)
type t

(** Computed once, before any routine changes. *)
val analyse : Quad.module_ -> t

(** Promote the promotable slots of [f], its own and then those of the
    routines around it that it names through its static link; how many. *)
val rewrite : t -> Quad.function_ -> int

(** The whole pass on a module: the number of slots promoted in each routine. *)
val promote : Quad.module_ -> (string * int) list
