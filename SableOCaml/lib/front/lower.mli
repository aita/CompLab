(** Lowering: the checked AST to Quad IR, one function per routine.

    Python counterpart: Sable/sable/lower.py.  Book: Sable/doc/03-quad.md.
    Appel, Modern Compiler Implementation, ch. 7: conditions become branches
    ([cond]), never values unless a value is wanted. *)

(** A lowered module, and for a unit the symbols it exports (its
    initialisation routine first, then the interface's routines and
    variables). *)
type lowered = { quad : Sable_ir.Quad.module_; exports : string list }

(** Lower a program or unit that {!Semant} has checked. *)
val lower_ex : Semant.info -> lowered

(** [lower info] is [(lower_ex info).quad]. *)
val lower : Semant.info -> Sable_ir.Quad.module_
