(** Strings and sets in memory updated in place at -O
    (Sable/sable/opt/inplace.py; doc/21-backopt.md §6, F): a character
    appended to a string, a set operation written to its destination, a set
    constructor built in its destination, elements added to or removed from a
    set in memory, and single-element set_range, set_in and small aligned
    memzero calls as quads. *)

(** Rewrite every routine of the module (before inlining); the number of
    rewrites in each. *)
val inplace_module : Sable_ir.Quad.module_ -> (string * int) list
