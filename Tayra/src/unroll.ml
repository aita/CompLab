open Tast

(* ---------- substitution ---------- *)

(* [e] with every known constant variable replaced by its value. *)
let rec subst env e =
  let s = subst env in
  let desc =
    match e.desc with
    | Var v -> (match Hashtbl.find_opt env v.id with Some c -> Const c | None -> e.desc)
    | Const _ | Read _ -> e.desc
    | Conv x -> Conv (s x)
    | Unop (op, x) -> Unop (op, s x)
    | Binop (op, a, b) -> Binop (op, s a, s b)
    | Cond (a, b, c) -> Cond (s a, s b, s c)
    | Load (a, idx) -> Load (a, List.map s idx)
    | Assign (lv, x) -> Assign (lval env lv, s x)
    | Incdec (p, i, lv) -> Incdec (p, i, lval env lv)
    | Call (f, args) -> Call (f, List.map (function A_scalar x -> A_scalar (s x) | a -> a) args)
  in
  { e with desc }

and lval env = function Lvar v -> Lvar v | Lelem (a, idx) -> Lelem (a, List.map (subst env) idx)

(* Renames variable [x] to [y] (for the copies of a partially unrolled body). *)
let rec rename_expr x y e =
  let r = rename_expr x y in
  let lv = function Lvar v when v.id = x.id -> Lvar y | Lvar v -> Lvar v
                  | Lelem (a, i) -> Lelem (a, List.map r i) in
  let desc =
    match e.desc with
    | Var v when v.id = x.id -> Var y
    | Var _ | Const _ | Read _ -> e.desc
    | Conv a -> Conv (r a)
    | Unop (op, a) -> Unop (op, r a)
    | Binop (op, a, b) -> Binop (op, r a, r b)
    | Cond (a, b, c) -> Cond (r a, r b, r c)
    | Load (a, idx) -> Load (a, List.map r idx)
    | Assign (l, a) -> Assign (lv l, r a)
    | Incdec (p, i, l) -> Incdec (p, i, lv l)
    | Call (f, args) -> Call (f, List.map (function A_scalar a -> A_scalar (r a) | a -> a) args)
  in
  { e with desc }

let rec rename_stmt x y s =
  let re = rename_expr x y and rs = List.map (rename_stmt x y) in
  match s with
  | Decl_var (v, e) -> Decl_var (v, re e)
  | Decl_arr _ -> s
  | Expr e -> Expr (re e)
  | Write (st, e) -> Write (st, re e)
  | If (c, t, e) -> If (re c, rs t, rs e)
  | For f -> For { f with lo = re f.lo; cond = re f.cond; step = re f.step; body = rs f.body }
  | While (c, b, p, l) -> While (re c, rs b, p, l)
  | Return e -> Return (Option.map re e)

(* ---------- trip counts ---------- *)

let trip_values env f =
  let env = Hashtbl.copy env in
  match Check.const_value (subst env f.lo) with
  | None -> None
  | Some lo ->
      let rec go i acc n =
        if n > 100_000 then None
        else (
          Hashtbl.replace env f.ivar.id i;
          match Check.const_value (subst env f.cond) with
          | Some 0 -> Some (List.rev acc)
          | Some _ -> go (Ty.convert f.ivar.vty (i + f.stride)) (i :: acc) (n + 1)
          | None -> None)
      in
      go lo [] 0

(* ---------- assigned variables ---------- *)

let rec assigned_expr acc e =
  let a = assigned_expr in
  match e.desc with
  | Const _ | Var _ | Read _ -> acc
  | Conv x | Unop (_, x) -> a acc x
  | Binop (_, x, y) -> a (a acc x) y
  | Cond (x, y, z) -> a (a (a acc x) y) z
  | Load (_, idx) -> List.fold_left a acc idx
  | Assign (lv, x) -> a (assigned_lval acc lv) x
  | Incdec (_, _, lv) -> assigned_lval acc lv
  | Call (_, args) -> List.fold_left (fun acc -> function A_scalar x -> a acc x | _ -> acc) acc args

and assigned_lval acc = function
  | Lvar v -> v.id :: acc
  | Lelem (_, idx) -> List.fold_left assigned_expr acc idx

let rec assigned_stmt acc = function
  | Decl_var (_, e) | Expr e | Write (_, e) | Return (Some e) -> assigned_expr acc e
  | Decl_arr _ | Return None -> acc
  | If (c, t, e) -> List.fold_left assigned_stmt (assigned_expr acc c) (t @ e)
  | For f ->
      let acc = List.fold_left assigned_expr acc [ f.lo; f.cond; f.step ] in
      List.fold_left assigned_stmt acc f.body
  | While (c, b, _, _) -> List.fold_left assigned_stmt (assigned_expr acc c) b

(* ---------- the pass ---------- *)

type st = { consts : (int, int) Hashtbl.t; assigned : int list }

(* Ids for the counters of the copies: above any id the checker hands out. *)
let counter = ref 1_000_000

let const_decl ivar c = Decl_var (ivar, { desc = Const c; ty = ivar.vty; loc = ivar.vloc })

let rec block st ss = List.concat_map (stmt st) ss

and stmt st s =
  match s with
  | Decl_var (v, e) ->
      (match Check.const_value (subst st.consts e) with
       | Some c when not (List.mem v.id st.assigned) -> Hashtbl.replace st.consts v.id c
       | _ -> Hashtbl.remove st.consts v.id);
      [ s ]
  | If (c, t, e) -> [ If (c, block st t, block st e) ]
  | While (c, b, p, l) -> [ While (c, block st b, p, l) ]
  | For f -> for_loop st f
  | Decl_arr _ | Expr _ | Write _ | Return _ -> [ s ]

and trips st f =
  match trip_values st.consts f with
  | Some l -> l
  | None ->
      Diag.error_hint f.floc "the bounds must be constants (perhaps after unrolling outer loops)"
        "cannot unroll a loop whose trip count is not known at compile time"

and full st f values =
  List.concat_map (fun c ->
      Hashtbl.replace st.consts f.ivar.id c;
      const_decl f.ivar c :: block st f.body) values

and for_loop st f =
  match f.fp.unroll with
  | None -> Hashtbl.remove st.consts f.ivar.id; [ For { f with body = block st f.body } ]
  | Some Full -> full st f (trips st f)
  | Some (Factor k) when k <= 1 -> [ For { f with fp = { f.fp with unroll = None } } ]
  | Some (Factor k) -> partial st f k (trips st f)

and partial st f k values =
  let n = List.length values in
  let main = n / k * k in
  let rest = List.filteri (fun i _ -> i >= main) values in
  if main = 0 then full st f rest
  else
    let ty = f.ivar.vty and l = f.floc in
    let pty = Ty.promote ty in
    let mk desc ty = { desc; ty; loc = l } in
    let ivar_p = mk (Conv (mk (Var f.ivar) ty)) pty in
    let bound = List.nth values (main - 1) + f.stride in
    let cond = mk (Binop (Ast.Lt, ivar_p, mk (Conv (mk (Const bound) Ty.int)) pty)) Ty.int in
    let inc = mk (Binop (Ast.Add, ivar_p, mk (Conv (mk (Const (k * f.stride)) Ty.int)) pty)) pty in
    let step = mk (Assign (Lvar f.ivar, mk (Conv inc) ty)) ty in
    let copy c =
      incr counter;
      let v = { f.ivar with name = Printf.sprintf "%s_%d" f.ivar.name c; id = !counter } in
      let off = mk (Binop (Ast.Add, ivar_p, mk (Conv (mk (Const
          (c * f.stride)) Ty.int)) pty)) pty in
      Decl_var (v, mk (Conv off) ty) :: List.map (rename_stmt f.ivar v) f.body in
    Hashtbl.remove st.consts f.ivar.id;
    let body = block st (List.concat (List.init k copy)) in
    let fp = { f.fp with unroll = None } in
    For { f with cond; step; stride = k * f.stride; body; fp } :: full st f rest

let func fn =
  let st = { consts = Hashtbl.create 16; assigned = List.fold_left assigned_stmt [] fn.body } in
  { fn with body = block st fn.body }

let program p = { p with funcs = List.map func p.funcs }
