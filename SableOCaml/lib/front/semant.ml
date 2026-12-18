(* Semantic analysis: scopes, types, constants, and escape analysis.

   Python counterpart: Sable/sable/semant.py.  Book: Sable/doc/02-semant.md
   (units: doc/14-units.md; reals: doc/23-real.md).  Entry points: [check]
   for a program, [program_with], [unit_interface] and [unit_implementation]
   with a [checker] that loads units.

   The result is a set of side tables keyed by AST node numbers ([info]). The
   AST is not changed. Errors are collected, not raised one at a time: an
   expression with an error gets [TError], which is compatible with
   everything, so that one mistake does not cascade into a page of messages.

   Constants are folded as they are checked (64-bit wrapping arithmetic, as
   the machine does), so that a constant expression can size an array or
   label a case.

   Escape analysis (Appel, Modern Compiler Implementation, §6.2, FindEscape)
   is done on the fly: a variable escapes, and must live in memory, if it is
   used from a routine other than the one that declares it, if its address
   is taken, or if it is an aggregate. Everything else lives in a temp.

   Symbols are mutable records compared by identity ([==]); each also has a
   number ([id]) so that the lowering can key tables by it.

   The file goes: symbols and [info], the checker, expressions (with the
   builtins), statements, types, declarations, programs and units. *)

open Source
open Ast
open Types
module Ordered_table = Sable_ir.Ordered_table

(* Constant values. *)

(* A constant's value: an integer, or a string (a one-character string is a Char). *)
type cval = CInt of int64 | CStr of string | CReal of float

let ordinal_value = function
  | CInt v -> v
  | CStr s -> if s = "" then 0L else Int64.of_int (Char.code s.[0])
  | CReal _ -> invalid_arg "ordinal_value of a real"

(* Symbols: what a name in scope stands for. *)

type var_kind = Local | Param | Result | Typedconst

(* The symbol types refer to each other ([var_sym.owner], [routine_sym.params],
   [symbol], [unit_sym.names]) and so share one recursive definition, and
   share field names ([id], [name], [ty], [level], [init]): the compiler's
   warning 30 about that is off here, and a function that reads such a field
   says which record it takes ([fun (v : var_sym) -> v.name]). *)
[@@@warning "-30"]

(* What the parser gave for a routine, and whether its body was seen. *)
type routine_syntax = {
  mutable decl : routine option;
  mutable iface : routine option;  (* its heading in the unit's interface *)
  mutable body : stmt option;      (* a Compound *)
  mutable defined : bool;
}

(* A routine, or the main program (level 0). Made by [new_routine] when its
   heading is checked; [params], [result_*], [locals] and [nested] are filled
   in then and while its body is checked. *)
type routine_sym = {
  id : int;
  name : string;                   (* lower case *)
  text : string;                   (* the name as first declared, for messages *)
  label : string;                  (* its assembly label *)
  level : int;                     (* nesting depth; the main program is 0 *)
  parent : routine_sym option;
  pos : pos;
  unit : string;                   (* the unit it belongs to ("" in the main program) *)
  mutable params : var_sym list;
  mutable result_ty : ty option;
  mutable result_var : var_sym option;
  mutable locals : var_sym list;   (* in declaration order *)
  mutable nested : routine_sym list;
  syntax : routine_syntax;
}

(* A unit named in a uses clause: the names its interface declares. *)
and unit_sym = { name : string; names : names; init : string }

and const_sym = { name : string; ty : ty; value : const_value }

(* A set constant is kept as its constructor. *)
and const_value = CV of cval | CSet of expr

and symbol =
  | SVar of var_sym
  | SRoutine of routine_sym
  | SConst of const_sym
  | SType of string * ty
  | SBuiltin of Builtin.t
  | SWithField of { stmt : int; record : int; offset : int; ty : ty }
      (* a field name made visible by "with": field of the [record]th record of the
         with statement numbered [stmt]; the record's address is in a temp, [offset]
         is the field's *)
  | SUnit of unit_sym              (* a unit named in a uses clause *)

(* A scope's names: a Python dict, whose iteration follows first insertion. *)
and names = (string, symbol) Ordered_table.t

(* A variable: a local, a parameter, a result or a typed constant. Made by
   [new_var]; [escapes] is set when the analysis finds the variable used
   from another routine or its address taken. *)
and var_sym = {
  id : int;
  name : string;
  ty : ty;
  level : int;                     (* of the routine that declares it *)
  kind : var_kind;
  mode : mode;
  mutable escapes : bool;
  init : expr option;              (* for typed constants *)
  owner : routine_sym option;
}

[@@@warning "+30"]

let is_ref v =
  v.kind = Param && (v.mode = Var || (v.mode = Const && not (is_scalar v.ty)))

let has_link r = r.level >= 2
let returns_string r = match r.result_ty with Some (TString _) -> true | _ -> false

(* The routines of the real-number library (runtime/sysreal.pas), a unit that
   every module that uses Real uses without saying so (doc/23-real.md). *)
let real_unit = "SysReal"

type call_target = CRoutine of routine_sym | CBuiltin of Builtin.t

type export = ExVar of var_sym | ExRoutine of routine_sym

(* What the analysis learned about each node, keyed by its number. One set
   is shared by all the modules of a compilation ([share]). *)
type tables = {
  alias : (int, expr) Hashtbl.t;           (* U.x read as the name x of unit U *)
  types : (int, ty) Hashtbl.t;             (* the type of an expression *)
  refs : (int, symbol) Hashtbl.t;          (* the symbol a name stands for *)
  consts : (int, cval) Hashtbl.t;          (* the value of a constant expression *)
  calls : (int, call_target) Hashtbl.t;    (* what a call calls *)
  set_ctx : (int, ty) Hashtbl.t;           (* the set type a set constructor builds *)
  with_types : (int, ty list) Hashtbl.t;   (* the record types of a with statement, by statement *)
  for_vars : (int, var_sym) Hashtbl.t;     (* the control variable of a for statement *)
}

(* Everything the analysis learned about one module (a program or a unit).
   Made by [new_info] (or [share]) and filled in by the checker; read by the
   lowering. *)
type info = {
  tables : tables;
  mutable routines : routine_sym list;     (* in order of declaration *)
  mutable main : routine_sym option;       (* the main program, or a unit's init routine *)
  mutable globals : var_sym list;          (* typed constants, in order *)
  mutable unit : string;                   (* a unit's name as declared; "" for the program *)
  mutable inits : string list;             (* V$init of each unit in uses, in order *)
  mutable exports : export list;           (* a unit's interface: .globl *)
  mutable reals : bool;                    (* the module uses Real: FP registers and SysReal *)
}

let new_tables () = {
  alias = Hashtbl.create 16; types = Hashtbl.create 256; refs = Hashtbl.create 256;
  consts = Hashtbl.create 256; calls = Hashtbl.create 64; set_ctx = Hashtbl.create 16;
  with_types = Hashtbl.create 16; for_vars = Hashtbl.create 16;
}

let new_info () = {
  tables = new_tables (); routines = []; main = None; globals = []; unit = "";
  inits = []; exports = []; reals = false;
}

(* The side tables of [info], read and written by node. *)
module Node = struct
  let type_ info (e : expr) = Hashtbl.find info.tables.types e.uid
  let type_opt info (e : expr) = Hashtbl.find_opt info.tables.types e.uid
  let set_type info (e : expr) t = Hashtbl.replace info.tables.types e.uid t

  (* the symbol a name stands for *)
  let symbol info (e : expr) = Hashtbl.find info.tables.refs e.uid
  let symbol_opt info (e : expr) = Hashtbl.find_opt info.tables.refs e.uid
  let set_symbol info (e : expr) sym = Hashtbl.replace info.tables.refs e.uid sym

  (* the value of a constant expression *)
  let const info (e : expr) = Hashtbl.find info.tables.consts e.uid
  let const_opt info (e : expr) = Hashtbl.find_opt info.tables.consts e.uid
  let has_const info (e : expr) = Hashtbl.mem info.tables.consts e.uid
  let set_const info (e : expr) v = Hashtbl.replace info.tables.consts e.uid v

  (* what a call calls *)
  let call info (e : expr) = Hashtbl.find info.tables.calls e.uid
  let call_opt info (e : expr) = Hashtbl.find_opt info.tables.calls e.uid
  let has_call info (e : expr) = Hashtbl.mem info.tables.calls e.uid
  let set_call info (e : expr) target = Hashtbl.replace info.tables.calls e.uid target

  (* U.x: the name x of unit U that stands for it *)
  let alias_opt info (e : expr) = Hashtbl.find_opt info.tables.alias e.uid
  let set_alias info (e : expr) n = Hashtbl.replace info.tables.alias e.uid n

  (* the set type a set constructor builds *)
  let set_context info (e : expr) = Hashtbl.find info.tables.set_ctx e.uid
  let set_set_context info (e : expr) t = Hashtbl.replace info.tables.set_ctx e.uid t
end

(* The elements of a constant set expression (checked already): a constructor
   of constants, a set constant's name, or + - * of those; None if not constant.
   No set holds an element outside 0..255, so only those are looked at. *)
module IntSet = Set.Make (Int)

let rec set_value (info : info) (e : expr) : IntSet.t option =
  let e = match Node.alias_opt info e with Some n -> n | None -> e in
  match e.e with
  | SetCons elems ->
      (* clamped to -1..256: past the elements a set may hold either way *)
      let clamp v = Int64.to_int (max (-1L) (min 256L (ordinal_value v))) in
      let const x = Option.map clamp (Node.const_opt info x) in
      List.fold_left
        (fun acc (lo, hi) ->
          match acc, const lo, (match hi with None -> const lo | Some h -> const h) with
          | Some s, Some a, Some b ->
              let a = max a 0 and b = min b 255 in
              Some (IntSet.union s (IntSet.of_seq (Seq.init (max 0 (b - a + 1)) (fun k -> a + k))))
          | _ -> None)
        (Some IntSet.empty) elems
  | Name _ -> (
      match Node.symbol_opt info e with
      | Some (SConst { value = CSet cons; _ }) -> set_value info cons
      | _ -> None)
  | Binary ((Add | Sub | Mul) as op, l, r) -> (
      match set_value info l, set_value info r with
      | Some a, Some b ->
          Some ((match op with Add -> IntSet.union | Sub -> IntSet.diff | _ -> IntSet.inter) a b)
      | _ -> None)
  | _ -> None

(* Sorted integers as runs lo..hi. *)
let int_ranges (xs : IntSet.t) : (int * int) list =
  List.rev
    (IntSet.fold
       (fun x acc ->
         match acc with
         | (lo, hi) :: rest when hi = x - 1 -> (lo, x) :: rest
         | _ -> (x, x) :: acc)
       xs [])

let share i =
  { i with routines = []; main = None; globals = []; unit = ""; inits = []; exports = [];
           reals = false }

(* The names visible in one routine (or the top level): its own, and its
   [parent]'s. Made when a routine's body is checked, dropped after it. *)
type scope = {
  parent : scope option;
  routine : routine_sym option;   (* the routine the scope belongs to *)
  names : names;
}

let new_scope parent routine : scope = { parent; routine; names = Ordered_table.create () }

let rec lookup (s : scope) name =
  match Ordered_table.find_opt s.names name with
  | Some _ as r -> r
  | None -> (match s.parent with Some p -> lookup p name | None -> None)

let ids = ref 0
let fresh_id () = incr ids; !ids

let new_var ?(mode = Val) ?(escapes = false) ?init ?owner name ty level kind : var_sym =
  { id = fresh_id (); name; ty; level; kind; mode; escapes; init; owner }

let new_routine ?parent ?decl ?(unit = "") ?(defined = false) name label level pos : routine_sym =
  { id = fresh_id (); name; label; level; parent; params = []; result_ty = None;
    result_var = None; locals = []; nested = []; pos; unit;
    syntax = { decl; iface = None; body = None; defined };
    text = (match decl with Some (d : routine) -> d.name.text | None -> name) }

(* Python's arithmetic folded into 64 bits; Int64 wraps the same way. *)
let fold op a b : int64 option =
  let open Int64 in
  match op with
  | Ast.Add -> Some (add a b)
  | Sub -> Some (sub a b)
  | Mul -> Some (mul a b)
  | Div -> if b = 0L then None else Some (div a b)
  | Mod -> if b = 0L then None else Some (rem a b)
  | And -> Some (logand a b)
  | Or -> Some (logor a b)
  | Xor -> Some (logxor a b)
  | Shl -> Some (shift_left a (to_int (logand b 63L)))
  | Shr -> Some (shift_right_logical a (to_int (logand b 63L)))
  | RDiv | Eq | Ne | Lt | Le | Gt | Ge | In -> None

(* a op b for a relational operator, on integers or reals (IEEE: a NaN is
   unordered). *)
let compare_values op a b =
  match op with
  | Ast.Eq -> a = b
  | Ne -> a <> b
  | Lt -> a < b
  | Le -> a <= b
  | Gt -> a > b
  | Ge -> a >= b
  | _ -> invalid_arg "compare_values: not a relational operator"

(* x op y for + - * / on reals; the caller has ruled out a zero divisor. *)
let real_fold op (x : float) y =
  match op with
  | Ast.Add -> x +. y
  | Sub -> x -. y
  | Mul -> x *. y
  | RDiv -> x /. y
  | _ -> invalid_arg "real_fold: not an operator on reals"

(* The codes of run-time errors that RunError may raise (doc/A-language.md). *)
let run_error_codes = [ 106L; 200L; 201L; 203L; 204L; 207L ]

let is_stringish t =
  match t with
  | TString _ | TChar -> true
  | TSub _ -> (match base_of t with TChar -> true | _ -> false)
  | _ -> false

(* A var argument must have the parameter's type. A string variable passes if
   it is at least as long as the parameter's type: the callee may write that many. *)
let same_for_var p a =
  if p == a || is_error a then true
  else
    match p, a with
    | TString { maxlen = pm }, TString { maxlen = am } -> am >= pm
    | _ ->
        is_ordinal p && is_ordinal a && same_ordinal_family p a && bounds p = bounds a
        && size_of p = size_of a

(* Can sets a and b meet in + - * or a comparison? Their elements must have
   the same host type (a set of Char and a set of 0..63 cannot). *)
let same_set_family a b =
  match a, b with
  | TSet { base = x; _ }, TSet { base = y; _ } ->
      is_error x || is_error y || same_ordinal_family x y
  | _ -> false

(* The checker's state, scopes and name lookup. *)

(* Finds and reads the interface of the unit a uses clause names; raises
   Compile_error (unit not found, circular reference, ...) if it cannot. *)
type loader = name -> unit_sym

(* The state of one check: made by [new_checker] for a program, a unit's
   interface or its implementation; [errors], [routine], [loops] and [scope]
   change as declarations and statements are checked. *)
type checker = {
  info : info;                        (* what is learned; its tables are shared by the units *)
  load : loader option;                     (* reads a unit named in a uses clause *)
  qual : (int, unit_sym) Hashtbl.t;         (* the alias of U.x -> U *)
  mutable errors : (pos * string) list;     (* reversed *)
  mutable routine : routine_sym option;     (* the routine whose body is being checked *)
  mutable loops : int;                      (* how many loops enclose the statement *)
  mutable scope : scope;                    (* the innermost scope *)
  with_records : (int, expr list) Hashtbl.t;  (* a with's records, for const_root *)
}

(* Record an error; the expression it is about gets the type [TError]. *)
let err checker pos msg =
  checker.errors <- (pos, msg) :: checker.errors;
  TError

let err_ checker pos msg = ignore (err checker pos msg)

(* [err] and [err_] with a printf format. *)
let errf checker pos fmt = Printf.ksprintf (err checker pos) fmt
let errf_ checker pos fmt = Printf.ksprintf (err_ checker pos) fmt

(* The outermost scope: the predefined types, constants and routines. *)
let top_scope () =
  let top = new_scope None None in
  let add name sym = Ordered_table.replace top.names name sym in
  let add_const name ty v = add name (SConst { name; ty; value = CV (CInt v) }) in
  List.iter
    (fun (n, t) -> add n (SType (n, t)))
    [ ("integer", TInt); ("longint", TInt); ("byte", byte); ("char", TChar); ("boolean", TBool);
      ("real", TReal); ("double", TReal); ("string", string255) ];
  add_const "false" TBool 0L;
  add_const "true" TBool 1L;
  add_const "maxint" TInt int_max;
  add_const "maxlongint" TInt int_max;
  List.iter (fun b -> add (Builtin.to_string b) (SBuiltin b)) Builtin.all;
  top

let new_checker ?info ?load () =
  { info = (match info with Some i -> i | None -> new_info ()); load; qual = Hashtbl.create 16;
    errors = []; routine = None; loops = 0; scope = top_scope ();
    with_records = Hashtbl.create 16 }

let set_const checker (e : expr) v = Node.set_const checker.info e v
let get_const checker (e : expr) = Node.const_opt checker.info e

(* A constant that is a number, as a real (Python's float(v) of an int or a float). *)
let num = function
  | Some (CInt v) -> Some (Int64.to_float v)
  | Some (CReal x) -> Some x
  | _ -> None

(* Int(x): x with its fraction cut off; the sign of a zero stays, and NaN,
   the infinities and every x of 2^52 or more are themselves. *)
let real_int x =
  if not (Float.abs x < 4503599627370496.0) then x
  else begin
    let r = Float.trunc x in
    if r <> 0.0 then r else Float.copy_sign 0.0 x
  end

(* Trunc(x); None outside the Integer range (or for a NaN). *)
let real_trunc x =
  if not (-9223372036854775808.0 <= x && x < 9223372036854775808.0) then None
  else Some (Int64.of_float (Float.trunc x))

(* Round(x): a half away from zero; None outside the Integer range. *)
let real_round x =
  let t = real_int x in
  let t = if x -. t >= 0.5 then t +. 1.0 else if x -. t <= -0.5 then t -. 1.0 else t in
  real_trunc t

(* A real is never made an integer without saying how. *)
let trunc_hint dst src = if src == TReal && is_ordinal dst then ": use Trunc or Round" else ""

(* Whether a value of the type is or holds a real. A record type is a DAG:
   [W1 = record a, b: W0 end] names W0 twice, so 40 such levels have 2^40
   paths; each record is visited once (by identity, [==]). *)
let has_real t =
  let seen = ref [] in
  let rec go t =
    match t with
    | TReal -> true
    | TArray { elem; _ } -> go elem
    | TRecord { fields; _ } -> (
        match List.assq_opt t !seen with
        | Some b -> b
        | None ->
            let b = List.exists (fun (_, (_, ft)) -> go ft) fields in
            seen := (t, b) :: !seen;
            b)
    | _ -> false
  in
  go t

(* A real constant expression's value: an infinity (or a NaN) is an error,
   as a literal too large is. *)
let real_const checker (e : expr) x =
  if Float.is_nan x || Float.abs x = Float.infinity
  then err_ checker e.pos "real constant out of range"
  else set_const checker e (CReal x)

let has_const checker (e : expr) = Node.has_const checker.info e

let declare checker (n : name) sym =
  (match Ordered_table.find_opt checker.scope.names n.id with
   | Some prev ->
       (* A routine may follow its own heading (forward, or in a unit's interface), not a body. *)
       let both_routines =
         (match sym, prev with SRoutine _, SRoutine pr -> not pr.syntax.defined | _ -> false) in
       if not both_routines then
         errf_ checker n.pos "'%s' is already declared in this scope" n.text
   | None -> (
       (* In a function's own scope its name is the result, as in Turbo Pascal. *)
       match checker.scope.routine with
       | Some r when r.result_ty <> None && n.id = r.name ->
           errf_ checker n.pos "'%s' is already declared in this scope" n.text
       | _ -> ()));
  Ordered_table.replace checker.scope.names n.id sym

(* [info.tables.alias.get(e, e)] *)
let unaliased checker (e : expr) = match Node.alias_opt checker.info e with Some n -> n | None -> e

(* U.x, where U names a unit (and no other name hides it), is the name x of
   that unit's interface: a Name made for it, looked up there. *)
let unalias checker (e : expr) : expr =
  match e.e with
  | Field (({ e = Name bn; _ } as b), f, ftext) -> (
      match Node.alias_opt checker.info e with
      | Some n -> n
      | None -> (
          match lookup checker.scope bn.id with
          | Some (SUnit u) ->
              let n =
                { uid = Parser.fresh (); pos = b.pos;
                  e = Name { pos = b.pos; id = f;
                             text = bn.text ^ "." ^ (if ftext = "" then f else ftext) } }
              in
              Node.set_alias checker.info e n;
              Hashtbl.replace checker.qual n.uid u;
              n
          | _ -> e))
  | _ -> e

let lookup_name checker (e : expr) (n : name) =
  match Hashtbl.find_opt checker.qual e.uid with
  | Some u -> Ordered_table.find_opt u.names n.id
  | None -> lookup checker.scope n.id

(* A type's name, maybe qualified (U.T). *)
let lookup_in checker unit name =
  match unit with
  | None -> lookup checker.scope name
  | Some u -> (
      match lookup checker.scope u with
      | Some (SUnit us) -> Ordered_table.find_opt us.names name
      | _ -> None)

(* A variable used from a routine other than its owner escapes (it must live
   in the frame, where the inner routine can reach it). *)
let touch checker (v : var_sym) =
  match checker.routine, v.owner with
  | Some r, Some o when o != r && v.kind <> Typedconst -> v.escapes <- true
  | _ -> ()

(* Whether the routine being checked is [r] or nested in it. *)
let inside checker (r : routine_sym) =
  let rec go = function Some x -> x == r || go x.parent | None -> false in
  go checker.routine

(* Whether [e] denotes a variable (something that can be assigned to). *)
let rec is_designator checker (e : expr) =
  let e = unaliased checker e in
  match e.e with
  | Name _ ->
      (match Node.symbol_opt checker.info e with Some (SVar _ | SWithField _) -> true | _ -> false)
  | Field (b, _, _) | Index (b, _, _) -> is_designator checker b
  | Deref _ -> true
  | _ -> false

(* The const parameter a designator is part of (cs[1], cr.f, a field named
   in [with cr do]), if any, with the position to report; through a pointer
   (cp^.f) it is not the parameter that changes. *)

let const_root checker (e : expr) : (string * pos) option =
  let rec go at (e : expr) =
    let e = unaliased checker e in
    match e.e with
    | Name n -> (
        match Node.symbol_opt checker.info e with
        | Some (SWithField { stmt; record; _ }) ->
            let base = List.nth (Hashtbl.find checker.with_records stmt) record in
            go (Some (Option.value at ~default:n.pos)) base
        | Some (SVar v) when v.kind = Param && v.mode = Const ->
            Some (n.text, Option.value at ~default:n.pos)
        | _ -> None)
    | Field (b, _, _) | Index (b, _, _) -> go at b
    | _ -> None
  in
  go None e

(* e is about to be changed (Inc, Read, a var argument...): not a const parameter. *)
let no_const checker (e : expr) =
  match const_root checker e with
  | Some (text, pos) -> errf_ checker pos "cannot modify the const parameter '%s'" text
  | None -> ()

(* The address of the designator's root variable is needed. *)
let rec address_taken checker (e : expr) =
  let e = unaliased checker e in
  match e.e with
  | Name _ ->
      (match Node.symbol_opt checker.info e with
       | Some (SVar v) when not (is_ref v) -> v.escapes <- true
       | _ -> ())
  | Field (b, _, _) | Index (b, _, _) ->
      (match Node.type_opt checker.info b with
       | Some (TPointer _) -> ()
       | _ -> address_taken checker b)
  | _ -> ()

(* The bounds of a set element or a case label: lo, or lo and hi. *)
let range_exprs (lo, hi) = lo :: Option.to_list hi

(* The type of a set constructor: the context's, else a set of the
   elements' base type (of 0..255 for integers and characters). *)
let set_cons_type want base mixed =
  match want with
  (* an untyped [] (the other side of [] = [k]) wants nothing: its small
     set would drop k = 255. A set of other elements than the one wanted
     keeps its own type, so that ['a'] is no set of 0..63: where it stands
     reports the mismatch (unless the elements were reported already). *)
  | Some (TSet { base = elem; _ } as w)
    when (not (is_error elem))
         && (mixed
            || match base with
               | None | Some TError -> true
               | Some b -> same_ordinal_family b elem) ->
      w
  | _ -> (
      match base with
      | Some (TError | TEnum _ | TBool) | None ->
          TSet { base = Option.value base ~default:TError; name = "" }
      | Some b -> TSet { base = TSub { base = b; lo = 0L; hi = 255L; name = "" }; name = "" })

(* Expressions: each gets a type, and a constant value when it has one. *)

(* The type of an expression, recorded for the lowering. A qualified name U.x
   is checked as its alias, and what is learned is copied to the original. *)

(* + - * / with a real on either side, or / on integers: an integer operand
   is converted to a real first. *)
let real_arithmetic checker (e : expr) op lv rv : ty =
  match num lv, num rv with
  | Some _, Some y when op = RDiv && y = 0.0 ->
      err checker e.pos "division by zero in a constant expression"
  | Some x, Some y ->
      real_const checker e (real_fold op x y);
      TReal
  | _ -> TReal

(* A comparison with a real on one side: the other side must be a number. *)
let real_comparison checker (e : expr) op lt rt lv rv : ty =
  if not (is_numeric lt && is_numeric rt) then
    errf checker e.pos "cannot compare %s with %s" (show lt) (show rt)
  else begin
    (match num lv, num rv with
     | Some x, Some y -> set_const checker e (CInt (if compare_values op x y then 1L else 0L))
     | _ -> ());
    TBool
  end

(* =, <>, <, <=, >, >= on ordinals, strings, pointers (= and <> only) and
   sets (no < or >). *)
let comparison checker (e : expr) op lt rt lv rv : ty =
  if is_ordinal lt && is_ordinal rt then begin
    if not (same_ordinal_family lt rt) then
      errf checker e.pos "cannot compare %s with %s" (show lt) (show rt)
    else begin
      (match lv, rv with
       | Some lv, Some rv ->
           let res = compare_values op (ordinal_value lv) (ordinal_value rv) in
           set_const checker e (CInt (if res then 1L else 0L))
       | _ -> ());
      TBool
    end
  end
  else if is_stringish lt && is_stringish rt then TBool
  else
    match lt, rt with
    | (TPointer _ | TNil), (TPointer _ | TNil) when op = Eq || op = Ne -> TBool
    | TSet _, TSet _ when List.mem op [ Eq; Ne; Le; Ge ] && same_set_family lt rt -> TBool
    | _ -> errf checker e.pos "cannot compare %s with %s" (show lt) (show rt)

let rec expr ?want ?(stmt = false) checker (e : expr) : ty =
  let a = unalias checker e in
  let t = expr_ checker a want stmt in
  if t == TReal then checker.info.reals <- true;
  Node.set_type checker.info a t;
  if a != e then begin
    Node.set_type checker.info e t;
    (match Node.const_opt checker.info a with
     | Some v -> Node.set_const checker.info e v
     | None -> ());
    match Node.call_opt checker.info a with
    | Some v -> Node.set_call checker.info e v
    | None -> ()
  end;
  t

and expr_ checker (e : expr) want stmt : ty =
  match e.e with
  | InitList _ -> err checker e.pos "a parenthesised list is only the value of a typed constant"
  | IntLit None -> err checker e.pos "integer constant out of range"
  | IntLit (Some v) ->
      set_const checker e (CInt v);
      TInt
  | RealLit v ->
      set_const checker e (CReal v);
      TReal
  | StrLit s ->
      set_const checker e (CStr s);
      if String.length s = 1 then TChar else TString { maxlen = max (String.length s) 1 }
  | NilLit -> TNil
  | Name n -> name checker e n stmt
  | Field (b, f, ftext) -> (
      let bt = expr checker b in
      match bt with
      | TError -> bt
      | TRecord { fields; _ } -> (
          match List.assoc_opt f fields with
          | Some (_, ft) -> ft
          | None -> errf checker e.pos "no field '%s'" ftext)
      | _ -> errf checker e.pos "'%s' has no fields" (show bt))
  | Index (b, ix, _) -> index checker e b ix
  | Deref (b, _) -> (
      let bt = expr checker b in
      match bt with
      | TError -> bt
      | TPointer { target = Some t; _ } -> t
      | _ -> errf checker e.pos "'%s' is not a pointer" (show bt))
  | Call (fn, args, _) -> call checker e fn args stmt
  | Unary (op, x) -> unary checker e op x want
  | Binary (op, l, r) -> binary checker e op l r want
  | SetCons elems -> set_cons checker e elems want
  | AddrOf x ->
      let xt = expr checker x in
      if not (is_designator checker x) then err checker e.pos "'@' needs a variable"
      else begin
        address_taken checker x;
        TPointer { target = Some xt; name = "" }
      end

(* not, - and + on a number (or a Boolean for not), folded when constant. *)
and unary checker (e : expr) op x want : ty =
  let xt = expr ?want checker x in
  let xv = get_const checker x in
  if is_error xt then xt
  else if op = Not then
    match base_of xt with
    | TBool ->
        (match xv with
         | Some v -> set_const checker e (CInt (Int64.sub 1L (ordinal_value v)))
         | None -> ());
        TBool
    | TInt ->
        (match xv with Some (CInt v) -> set_const checker e (CInt (Int64.lognot v)) | _ -> ());
        TInt
    | _ -> errf checker e.pos "'not' on %s" (show xt)
  else if xt == TReal then begin
    let sign v = if op = Neg then -.v else v in
    (match xv with
     | Some (CReal v) -> set_const checker e (CReal (sign v))
     | Some (CInt v) -> set_const checker e (CReal (sign (Int64.to_float v)))
     | _ -> ());
    TReal
  end
  else
    match base_of xt with
    | TInt ->
        (match xv with
         | Some (CInt v) -> set_const checker e (CInt (if op = Neg then Int64.neg v else v))
         | _ -> ());
        TInt
    | _ -> errf checker e.pos "'%s' on %s" (unop_text op) (show xt)

(* b[ix]: a string's character or an array's element; a constant index must
   lie in the bounds. *)
and index checker (e : expr) b ix : ty =
  let bt = expr checker b in
  let it = expr checker ix in
  match bt with
  | TError -> bt
  | TString { maxlen } ->
      (match base_of it with
       | TInt | TError -> (
           match get_const checker ix with
           | Some (CInt v)
             when Int64.compare v 0L < 0 || Int64.compare v (Int64.of_int maxlen) > 0 ->
               err_ checker ix.pos "constant index out of range"
           | _ -> ())
       | _ -> err_ checker ix.pos "string index must be an integer");
      TChar
  | TArray { index; elem; _ } ->
      if not (assignable index it) then
        errf_ checker ix.pos "index of type %s for %s" (show it) (show index);
      (match get_const checker ix with
       | Some v when is_ordinal it ->
           let lo, hi = bounds index in
           let o = ordinal_value v in
           if not (Int64.compare lo o <= 0 && Int64.compare o hi <= 0) then
             err_ checker ix.pos "constant index out of range"
       | _ -> ());
      elem
  | _ -> errf checker e.pos "'%s' cannot be indexed" (show bt)

(* A set constructor [a, b..c]: its set type comes from the context ([want])
   or else from its elements. A constant element must lie in the base type. *)
and set_cons checker (e : expr) elems want : ty =
  let base, mixed = set_elements_base checker elems in
  let st = set_cons_type want base mixed in
  Node.set_set_context checker.info e st;
  (match st with
   | TSet { base = elem; _ } when not (is_error elem) -> check_set_elements checker elems elem
   | _ -> ());
  st

(* The base type of the first ordinal element (after an erroneous one), and
   whether elements of different types were reported. *)
and set_elements_base checker elems =
  let mixed = ref false in
  let element base x =
    let xt = expr checker x in
    if (not (is_ordinal xt)) && not (is_error xt) then begin
      err_ checker x.pos "set elements must be ordinal";
      base
    end
    else
      match base with
      | None | Some TError -> Some (base_of xt)
      | Some b ->
          if not (same_ordinal_family b xt) then begin
            err_ checker x.pos "set elements of different types";
            mixed := true
          end;
          base
  in
  let base = List.fold_left element None (List.concat_map range_exprs elems) in
  (base, !mixed)

(* A constant element must be one of the set's (a variable one is dropped). *)
and check_set_elements checker elems elem =
  let slo, shi = bounds elem in
  let element (x : expr) =
    match get_const checker x, Node.type_opt checker.info x with
    | Some v, Some xt when is_ordinal xt && same_ordinal_family xt elem ->
        let o = ordinal_value v in
        if Int64.compare o slo < 0 || Int64.compare o shi > 0 then begin
          let msg = "constant set element out of range" in
          (* a constructor may be checked twice *)
          if not (List.mem (x.pos, msg) checker.errors) then err_ checker x.pos msg
        end
    | _ -> ()
  in
  List.iter (fun range -> List.iter element (range_exprs range)) elems

(* The type of a binary operation, and its value if both sides are constants. *)
and binary checker (e : expr) op l r want : ty =
  let lt, rt = binary_operands checker op l r want in
  let lv = get_const checker l and rv = get_const checker r in
  if is_error lt || is_error rt then TError
  else begin
    let lb = base_of lt and rb = base_of rt in
    if op = In then membership checker e lt rt
    else if is_rel op then
      if lt == TReal || rt == TReal then real_comparison checker e op lt rt lv rv
      else comparison checker e op lt rt lv rv
    else if List.mem op [ And; Or; Xor ] && lb = TBool && rb = TBool then begin
      (match lv, rv with
       | Some lv, Some rv ->
           let folded = fold op (ordinal_value lv) (ordinal_value rv) in
           Option.iter (fun v -> set_const checker e (CInt v)) folded
       | _ -> ());
      TBool
    end
    else if op = Add && is_stringish lt && is_stringish rt then concatenation checker e lv rv
    else arithmetic checker e op lt rt lv rv
  end

(* The types of both sides: a set constructor on one side takes its type
   from the other side. *)
and binary_operands checker op l r want =
  let lt = expr ?want:(match op with Add | Sub | Mul -> want | _ -> None) checker l in
  if op = In then (lt, expr checker r)
  else begin
    let rt = expr ?want:(match lt with TSet _ -> Some lt | _ -> None) checker r in
    match rt, l.e with TSet _, SetCons _ -> (expr ~want:rt checker l, rt) | _ -> (lt, rt)
  end

(* x in s *)
and membership checker (e : expr) lt rt =
  match rt with
  | TSet { base = elem; _ } ->
      if (not (same_ordinal_family lt elem)) && not (is_error elem) then
        errf checker e.pos "%s is not an element type of %s" (show lt) (show rt)
      else TBool
  | _ -> err checker e.pos "'in' needs a set on the right"

(* s + t on strings (or Chars), folded when both are constants. *)
and concatenation checker (e : expr) lv rv =
  (match lv, rv with
   | Some (CStr a), Some (CStr b) ->
       let s = a ^ b in
       if String.length s > 255 then
         err_ checker e.pos "string constant longer than 255 characters";
       set_const checker e (CStr (if String.length s > 255 then String.sub s 0 255 else s))
   | _ -> ());
  string255

(* + - * / div mod and the shifts: on sets, reals or integers. *)
and arithmetic checker (e : expr) op lt rt lv rv =
  let lb = base_of lt and rb = base_of rt in
  let has_real = lt == TReal || rt == TReal in
  match lt, rt with
  | TSet _, TSet _ when List.mem op [ Add; Sub; Mul ] && same_set_family lt rt ->
      (* a set in memory on either side makes the result one: no element is lost *)
      if is_small_set lt && not (is_small_set rt) then rt else lt
  | _ when List.mem op [ Add; Sub; Mul; RDiv ] && is_numeric lt && is_numeric rt
           && (op = RDiv || has_real) ->
      real_arithmetic checker e op lv rv
  | _ when (op = Div || op = Mod) && has_real ->
      let msg = Printf.sprintf "'%s' is integer division; '/' divides reals" (binop_text op) in
      err checker e.pos msg
  | _ when lb = TInt && rb = TInt && not (is_rel op || op = In) -> (
      match lv, rv with
      | Some (CInt a), Some (CInt b) -> (
          match fold op a b with
          | None -> err checker e.pos "division by zero in a constant expression"
          | Some v ->
              set_const checker e (CInt v);
              TInt)
      | _ -> TInt)
  | _ ->
      let msg =
        Printf.sprintf "operator '%s' on %s and %s" (binop_text op) (show lt) (show rt)
      in
      err checker e.pos msg

and name checker (e : expr) (n : name) stmt : ty =
  match lookup_name checker e n with
  | None -> errf checker e.pos "'%s' is not declared" n.text
  | Some sym -> (
      Node.set_symbol checker.info e sym;
      match sym with
      | SVar v -> touch checker v; v.ty
      | SConst { ty; value; _ } ->
          (match value with CV v -> set_const checker e v | CSet _ -> ());
          ty
      | SWithField { ty; _ } -> ty
      | SType _ -> errf checker e.pos "type '%s' used as a value" n.text
      | SRoutine r ->
          Node.set_call checker.info e (CRoutine r);
          check_args checker e r [] stmt
      | SBuiltin b ->
          Node.set_call checker.info e (CBuiltin b);
          builtin checker e b [] stmt
      | SUnit _ -> errf checker e.pos "unit '%s' used as a value" n.text)

and call checker (e : expr) (fn : expr) args stmt : ty =
  let fn = unalias checker fn in
  match fn.e with
  | Name n -> (
      match lookup_name checker fn n with
      | None -> errf checker e.pos "'%s' is not declared" n.text
      | Some sym -> (
          Node.set_symbol checker.info fn sym;
          match sym with
          | SRoutine r ->
              Node.set_call checker.info e (CRoutine r);
              check_args checker e r args stmt
          | SBuiltin b ->
              Node.set_call checker.info e (CBuiltin b);
              builtin checker e b args stmt
          | SType (_, st) when List.length args = 1 ->
              (* a type cast between ordinal types, e.g. Char(65) or Color(2) *)
              let a = (List.hd args).expr in
              let at = expr checker a in
              if is_ordinal st && (is_ordinal at || is_error at) then begin
                (* a one-byte type keeps the low byte, as Chr does *)
                (match get_const checker a with
                 | Some v ->
                     let n = ordinal_value v in
                     set_const checker e (CInt (if size_of st = 1 then Int64.logand n 255L else n))
                 | None -> ());
                Node.set_call checker.info e (CBuiltin Builtin.Cast);
                st
              end
              else errf checker e.pos "'%s' is not a routine" n.text
          | _ -> errf checker e.pos "'%s' is not a routine" n.text))
  | _ -> err checker e.pos "only a routine can be called"

and check_args checker (e : expr) (r : routine_sym) (args : arg list) stmt : ty =
  if r.result_ty = None && not stmt then
    errf checker e.pos "procedure '%s' used as a value" r.text
  else begin
    if List.length args <> List.length r.params then
      errf_ checker e.pos "'%s' takes %d arguments, %d given" r.text (List.length r.params)
        (List.length args);
    let rec zip (a : arg list) (p : var_sym list) =
      match a, p with
      | a :: ar, p :: pr ->
          if a.width <> None then err_ checker a.pos "a width is allowed only in Write and Str";
          let at = expr ~want:p.ty checker a.expr in
          if p.mode = Var then begin
            if not (is_designator checker a.expr) then
              err_ checker a.pos "a var argument must be a variable"
            else if not (same_for_var p.ty at) then
              errf_ checker a.pos "var argument of type %s for %s" (show at) (show p.ty)
            else no_const checker a.expr;
            address_taken checker a.expr
          end
          else if not (assignable p.ty at) then
            errf_ checker a.pos "argument of type %s for %s%s" (show at) (show p.ty)
              (trunc_hint p.ty at)
          else if p.mode = Const && (not (is_scalar p.ty)) && is_designator checker a.expr then
            address_taken checker a.expr;
          zip ar pr
      | _ -> ()
    in
    zip args r.params;
    match r.result_ty with Some t -> t | None -> TError
  end

(* A call of a builtin: first whether it is used as a procedure or as a
   function, then its arguments. Only Write and Writeln take widths. *)
and builtin checker (e : expr) (name : Builtin.t) (args : arg list) stmt : ty =
  let text = Builtin.to_string name in
  if Builtin.is_procedure name && not stmt then errf checker e.pos "'%s' is a procedure" text
  else begin
    if (not (Builtin.is_procedure name)) && stmt then
      errf_ checker e.pos "'%s' is a function; its value is unused" text;
    match name with
    | Write | Writeln ->
        List.iter (write_arg checker) args;
        TError
    | _ ->
        if name <> Str then
          List.iter
            (fun a ->
              if a.width <> None then
                err_ checker a.pos "a width is allowed only in Write and Str")
            args;
        builtin_args checker e name args
  end

(* One argument of Write: a value that can be printed, and its format. *)
and write_arg checker (a : arg) =
  let t = expr checker a.expr in
  let printable =
    (is_ordinal t && not (is_enum (base_of t))) || is_stringish t || is_error t || t == TReal
  in
  if not printable then errf_ checker a.pos "cannot write a %s" (show t);
  format_args checker a t

(* x:w and x:w:d in Write and Str: integers; :d only for a real. *)
and format_args checker (a : arg) t =
  let check what = function
    | Some x -> (
        let xt = expr checker x in
        match base_of xt with
        | TInt | TError -> ()
        | _ -> err_ checker x.pos (what ^ " must be an integer"))
    | None -> ()
  in
  check "width" a.width;
  check "decimals" a.decimals;
  match a.decimals with
  | Some d when t != TReal && t != TError ->
      err_ checker d.pos "decimals are allowed only for a real"
  | _ -> ()

(* Report a wrong number of arguments; true when it is right. *)
and arity checker (e : expr) (name : Builtin.t) args lo hi =
  let n = List.length args in
  if not (lo <= n && n <= hi) then begin
    let text = Builtin.to_string name in
    err_ checker e.pos
      (if lo <> hi then Printf.sprintf "%s takes %d..%d arguments" text lo hi
       else Printf.sprintf "%s takes %d argument(s)" text lo);
    false
  end
  else true

(* The arguments of every builtin but Write: their number, their types, and
   the constant value of the call when the arguments are constants. *)
and builtin_args checker (e : expr) (name : Builtin.t) args : ty =
  let arity = arity checker e name args in
  let arg k = (List.nth args k).expr in
  match name with
  | Read | Readln | Break | Continue | Exit | Runerror | Inc | Dec | Halt | New | Dispose | Str ->
      builtin_procedure checker e name args;
      TError
  | Realbits | Bitsreal -> builtin_bits checker e name args
  | Sizeof ->
      if arity 1 1 then builtin_sizeof checker e (arg 0);
      TInt
  | Low | High -> if arity 1 1 then builtin_low_high checker e name (arg 0) else TError
  | Pi ->
      ignore (arity 0 0);
      set_const checker e (CReal Float.pi);
      TReal
  | _ ->
      let max_args = match name with Copy -> 3 | Pos -> 2 | _ -> 1 in
      if not (arity 1 max_args) then TError
      else begin
        let t = expr checker (arg 0) in
        if is_error t then t else builtin_function checker e name args t (get_const checker (arg 0))
      end

(* The builtin procedures but Write: Read, Break, Exit, RunError, Inc, Halt,
   New, Dispose and Str. *)
and builtin_procedure checker (e : expr) (name : Builtin.t) args =
  let text = Builtin.to_string name in
  let n = List.length args in
  let arity = arity checker e name args in
  let arg k = (List.nth args k).expr in
  match name with
  | Read | Readln -> List.iter (read_arg checker) args
  | Break | Continue ->
      ignore (arity 0 0);
      if checker.loops = 0 then err_ checker e.pos (text ^ " outside a loop")
  | Exit -> ignore (arity 0 0)
  | Runerror ->
      if arity 1 1 then begin
        ignore (expr checker (arg 0));
        match get_const checker (arg 0) with
        | Some (CInt code) when List.mem code run_error_codes -> ()
        | _ ->
            let msg = "RunError needs the constant code of a run-time error" in
            err_ checker (List.hd args).pos msg
      end
  | Inc | Dec -> if arity 1 2 then increment_args checker text args
  | Halt ->
      if arity 0 1 && n > 0 then begin
        let t = expr checker (arg 0) in
        (* the exit code would be the low byte of the real's bits *)
        if t == TReal then
          let msg =
            Printf.sprintf "argument of type %s for %s%s" (show t) (show TInt) (trunc_hint TInt t)
          in
          err_ checker (List.hd args).pos msg
      end
  | New | Dispose ->
      if arity 1 1 then begin
        let t = expr checker (arg 0) in
        let is_pointer = match t with TPointer _ | TError -> true | _ -> false in
        if (not is_pointer) || not (is_designator checker (arg 0)) then
          err_ checker (List.hd args).pos (text ^ " needs a pointer variable")
        else if name = New then no_const checker (arg 0)
      end
  | Str -> if arity 2 2 then str_args checker (List.hd args) (List.nth args 1)
  | _ -> invalid_arg ("builtin_procedure " ^ text)

(* One argument of Read: a variable of a type that can be read. *)
and read_arg checker a =
  let t = expr checker a.expr in
  if not (is_designator checker a.expr) then err_ checker a.pos "Read needs variables"
  else begin
    match base_of t, t with
    | (TInt | TChar | TError), _ | _, TString _ -> no_const checker a.expr
    | _ -> errf_ checker a.pos "cannot read a %s" (show t)
  end;
  address_taken checker a.expr

(* Inc(x) and Inc(x, step): an ordinal variable and an integer step. *)
and increment_args checker text args =
  let target = List.hd args in
  let t = expr checker target.expr in
  if (not (is_designator checker target.expr)) || ((not (is_ordinal t)) && not (is_error t))
  then err_ checker target.pos (text ^ " needs an ordinal variable")
  else no_const checker target.expr;
  match args with
  | [ _; step ] -> (
      let nt = expr checker step.expr in
      match base_of nt with
      | TInt | TError -> ()
      | _ -> err_ checker step.pos "the step must be an integer")
  | _ -> ()

(* Str(x:w:d, s): a number, its format, and a string variable. *)
and str_args checker x s =
  let t = expr checker x.expr in
  (match base_of t with
   | TInt | TError | TReal -> ()
   | _ -> err_ checker x.pos "Str converts an integer or a real");
  format_args checker x t;
  if s.width <> None then err_ checker s.pos "a width is allowed only in Write and Str";
  let st = expr checker s.expr in
  let is_string = match st with TString _ | TError -> true | _ -> false in
  if (not is_string) || not (is_designator checker s.expr) then
    err_ checker s.pos "Str needs a string variable"
  else no_const checker s.expr;
  address_taken checker s.expr

(* Realbits takes a real (or an integer) and gives its bits; Bitsreal an
   integer, and gives the real with those bits. *)
and builtin_bits checker (e : expr) (name : Builtin.t) args : ty =
  let text = Builtin.to_string name in
  let arity = arity checker e name args in
  let arg k = (List.nth args k).expr in
  if arity 1 1 then begin
    let at = expr checker (arg 0) in
    let ok =
      match base_of at with
      | TReal -> name = Realbits
      | TInt -> true
      | _ -> false in
    if not ok then err_ checker (List.hd args).pos (Printf.sprintf "%s of %s" text (show at))
  end;
  checker.info.reals <- true;
  if name = Realbits then TInt else TReal

(* SizeOf takes a type or a value; either way the result is a constant. *)
and builtin_sizeof checker (e : expr) (x : expr) =
  set_const checker e (CInt (Int64.of_int (size_of (type_or_expr checker x))))

(* The argument of SizeOf, Low or High: a type's name, string[n], or an expression. *)
and type_or_expr checker (x : expr) : ty =
  let a = unalias checker x in
  match a.e with
  | Name nm when (match lookup_name checker a nm with Some (SType _) -> true | _ -> false) -> (
      match lookup_name checker a nm with Some (SType (_, t)) -> t | _ -> TError)
  | Index ({ e = Name { id = "string"; _ }; _ }, n, _) ->
      (* string[n]: no identifier is spelt "string", so this is the keyword. *)
      string_type checker a.pos n
  | _ -> expr checker a

(* string[n] *)
and string_type checker pos (n : expr) : ty =
  ignore (expr checker n);
  match get_const checker n with
  | Some (CInt k) when Int64.compare k 1L >= 0 && Int64.compare k 255L <= 0 ->
      TString { maxlen = Int64.to_int k }
  | _ -> err checker pos "string length must be a constant in 1..255"

(* Low and High of a type, a value, or an array (its index type): always a constant. *)
and builtin_low_high checker (e : expr) (name : Builtin.t) (x : expr) : ty =
  let text = Builtin.to_string name in
  let t = type_or_expr checker x in
  let t = match t with TArray { index; _ } -> index | _ -> t in
  match t with
  | TString { maxlen } ->
      set_const checker e (CInt (if name = Low then 0L else Int64.of_int maxlen));
      TInt
  | _ when is_error t -> TError                  (* reported already *)
  | _ ->
      if not (is_ordinal t) then errf checker e.pos "%s of %s" text (show t)
      else begin
        let lo, hi = bounds t in
        set_const checker e (CInt (if name = Low then lo else hi));
        t
      end

(* The builtin functions of one main argument, of type [t] and constant value
   [v] (if it has one): Ord, Chr, Succ, Pred, Abs, Sqr, Odd, UpCase and the
   real functions here, Length, Copy and Pos in [string_function]. *)
and builtin_function checker (e : expr) (name : Builtin.t) args t v : ty =
  let text = Builtin.to_string name in
  match name with
  | Ord | Chr | Succ | Pred -> ordinal_function checker e name t v
  | Abs | Sqr when t == TReal ->
      (match v with
       | Some (CReal x) -> real_const checker e (if name = Abs then Float.abs x else x *. x)
       | _ -> ());
      TReal
  | Sqrt | Sin | Cos | Arctan | Exp | Ln | Trunc | Round | Int | Frac ->
      if not (is_numeric t) then err checker e.pos (text ^ " needs a real")
      else begin
        checker.info.reals <- true;            (* an integer argument is converted to a real *)
        real_function checker e name (num v)
      end
  | Abs | Sqr | Odd | Upcase -> scalar_function checker e name t v
  | Length | Copy | Pos -> string_function checker e name args t v
  | _ -> err checker e.pos ("unknown builtin " ^ text)

(* Ord, Chr, Succ and Pred, of an argument of type [t] and constant value [v]. *)
and ordinal_function checker (e : expr) (name : Builtin.t) t v : ty =
  let char_of n = CStr (String.make 1 (Char.chr (Int64.to_int n))) in
  match name with
  | Ord ->
      if not (is_ordinal t) then err checker e.pos "Ord needs an ordinal"
      else begin
        (match v with Some v -> set_const checker e (CInt (ordinal_value v)) | None -> ());
        TInt
      end
  | Chr ->
      if base_of t <> TInt then err checker e.pos "Chr needs an integer"
      else begin
        (match v with
         | Some (CInt v) -> set_const checker e (char_of (Int64.logand v 255L))
         | _ -> ());
        TChar
      end
  | _ ->
      if not (is_ordinal t) then err checker e.pos (Builtin.to_string name ^ " needs an ordinal")
      else begin
        (match v with
         | Some v ->
             (* a Char stays a Char while it is in range *)
             let nv = Int64.add (ordinal_value v) (if name = Succ then 1L else -1L) in
             if base_of t = TChar && Int64.compare nv 0L >= 0 && Int64.compare nv 255L <= 0 then
               set_const checker e (char_of nv)
             else set_const checker e (CInt nv)
         | None -> ());
        t
      end

(* Abs and Sqr of an integer, Odd and UpCase. *)
and scalar_function checker (e : expr) (name : Builtin.t) t v : ty =
  let b = base_of t in
  match name with
  | Abs | Sqr ->
      if b <> TInt then err checker e.pos (Builtin.to_string name ^ " needs an integer")
      else begin
        (match v with
         | Some (CInt v) ->
             set_const checker e (CInt (if name = Abs then Int64.abs v else Int64.mul v v))
         | _ -> ());
        TInt
      end
  | Odd ->
      if b <> TInt then err checker e.pos "Odd needs an integer"
      else begin
        (match v with Some (CInt v) -> set_const checker e (CInt (Int64.logand v 1L)) | _ -> ());
        TBool
      end
  | _ ->
      if b <> TChar then err checker e.pos "UpCase needs a Char"
      else begin
        let upcase s = if s >= "a" && s <= "z" then String.uppercase_ascii s else s in
        (match v with Some (CStr s) -> set_const checker e (CStr (upcase s)) | _ -> ());
        TChar
      end

(* Length, Copy and Pos, whose main argument (of type [t] and constant
   value [v]) is a string. *)
and string_function checker (e : expr) (name : Builtin.t) args t v : ty =
  let n = List.length args in
  match name with
  | Length ->
      if not (is_stringish t) then err checker e.pos "Length needs a string"
      else begin
        (match v with
         | Some (CStr s) -> set_const checker e (CInt (Int64.of_int (String.length s)))
         | _ -> ());
        TInt
      end
  | Copy ->
      if n <> 3 then err checker e.pos "Copy takes 3 arguments"
      else begin
        if not (is_stringish t) then err_ checker e.pos "Copy needs a string";
        List.iteri
          (fun k a ->
            if k > 0 then begin
              let at = expr checker a.expr in
              match base_of at with
              | TInt | TError -> ()
              | _ -> err_ checker a.pos "Copy's position and count are integers"
            end)
          args;
        string255
      end
  | Pos ->
      if n <> 2 then err checker e.pos "Pos takes 2 arguments"
      else begin
        let st = expr checker (List.nth args 1).expr in
        if (not (is_stringish t)) || not (is_stringish st) then
          err_ checker e.pos "Pos needs strings";
        TInt
      end
  | _ -> invalid_arg ("string_function " ^ Builtin.to_string name)

(* A real function of a constant [x] is a constant: Trunc and Round give an
   integer (an error outside Integer), the others a real. *)
and real_function checker (e : expr) (name : Builtin.t) x : ty =
  match name, x with
  | (Trunc | Round), Some x -> (
      match (if name = Round then real_round x else real_trunc x) with
      | None -> err checker e.pos "integer constant out of range"
      | Some n ->
          set_const checker e (CInt n);
          TInt)
  | (Trunc | Round), None -> TInt
  | Int, Some x ->
      real_const checker e (real_int x);
      TReal
  | Frac, Some x ->
      real_const checker e (x -. real_int x);
      TReal
  | _ -> TReal

(* Statements: conditions, assignments, loops and the rest. *)

let condition checker (e : expr) =
  let t = expr checker e in
  match base_of t with
  | TBool | TError -> ()
  | _ -> errf_ checker e.pos "Boolean expected, %s found" (show t)

let lvalue checker (e : expr) : ty =
  let ne = unalias checker e in
  let early =
    match ne.e with
    | Name n -> (
        match lookup_name checker ne n with
        | Some (SRoutine ({ result_var = Some rv; _ } as r)) when inside checker r ->
            (* assigning to a function's own name sets its result, also from nested routines *)
            Node.set_symbol checker.info ne (SVar rv);
            touch checker rv;
            Node.set_type checker.info ne rv.ty;
            Node.set_type checker.info e rv.ty;
            Some rv.ty
        | Some (SConst _ | SRoutine _ | SUnit _) ->
            Some (errf checker ne.pos "cannot assign to '%s'" n.text)
        | Some (SVar { kind = Param; mode = Const; _ }) ->
            Some (errf checker ne.pos "cannot assign to the const parameter '%s'" n.text)
        | _ -> None)
    | _ -> None
  in
  match early with
  | Some t -> t
  | None ->
      let t = expr checker e in
      if not (is_designator checker e) then err checker e.pos "cannot assign to this expression"
      else
        match const_root checker e with
        | Some (text, pos) -> errf checker pos "cannot assign to the const parameter '%s'" text
        | None -> t

(* The label's value; None if it has none (the error is reported). *)
let case_label checker (e : expr) sel : int64 option =
  let t = expr checker e in
  match get_const checker e with
  | None -> err_ checker e.pos "case label must be a constant"; Some 0L
  | Some v ->
      if (not (same_ordinal_family t sel)) && not (is_error sel) then
        errf_ checker e.pos "case label of type %s for a %s selector" (show t) (show sel);
      if not (is_ordinal t) then None
      else
        let x = ordinal_value v in
        let lo, hi = bounds sel in
        if is_ordinal sel && same_ordinal_family t sel && (x < lo || x > hi) then begin
          (* As in Turbo Pascal: a label the selector's type cannot hold. *)
          err_ checker e.pos "constant out of range";
          None
        end
        else Some x

let rec stmt checker (s : stmt) =
  match s.s with
  | Assign (tgt, v, _) ->
      let tt = lvalue checker tgt in
      let vt = expr ~want:tt checker v in
      if not (assignable tt vt) then
        errf_ checker s.pos "cannot assign %s to %s%s" (show vt) (show tt) (trunc_hint tt vt)
  | CallStmt call ->
      ignore (expr ~stmt:true checker call);
      if not (Node.has_call checker.info call) then
        err_ checker s.pos "a statement must be an assignment or a procedure call"
  | Compound ss -> List.iter (stmt checker) ss
  | If (cond, th, el) ->
      condition checker cond;
      stmt checker th;
      Option.iter (stmt checker) el
  | While (cond, b) ->
      condition checker cond;
      checker.loops <- checker.loops + 1;
      stmt checker b;
      checker.loops <- checker.loops - 1
  | Repeat (b, cond) ->
      checker.loops <- checker.loops + 1;
      List.iter (stmt checker) b;
      checker.loops <- checker.loops - 1;
      condition checker cond
  | For (v, lo, hi, _, b) -> for_stmt checker s v lo hi b
  | Case (e, arms, el) -> case_stmt checker e arms el
  | With (recs, b) -> with_stmt checker s recs b
  | Empty -> ()

(* with r1, r2 do b: the fields of each record become names in a new scope
   around b; a later record's fields hide an earlier one's. *)
and with_stmt checker (s : stmt) recs b =
  let outer = checker.scope in
  checker.scope <- new_scope (Some checker.scope) checker.routine;
  Hashtbl.replace checker.with_records s.uid recs;
  let rts =
    List.mapi
      (fun k (r : expr) ->
        let rt = expr checker r in
        match rt with
        | TRecord { fields; _ } ->
            address_taken checker r;
            List.iter
              (fun (fname, (off, ft)) ->
                Ordered_table.replace checker.scope.names fname
                  (SWithField { stmt = s.uid; record = k; offset = off; ty = ft }))
              fields;
            rt
        | _ ->
            if not (is_error rt) then err_ checker r.pos "with needs a record";
            TRecord { fields = []; size = 0; name = ""; align = 1 })
      recs
  in
  Hashtbl.replace checker.info.tables.with_types s.uid rts;
  stmt checker b;
  checker.scope <- outer

(* case e of ...: constant labels of the selector's type, no range twice. *)
and case_stmt checker (e : expr) arms el =
  let et = expr checker e in
  if (not (is_ordinal et)) && not (is_error et) then
    err_ checker e.pos "case selector must be ordinal";
  (* seen: the label ranges so far, reversed *)
  ignore
    (List.fold_left
       (fun seen arm ->
         let seen =
           List.fold_left
             (fun seen ((lo : expr), hi) ->
               let a = case_label checker lo et in
               let b = match hi with Some h -> case_label checker h et | None -> a in
               match a, b with
               | Some a, Some b ->
                   if Int64.compare a b > 0 then
                     (err_ checker lo.pos "empty range in a case label"; seen)
                   else begin
                     List.iter
                       (fun (x, y) ->
                         if Int64.compare a y <= 0 && Int64.compare x b <= 0 then
                           err_ checker lo.pos "duplicate case label")
                       (List.rev seen);
                     (a, b) :: seen
                   end
               | _ -> seen)
             seen arm.labels
         in
         stmt checker arm.body;
         seen)
       [] arms);
  Option.iter (List.iter (stmt checker)) el

(* for v := lo to hi do b: v must be a simple local variable of an ordinal
   type, and the bounds must be assignable to it. *)
and for_stmt checker (s : stmt) (v : expr) lo hi b =
  let n = match v.e with Name n -> n | _ -> assert false in
  let sym = lookup checker.scope n.id in
  let unknown = SConst { name = "?"; ty = TError; value = CV (CInt 0L) } in
  Node.set_symbol checker.info v (Option.value sym ~default:unknown);

  (* the control variable's type, TError if it cannot be one *)
  let vt =
    match sym with
    | Some (SVar sv) when sv.kind <> Typedconst && not (is_ref sv) ->
        if sv.kind = Param && sv.mode = Const then
          errf checker n.pos "cannot modify the const parameter '%s'" n.text
        else if not (is_ordinal sv.ty) then
          err checker n.pos "the control variable must be of an ordinal type"
        else begin
          Hashtbl.replace checker.info.tables.for_vars s.uid sv;
          touch checker sv;
          sv.ty
        end
    | _ -> err checker n.pos "the control variable must be a simple variable"
  in

  List.iter
    (fun (x : expr) ->
      let et = expr ~want:vt checker x in
      if not (assignable vt et) then
        errf_ checker x.pos "bound of type %s for a %s variable" (show et) (show vt))
    [ lo; hi ];
  checker.loops <- checker.loops + 1;
  stmt checker b;
  checker.loops <- checker.loops - 1

(* Type expressions, resolved to [Types.ty] values. *)

let replace_field fields name v =
  if List.mem_assoc name fields then
    List.map (fun (n, x) -> if n = name then (n, v) else (n, x)) fields
  else fields @ [ (name, v) ]

(* The largest array or record: sizes stay far from 2^62, so that no offset
   computation overflows. *)
let max_type_size = 1 lsl 26

(* n rounded up to a multiple of a. *)
let align_up n a = (n + a - 1) / a * a

(* A pointer type ^T whose T is not declared yet: resolved when the section
   of declarations ends ([resolve_pointers]). *)
type pending_pointer = { pointer : ty; target_name : string; pos : pos }

(* The type a type expression denotes; [tname] is the name it is declared
   under ("" for an anonymous type). *)
let rec type_expr checker (te : type_expr) (tname : string) (pending : pending_pointer list ref) :
    ty =
  match te.t with
  | TName (n, u) -> named_type checker te n u
  | TString None -> string255
  | TString (Some e) -> string_type checker te.pos e
  | TEnum names ->
      let et = TEnum { name = tname; members = List.map (fun (n : name) -> n.text) names } in
      let member k n =
        declare checker n (SConst { name = n.id; ty = et; value = CV (CInt (Int64.of_int k)) })
      in
      List.iteri member names;
      et
  | TSubrange (lo, hi) -> subrange_type checker te tname lo hi
  | TArray (ix, el) ->
      let it = type_expr checker ix "" pending in
      let et = type_expr checker el "" pending in
      array_type checker te tname ix it et
  | TRecord groups -> record_type checker te tname groups pending
  | TSet b -> set_type checker te tname (type_expr checker b "" pending)
  | TPointer (tn, Some u) -> (
      match lookup_in checker (Some u) tn with
      | Some (SType (_, t)) -> TPointer { target = Some t; name = tname }
      | _ ->
          let msg = Printf.sprintf "type '%s.%s' in '^%s.%s' is not declared" u tn u tn in
          err checker te.pos msg)
  | TPointer (tn, None) -> (
      match lookup checker.scope tn with
      | Some (SType (_, t)) -> TPointer { target = Some t; name = tname }
      | _ ->
          let pointer = TPointer { target = None; name = tname } in
          pending := { pointer; target_name = tn; pos = te.pos } :: !pending;
          pointer)

(* T or U.T *)
and named_type checker te n u =
  match lookup_in checker u n with
  | Some (SType (_, t)) ->
      if has_real t then checker.info.reals <- true;
      t
  | _ ->
      let shown = match u with None -> n | Some u -> u ^ "." ^ n in
      errf checker te.pos "'%s' is not a type" shown

(* lo..hi: constant bounds of one ordinal type, lo <= hi. *)
and subrange_type checker te tname lo hi =
  let lt = expr checker lo in
  let ht = expr checker hi in
  match get_const checker lo, get_const checker hi with
  | Some _, Some _ when not (is_ordinal lt && is_ordinal ht) ->
      err checker te.pos "subrange bounds must be ordinal"
  | Some lv, Some hv ->
      if not (same_ordinal_family lt ht) then
        err checker te.pos "subrange bounds have different types"
      else begin
        let a = ordinal_value lv and b = ordinal_value hv in
        if Int64.compare a b > 0 then err checker te.pos "empty subrange"
        else TSub { base = base_of lt; lo = a; hi = b; name = tname }
      end
  | _ -> err checker te.pos "subrange bounds must be constants"

(* array [it] of et: a bounded index type, and not too large. *)
and array_type checker te tname ix it et =
  if is_error it || is_error et then TError
  else if (not (is_ordinal it)) || it = TInt then
    err checker ix.pos "array index must be a bounded ordinal type"
  else begin
    let lo, hi = bounds it in
    let d = Int64.sub hi lo in
    if Int64.compare d 0L < 0 || Int64.compare d (Int64.of_int max_type_size) >= 0
       || (Int64.to_int d + 1) * size_of et > max_type_size
    then err checker te.pos "array is too large"
    else TArray { index = it; elem = et; name = tname }
  end

(* set of bt: an ordinal type whose values lie in 0..255. *)
and set_type checker te tname bt =
  if is_error bt then bt
  else if not (is_ordinal bt) then err checker te.pos "set base must be an ordinal type"
  else begin
    let lo, hi = bounds bt in
    if Int64.compare lo 0L < 0 || Int64.compare hi 255L > 0 then
      err checker te.pos "set elements must have ordinal values in 0..255"
    else TSet { base = bt; name = tname }
  end

(* A record's fields laid out in order, each at the next offset aligned for
   it; the record is aligned for its most aligned field. *)
and record_type checker (te : type_expr) tname groups pending : ty =
  (* the fields so far and the offset after them *)
  let fields, off =
    List.fold_left
      (fun (fields, off) (names, fte) ->
        let ft = type_expr checker fte "" pending in
        if is_error ft then (fields, off)
        else begin
          let a = align_of ft in
          List.fold_left
            (fun (fields, off) (n : name) ->
              let off = align_up off a in
              if List.mem_assoc n.id fields then
                errf_ checker n.pos "duplicate field '%s'" n.text;
              (replace_field fields n.id (off, ft), off + size_of ft))
            (fields, off) names
        end)
      ([], 0) groups
  in
  let a = List.fold_left (fun m (_, (_, ft)) -> max m (align_of ft)) 1 fields in
  let size = max 1 (align_up off a) in
  if size > max_type_size then err checker te.pos "record is too large"
  else TRecord { fields; size; name = tname; align = a }

(* ^T may name a type declared later in the same section: such pointers wait
   in [pending] until the section ends, and are resolved here. *)

let resolve_pointers checker (pending : pending_pointer list ref) =
  List.iter
    (fun { pointer; target_name = name; pos } ->
      match pointer with
      | TPointer pr -> (
          match lookup checker.scope name with
          | Some (SType (_, t)) -> pr.target <- Some t
          | _ ->
              errf_ checker pos "type '%s' in '^%s' is not declared" name name;
              pr.target <- Some TError)
      | _ -> ())
    (List.rev !pending);
  pending := []

(* Declarations: constants, types, variables and routines. *)

(* The initial value of a typed constant: a constant of the type, or for an
   array a parenthesised list with one value per element. *)
let rec check_init checker (init : expr) t =
  match init.e with
  | InitList items -> (
      match t with
      | TArray { index; elem; _ } ->
          let lo, hi = bounds index in
          let want = Int64.add (Int64.sub hi lo) 1L in
          let given = List.length items in
          if Int64.compare want (Int64.of_int given) <> 0 then
            errf_ checker init.pos "%Ld values expected, %d given" want given;
          List.iter (fun it -> check_init checker it elem) items
      | _ -> err_ checker init.pos "a parenthesised list initialises only an array")
  | _ ->
      let et = expr ?want:(match t with TSet _ -> Some t | _ -> None) checker init in
      match t, et, init.e with
      | TSet _, TSet _, _ ->
          if set_value checker.info init = None then
            err_ checker init.pos "constant expression expected"
          else if not (assignable t et) then
            errf_ checker init.pos "cannot initialise %s with %s" (show t) (show et)
      | TPointer _, _, NilLit -> ()             (* the only constant pointer *)
      | _ ->
      if not (has_const checker init) then err_ checker init.pos "constant expression expected"
      else if not (assignable t et) then
        errf_ checker init.pos "cannot initialise %s with %s" (show t) (show et)
      else if is_ordinal t then begin
        let lo, hi = bounds t in
        let v = match get_const checker init with Some v -> ordinal_value v | None -> 0L in
        if Int64.compare v lo < 0 || Int64.compare v hi > 0 then
          err_ checker init.pos "constant out of range"
      end

(* The constructor of a folded set constant: its elements as ranges of literals. *)
let set_constructor checker pos (elems : IntSet.t) (t : ty) : expr =
  let base = match t with TSet { base = elem; _ } -> elem | _ -> TError in
  let lit v =
    let x = { uid = Parser.fresh (); pos; e = IntLit (Some (Int64.of_int v)) } in
    Node.set_type checker.info x base;
    set_const checker x (CInt (Int64.of_int v));
    x
  in
  let range (lo, hi) = (lit lo, if hi > lo then Some (lit hi) else None) in
  let ranges = List.map range (int_ranges elems) in
  let e = { uid = Parser.fresh (); pos; e = SetCons ranges } in
  Node.set_set_context checker.info e t;
  Node.set_type checker.info e t;
  e

(* const x = v (a constant) or const x: T = v (a typed constant, which is
   an initialised global variable). *)
let const_decl checker (name : name) (ty : type_expr option) (value : expr) (r : routine_sym) =
  match ty with
  | None -> (
      match value.e with
      | InitList _ ->
          let msg = "a parenthesised list needs a type: write 'const name: T = (...)'" in
          err_ checker value.pos msg;
          declare checker name (SConst { name = name.id; ty = TError; value = CV (CInt 0L) })
      | _ -> (
          let t = expr checker value in
          match value.e, t with
          | SetCons elems, TSet _ ->
              let constant (x, y) =
                has_const checker x && match y with None -> true | Some y -> has_const checker y
              in
              if not (List.for_all constant elems) then
                err_ checker value.pos "constant expression expected";
              declare checker name (SConst { name = name.id; ty = t; value = CSet value })
          | _, TSet _ ->
              (* L - ['q'], or another set constant's name: folded into a constructor. *)
              let elems =
                match set_value checker.info value with
                | Some s -> s
                | None -> err_ checker value.pos "constant expression expected"; IntSet.empty
              in
              let value = CSet (set_constructor checker value.pos elems t) in
              declare checker name (SConst { name = name.id; ty = t; value })
          | _ ->
              let v =
                match get_const checker value with
                | Some v -> v
                | None -> err_ checker value.pos "constant expression expected"; CInt 0L
              in
              declare checker name (SConst { name = name.id; ty = t; value = CV v })))
  | Some te ->
      let t = type_expr checker te "" (ref []) in
      check_init checker value t;
      let v = new_var ~escapes:true ~init:value ~owner:r name.id t 0 Typedconst in
      declare checker name (SVar v);
      checker.info.globals <- checker.info.globals @ [ v ]

(* The implementation repeats the interface's heading: the same parameters,
   names, modes and type names, and the same result type. *)
let same_heading (a : routine) (b : routine) =
  let ref_ (t : type_expr option) =
    match t with
    | Some { t = TName (n, u); _ } -> `Name (n, u)
    | Some { t = TString None; _ } -> `String
    | Some x -> `Other x.pos         (* Python compares the nodes by identity *)
    | None -> `None
  in
  let params (r : routine) =
    let group (g : param) = (g.mode, List.map (fun (n : name) -> n.id) g.names, ref_ (Some g.ty)) in
    List.map group r.params
  in
  params a = params b
  && ref_ a.result = ref_ b.result
  && (a.result = None) = (b.result = None)
  && a.is_fn = b.is_fn

(* The declarations of a block, in order, owned by the routine [r]. *)
(* A new routine from its heading: its label, parameters and result. *)
let routine_head checker (d : routine) (parent : routine_sym) : routine_sym =
  let label =
    if parent.level > 0 then parent.label ^ "." ^ d.name.text
    else if parent.unit <> "" then parent.unit ^ "$" ^ d.name.text
    else "P." ^ d.name.text
  in
  let r =
    new_routine ~parent ~decl:d ~unit:parent.unit d.name.id label (parent.level + 1) d.pos
  in
  declare checker d.name (SRoutine r);
  parent.nested <- parent.nested @ [ r ];
  checker.info.routines <- checker.info.routines @ [ r ];
  (* a function's name is its result: no parameter may have it, nor two parameters one name *)
  let seen = Hashtbl.create 8 in
  if d.result <> None then Hashtbl.replace seen d.name.id ();
  List.iter
    (fun (g : param) ->
      let t = type_expr checker g.ty "" (ref []) in
      List.iter
        (fun (n : name) ->
          if Hashtbl.mem seen n.id then
            errf_ checker n.pos "'%s' is already declared in this scope" n.text;
          Hashtbl.replace seen n.id ();
          let v = new_var ~mode:g.mode ~owner:r n.id t r.level Param in
          v.escapes <- (not (is_ref v)) && not (is_scalar t);   (* copied into the frame *)
          r.params <- r.params @ [ v ])
        g.names)
    d.params;
  if d.is_fn && d.result = None then
    errf_ checker d.name.pos "the function '%s' needs a result type" d.name.text;
  (match d.result with
   | Some rte ->
       let rt = type_expr checker rte "" (ref []) in
       if not (is_scalar rt || is_string rt) then
         err_ checker rte.pos "a function returns a scalar, a pointer or a string";
       r.result_ty <- Some rt;
       r.result_var <- Some (new_var ~owner:r ~escapes:(is_string rt) d.name.id rt r.level Result)
   | None -> ());
  r

let rec decls checker (ds : decl list) (r : routine_sym) =
  let pending = ref [] in
  List.iter
    (fun d ->
      match d with
      | ConstDecl { name; ty; value; _ } -> const_decl checker name ty value r
      | TypeDecl { name; ty; _ } ->
          let t = type_expr checker ty name.text pending in
          declare checker name (SType (name.id, t))
      | VarDecl { names; ty; _ } ->
          let t = type_expr checker ty "" pending in
          (* a unit's variables are always in memory: another object may read them *)
          let in_unit = r.level = 0 && r.unit <> "" in
          List.iter
            (fun (n : name) ->
              let escapes = (not (is_scalar t)) || in_unit in
              let v = new_var ~owner:r ~escapes n.id t r.level Local in
              declare checker n (SVar v);
              r.locals <- r.locals @ [ v ])
            names
      | Routine d ->
          resolve_pointers checker pending;
          routine_decl checker d r)
    ds;
  resolve_pointers checker pending

and block checker (b : Ast.block) (r : routine_sym) =
  decls checker b.decls r;
  checker.routine <- Some r;
  stmt checker b.body

(* A routine declaration: a heading (new, or the body of an earlier forward
   or interface heading, which must match it) and, if it has one, its body
   checked in a new scope. *)
and routine_decl checker (d : routine) (parent : routine_sym) =
  let r =
    match Ordered_table.find_opt checker.scope.names d.name.id with
    | Some (SRoutine prev)
      when (not prev.syntax.defined) && prev.level = parent.level + 1 && d.body = None ->
        (* a second forward heading (or a forward one after the interface's) *)
        errf_ checker d.name.pos "'%s' is already declared in this scope" d.name.text;
        prev
    | Some (SRoutine prev) when (not prev.syntax.defined) && prev.level = parent.level + 1 ->
        (* the body of a forward declaration *)
        (match prev.syntax.iface with
         | Some h when d.body <> None && not (same_heading h d) ->
             errf_ checker d.pos "'%s' does not match its heading in the interface" d.name.text
         | None -> (
             match prev.syntax.decl with
             | Some f
               when d.body <> None
                    && not (same_heading f d
                            || d.params = []
                               && (same_heading { f with params = [] } d
                                   || d.is_fn && d.result = None
                                      && same_heading { f with params = []; result = None } d)) ->
                 (* As in Turbo Pascal, the body may leave out the parameter list and
                    the result type. *)
                 errf_ checker d.pos "'%s' does not match its forward declaration" d.name.text
             | _ -> ())
         | _ -> ());
        prev
    | _ -> routine_head checker d parent
  in
  match d.body with
  | None -> ()
  | Some body ->
      begin
        r.syntax.defined <- true;
        r.syntax.decl <- Some d;
        let outer_scope = checker.scope and outer_routine = checker.routine in
        checker.scope <- new_scope (Some checker.scope) (Some r);
        checker.routine <- Some r;
        let bind (v : var_sym) = Ordered_table.replace checker.scope.names v.name (SVar v) in
        List.iter bind r.params;
        block checker body r;
        r.syntax.body <- Some body.body;
        checker.scope <- outer_scope;
        checker.routine <- outer_routine
      end

(* Raise the errors collected so far, sorted by position, if there are any. *)
let raise_errors checker =
  if checker.errors <> [] then raise (Compile_error (sort_diags (List.rev checker.errors)))

(* Every forward or interface heading must have got its body. *)
let check_defined checker (main : routine_sym) =
  List.iter
    (fun r ->
      if (not r.syntax.defined) && r != main then
        match r.syntax.iface with
        | Some h ->
            errf_ checker r.pos "'%s' is declared in the interface but not implemented"
              h.name.text
        | None ->
            errf_ checker r.pos "forward routine '%s' is never defined" r.text)
    checker.info.routines

(* Programs and units: the entry points of the analysis. *)

(* uses A, B: a scope for each unit's interface, in order, inside the builtins
   and outside one's own declarations; a later one hides an earlier one. The
   unit's own name is in its scope, as a qualifier. *)
let use_units checker (ns : name list) =
  let seen = Hashtbl.create 8 in
  List.iter
    (fun (n : name) ->
      if Hashtbl.mem seen n.id then
        errf_ checker n.pos "'%s' is already declared in this scope" n.text
      else begin
        Hashtbl.replace seen n.id ();
        let u =
          match checker.load with
          | None -> raise (error n.pos (Printf.sprintf "unit '%s' not found" n.text))
          | Some load -> load n
        in
        let layer = new_scope (Some checker.scope) None in
        Ordered_table.replace layer.names n.id (SUnit u);
        Ordered_table.iter (Ordered_table.replace layer.names) u.names;
        checker.scope <- layer;
        checker.info.inits <- checker.info.inits @ [ u.init ]
      end)
    ns

(* Check a program with a given checker (one that can load units). *)
let program_with checker (prog : program) : info =
  let main = new_routine "main" "sable_main" 0 prog.pos in
  checker.info.main <- Some main;
  checker.info.routines <- checker.info.routines @ [ main ];
  checker.routine <- Some main;
  use_units checker prog.uses;
  checker.scope <- new_scope (Some checker.scope) (Some main);
  block checker prog.block main;
  main.syntax.body <- Some prog.block.body;
  check_defined checker main;
  raise_errors checker;
  checker.info

(* Check a program that uses no units. *)
let check (prog : program) : info = program_with (new_checker ()) prog

(* The first half of a unit: its uses and its interface. What the interface
   declares is what a user of the unit sees; raises on an error. *)
let unit_interface checker (u : unit_) : unit_sym =
  let name = u.name.text in
  if name = real_unit then
    List.iter
      (fun b -> Ordered_table.replace checker.scope.names (Builtin.to_string b) (SBuiltin b))
      Builtin.real_unit_only;
  let init = new_routine ~unit:name ~defined:true "init" (name ^ "$.init") 0 u.pos in
  checker.info.unit <- name;
  checker.info.main <- Some init;
  checker.info.routines <- checker.info.routines @ [ init ];
  checker.routine <- Some init;
  use_units checker u.uses;
  checker.scope <- new_scope (Some checker.scope) (Some init);
  decls checker u.intf init;
  List.iter
    (function
      | SVar v -> checker.info.exports <- checker.info.exports @ [ ExVar v ]
      | SRoutine r ->
          r.syntax.iface <- r.syntax.decl;
          checker.info.exports <- checker.info.exports @ [ ExRoutine r ]
      | _ -> ())
    (Ordered_table.values checker.scope.names);
  raise_errors checker;
  { name; names = Ordered_table.copy checker.scope.names; init = init.label }

(* The second half, in the scope the interface left: the implementation's
   declarations and the initialisation part. *)
let unit_implementation checker (u : unit_) : info =
  let init = match checker.info.main with Some m -> m | None -> assert false in
  decls checker u.impl init;
  checker.routine <- Some init;
  let body = match u.init with Some b -> b | None -> Parser.mk_s u.pos (Compound []) in
  init.syntax.body <- Some body;
  stmt checker body;
  check_defined checker init;
  raise_errors checker;
  checker.info
