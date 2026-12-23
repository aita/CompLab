(** The typed syntax tree: what the checker returns, what the reference
    interpreter runs, and what inlining and unrolling rewrite.

    Every implicit conversion of C is explicit here ([Conv]), so that each
    operator's operands already have the type it computes in. Names are
    resolved to variables with unique ids. *)

(** A scalar variable. [id] is unique in the program. *)
type var = { name : string; id : int; vty : Ty.t; vloc : Diag.loc }

(** Where an array lives. *)
type storage =
  | Arg of bool          (** an argument: external memory; [true] when const *)
  | Local                (** a local array: an internal RAM *)
  | Rom                  (** a [static const] array: a ROM *)

(** An array: element type, dimensions, storage, and initial contents
    (flattened, row-major; zeros where C would put them). *)
type arr = {
  aname : string;
  aid : int;
  elt : Ty.t;
  dims : int list;
  storage : storage;
  init : int array;
  aloc : Diag.loc;
}

(** Which way a stream carries data, seen from the function. *)
type dir = In | Out

(** A stream argument. *)
type stream = { sname : string; sid : int; selt : Ty.t; dir : dir; sloc : Diag.loc }

(** An expression of type [ty] (for void calls and writes, [ty] is unused). *)
type expr = { desc : desc; ty : Ty.t; loc : Diag.loc }

and desc =
  | Const of int
  | Var of var
  | Conv of expr                        (** to [ty] *)
  | Unop of Ast.unop * expr             (** [Lnot]: operand of any type, result int *)
  | Binop of Ast.binop * expr * expr
      (** arithmetic: operands of [ty]; shifts: left of [ty]; comparisons:
          operands of one common type, result [int]; [Land]/[Lor]: any
          scalar operands, short-circuit, result [int] *)
  | Cond of expr * expr * expr          (** arms of [ty] *)
  | Load of arr * expr list             (** one index per dimension *)
  | Assign of lval * expr               (** right side of the lvalue's type *)
  | Incdec of bool * bool * lval        (** prefix?, increment? *)
  | Call of string * arg list
  | Read of stream

(** Something that can be assigned. *)
and lval = Lvar of var | Lelem of arr * expr list

(** An argument of a call. *)
and arg = A_scalar of expr | A_array of arr | A_stream of stream

(** How to unroll a loop. *)
type unroll = Full | Factor of int

(** The directives of one loop. *)
type loop_pragma = { unroll : unroll option; pipeline : int option; max_trip : int option }

(** How to split an array into banks, and along which dimension (1 is the
    outermost; Vivado HLS counts the same way). *)
type scheme = Complete | Cyclic of int | Block of int

type partition = { scheme : scheme; dim : int }

(** The directives of a function. *)
type func_pragma = {
  resources : (string * int) list;      (** unit kind ([add], [mul], ...) to count *)
  rams : (string * int) list;           (** array name to port count *)
  partitions : (string * partition) list;
  clock : float option;                 (** target clock period in ns *)
  top : bool;
}

(** A canonical [for (T i = lo; i < hi; i += stride)]. *)
type for_loop = {
  ivar : var;
  lo : expr;                            (** of [ivar]'s type *)
  cond : expr;                          (** the whole condition *)
  step : expr;                          (** the whole step expression *)
  stride : int;
  body : stmt list;
  fp : loop_pragma;
  floc : Diag.loc;
}

(** Statements. *)
and stmt =
  | Decl_var of var * expr
  | Decl_arr of arr
  | Expr of expr
  | Write of stream * expr
  | If of expr * stmt list * stmt list
  | For of for_loop
  | While of expr * stmt list * loop_pragma * Diag.loc
  | Return of expr option

(** A parameter. *)
type param = P_scalar of var | P_array of arr | P_stream of stream

(** A function. *)
type func = {
  fname : string;
  params : param list;
  ret : Ty.t option;
  body : stmt list;
  pragma : func_pragma;
  floc : Diag.loc;
}

(** A checked program: its functions in definition order, its ROMs, and
    the name of the top-level function. *)
type program = { funcs : func list; roms : arr list; top : string }

let no_loop_pragma = { unroll = None; pipeline = None; max_trip = None }

let no_func_pragma = { resources = []; rams = []; partitions = []; clock = None; top = false }

let find_func p name = List.find (fun f -> f.fname = name) p.funcs
let size a = List.fold_left ( * ) 1 a.dims
