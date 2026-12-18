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
   number ([vid], [rid]) so that the lowering can key tables by it.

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

type var_sym = {
  vid : int;
  vname : string;
  vty : ty;
  vlevel : int;
  vkind : var_kind;
  vmode : mode;
  mutable escapes : bool;
  vinit : expr option;             (* for typed constants *)
  vowner : routine_sym option;
}

and routine_sym = {
  rid : int;
  rname_ : string;
  label : string;
  level : int;
  parent : routine_sym option;
  mutable params : var_sym list;
  mutable result_ty : ty option;
  mutable result_var : var_sym option;
  mutable locals : var_sym list;   (* in declaration order *)
  mutable nested : routine_sym list;
  mutable decl : routine option;
  mutable body : stmt option;      (* a Compound *)
  mutable defined : bool;
  rpos_ : pos;
  runit : string;                  (* the unit it belongs to ("" in the main program) *)
  mutable iface : routine option;  (* its heading in the unit's interface *)
  rtext : string;                  (* the name as first declared (rname_ is in lower case), for messages *)
}

type const_value = CV of cval | CSet of expr  (* a set constant is kept as its constructor *)

type const_sym = { cname_ : string; cty : ty; cvalue : const_value }

type symbol =
  | SVar of var_sym
  | SRoutine of routine_sym
  | SConst of const_sym
  | SType of string * ty
  | SBuiltin of Builtin.t
  | SWithField of { with_id : int; windex : int; woffset : int; wty : ty }
      (* a field name made visible by "with": the record's address is in a temp *)
  | SUnit of unit_sym              (* a unit named in a uses clause *)

(* A unit named in a uses clause: the names its interface declares. *)
and unit_sym = { uname : string; unames : names; uinit : string }

(* A scope's names: a Python dict, whose iteration follows first insertion. *)
and names = (string, symbol) Ordered_table.t


let is_ref v =
  v.vkind = Param && (v.vmode = Var || (v.vmode = Const && not (is_scalar v.vty)))

let has_link r = r.level >= 2
let returns_string r = match r.result_ty with Some (TString _) -> true | _ -> false

(* The routines of the real-number library (runtime/sysreal.pas), a unit that
   every module that uses Real uses without saying so (doc/23-real.md). *)
let real_unit = "SysReal"

type call_target = CRoutine of routine_sym | CBuiltin of Builtin.t

type export = ExVar of var_sym | ExRoutine of routine_sym

(* Everything the analysis learned, keyed by node number. The tables keyed by
   node are shared by all the units of one compilation ([share]); the lists
   of what the module defines are its own. *)
type info = {
  alias : (int, expr) Hashtbl.t;           (* U.x read as the name x of unit U *)
  types : (int, ty) Hashtbl.t;
  refs : (int, symbol) Hashtbl.t;
  consts : (int, cval) Hashtbl.t;
  calls : (int, call_target) Hashtbl.t;
  set_ctx : (int, ty) Hashtbl.t;
  with_types : (int, ty list) Hashtbl.t;
  for_vars : (int, var_sym) Hashtbl.t;
  mutable routines : routine_sym list;     (* in order of declaration *)
  mutable main : routine_sym option;
  mutable globals : var_sym list;          (* typed constants, in order *)
  mutable unit : string;                   (* a unit's name as declared; "" for the program *)
  mutable inits : string list;             (* V$init of each unit in uses, in order *)
  mutable exports : export list;           (* a unit's interface: .globl *)
  mutable reals : bool;                    (* the module uses Real: FP registers and SysReal *)
}

let new_info () = {
  alias = Hashtbl.create 16; types = Hashtbl.create 256; refs = Hashtbl.create 256; consts = Hashtbl.create 256;
  calls = Hashtbl.create 64; set_ctx = Hashtbl.create 16; with_types = Hashtbl.create 16;
  for_vars = Hashtbl.create 16; routines = []; main = None; globals = []; unit = "";
  inits = []; exports = []; reals = false;
}

(* The elements of a constant set expression (checked already): a constructor
   of constants, a set constant's name, or + - * of those; None if not constant.
   No set holds an element outside 0..255, so only those are looked at. *)
module IntSet = Set.Make (Int)

let rec set_value (info : info) (e : expr) : IntSet.t option =
  let e = match Hashtbl.find_opt info.alias e.eid with Some n -> n | None -> e in
  match e.e with
  | SetCons elems ->
      let const x =
        Option.map (fun v -> Int64.to_int (max (-1L) (min 256L (ordinal_value v)))) (Hashtbl.find_opt info.consts x.eid)
      in
      List.fold_left
        (fun acc (lo, hi) ->
          match acc, const lo, (match hi with None -> const lo | Some h -> const h) with
          | Some s, Some a, Some b ->
              let a = max a 0 and b = min b 255 in
              Some (IntSet.union s (IntSet.of_seq (Seq.init (max 0 (b - a + 1)) (fun k -> a + k))))
          | _ -> None)
        (Some IntSet.empty) elems
  | Name _ -> (
      match Hashtbl.find_opt info.refs e.eid with
      | Some (SConst { cvalue = CSet cons; _ }) -> set_value info cons
      | _ -> None)
  | Binary ((Add | Sub | Mul) as op, l, r) -> (
      match set_value info l, set_value info r with
      | Some a, Some b -> Some ((match op with Add -> IntSet.union | Sub -> IntSet.diff | _ -> IntSet.inter) a b)
      | _ -> None)
  | _ -> None

(* Sorted integers as runs lo..hi. *)
let int_ranges (xs : IntSet.t) : (int * int) list =
  List.rev
    (IntSet.fold
       (fun x acc -> match acc with (lo, hi) :: rest when hi = x - 1 -> (lo, x) :: rest | _ -> (x, x) :: acc)
       xs [])

let share i = { i with routines = []; main = None; globals = []; unit = ""; inits = []; exports = []; reals = false }

type scope = { sparent : scope option; sroutine : routine_sym option; names : names }

let new_scope parent routine = { sparent = parent; sroutine = routine; names = Ordered_table.create () }

let rec lookup s name =
  match Ordered_table.find_opt s.names name with
  | Some _ as r -> r
  | None -> (match s.sparent with Some p -> lookup p name | None -> None)

let ids = ref 0
let fresh_id () = incr ids; !ids

let new_var ?(mode = Val) ?(escapes = false) ?init ?owner name ty level kind =
  { vid = fresh_id (); vname = name; vty = ty; vlevel = level; vkind = kind; vmode = mode;
    escapes; vinit = init; vowner = owner }

let new_routine ?parent ?decl ?(unit = "") ?(defined = false) name label level pos =
  { rid = fresh_id (); rname_ = name; label; level; parent; params = []; result_ty = None;
    result_var = None; locals = []; nested = []; decl; body = None; defined;
    rpos_ = pos; runit = unit; iface = None;
    rtext = (match decl with Some (d : routine) -> d.rname.text | None -> name) }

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
  | TSet { sbase = x; _ }, TSet { sbase = y; _ } -> is_error x || is_error y || same_ordinal_family x y
  | _ -> false

(* The checker's state, scopes and name lookup. *)

(* Finds and reads the interface of the unit a uses clause names; raises
   Compile_error (unit not found, circular reference, ...) if it cannot. *)
type loader = name -> unit_sym

type checker = {
  info : info;
  load : loader option;
  qual : (int, unit_sym) Hashtbl.t;         (* the alias of U.x -> U *)
  mutable errors : (pos * string) list;     (* reversed *)
  mutable routine : routine_sym option;
  mutable loops : int;
  mutable scope : scope;
  with_records : (int, expr list) Hashtbl.t;  (* a with's records, for const_root *)
}

(* Record an error; the expression it is about gets the type [TError]. *)
let err c pos msg =
  c.errors <- (pos, msg) :: c.errors;
  TError

let err_ c pos msg = ignore (err c pos msg)

(* The outermost scope: the predefined types, constants and routines. *)
let top_scope () =
  let top = new_scope None None in
  let add_const name ty v = Ordered_table.replace top.names name (SConst { cname_ = name; cty = ty; cvalue = CV (CInt v) }) in
  List.iter
    (fun (n, t) -> Ordered_table.replace top.names n (SType (n, t)))
    [ ("integer", TInt); ("longint", TInt); ("byte", byte); ("char", TChar); ("boolean", TBool); ("real", TReal);
      ("double", TReal); ("string", string255) ];
  add_const "false" TBool 0L;
  add_const "true" TBool 1L;
  add_const "maxint" TInt int_max;
  add_const "maxlongint" TInt int_max;
  List.iter (fun b -> Ordered_table.replace top.names (Builtin.to_string b) (SBuiltin b)) Builtin.all;
  top

let new_checker ?info ?load () =
  { info = (match info with Some i -> i | None -> new_info ()); load; qual = Hashtbl.create 16;
    errors = []; routine = None; loops = 0; scope = top_scope ();
    with_records = Hashtbl.create 16 }

let set_const c (e : expr) v = Hashtbl.replace c.info.consts e.eid v
let get_const c (e : expr) = Hashtbl.find_opt c.info.consts e.eid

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
let real_const c (e : expr) x =
  if Float.is_nan x || Float.abs x = Float.infinity
  then err_ c e.epos "real constant out of range"
  else set_const c e (CReal x)

let has_const c (e : expr) = Hashtbl.mem c.info.consts e.eid

let declare c (n : name) sym =
  (match Ordered_table.find_opt c.scope.names n.id with
   | Some prev ->
       (* A routine may follow its own heading (forward, or in a unit's interface), not a body. *)
       let both_routines =
         (match sym, prev with SRoutine _, SRoutine pr -> not pr.defined | _ -> false) in
       if not both_routines then err_ c n.npos (Printf.sprintf "'%s' is already declared in this scope" n.text)
   | None -> (
       (* In a function's own scope its name is the result, as in Turbo Pascal. *)
       match c.scope.sroutine with
       | Some r when r.result_ty <> None && n.id = r.rname_ ->
           err_ c n.npos (Printf.sprintf "'%s' is already declared in this scope" n.text)
       | _ -> ()));
  Ordered_table.replace c.scope.names n.id sym

(* [info.alias.get(e, e)] *)
let unaliased c (e : expr) = match Hashtbl.find_opt c.info.alias e.eid with Some n -> n | None -> e

(* U.x, where U names a unit (and no other name hides it), is the name x of
   that unit's interface: a Name made for it, looked up there. *)
let unalias c (e : expr) : expr =
  match e.e with
  | Field (({ e = Name bn; _ } as b), f, ftext) -> (
      match Hashtbl.find_opt c.info.alias e.eid with
      | Some n -> n
      | None -> (
          match lookup c.scope bn.id with
          | Some (SUnit u) ->
              let n =
                { eid = Parser.fresh (); epos = b.epos;
                  e = Name { npos = b.epos; id = f; text = bn.text ^ "." ^ (if ftext = "" then f else ftext) } }
              in
              Hashtbl.replace c.info.alias e.eid n;
              Hashtbl.replace c.qual n.eid u;
              n
          | _ -> e))
  | _ -> e

let lookup_name c (e : expr) (n : name) =
  match Hashtbl.find_opt c.qual e.eid with
  | Some u -> Ordered_table.find_opt u.unames n.id
  | None -> lookup c.scope n.id

(* A type's name, maybe qualified (U.T). *)
let lookup_in c unit name =
  match unit with
  | None -> lookup c.scope name
  | Some u -> (match lookup c.scope u with Some (SUnit us) -> Ordered_table.find_opt us.unames name | _ -> None)

(* A variable used from a routine other than its owner escapes (it must live
   in the frame, where the inner routine can reach it). *)
let touch c (v : var_sym) =
  match c.routine, v.vowner with
  | Some r, Some o when o != r && v.vkind <> Typedconst -> v.escapes <- true
  | _ -> ()

(* Whether the routine being checked is [r] or nested in it. *)
let rec inside c (r : routine_sym) =
  let rec go = function Some x -> x == r || go x.parent | None -> false in
  go c.routine

(* Whether [e] denotes a variable (something that can be assigned to). *)
and is_designator c (e : expr) =
  let e = unaliased c e in
  match e.e with
  | Name _ -> (match Hashtbl.find_opt c.info.refs e.eid with Some (SVar _ | SWithField _) -> true | _ -> false)
  | Field (b, _, _) | Index (b, _, _) -> is_designator c b
  | Deref _ -> true
  | _ -> false

(* The const parameter a designator is part of (cs[1], cr.f, a field named
   in [with cr do]), if any, with the position to report; through a pointer
   (cp^.f) it is not the parameter that changes. *)
let const_root c (e : expr) : (string * pos) option =
  let rec go at (e : expr) =
    let e = unaliased c e in
    match e.e with
    | Name n -> (
        match Hashtbl.find_opt c.info.refs e.eid with
        | Some (SWithField { with_id; windex; _ }) ->
            go (Some (Option.value at ~default:n.npos)) (List.nth (Hashtbl.find c.with_records with_id) windex)
        | Some (SVar v) when v.vkind = Param && v.vmode = Const -> Some (n.text, Option.value at ~default:n.npos)
        | _ -> None)
    | Field (b, _, _) | Index (b, _, _) -> go at b
    | _ -> None
  in
  go None e

(* e is about to be changed (Inc, Read, a var argument...): not a const parameter. *)
let no_const c (e : expr) =
  match const_root c e with
  | Some (text, pos) -> err_ c pos (Printf.sprintf "cannot modify the const parameter '%s'" text)
  | None -> ()

(* The address of the designator's root variable is needed. *)
let rec address_taken c (e : expr) =
  let e = unaliased c e in
  match e.e with
  | Name _ ->
      (match Hashtbl.find_opt c.info.refs e.eid with
       | Some (SVar v) when not (is_ref v) -> v.escapes <- true
       | _ -> ())
  | Field (b, _, _) | Index (b, _, _) ->
      (match Hashtbl.find_opt c.info.types b.eid with
       | Some (TPointer _) -> ()
       | _ -> address_taken c b)
  | _ -> ()

(* Expressions: each gets a type, and a constant value when it has one. *)

(* The type of an expression, recorded for the lowering. A qualified name U.x
   is checked as its alias, and what is learned is copied to the original. *)
let rec expr ?want ?(stmt = false) c (e : expr) : ty =
  let a = unalias c e in
  let t = expr_ c a want stmt in
  if t == TReal then c.info.reals <- true;
  Hashtbl.replace c.info.types a.eid t;
  if a != e then begin
    Hashtbl.replace c.info.types e.eid t;
    (match Hashtbl.find_opt c.info.consts a.eid with
     | Some v -> Hashtbl.replace c.info.consts e.eid v
     | None -> ());
    match Hashtbl.find_opt c.info.calls a.eid with
    | Some v -> Hashtbl.replace c.info.calls e.eid v
    | None -> ()
  end;
  t

and expr_ c e want stmt : ty =
  match e.e with
  | InitList _ -> err c e.epos "a parenthesised list is only the value of a typed constant"
  | IntLit None -> err c e.epos "integer constant out of range"
  | IntLit (Some v) ->
      set_const c e (CInt v);
      TInt
  | RealLit v ->
      set_const c e (CReal v);
      TReal
  | StrLit s ->
      set_const c e (CStr s);
      if String.length s = 1 then TChar else TString { maxlen = max (String.length s) 1 }
  | NilLit -> TNil
  | Name n -> name c e n stmt
  | Field (b, f, ftext) -> (
      let bt = expr c b in
      match bt with
      | TError -> bt
      | TRecord { fields; _ } -> (
          match List.assoc_opt f fields with
          | Some (_, ft) -> ft
          | None -> err c e.epos (Printf.sprintf "no field '%s'" ftext))
      | _ -> err c e.epos (Printf.sprintf "'%s' has no fields" (show bt)))
  | Index (b, ix, _) -> index c e b ix
  | Deref (b, _) -> (
      let bt = expr c b in
      match bt with
      | TError -> bt
      | TPointer { target = Some t; _ } -> t
      | _ -> err c e.epos (Printf.sprintf "'%s' is not a pointer" (show bt)))
  | Call (fn, args, _) -> call c e fn args stmt
  | Unary (op, x) -> unary c e op x want
  | Binary (op, l, r) -> binary c e op l r want
  | SetCons elems -> set_cons c e elems want
  | AddrOf x ->
      let xt = expr c x in
      if not (is_designator c x) then err c e.epos "'@' needs a variable"
      else begin
        address_taken c x;
        TPointer { target = Some xt; pname = "" }
      end

(* not, - and + on a number (or a Boolean for not), folded when constant. *)
and unary c e op x want : ty =
  let xt = expr ?want c x in
  let xv = get_const c x in
  if is_error xt then xt
  else if op = Not then
    match base_of xt with
    | TBool ->
        (match xv with Some v -> set_const c e (CInt (Int64.sub 1L (ordinal_value v))) | None -> ());
        TBool
    | TInt ->
        (match xv with Some (CInt v) -> set_const c e (CInt (Int64.lognot v)) | _ -> ());
        TInt
    | _ -> err c e.epos (Printf.sprintf "'not' on %s" (show xt))
  else if xt == TReal then begin
    let sign v = if op = Neg then -.v else v in
    (match xv with
     | Some (CReal v) -> set_const c e (CReal (sign v))
     | Some (CInt v) -> set_const c e (CReal (sign (Int64.to_float v)))
     | _ -> ());
    TReal
  end
  else
    match base_of xt with
    | TInt ->
        (match xv with
         | Some (CInt v) -> set_const c e (CInt (if op = Neg then Int64.neg v else v))
         | _ -> ());
        TInt
    | _ -> err c e.epos (Printf.sprintf "'%s' on %s" (unop_text op) (show xt))

(* b[ix]: a string's character or an array's element; a constant index must
   lie in the bounds. *)
and index c e b ix : ty =
  let bt = expr c b in
  let it = expr c ix in
  match bt with
  | TError -> bt
  | TString { maxlen } ->
      (match base_of it with
       | TInt | TError -> (
           match get_const c ix with
           | Some (CInt v) when Int64.compare v 0L < 0 || Int64.compare v (Int64.of_int maxlen) > 0 ->
               err_ c ix.epos "constant index out of range"
           | _ -> ())
       | _ -> err_ c ix.epos "string index must be an integer");
      TChar
  | TArray { index; elem; _ } ->
      if not (assignable index it) then
        err_ c ix.epos (Printf.sprintf "index of type %s for %s" (show it) (show index));
      (match get_const c ix with
       | Some v when is_ordinal it ->
           let lo, hi = bounds index in
           let o = ordinal_value v in
           if not (Int64.compare lo o <= 0 && Int64.compare o hi <= 0) then
             err_ c ix.epos "constant index out of range"
       | _ -> ());
      elem
  | _ -> err c e.epos (Printf.sprintf "'%s' cannot be indexed" (show bt))

(* A set constructor [a, b..c]: its set type comes from the context ([want])
   or else from its elements. A constant element must lie in the base type. *)
and set_cons c e elems want : ty =
  (* the base type of the first ordinal element (after an erroneous one) *)
  let mixed = ref false in
  let base =
    List.fold_left
      (fun base x ->
        let xt = expr c x in
        if (not (is_ordinal xt)) && not (is_error xt) then (err_ c x.epos "set elements must be ordinal"; base)
        else
          match base with
          | None | Some TError -> Some (base_of xt)
          | Some b ->
              if not (same_ordinal_family b xt) then begin
                err_ c x.epos "set elements of different types";
                mixed := true
              end;
              base)
      None
      (List.concat_map (fun (lo, hi) -> lo :: Option.to_list hi) elems)
  in

  (* the set's type: the context's, else a set of the elements' base type
     (of 0..255 for integers and characters) *)
  let st =
    match want with
    (* an untyped [] (the other side of [] = [k]) wants nothing: its small
       set would drop k = 255. A set of other elements than the one wanted
       keeps its own type, so that ['a'] is no set of 0..63: where it stands
       reports the mismatch (unless the elements were reported already). *)
    | Some (TSet { sbase; _ } as w)
      when (not (is_error sbase))
           && (!mixed || match base with None | Some TError -> true | Some b -> same_ordinal_family b sbase) -> w
    | _ -> (
        match base with
        | Some (TError | TEnum _ | TBool) | None ->
            TSet { sbase = Option.value base ~default:TError; setname = "" }
        | Some b -> TSet { sbase = TSub { base = b; lo = 0L; hi = 255L; sname = "" }; setname = "" })
  in
  Hashtbl.replace c.info.set_ctx e.eid st;

  (match st with
   | TSet { sbase; _ } when not (is_error sbase) ->
       (* A constant element must be one of the set's (a variable one is dropped). *)
       let slo, shi = bounds sbase in
       List.iter
         (fun (lo, hi) ->
           List.iter
             (fun (x : expr) ->
               match get_const c x, Hashtbl.find_opt c.info.types x.eid with
               | Some v, Some xt when is_ordinal xt && same_ordinal_family xt sbase ->
                   let o = ordinal_value v in
                   if Int64.compare o slo < 0 || Int64.compare o shi > 0 then begin
                     let msg = "constant set element out of range" in
                     (* a constructor may be checked twice *)
                     if not (List.mem (x.epos, msg) c.errors) then err_ c x.epos msg
                   end
               | _ -> ())
             (lo :: (match hi with Some h -> [ h ] | None -> [])))
         elems
   | _ -> ());
  st

(* The type of a binary operation, and its value if both sides are constants. *)
and binary c e op l r want : ty =
  (* a set constructor on one side takes its type from the other side *)
  let lt = expr ?want:(match op with Add | Sub | Mul -> want | _ -> None) c l in
  let lt, rt =
    if op = In then (lt, expr c r)
    else begin
      let rt = expr ?want:(match lt with TSet _ -> Some lt | _ -> None) c r in
      match rt, l.e with TSet _, SetCons _ -> (expr ~want:rt c l, rt) | _ -> (lt, rt)
    end
  in
  let lv = get_const c l and rv = get_const c r in
  if is_error lt || is_error rt then TError
  else begin
    let lb = base_of lt and rb = base_of rt in
    if op = In then
      match rt with
      | TSet { sbase; _ } ->
          if (not (same_ordinal_family lt sbase)) && not (is_error sbase) then
            err c e.epos (Printf.sprintf "%s is not an element type of %s" (show lt) (show rt))
          else TBool
      | _ -> err c e.epos "'in' needs a set on the right"
    else if is_rel op then
      if lt == TReal || rt == TReal then real_comparison c e op lt rt lv rv
      else comparison c e op lt rt lv rv
    else if List.mem op [ And; Or; Xor ] && lb = TBool && rb = TBool then begin
      (match lv, rv with
       | Some lv, Some rv -> Option.iter (fun v -> set_const c e (CInt v)) (fold op (ordinal_value lv) (ordinal_value rv))
       | _ -> ());
      TBool
    end
    else if op = Add && is_stringish lt && is_stringish rt then begin
      (match lv, rv with
       | Some (CStr a), Some (CStr b) ->
           let s = a ^ b in
           if String.length s > 255 then err_ c e.epos "string constant longer than 255 characters";
           set_const c e (CStr (if String.length s > 255 then String.sub s 0 255 else s))
       | _ -> ());
      string255
    end
    else
      match lt, rt with
      | TSet _, TSet _ when List.mem op [ Add; Sub; Mul ] && same_set_family lt rt ->
          (* a set in memory on either side makes the result one: no element is lost *)
          if is_small_set lt && not (is_small_set rt) then rt else lt
      | _ when List.mem op [ Add; Sub; Mul; RDiv ] && is_numeric lt && is_numeric rt
               && (op = RDiv || lt == TReal || rt == TReal) ->
          real_arithmetic c e op lv rv
      | _ when (op = Div || op = Mod) && (lt == TReal || rt == TReal) ->
          err c e.epos (Printf.sprintf "'%s' is integer division; '/' divides reals" (binop_text op))
      | _ when lb = TInt && rb = TInt && not (is_rel op || op = In) -> (
          match lv, rv with
          | Some (CInt a), Some (CInt b) -> (
              match fold op a b with
              | None -> err c e.epos "division by zero in a constant expression"
              | Some v -> set_const c e (CInt v); TInt)
          | _ -> TInt)
      | _ -> err c e.epos (Printf.sprintf "operator '%s' on %s and %s" (binop_text op) (show lt) (show rt))
  end

(* + - * / with a real on either side, or / on integers: an integer operand
   is converted to a real first. *)
and real_arithmetic c e op lv rv : ty =
  match num lv, num rv with
  | Some _, Some y when op = RDiv && y = 0.0 -> err c e.epos "division by zero in a constant expression"
  | Some x, Some y ->
      real_const c e (real_fold op x y);
      TReal
  | _ -> TReal

(* A comparison with a real on one side: the other side must be a number. *)
and real_comparison c e op lt rt lv rv : ty =
  if not (is_numeric lt && is_numeric rt) then
    err c e.epos (Printf.sprintf "cannot compare %s with %s" (show lt) (show rt))
  else begin
    (match num lv, num rv with
     | Some x, Some y -> set_const c e (CInt (if compare_values op x y then 1L else 0L))
     | _ -> ());
    TBool
  end

(* =, <>, <, <=, >, >= on ordinals, strings, pointers (= and <> only) and
   sets (no < or >). *)
and comparison c e op lt rt lv rv : ty =
  if is_ordinal lt && is_ordinal rt then begin
    if not (same_ordinal_family lt rt) then
      err c e.epos (Printf.sprintf "cannot compare %s with %s" (show lt) (show rt))
    else begin
      (match lv, rv with
       | Some lv, Some rv ->
           let res = compare_values op (ordinal_value lv) (ordinal_value rv) in
           set_const c e (CInt (if res then 1L else 0L))
       | _ -> ());
      TBool
    end
  end
  else if is_stringish lt && is_stringish rt then TBool
  else
    match lt, rt with
    | (TPointer _ | TNil), (TPointer _ | TNil) when op = Eq || op = Ne -> TBool
    | TSet _, TSet _ when List.mem op [ Eq; Ne; Le; Ge ] && same_set_family lt rt -> TBool
    | _ -> err c e.epos (Printf.sprintf "cannot compare %s with %s" (show lt) (show rt))

and name c e (n : name) stmt : ty =
  match lookup_name c e n with
  | None -> err c e.epos (Printf.sprintf "'%s' is not declared" n.text)
  | Some sym -> (
      Hashtbl.replace c.info.refs e.eid sym;
      match sym with
      | SVar v -> touch c v; v.vty
      | SConst { cty; cvalue; _ } ->
          (match cvalue with CV v -> set_const c e v | CSet _ -> ());
          cty
      | SWithField { wty; _ } -> wty
      | SType _ -> err c e.epos (Printf.sprintf "type '%s' used as a value" n.text)
      | SRoutine r ->
          Hashtbl.replace c.info.calls e.eid (CRoutine r);
          check_args c e r [] stmt
      | SBuiltin b ->
          Hashtbl.replace c.info.calls e.eid (CBuiltin b);
          builtin c e b [] stmt
      | SUnit _ -> err c e.epos (Printf.sprintf "unit '%s' used as a value" n.text))

and call c e (fn : expr) args stmt : ty =
  let fn = unalias c fn in
  match fn.e with
  | Name n -> (
      match lookup_name c fn n with
      | None -> err c e.epos (Printf.sprintf "'%s' is not declared" n.text)
      | Some sym -> (
          Hashtbl.replace c.info.refs fn.eid sym;
          match sym with
          | SRoutine r ->
              Hashtbl.replace c.info.calls e.eid (CRoutine r);
              check_args c e r args stmt
          | SBuiltin b ->
              Hashtbl.replace c.info.calls e.eid (CBuiltin b);
              builtin c e b args stmt
          | SType (_, st) when List.length args = 1 ->
              (* a type cast between ordinal types, e.g. Char(65) or Color(2) *)
              let a = (List.hd args).aexpr in
              let at = expr c a in
              if is_ordinal st && (is_ordinal at || is_error at) then begin
                (* a one-byte type keeps the low byte, as Chr does *)
                (match get_const c a with
                 | Some v ->
                     let n = ordinal_value v in
                     set_const c e (CInt (if size_of st = 1 then Int64.logand n 255L else n))
                 | None -> ());
                Hashtbl.replace c.info.calls e.eid (CBuiltin Builtin.Cast);
                st
              end
              else err c e.epos (Printf.sprintf "'%s' is not a routine" n.text)
          | _ -> err c e.epos (Printf.sprintf "'%s' is not a routine" n.text)))
  | _ -> err c e.epos "only a routine can be called"

and check_args c e (r : routine_sym) (args : arg list) stmt : ty =
  if r.result_ty = None && not stmt then err c e.epos (Printf.sprintf "procedure '%s' used as a value" r.rtext)
  else begin
    if List.length args <> List.length r.params then
      err_ c e.epos
        (Printf.sprintf "'%s' takes %d arguments, %d given" r.rtext (List.length r.params) (List.length args));
    let rec zip a p =
      match a, p with
      | a :: ar, p :: pr ->
          if a.width <> None then err_ c a.apos "a width is allowed only in Write and Str";
          let at = expr ~want:p.vty c a.aexpr in
          if p.vmode = Var then begin
            if not (is_designator c a.aexpr) then err_ c a.apos "a var argument must be a variable"
            else if not (same_for_var p.vty at) then
              err_ c a.apos (Printf.sprintf "var argument of type %s for %s" (show at) (show p.vty))
            else no_const c a.aexpr;
            address_taken c a.aexpr
          end
          else if not (assignable p.vty at) then
            err_ c a.apos (Printf.sprintf "argument of type %s for %s%s" (show at) (show p.vty) (trunc_hint p.vty at))
          else if p.vmode = Const && (not (is_scalar p.vty)) && is_designator c a.aexpr then
            address_taken c a.aexpr;
          zip ar pr
      | _ -> ()
    in
    zip args r.params;
    match r.result_ty with Some t -> t | None -> TError
  end

(* A call of a builtin: first whether it is used as a procedure or as a
   function, then its arguments. Only Write and Writeln take widths. *)
and builtin c e (name : Builtin.t) (args : arg list) stmt : ty =
  let text = Builtin.to_string name in
  if Builtin.is_procedure name && not stmt then err c e.epos (Printf.sprintf "'%s' is a procedure" text)
  else begin
    if (not (Builtin.is_procedure name)) && stmt then
      err_ c e.epos (Printf.sprintf "'%s' is a function; its value is unused" text);
    match name with
    | Write | Writeln ->
        List.iter (write_arg c) args;
        TError
    | _ ->
        if name <> Str then
          List.iter (fun a -> if a.width <> None then err_ c a.apos "a width is allowed only in Write and Str") args;
        builtin_args c e name args
  end

(* One argument of Write: a value that can be printed, and its format. *)
and write_arg c (a : arg) =
  let t = expr c a.aexpr in
  let printable = (is_ordinal t && not (is_enum (base_of t))) || is_stringish t || is_error t || t == TReal in
  if not printable then err_ c a.apos (Printf.sprintf "cannot write a %s" (show t));
  format_args c a t

(* x:w and x:w:d in Write and Str: integers; :d only for a real. *)
and format_args c (a : arg) t =
  let check what = function
    | Some x -> (
        let xt = expr c x in
        match base_of xt with
        | TInt | TError -> ()
        | _ -> err_ c x.epos (what ^ " must be an integer"))
    | None -> ()
  in
  check "width" a.width;
  check "decimals" a.decimals;
  match a.decimals with
  | Some d when t != TReal && t != TError -> err_ c d.epos "decimals are allowed only for a real"
  | _ -> ()

(* Report a wrong number of arguments; true when it is right. *)
and arity c e (name : Builtin.t) args lo hi =
  let n = List.length args in
  if not (lo <= n && n <= hi) then begin
    let text = Builtin.to_string name in
    err_ c e.epos
      (if lo <> hi then Printf.sprintf "%s takes %d..%d arguments" text lo hi
       else Printf.sprintf "%s takes %d argument(s)" text lo);
    false
  end
  else true

(* The arguments of every builtin but Write: their number, their types, and
   the constant value of the call when the arguments are constants. *)
and builtin_args c e (name : Builtin.t) args : ty =
  let arity = arity c e name args in
  let arg k = (List.nth args k).aexpr in
  match name with
  | Read | Readln | Break | Continue | Exit | Runerror | Inc | Dec | Halt | New | Dispose | Str ->
      builtin_procedure c e name args;
      TError
  | Realbits | Bitsreal -> builtin_bits c e name args
  | Sizeof ->
      if arity 1 1 then builtin_sizeof c e (arg 0);
      TInt
  | Low | High -> if arity 1 1 then builtin_low_high c e name (arg 0) else TError
  | Pi ->
      ignore (arity 0 0);
      set_const c e (CReal Float.pi);
      TReal
  | _ ->
      let max_args = match name with Copy -> 3 | Pos -> 2 | _ -> 1 in
      if not (arity 1 max_args) then TError
      else begin
        let t = expr c (arg 0) in
        if is_error t then t else builtin_function c e name args t (get_const c (arg 0))
      end

(* The builtin procedures but Write: Read, Break, Exit, RunError, Inc, Halt,
   New, Dispose and Str. *)
and builtin_procedure c e (name : Builtin.t) args =
  let text = Builtin.to_string name in
  let n = List.length args in
  let arity = arity c e name args in
  let arg k = (List.nth args k).aexpr in
  match name with
  | Read | Readln ->
      List.iter
        (fun a ->
          let t = expr c a.aexpr in
          if not (is_designator c a.aexpr) then err_ c a.apos "Read needs variables"
          else begin
            match base_of t, t with
            | (TInt | TChar | TError), _ | _, TString _ -> no_const c a.aexpr
            | _ -> err_ c a.apos (Printf.sprintf "cannot read a %s" (show t))
          end;
          address_taken c a.aexpr)
        args
  | Break | Continue ->
      ignore (arity 0 0);
      if c.loops = 0 then err_ c e.epos (text ^ " outside a loop")
  | Exit -> ignore (arity 0 0)
  | Runerror ->
      if arity 1 1 then begin
        ignore (expr c (arg 0));
        match get_const c (arg 0) with
        | Some (CInt code) when List.mem code run_error_codes -> ()
        | _ -> err_ c (List.hd args).apos "RunError needs the constant code of a run-time error"
      end
  | Inc | Dec ->
      if arity 1 2 then begin
        let t = expr c (arg 0) in
        if (not (is_designator c (arg 0))) || ((not (is_ordinal t)) && not (is_error t)) then
          err_ c (List.hd args).apos (text ^ " needs an ordinal variable")
        else no_const c (arg 0);
        if n = 2 then begin
          let nt = expr c (arg 1) in
          match base_of nt with
          | TInt | TError -> ()
          | _ -> err_ c (List.nth args 1).apos "the step must be an integer"
        end
      end
  | Halt ->
      if arity 0 1 && n > 0 then begin
        let t = expr c (arg 0) in
        (* the exit code would be the low byte of the real's bits *)
        if t == TReal then
          err_ c (List.hd args).apos (Printf.sprintf "argument of type %s for %s%s" (show t) (show TInt) (trunc_hint TInt t))
      end
  | New | Dispose ->
      if arity 1 1 then begin
        let t = expr c (arg 0) in
        let is_pointer = match t with TPointer _ | TError -> true | _ -> false in
        if (not is_pointer) || not (is_designator c (arg 0)) then
          err_ c (List.hd args).apos (text ^ " needs a pointer variable")
        else if name = New then no_const c (arg 0)
      end
  | Str ->
      if arity 2 2 then begin
        let t = expr c (arg 0) in
        (match base_of t with
         | TInt | TError | TReal -> ()
         | _ -> err_ c (List.hd args).apos "Str converts an integer or a real");
        format_args c (List.hd args) t;
        if (List.nth args 1).width <> None then
          err_ c (List.nth args 1).apos "a width is allowed only in Write and Str";
        let st = expr c (arg 1) in
        let is_string = match st with TString _ | TError -> true | _ -> false in
        if (not is_string) || not (is_designator c (arg 1)) then
          err_ c (List.nth args 1).apos "Str needs a string variable"
        else no_const c (arg 1);
        address_taken c (arg 1)
      end
  | _ -> invalid_arg ("builtin_procedure " ^ text)

(* Realbits takes a real (or an integer) and gives its bits; Bitsreal an
   integer, and gives the real with those bits. *)
and builtin_bits c e (name : Builtin.t) args : ty =
  let text = Builtin.to_string name in
  let arity = arity c e name args in
  let arg k = (List.nth args k).aexpr in
  if arity 1 1 then begin
    let at = expr c (arg 0) in
    let ok =
      match base_of at with
      | TReal -> name = Realbits
      | TInt -> true
      | _ -> false in
    if not ok then err_ c (List.hd args).apos (Printf.sprintf "%s of %s" text (show at))
  end;
  c.info.reals <- true;
  if name = Realbits then TInt else TReal

(* SizeOf takes a type or a value; either way the result is a constant. *)
and builtin_sizeof c e (x : expr) = set_const c e (CInt (Int64.of_int (size_of (type_or_expr c x))))

(* The argument of SizeOf, Low or High: a type's name, string[n], or an expression. *)
and type_or_expr c (x : expr) : ty =
  let a = unalias c x in
  match a.e with
  | Name nm when (match lookup_name c a nm with Some (SType _) -> true | _ -> false) -> (
      match lookup_name c a nm with Some (SType (_, t)) -> t | _ -> TError)
  | Index ({ e = Name { id = "string"; _ }; _ }, n, _) ->
      (* string[n]: no identifier is spelt "string", so this is the keyword. *)
      string_type c a.epos n
  | _ -> expr c a

(* string[n] *)
and string_type c pos (n : expr) : ty =
  ignore (expr c n);
  match get_const c n with
  | Some (CInt k) when Int64.compare k 1L >= 0 && Int64.compare k 255L <= 0 -> TString { maxlen = Int64.to_int k }
  | _ -> err c pos "string length must be a constant in 1..255"

(* Low and High of a type, a value, or an array (its index type): always a constant. *)
and builtin_low_high c e (name : Builtin.t) (x : expr) : ty =
  let text = Builtin.to_string name in
  let t = type_or_expr c x in
  let t = match t with TArray { index; _ } -> index | _ -> t in
  match t with
  | TString { maxlen } ->
      set_const c e (CInt (if name = Low then 0L else Int64.of_int maxlen));
      TInt
  | _ when is_error t -> TError                  (* reported already *)
  | _ ->
      if not (is_ordinal t) then err c e.epos (Printf.sprintf "%s of %s" text (show t))
      else begin
        let lo, hi = bounds t in
        set_const c e (CInt (if name = Low then lo else hi));
        t
      end

(* The builtin functions of one main argument, of type [t] and constant value
   [v] (if it has one): Ord, Chr, Succ, Pred, Abs, Sqr, Odd, UpCase and the
   real functions here, Length, Copy and Pos in [string_function]. *)
and builtin_function c e (name : Builtin.t) args t v : ty =
  let text = Builtin.to_string name in
  let b = base_of t in
  match name with
  | Ord ->
      if not (is_ordinal t) then err c e.epos "Ord needs an ordinal"
      else begin
        (match v with Some v -> set_const c e (CInt (ordinal_value v)) | None -> ());
        TInt
      end
  | Chr ->
      if b <> TInt then err c e.epos "Chr needs an integer"
      else begin
        (match v with
         | Some (CInt v) -> set_const c e (CStr (String.make 1 (Char.chr (Int64.to_int (Int64.logand v 255L)))))
         | _ -> ());
        TChar
      end
  | Succ | Pred ->
      if not (is_ordinal t) then err c e.epos (text ^ " needs an ordinal")
      else begin
        (match v with
         | Some v ->
             (* a Char stays a Char while it is in range *)
             let nv = Int64.add (ordinal_value v) (if name = Succ then 1L else -1L) in
             if b = TChar && Int64.compare nv 0L >= 0 && Int64.compare nv 255L <= 0 then
               set_const c e (CStr (String.make 1 (Char.chr (Int64.to_int nv))))
             else set_const c e (CInt nv)
         | None -> ());
        t
      end
  | Abs | Sqr when t == TReal ->
      (match v with
       | Some (CReal x) -> real_const c e (if name = Abs then Float.abs x else x *. x)
       | _ -> ());
      TReal
  | Sqrt | Sin | Cos | Arctan | Exp | Ln | Trunc | Round | Int | Frac ->
      if not (is_numeric t) then err c e.epos (text ^ " needs a real")
      else begin
        c.info.reals <- true;            (* an integer argument is converted to a real *)
        real_function c e name (num v)
      end
  | Abs | Sqr ->
      if b <> TInt then err c e.epos (text ^ " needs an integer")
      else begin
        (match v with
         | Some (CInt v) -> set_const c e (CInt (if name = Abs then Int64.abs v else Int64.mul v v))
         | _ -> ());
        TInt
      end
  | Odd ->
      if b <> TInt then err c e.epos "Odd needs an integer"
      else begin
        (match v with Some (CInt v) -> set_const c e (CInt (Int64.logand v 1L)) | _ -> ());
        TBool
      end
  | Upcase ->
      if b <> TChar then err c e.epos "UpCase needs a Char"
      else begin
        (match v with
         | Some (CStr s) -> set_const c e (CStr (if s >= "a" && s <= "z" then String.uppercase_ascii s else s))
         | _ -> ());
        TChar
      end
  | Length | Copy | Pos -> string_function c e name args t v
  | _ -> err c e.epos ("unknown builtin " ^ text)

(* Length, Copy and Pos, whose main argument (of type [t] and constant
   value [v]) is a string. *)
and string_function c e (name : Builtin.t) args t v : ty =
  let n = List.length args in
  match name with
  | Length ->
      if not (is_stringish t) then err c e.epos "Length needs a string"
      else begin
        (match v with Some (CStr s) -> set_const c e (CInt (Int64.of_int (String.length s))) | _ -> ());
        TInt
      end
  | Copy ->
      if n <> 3 then err c e.epos "Copy takes 3 arguments"
      else begin
        if not (is_stringish t) then err_ c e.epos "Copy needs a string";
        List.iteri
          (fun k a ->
            if k > 0 then begin
              let at = expr c a.aexpr in
              match base_of at with
              | TInt | TError -> ()
              | _ -> err_ c a.apos "Copy's position and count are integers"
            end)
          args;
        string255
      end
  | Pos ->
      if n <> 2 then err c e.epos "Pos takes 2 arguments"
      else begin
        let st = expr c (List.nth args 1).aexpr in
        if (not (is_stringish t)) || not (is_stringish st) then err_ c e.epos "Pos needs strings";
        TInt
      end
  | _ -> invalid_arg ("string_function " ^ Builtin.to_string name)

(* A real function of a constant [x] is a constant: Trunc and Round give an
   integer (an error outside Integer), the others a real. *)
and real_function c e (name : Builtin.t) x : ty =
  match name, x with
  | (Trunc | Round), Some x -> (
      match (if name = Round then real_round x else real_trunc x) with
      | None -> err c e.epos "integer constant out of range"
      | Some n ->
          set_const c e (CInt n);
          TInt)
  | (Trunc | Round), None -> TInt
  | Int, Some x ->
      real_const c e (real_int x);
      TReal
  | Frac, Some x ->
      real_const c e (x -. real_int x);
      TReal
  | _ -> TReal

(* Statements: conditions, assignments, loops and the rest. *)

let condition c (e : expr) =
  let t = expr c e in
  match base_of t with
  | TBool | TError -> ()
  | _ -> err_ c e.epos (Printf.sprintf "Boolean expected, %s found" (show t))

let lvalue c (e : expr) : ty =
  let ne = unalias c e in
  let early =
    match ne.e with
    | Name n -> (
        match lookup_name c ne n with
        | Some (SRoutine ({ result_var = Some rv; _ } as r)) when inside c r ->
            (* assigning to a function's own name sets its result, also from nested routines *)
            Hashtbl.replace c.info.refs ne.eid (SVar rv);
            touch c rv;
            Hashtbl.replace c.info.types ne.eid rv.vty;
            Hashtbl.replace c.info.types e.eid rv.vty;
            Some rv.vty
        | Some (SConst _ | SRoutine _ | SUnit _) ->
            Some (err c ne.epos (Printf.sprintf "cannot assign to '%s'" n.text))
        | Some (SVar { vkind = Param; vmode = Const; _ }) ->
            Some (err c ne.epos (Printf.sprintf "cannot assign to the const parameter '%s'" n.text))
        | _ -> None)
    | _ -> None
  in
  match early with
  | Some t -> t
  | None ->
      let t = expr c e in
      if not (is_designator c e) then err c e.epos "cannot assign to this expression"
      else
        match const_root c e with
        | Some (text, pos) -> err c pos (Printf.sprintf "cannot assign to the const parameter '%s'" text)
        | None -> t

(* The label's value; None if it has none (the error is reported). *)
let case_label c (e : expr) sel : int64 option =
  let t = expr c e in
  match get_const c e with
  | None -> err_ c e.epos "case label must be a constant"; Some 0L
  | Some v ->
      if (not (same_ordinal_family t sel)) && not (is_error sel) then
        err_ c e.epos (Printf.sprintf "case label of type %s for a %s selector" (show t) (show sel));
      if not (is_ordinal t) then None
      else
        let x = ordinal_value v in
        let lo, hi = bounds sel in
        if is_ordinal sel && same_ordinal_family t sel && (x < lo || x > hi) then begin
          (* As in Turbo Pascal: a label the selector's type cannot hold. *)
          err_ c e.epos "constant out of range";
          None
        end
        else Some x

let rec stmt c (s : stmt) =
  match s.s with
  | Assign (tgt, v, _) ->
      let tt = lvalue c tgt in
      let vt = expr ~want:tt c v in
      if not (assignable tt vt) then
        err_ c s.spos (Printf.sprintf "cannot assign %s to %s%s" (show vt) (show tt) (trunc_hint tt vt))
  | CallStmt call ->
      ignore (expr ~stmt:true c call);
      if not (Hashtbl.mem c.info.calls call.eid) then
        err_ c s.spos "a statement must be an assignment or a procedure call"
  | Compound ss -> List.iter (stmt c) ss
  | If (cond, th, el) ->
      condition c cond;
      stmt c th;
      Option.iter (stmt c) el
  | While (cond, b) ->
      condition c cond;
      c.loops <- c.loops + 1;
      stmt c b;
      c.loops <- c.loops - 1
  | Repeat (b, cond) ->
      c.loops <- c.loops + 1;
      List.iter (stmt c) b;
      c.loops <- c.loops - 1;
      condition c cond
  | For (v, lo, hi, _, b) -> for_stmt c s v lo hi b
  | Case (e, arms, el) -> case_stmt c e arms el
  | With (recs, b) -> with_stmt c s recs b
  | Empty -> ()

(* with r1, r2 do b: the fields of each record become names in a new scope
   around b; a later record's fields hide an earlier one's. *)
and with_stmt c (s : stmt) recs b =
  let outer = c.scope in
  c.scope <- new_scope (Some c.scope) c.routine;
  Hashtbl.replace c.with_records s.sid recs;
  let rts =
    List.mapi
      (fun k (r : expr) ->
        let rt = expr c r in
        match rt with
        | TRecord { fields; _ } ->
            address_taken c r;
            List.iter
              (fun (fname, (off, ft)) ->
                Ordered_table.replace c.scope.names fname
                  (SWithField { with_id = s.sid; windex = k; woffset = off; wty = ft }))
              fields;
            rt
        | _ ->
            if not (is_error rt) then err_ c r.epos "with needs a record";
            TRecord { fields = []; size = 0; rname = ""; ralign = 1 })
      recs
  in
  Hashtbl.replace c.info.with_types s.sid rts;
  stmt c b;
  c.scope <- outer

(* case e of ...: constant labels of the selector's type, no range twice. *)
and case_stmt c (e : expr) arms el =
  let et = expr c e in
  if (not (is_ordinal et)) && not (is_error et) then err_ c e.epos "case selector must be ordinal";
  (* seen: the label ranges so far, reversed *)
  ignore
    (List.fold_left
       (fun seen arm ->
         let seen =
           List.fold_left
             (fun seen ((lo : expr), hi) ->
               let a = case_label c lo et in
               let b = match hi with Some h -> case_label c h et | None -> a in
               match a, b with
               | Some a, Some b ->
                   if Int64.compare a b > 0 then (err_ c lo.epos "empty range in a case label"; seen)
                   else begin
                     List.iter
                       (fun (x, y) ->
                         if Int64.compare a y <= 0 && Int64.compare x b <= 0 then
                           err_ c lo.epos "duplicate case label")
                       (List.rev seen);
                     (a, b) :: seen
                   end
               | _ -> seen)
             seen arm.labels
         in
         stmt c arm.body;
         seen)
       [] arms);
  Option.iter (List.iter (stmt c)) el

(* for v := lo to hi do b: v must be a simple local variable of an ordinal
   type, and the bounds must be assignable to it. *)
and for_stmt c (s : stmt) (v : expr) lo hi b =
  let n = match v.e with Name n -> n | _ -> assert false in
  let sym = lookup c.scope n.id in
  let unknown = SConst { cname_ = "?"; cty = TError; cvalue = CV (CInt 0L) } in
  Hashtbl.replace c.info.refs v.eid (Option.value sym ~default:unknown);

  (* the control variable's type, TError if it cannot be one *)
  let vt =
    match sym with
    | Some (SVar sv) when sv.vkind <> Typedconst && not (is_ref sv) ->
        if sv.vkind = Param && sv.vmode = Const then
          err c n.npos (Printf.sprintf "cannot modify the const parameter '%s'" n.text)
        else if not (is_ordinal sv.vty) then err c n.npos "the control variable must be of an ordinal type"
        else begin
          Hashtbl.replace c.info.for_vars s.sid sv;
          touch c sv;
          sv.vty
        end
    | _ -> err c n.npos "the control variable must be a simple variable"
  in

  List.iter
    (fun (x : expr) ->
      let et = expr ~want:vt c x in
      if not (assignable vt et) then
        err_ c x.epos (Printf.sprintf "bound of type %s for a %s variable" (show et) (show vt)))
    [ lo; hi ];
  c.loops <- c.loops + 1;
  stmt c b;
  c.loops <- c.loops - 1

(* Type expressions, resolved to [Types.ty] values. *)

let replace_field fields name v =
  if List.mem_assoc name fields then List.map (fun (n, x) -> if n = name then (n, v) else (n, x)) fields
  else fields @ [ (name, v) ]

(* The largest array or record: sizes stay far from 2^62, so that no offset
   computation overflows. *)
let max_type_size = 1 lsl 26

(* n rounded up to a multiple of a. *)
let align_up n a = (n + a - 1) / a * a

let rec type_expr c (te : type_expr) (tname : string) (pending : (ty * string * pos) list ref) : ty =
  match te.t with
  | TName (n, u) -> (
      match lookup_in c u n with
      | Some (SType (_, t)) ->
          if has_real t then c.info.reals <- true;
          t
      | _ ->
          err c te.tpos
            (Printf.sprintf "'%s' is not a type" (match u with None -> n | Some u -> u ^ "." ^ n)))
  | TString None -> string255
  | TString (Some e) -> string_type c te.tpos e
  | TEnum names ->
      let et = TEnum { ename = tname; members = List.map (fun n -> n.text) names } in
      List.iteri
        (fun k n -> declare c n (SConst { cname_ = n.id; cty = et; cvalue = CV (CInt (Int64.of_int k)) }))
        names;
      et
  | TSubrange (lo, hi) -> (
      let lt = expr c lo in
      let ht = expr c hi in
      match get_const c lo, get_const c hi with
      | Some _, Some _ when not (is_ordinal lt && is_ordinal ht) ->
          err c te.tpos "subrange bounds must be ordinal"
      | Some lv, Some hv ->
          if not (same_ordinal_family lt ht) then err c te.tpos "subrange bounds have different types"
          else begin
            let a = ordinal_value lv and b = ordinal_value hv in
            if Int64.compare a b > 0 then err c te.tpos "empty subrange"
            else TSub { base = base_of lt; lo = a; hi = b; sname = tname }
          end
      | _ -> err c te.tpos "subrange bounds must be constants")
  | TArray (ix, el) ->
      let it = type_expr c ix "" pending in
      let et = type_expr c el "" pending in
      if is_error it || is_error et then TError
      else if (not (is_ordinal it)) || it = TInt then err c ix.tpos "array index must be a bounded ordinal type"
      else begin
        let lo, hi = bounds it in
        let d = Int64.sub hi lo in
        if Int64.compare d 0L < 0 || Int64.compare d (Int64.of_int max_type_size) >= 0
           || (Int64.to_int d + 1) * size_of et > max_type_size
        then err c te.tpos "array is too large"
        else TArray { index = it; elem = et; aname = tname }
      end
  | TRecord groups -> record_type c te tname groups pending
  | TSet b ->
      let bt = type_expr c b "" pending in
      if is_error bt then bt
      else if not (is_ordinal bt) then err c te.tpos "set base must be an ordinal type"
      else begin
        let lo, hi = bounds bt in
        if Int64.compare lo 0L < 0 || Int64.compare hi 255L > 0 then
          err c te.tpos "set elements must have ordinal values in 0..255"
        else TSet { sbase = bt; setname = tname }
      end
  | TPointer (tn, Some u) -> (
      match lookup_in c (Some u) tn with
      | Some (SType (_, t)) -> TPointer { target = Some t; pname = tname }
      | _ -> err c te.tpos (Printf.sprintf "type '%s.%s' in '^%s.%s' is not declared" u tn u tn))
  | TPointer (tn, None) -> (
      match lookup c.scope tn with
      | Some (SType (_, t)) -> TPointer { target = Some t; pname = tname }
      | _ ->
          let p = TPointer { target = None; pname = tname } in
          pending := (p, tn, te.tpos) :: !pending;
          p)

(* A record's fields laid out in order, each at the next offset aligned for
   it; the record is aligned for its most aligned field. *)
and record_type c (te : type_expr) tname groups pending : ty =
  (* the fields so far and the offset after them *)
  let fields, off =
    List.fold_left
      (fun (fields, off) (names, fte) ->
        let ft = type_expr c fte "" pending in
        if is_error ft then (fields, off)
        else begin
          let a = align_of ft in
          List.fold_left
            (fun (fields, off) (n : name) ->
              let off = align_up off a in
              if List.mem_assoc n.id fields then err_ c n.npos (Printf.sprintf "duplicate field '%s'" n.text);
              (replace_field fields n.id (off, ft), off + size_of ft))
            (fields, off) names
        end)
      ([], 0) groups
  in
  let a = List.fold_left (fun m (_, (_, ft)) -> max m (align_of ft)) 1 fields in
  let size = max 1 (align_up off a) in
  if size > max_type_size then err c te.tpos "record is too large"
  else TRecord { fields; size; rname = tname; ralign = a }

(* ^T may name a type declared later in the same section: such pointers wait
   in [pending] until the section ends, and are resolved here. *)
let resolve_pointers c (pending : (ty * string * pos) list ref) =
  List.iter
    (fun (p, name, pos) ->
      match p with
      | TPointer pr -> (
          match lookup c.scope name with
          | Some (SType (_, t)) -> pr.target <- Some t
          | _ ->
              err_ c pos (Printf.sprintf "type '%s' in '^%s' is not declared" name name);
              pr.target <- Some TError)
      | _ -> ())
    (List.rev !pending);
  pending := []

(* Declarations: constants, types, variables and routines. *)

(* The initial value of a typed constant: a constant of the type, or for an
   array a parenthesised list with one value per element. *)
let rec check_init c (init : expr) t =
  match init.e with
  | InitList items -> (
      match t with
      | TArray { index; elem; _ } ->
          let lo, hi = bounds index in
          let want = Int64.add (Int64.sub hi lo) 1L in
          let given = List.length items in
          if Int64.compare want (Int64.of_int given) <> 0 then
            err_ c init.epos (Printf.sprintf "%Ld values expected, %d given" want given);
          List.iter (fun it -> check_init c it elem) items
      | _ -> err_ c init.epos "a parenthesised list initialises only an array")
  | _ ->
      let et = expr ?want:(match t with TSet _ -> Some t | _ -> None) c init in
      match t, et, init.e with
      | TSet _, TSet _, _ ->
          if set_value c.info init = None then err_ c init.epos "constant expression expected"
          else if not (assignable t et) then
            err_ c init.epos (Printf.sprintf "cannot initialise %s with %s" (show t) (show et))
      | TPointer _, _, NilLit -> ()             (* the only constant pointer *)
      | _ ->
      if not (has_const c init) then err_ c init.epos "constant expression expected"
      else if not (assignable t et) then
        err_ c init.epos (Printf.sprintf "cannot initialise %s with %s" (show t) (show et))
      else if is_ordinal t then begin
        let lo, hi = bounds t in
        let v = match get_const c init with Some v -> ordinal_value v | None -> 0L in
        if Int64.compare v lo < 0 || Int64.compare v hi > 0 then err_ c init.epos "constant out of range"
      end

(* The constructor of a folded set constant: its elements as ranges of literals. *)
let set_constructor c pos (elems : IntSet.t) (t : ty) : expr =
  let base = match t with TSet { sbase; _ } -> sbase | _ -> TError in
  let lit v =
    let x = { eid = Parser.fresh (); epos = pos; e = IntLit (Some (Int64.of_int v)) } in
    Hashtbl.replace c.info.types x.eid base;
    set_const c x (CInt (Int64.of_int v));
    x
  in
  let ranges = List.map (fun (lo, hi) -> (lit lo, if hi > lo then Some (lit hi) else None)) (int_ranges elems) in
  let e = { eid = Parser.fresh (); epos = pos; e = SetCons ranges } in
  Hashtbl.replace c.info.set_ctx e.eid t;
  Hashtbl.replace c.info.types e.eid t;
  e

(* const x = v (a constant) or const x: T = v (a typed constant, which is
   an initialised global variable). *)
let const_decl c (cname : name) (ctype : type_expr option) (value : expr) (r : routine_sym) =
  match ctype with
  | None -> (
      match value.e with
      | InitList _ ->
          err_ c value.epos "a parenthesised list needs a type: write 'const name: T = (...)'";
          declare c cname (SConst { cname_ = cname.id; cty = TError; cvalue = CV (CInt 0L) })
      | _ -> (
          let t = expr c value in
          match value.e, t with
          | SetCons elems, TSet _ ->
              if not (List.for_all
                        (fun (x, y) -> has_const c x && (match y with None -> true | Some y -> has_const c y))
                        elems)
              then err_ c value.epos "constant expression expected";
              declare c cname (SConst { cname_ = cname.id; cty = t; cvalue = CSet value })
          | _, TSet _ ->
              (* L - ['q'], or another set constant's name: folded into a constructor. *)
              let elems =
                match set_value c.info value with
                | Some s -> s
                | None -> err_ c value.epos "constant expression expected"; IntSet.empty
              in
              declare c cname (SConst { cname_ = cname.id; cty = t; cvalue = CSet (set_constructor c value.epos elems t) })
          | _ ->
              let v =
                match get_const c value with
                | Some v -> v
                | None -> err_ c value.epos "constant expression expected"; CInt 0L
              in
              declare c cname (SConst { cname_ = cname.id; cty = t; cvalue = CV v })))
  | Some te ->
      let t = type_expr c te "" (ref []) in
      check_init c value t;
      let v = new_var ~escapes:true ~init:value ~owner:r cname.id t 0 Typedconst in
      declare c cname (SVar v);
      c.info.globals <- c.info.globals @ [ v ]

(* The implementation repeats the interface's heading: the same parameters,
   names, modes and type names, and the same result type. *)
let same_heading (a : routine) (b : routine) =
  let ref_ (t : type_expr option) =
    match t with
    | Some { t = TName (n, u); _ } -> `Name (n, u)
    | Some { t = TString None; _ } -> `String
    | Some x -> `Other x.tpos         (* Python compares the nodes by identity *)
    | None -> `None
  in
  let params (r : routine) =
    List.map (fun g -> (g.mode, List.map (fun n -> n.id) g.pnames, ref_ (Some g.ptype))) r.params
  in
  params a = params b && ref_ a.result = ref_ b.result && (a.result = None) = (b.result = None) && a.is_fn = b.is_fn

(* The declarations of a block, in order, owned by the routine [r]. *)
let rec decls c (ds : decl list) (r : routine_sym) =
  let pending = ref [] in
  List.iter
    (fun d ->
      match d with
      | ConstDecl { cname; ctype; value; _ } -> const_decl c cname ctype value r
      | TypeDecl { tname; ty; _ } ->
          let t = type_expr c ty tname.text pending in
          declare c tname (SType (tname.id, t))
      | VarDecl { vnames; vtype; _ } ->
          let t = type_expr c vtype "" pending in
          (* a unit's variables are always in memory: another object may read them *)
          let in_unit = r.level = 0 && r.runit <> "" in
          List.iter
            (fun (n : name) ->
              let v = new_var ~owner:r ~escapes:((not (is_scalar t)) || in_unit) n.id t r.level Local in
              declare c n (SVar v);
              r.locals <- r.locals @ [ v ])
            vnames
      | Routine d ->
          resolve_pointers c pending;
          routine_decl c d r)
    ds;
  resolve_pointers c pending

and block c (b : Ast.block) (r : routine_sym) =
  decls c b.decls r;
  c.routine <- Some r;
  stmt c b.body

(* A new routine from its heading: its label, parameters and result. *)
and routine_head c (d : routine) (parent : routine_sym) : routine_sym =
  let label =
    if parent.level > 0 then parent.label ^ "." ^ d.rname.text
    else if parent.runit <> "" then parent.runit ^ "$" ^ d.rname.text
    else "P." ^ d.rname.text
  in
  let r = new_routine ~parent ~decl:d ~unit:parent.runit d.rname.id label (parent.level + 1) d.rpos in
  declare c d.rname (SRoutine r);
  parent.nested <- parent.nested @ [ r ];
  c.info.routines <- c.info.routines @ [ r ];
  (* a function's name is its result: no parameter may have it, nor two parameters one name *)
  let seen = Hashtbl.create 8 in
  if d.result <> None then Hashtbl.replace seen d.rname.id ();
  List.iter
    (fun (g : param) ->
      let t = type_expr c g.ptype "" (ref []) in
      List.iter
        (fun (n : name) ->
          if Hashtbl.mem seen n.id then
            err_ c n.npos (Printf.sprintf "'%s' is already declared in this scope" n.text);
          Hashtbl.replace seen n.id ();
          let v = new_var ~mode:g.mode ~owner:r n.id t r.level Param in
          v.escapes <- (not (is_ref v)) && not (is_scalar t);   (* copied into the frame *)
          r.params <- r.params @ [ v ])
        g.pnames)
    d.params;
  if d.is_fn && d.result = None then
    err_ c d.rname.npos (Printf.sprintf "the function '%s' needs a result type" d.rname.text);
  (match d.result with
   | Some rte ->
       let rt = type_expr c rte "" (ref []) in
       if not (is_scalar rt || is_string rt) then
         err_ c rte.tpos "a function returns a scalar, a pointer or a string";
       r.result_ty <- Some rt;
       r.result_var <- Some (new_var ~owner:r ~escapes:(is_string rt) d.rname.id rt r.level Result)
   | None -> ());
  r

(* A routine declaration: a heading (new, or the body of an earlier forward
   or interface heading, which must match it) and, if it has one, its body
   checked in a new scope. *)
and routine_decl c (d : routine) (parent : routine_sym) =
  let r =
    match Ordered_table.find_opt c.scope.names d.rname.id with
    | Some (SRoutine prev) when (not prev.defined) && prev.level = parent.level + 1 && d.rbody = None ->
        (* a second forward heading (or a forward one after the interface's) *)
        err_ c d.rname.npos (Printf.sprintf "'%s' is already declared in this scope" d.rname.text);
        prev
    | Some (SRoutine prev) when (not prev.defined) && prev.level = parent.level + 1 ->
        (* the body of a forward declaration *)
        (match prev.iface with
         | Some h when d.rbody <> None && not (same_heading h d) ->
             err_ c d.rpos (Printf.sprintf "'%s' does not match its heading in the interface" d.rname.text)
         | None -> (
             match prev.decl with
             | Some f
               when d.rbody <> None
                    && not (same_heading f d
                            || d.params = []
                               && (same_heading { f with params = [] } d
                                   || d.is_fn && d.result = None
                                      && same_heading { f with params = []; result = None } d)) ->
                 (* As in Turbo Pascal, the body may leave out the parameter list and the result type. *)
                 err_ c d.rpos (Printf.sprintf "'%s' does not match its forward declaration" d.rname.text)
             | _ -> ())
         | _ -> ());
        prev
    | _ -> routine_head c d parent
  in
  match d.rbody with
  | None -> ()
  | Some body ->
      begin
        r.defined <- true;
        r.decl <- Some d;
        let outer_scope = c.scope and outer_routine = c.routine in
        c.scope <- new_scope (Some c.scope) (Some r);
        c.routine <- Some r;
        List.iter (fun v -> Ordered_table.replace c.scope.names v.vname (SVar v)) r.params;
        block c body r;
        r.body <- Some body.body;
        c.scope <- outer_scope;
        c.routine <- outer_routine
      end

(* Raise the errors collected so far, sorted by position, if there are any. *)
let raise_errors c =
  if c.errors <> [] then raise (Compile_error (sort_diags (List.rev c.errors)))

(* Every forward or interface heading must have got its body. *)
let check_defined c (main : routine_sym) =
  List.iter
    (fun r ->
      if (not r.defined) && r != main then
        match r.iface with
        | Some h ->
            err_ c r.rpos_ (Printf.sprintf "'%s' is declared in the interface but not implemented" h.rname.text)
        | None ->
            err_ c r.rpos_ (Printf.sprintf "forward routine '%s' is never defined" r.rtext))
    c.info.routines

(* Programs and units: the entry points of the analysis. *)

(* uses A, B: a scope for each unit's interface, in order, inside the builtins
   and outside one's own declarations; a later one hides an earlier one. The
   unit's own name is in its scope, as a qualifier. *)
let use_units c (ns : name list) =
  let seen = Hashtbl.create 8 in
  List.iter
    (fun (n : name) ->
      if Hashtbl.mem seen n.id then err_ c n.npos (Printf.sprintf "'%s' is already declared in this scope" n.text)
      else begin
        Hashtbl.replace seen n.id ();
        let u =
          match c.load with
          | None -> raise (error n.npos (Printf.sprintf "unit '%s' not found" n.text))
          | Some load -> load n
        in
        let layer = new_scope (Some c.scope) None in
        Ordered_table.replace layer.names n.id (SUnit u);
        Ordered_table.iter (Ordered_table.replace layer.names) u.unames;
        c.scope <- layer;
        c.info.inits <- c.info.inits @ [ u.uinit ]
      end)
    ns

(* Check a program with a given checker (one that can load units). *)
let program_with c (prog : program) : info =
  let main = new_routine "main" "sable_main" 0 prog.ppos_ in
  c.info.main <- Some main;
  c.info.routines <- c.info.routines @ [ main ];
  c.routine <- Some main;
  use_units c prog.uses;
  c.scope <- new_scope (Some c.scope) (Some main);
  block c prog.block main;
  main.body <- Some prog.block.body;
  check_defined c main;
  raise_errors c;
  c.info

(* Check a program that uses no units. *)
let check (prog : program) : info = program_with (new_checker ()) prog

(* The first half of a unit: its uses and its interface. What the interface
   declares is what a user of the unit sees; raises on an error. *)
let unit_interface c (u : unit_) : unit_sym =
  let name = u.uname.text in
  if name = real_unit then
    List.iter (fun b -> Ordered_table.replace c.scope.names (Builtin.to_string b) (SBuiltin b)) Builtin.real_unit_only;
  let init = new_routine ~unit:name ~defined:true "init" (name ^ "$.init") 0 u.upos in
  c.info.unit <- name;
  c.info.main <- Some init;
  c.info.routines <- c.info.routines @ [ init ];
  c.routine <- Some init;
  use_units c u.iuses;
  c.scope <- new_scope (Some c.scope) (Some init);
  decls c u.intf init;
  List.iter
    (function
      | SVar v -> c.info.exports <- c.info.exports @ [ ExVar v ]
      | SRoutine r ->
          r.iface <- r.decl;
          c.info.exports <- c.info.exports @ [ ExRoutine r ]
      | _ -> ())
    (Ordered_table.values c.scope.names);
  raise_errors c;
  { uname = name; unames = Ordered_table.copy c.scope.names; uinit = init.label }

(* The second half, in the scope the interface left: the implementation's
   declarations and the initialisation part. *)
let unit_implementation c (u : unit_) : info =
  let init = match c.info.main with Some m -> m | None -> assert false in
  decls c u.impl init;
  c.routine <- Some init;
  let body = match u.init with Some b -> b | None -> Parser.mk_s u.upos (Compound []) in
  init.body <- Some body;
  stmt c body;
  check_defined c init;
  raise_errors c;
  c.info
