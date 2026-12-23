(** The meaning of each operator on values that are already of the right
    type: the one definition the checker's constant folding, the reference
    interpreter and the CDFG interpreter all use.

    Values are OCaml [int]s in the type's range (see [Ty.convert]). Signed
    overflow wraps, as with clang's [-fwrapv]. What C leaves undefined
    (division by zero, [INT_MIN / -1], a shift by the width or more, or by a
    negative count) raises [Undefined]. *)

(** Undefined behaviour, with a short description. *)
exception Undefined of string

(** [arith op t a b]: [+ - * / % & | ^] on two values of type [t]. *)
val arith : Ast.binop -> Ty.t -> int -> int -> int

(** [shift op t a n]: [a << n] or [a >> n] where [a] has type [t]. *)
val shift : Ast.binop -> Ty.t -> int -> int -> int

(** [compare op a b]: [< <= > >= == !=] as 0 or 1 (values of a common type). *)
val compare : Ast.binop -> int -> int -> int

(** [unary op t a]: [-a], [~a] (of type [t]) or [!a] (0 or 1). *)
val unary : Ast.unop -> Ty.t -> int -> int
