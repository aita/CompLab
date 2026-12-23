(** Partial redundancy elimination by lazy code motion (Sable/sable/opt/pre.py,
    Sable/doc/24-pre.md). *)

open Sable_ir

(** Insert each arithmetic quad (Bin) and each check on the edges where it is
    missing, as late as possible, so that the computations it made partly
    redundant become fully redundant and go (Knoop, Rüthing and Steffen).
    Nothing is inserted where it was not anticipated; a check does not move
    above a call or another check.  Whether anything moved. *)
val pre : Quad.function_ -> bool
