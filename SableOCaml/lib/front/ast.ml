(* The abstract syntax tree.

   Python counterpart: Sable/sable/ast.py.
   Book: Sable/doc/01-syntax.md.

   Nodes carry syntax and a position and nothing else. What the semantic
   analysis learns about a node goes into side tables keyed by the node.
   Python keys them by object identity; here every expression and statement
   carries a number [uid], unique within one parse, and the tables are keyed
   by it. Two nodes are the same key only if they are the same node.

   Every record has a [pos] field. Several have [name], [names], [ty], [body],
   [params] or [uses] too, with the same meaning, so a function that reads one
   of them says which record it takes: [fun (r : routine) -> r.name]. *)

open Source

(* A node and the nodes it holds are defined together, so the labels they share
   ([pos], [body]) draw the compiler's warning 30; it is off for the file. *)
[@@@warning "-30"]

type name = { pos : pos; id : string (* lower case *); text : string (* as written *) }

(* Operators, by precedence: relational, adding, multiplying. *)
type unop = Neg | Pos | Not

type binop =
  | Eq | Ne | Lt | Le | Gt | Ge | In
  | Add | Sub | Or | Xor
  | Mul | RDiv | Div | Mod | And | Shl | Shr

let unop_text = function Neg -> "-" | Pos -> "+" | Not -> "not"

let binop_text = function
  | Eq -> "=" | Ne -> "<>" | Lt -> "<" | Le -> "<=" | Gt -> ">" | Ge -> ">=" | In -> "in"
  | Add -> "+" | Sub -> "-" | Or -> "or" | Xor -> "xor"
  | Mul -> "*" | RDiv -> "/" | Div -> "div" | Mod -> "mod" | And -> "and"
  | Shl -> "shl" | Shr -> "shr"

(* The comparisons =, <>, <, <=, >, >= (not "in"). *)
let is_rel = function Eq | Ne | Lt | Le | Gt | Ge -> true | _ -> false

type expr = { uid : int; pos : pos; e : edesc }

and edesc =
  | IntLit of int64 option          (* None: above Integer's maximum *)
  | RealLit of float                (* the double nearest to the literal *)
  | StrLit of string                (* one byte per character *)
  | NilLit
  | Name of name
  | Field of expr * string * string (* base, field name (lower case), as written *)
  | Index of expr * expr * bool     (* base, index, {$R+} in force; a[i, j] = a[i][j] *)
  | Deref of expr * bool
  | Call of expr * arg list * bool
      (* the bool: {$R+} in force at "(", so value arguments and Read are checked *)
  | Unary of unop * expr
  | Binary of binop * expr * expr
  | SetCons of (expr * expr option) list
  | AddrOf of expr
  | InitList of expr list           (* an aggregate (1, 2, 3) *)

(* width and decimals: Write(x:8:3) *)
and arg = { pos : pos; expr : expr; width : expr option; decimals : expr option }

type stmt = { uid : int; pos : pos; s : sdesc }

and sdesc =
  | Assign of expr * expr * bool
  | CallStmt of expr                (* a Name (no arguments) or a Call *)
  | Compound of stmt list
  | If of expr * stmt * stmt option
  | Case of expr * case_arm list * stmt list option
  | While of expr * stmt
  | Repeat of stmt list * expr
  | For of expr * expr * expr * bool * stmt   (* var (a Name), lo, hi, downto, body *)
  | With of expr list * stmt
  | Empty

and case_arm = { pos : pos; labels : (expr * expr option) list; body : stmt }

type type_expr = { pos : pos; t : tdesc }

and tdesc =
  | TName of string * string option   (* name; U.T: the unit's name, lower case *)
  | TString of expr option
  | TEnum of name list
  | TSubrange of expr * expr
  | TArray of type_expr * type_expr    (* multi-dimensional arrays nest *)
  | TRecord of (name list * type_expr) list
  | TSet of type_expr
  | TPointer of string * string option  (* ^T, ^U.T *)

type mode = Val | Var | Const

type param = { pos : pos; mode : mode; names : name list; ty : type_expr }

type decl =
  | ConstDecl of { pos : pos; name : name; ty : type_expr option; value : expr }
  | TypeDecl of { pos : pos; name : name; ty : type_expr }
  | VarDecl of { pos : pos; names : name list; ty : type_expr }
  | Routine of routine

and routine = {
  pos : pos;
  name : name;
  params : param list;
  (* None for a procedure, or a function's body that leaves it out *)
  result : type_expr option;
  body : block option;            (* None for a forward declaration (or a heading) *)
  is_fn : bool;
}

and block = { pos : pos; decls : decl list; body : stmt (* a Compound *) }

type program = { pos : pos; name : string; uses : name list; block : block }

(* A unit (Appendix B §1). The interface has no bodies: its routines are
   headings ([body = None]). *)
type unit_ = {
  pos : pos;
  name : name;
  uses : name list;               (* the interface's uses clause *)
  intf : decl list;
  impl : decl list;
  init : stmt option;             (* the initialisation part, a Compound *)
}

type comp_unit = Program of program | Unit of unit_

let mode_string = function Val -> "val" | Var -> "var" | Const -> "const"
