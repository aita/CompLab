(** Calls that -O removes before SSA: tail recursion becomes a loop, small
    routines are inlined (Sable/sable/opt/inline.py; doc/21-backopt.md §5,
    §11). *)

(** Tail recursion, then inlining, in every routine of the module (at -O,
    before promotion); (tail calls, calls inlined) for each routine.
    Nested routines no longer called are removed from [m.functions]. *)
val inline_module : Sable_ir.Quad.module_ -> (string * (int * int)) list
