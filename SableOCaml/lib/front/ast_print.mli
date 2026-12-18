(** The AST printed back as Sable source, such that parsing the text gives
    the same tree up to positions and node numbers (the parser's round-trip
    property in test/front). *)

(** A string literal: printable ASCII in quotes, the rest as #n. *)
val str_lit : string -> string

(** Where an expression is printed, and which integers are printed in hex. *)
type printer = { buf : Buffer.t; hex : int64 -> bool }

(** An expression, parenthesised when its precedence level is below [at]
    (0 relational, 1 adding, 2 multiplying, 3 a factor). *)
val expr : ?at:int -> printer -> Ast.expr -> unit

(** A whole program as source text; [hex] picks the integers printed in hex. *)
val program : ?hex:(int64 -> bool) -> Ast.program -> string

(** A whole unit as source text. *)
val unit_ : ?hex:(int64 -> bool) -> Ast.unit_ -> string
