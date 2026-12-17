(** The lexer: characters to tokens (Sable/sable/lexer.py). Identifiers and
    reserved words are folded to lower case; a comment that starts with "{$"
    is a directive token. Columns count code points, as Python's. *)

(** The reserved words, in the order of Python's KEYWORDS. *)
module Kw : sig
  (** One reserved word. *)
  type t =
    | And | Array | Begin | Case | Const | Div | Do | Downto | Else | End
    | For | Forward | Function | If | Implementation | In | Interface | Mod
    | Nil | Not | Of | Or | Packed | Procedure | Program | Record | Repeat
    | Set | Shl | Shr | String | Then | To | Type | Unit | Until | Uses
    | Var | While | With | Xor

  (** Every reserved word. *)
  val all : t list

  (** The word in lower case. *)
  val to_string : t -> string

  (** The reserved word a lower-case word is, if it is one. *)
  val of_string : string -> t option
end

(** The symbols. *)
module Sym : sig
  (** One symbol. *)
  type t =
    | Becomes | Le | Ge | Ne | Dotdot | Plus | Minus | Star | Slash | Eq | Lt | Gt
    | Lparen | Rparen | Lbrack | Rbrack | Comma | Semi | Colon | Dot | Caret | At

  (** longest first: maximal munch tries them in this order *)
  val all : t list

  (** The symbol as written. *)
  val to_string : t -> string
end

(** A token. *)
type tok =
  | IDENT of string        (** lower case *)
  | INT of int64 option    (** [None]: above Integer's maximum *)
  | REAL of float          (** 1.5, 2e10, 1.0E-3: the nearest double *)
  | STRING of string       (** the decoded text, one byte per character *)
  | DIRECTIVE of string    (** {$R+} -> "R+" *)
  | KEYWORD of Kw.t
  | SYM of Sym.t
  | EOF

type token = { tok : tok; text : string  (** as written *); pos : Source.pos }

(** A token in a message: Python's repr of its text, or "end of file". *)
val show_token : token -> string

(** Without ASCII white space at either end (Python's str.strip). *)
val strip_ascii : string -> string

(** The tokens of a source text, ending with [EOF]; [Source.Compile_error]
    at the first lexical error. *)
val lex : string -> token list
