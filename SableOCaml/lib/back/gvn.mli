(** Optimistic global value numbering (Sable/sable/opt/gvn.py; Simpson's RPO
    algorithm).  Finds the values equal through φ that [Simple.dvnt] misses
    (two variables that go round a loop in lock step), and everything
    [Simple.dvnt] finds; a definition whose value a dominating one holds
    becomes a copy of it.  Returns whether it changed anything. *)

open Sable_ir

(** The value number of every temp defined in a reachable block: a leader
    temp or a constant. *)
val number : Quad.function_ -> Quad.block_id list -> (Quad.temp, Quad.operand) Hashtbl.t

val gvn : Quad.function_ -> bool
