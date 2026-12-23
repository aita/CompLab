(** The parser: tokens to [Ast.program], by recursive descent with
    precedence climbing for the binary operators. The macros of [tayra.h]
    that compute ([TAYRA_BIT], [TAYRA_SLICE]) are expanded here into the casts
    and shifts that a C compiler sees. *)

(** The program in a source text. [Diag.Error] at the first syntax error. *)
val parse : file:string -> string -> Ast.program

(** Whether a name is one of the integer typedefs of [tayra.h] or
    [stdint.h] ([u8], [i40], [uint16_t], ...). *)
val is_int_typedef : string -> bool
