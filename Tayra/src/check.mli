(** The checker: [Ast.program] to [Tast.program].

    It resolves names, gives every expression its C23 type and makes each
    implicit conversion explicit. On top of C it refuses what is easy to get
    wrong in hardware (design §2.4, §2.7): a comparison of a signed and an
    unsigned value, an assignment that narrows without a cast, a constant
    that does not fit, recursion, and a [for] loop that is not canonical. *)

(** [check ?top program] checks a program. The top-level function is [top]
    if given, else the one with [#pragma tayra top], else the last one.
    [Diag.Error] at the first error. *)
val check : ?top:string -> Ast.program -> Tast.program

(** The value of a constant expression, if it is one. *)
val const_value : Tast.expr -> int option

(** Parses the words of a loop directive into the record (for the command
    line's overrides). *)
val loop_pragma_of_words : Diag.loc -> Tast.loop_pragma -> string list -> Tast.loop_pragma

(** Parses the words of a function directive into the record. *)
val func_pragma_of_words : Diag.loc -> Tast.func_pragma -> string list -> Tast.func_pragma
