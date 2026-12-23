(** The lexer and the small preprocessor. [#include] of [tayra.h] and the
    standard headers is skipped, [#define NAME tokens] defines a constant
    (object-like) macro that is expanded on the fly, and a [#pragma tayra]
    line becomes one [PRAGMA] token. Anything else after [#] is an error. *)

(** A token. *)
type tok =
  | IDENT of string
  | INT of int * Ast.lit_suffix * bool  (** value, suffix, decimal? *)
  | PUNCT of string             (** an operator or punctuation, as written *)
  | KW of string                (** a reserved word *)
  | PRAGMA of string list       (** the words after [#pragma tayra] *)
  | EOF

(** A token with its position. *)
type token = { tok : tok; loc : Diag.loc }

(** A token in a message, as written. *)
val show : tok -> string

(** The tokens of a source text, macros expanded, ending with [EOF].
    [Diag.Error] at the first lexical error. *)
val lex : file:string -> string -> token list
