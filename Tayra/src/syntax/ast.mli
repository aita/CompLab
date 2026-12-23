(** The surface syntax: what the parser returns, before any type is known.
    [_BitInt] widths are still expressions here; the checker folds them. *)

(** A type as written. *)
type tyname =
  | Tn_bitint of bool * expr      (** [_BitInt(N)]; [true] when signed *)
  | Tn_named of string            (** [int], [unsigned], [bool], [u8], [int16_t], ... *)
  | Tn_stream of string           (** [tayra_stream_T *]: the element type's name *)
  | Tn_void

(** Unary operators. *)
and unop = Neg | Plus | Bnot | Lnot

(** Binary operators, without assignment. *)
and binop =
  | Add | Sub | Mul | Div | Mod | Shl | Shr | Band | Bor | Bxor
  | Lt | Le | Gt | Ge | Eq | Ne | Land | Lor

(** An expression and where it starts. *)
and expr = { edesc : edesc; eloc : Diag.loc }

and edesc =
  | Int_lit of int * lit_suffix * bool   (** value, suffix, written in decimal? *)
  | Var of string
  | Unop of unop * expr
  | Binop of binop * expr * expr
  | Assign of binop option * expr * expr  (** [x op= e] when [Some op] *)
  | Incdec of bool * bool * expr          (** prefix?, increment?, operand *)
  | Cond of expr * expr * expr
  | Cast of tyname * expr
  | Index of expr * expr
  | Call of string * expr list

(** The suffix of an integer constant: none, [u], [wb], [uwb]. *)
and lit_suffix = Sfx_none | Sfx_u | Sfx_wb | Sfx_uwb

(** One declared name: [name[d1][d2] = init]. *)
type declarator = {
  dname : string;
  dims : expr list;             (** array dimensions, outermost first *)
  init : init option;
  dloc : Diag.loc;
}

(** An initializer: an expression or a brace list (possibly nested). *)
and init = Init_expr of expr | Init_list of init list

(** A declaration: [static const T a = ..., b[4] = {...};]. *)
type decl = { dty : tyname; static : bool; const : bool; names : declarator list }

(** A [#pragma tayra] line, split into words; [k=v] stays one word. *)
type pragma = { words : string list; ploc : Diag.loc }

(** Statements. *)
type stmt = { sdesc : sdesc; sloc : Diag.loc }

and sdesc =
  | Decl of decl
  | Expr of expr
  | If of expr * stmt * stmt option
  | For of decl * expr * expr * stmt    (** init, condition, step, body *)
  | While of expr * stmt
  | Block of stmt list
  | Return of expr option
  | Pragma of pragma
  | Empty

(** A parameter: [const T name[N]], [T name], or [tayra_stream_T *name]. *)
type param = { pty : tyname; pname : string; pdims : expr list; pconst : bool; ploc : Diag.loc }

(** A function definition. *)
type func = {
  fname : string;
  ret : tyname;
  params : param list;
  body : stmt list;
  floc : Diag.loc;
}

(** A top-level item: a function, a prototype or a [static const] array (a ROM). *)
type item =
  | Func of func
  | Proto of func                (** a prototype: [body] is empty *)
  | Global of decl * Diag.loc

(** A whole translation unit. *)
type program = item list
