open Tast
module A = Ast

(* ---------- constants ---------- *)

let rec const_value e =
  let ( let* ) = Option.bind in
  try
    match e.desc with
    | Const v -> Some v
    | Conv x -> let* v = const_value x in Some (Ty.convert e.ty v)
    | Unop (op, x) -> let* v = const_value x in Some (Ops.unary op e.ty v)
    | Binop ((A.Land | A.Lor) as op, a, b) ->
        let* va = const_value a in
        if (op = A.Land && va = 0) || (op = A.Lor && va <> 0) then Some (if va = 0 then 0 else 1)
        else let* vb = const_value b in Some (if vb = 0 then 0 else 1)
    | Binop (op, a, b) -> let* va = const_value a in let* vb = const_value b in
        Some (binop_value op e.ty a.ty va vb)
    | Cond (c, a, b) -> let* vc = const_value c in const_value (if vc <> 0 then a else b)
    | _ -> None
  with Ops.Undefined _ -> None

and binop_value op ty aty va vb =
  match op with
  | A.Shl | A.Shr -> Ops.shift op ty va vb
  | A.Lt | A.Le | A.Gt | A.Ge | A.Eq | A.Ne -> ignore aty; Ops.compare op va vb
  | _ -> Ops.arith op ty va vb

(* ---------- scopes ---------- *)

type entry =
  | E_var of var * bool       (* the variable, and whether it may be assigned *)
  | E_const of int * Ty.t     (* a constant scalar *)
  | E_arr of arr
  | E_stream of stream

(* A function's signature, from its prototype or its definition. *)
type sig_ = { sparams : A.param list; sret : A.tyname }

type env = {
  scopes : (string, entry) Hashtbl.t list;
  sigs : (string, sig_) Hashtbl.t;
  bodies : (string, A.func) Hashtbl.t;     (* definitions, for stream directions *)
  counter : int ref;
}

let fresh env = incr env.counter; !(env.counter)
let push env = { env with scopes = Hashtbl.create 8 :: env.scopes }

let bind env loc name e =
  match env.scopes with
  | s :: _ ->
      if Hashtbl.mem s name then Diag.error loc "redefinition of '%s'" name;
      Hashtbl.replace s name e
  | [] -> assert false

let lookup env loc name =
  match List.find_map (fun s -> Hashtbl.find_opt s name) env.scopes with
  | Some e -> e
  | None -> Diag.error loc "use of undeclared identifier '%s'" name

let mk desc ty loc = { desc; ty; loc }
let conv e ty = if e.ty = ty then e else mk (Conv e) ty e.loc

(* ---------- types ---------- *)

let rec const_int env what (e : A.expr) =
  match const_value (expr env e) with
  | Some v -> v
  | None -> Diag.error e.eloc "%s must be a constant expression" what

and tyname env loc = function
  | A.Tn_bitint (signed, w) ->
      let n = const_int env "the width of _BitInt" w in
      let lo = if signed then 2 else 1 in
      if n < lo || n > Ty.max_width then
        Diag.error_hint loc "Tayra's integers have at most 62 bits"
          "_BitInt(%d) is out of range (%d to %d)" n lo Ty.max_width;
      Ty.bitint signed n
  | A.Tn_named s -> (
      match Ty.of_name s with Some t -> t | None -> Diag.error loc "unknown type '%s'" s)
  | A.Tn_stream _ -> Diag.error loc "a stream can only be a parameter"
  | A.Tn_void -> Diag.error loc "void is not a value type"

(* ---------- literals ---------- *)

and bits_needed v = if v = 0 then 0 else 1 + bits_needed (v lsr 1)

and literal loc v sfx decimal =
  let ty =
    match sfx with
    | A.Sfx_none when Ty.fits_value v Ty.int -> Ty.int
    | A.Sfx_none when (not decimal) && Ty.fits_value v Ty.unsigned -> Ty.unsigned
    | A.Sfx_u when Ty.fits_value v Ty.unsigned -> Ty.unsigned
    | A.Sfx_none | A.Sfx_u ->
        Diag.error_hint loc "use a wb or uwb suffix, or a cast to a wider _BitInt"
          "integer constant %d does not fit in 'int' or 'unsigned int'" v
    | A.Sfx_wb -> Ty.bitint true (max 2 (bits_needed v + 1))
    | A.Sfx_uwb -> Ty.bitint false (max 1 (bits_needed v))
  in
  if ty.width > Ty.max_width then Diag.error loc "integer constant needs more than 62 bits";
  mk (Const v) ty loc

(* ---------- implicit conversions ---------- *)

and implicit what (e : expr) (dst : Ty.t) =
  if e.ty = dst || dst.kind = Ty.Boolean then conv e dst
  else
    match const_value e with
    | Some v when Ty.fits_value v dst -> conv e dst
    | Some v ->
        Diag.error_hint e.loc (Printf.sprintf "write an explicit cast: (%s)(...)" (Ty.show dst))
          "constant %d does not fit in '%s' in %s" v (Ty.show dst) what
    | None when Ty.fits_type e.ty dst -> conv e dst
    | None ->
        Diag.error_hint e.loc (Printf.sprintf "write an explicit cast: (%s)(...)" (Ty.show dst))
          "implicit narrowing from '%s' to '%s' in %s" (Ty.show e.ty) (Ty.show dst) what

and promote e = conv e (Ty.promote e.ty)

(* ---------- expressions ---------- *)

and expr ?(void_ok = false) env (e : A.expr) : expr =
  let l = e.eloc in
  match e.edesc with
  | A.Int_lit (v, sfx, dec) -> literal l v sfx dec
  | A.Var name -> var_ref env l name
  | A.Unop (op, x) -> unop l op (expr env x)
  | A.Binop (op, a, b) -> binop l op (expr env a) (expr env b)
  | A.Assign (None, lhs, rhs) ->
      let lv, ty = lvalue env lhs in
      mk (Assign (lv, implicit "assignment" (expr env rhs) ty)) ty l
  | A.Assign (Some op, lhs, rhs) -> compound env l op lhs rhs
  | A.Incdec (pre, inc, x) ->
      let lv, ty = lvalue env x in
      (match lv with
       | Lelem (_, idx) when List.exists has_effect idx ->
           Diag.error l "the index of ++ or -- must have no side effects"
       | _ -> ());
      mk (Incdec (pre, inc, lv)) ty l
  | A.Cond (c, a, b) -> cond l (expr env c) (expr env a) (expr env b)
  | A.Cast (tn, x) -> conv { (expr env x) with loc = l } (tyname env l tn)
  | A.Index _ -> let a, idx = index env e in mk (Load (a, idx)) a.elt l
  | A.Call ("tayra_read", [ { edesc = A.Var s; _ } ]) -> read env l s
  | A.Call ("tayra_write", _) -> Diag.error l "tayra_write must be a statement of its own"
  | A.Call (f, args) -> call env ~void_ok l f args

and var_ref env l name =
  match lookup env l name with
  | E_var (v, _) -> mk (Var v) v.vty l
  | E_const (v, ty) -> mk (Const v) ty l
  | E_arr _ -> Diag.error l "array '%s' used as a value" name
  | E_stream _ ->
      Diag.error_hint l "use tayra_read or tayra_write" "stream '%s' used as a value" name

and unop l op x =
  match op with
  | A.Lnot -> mk (Unop (A.Lnot, x)) Ty.int l
  | A.Plus -> promote x
  | A.Neg | A.Bnot -> let x = promote x in mk (Unop (op, x)) x.ty l

and binop l op a b =
  match op with
  | A.Land | A.Lor -> mk (Binop (op, a, b)) Ty.int l
  | A.Shl | A.Shr ->
      let a = promote a and b = promote b in
      (match const_value b with
       | Some n when n < 0 || n >= a.ty.width ->
           Diag.error l "shift count %d is out of range for '%s'" n (Ty.show a.ty)
       | _ -> ());
      mk (Binop (op, a, b)) a.ty l
  | A.Lt | A.Le | A.Gt | A.Ge | A.Eq | A.Ne ->
      let a = promote a and b = promote b in
      let t = Ty.common a.ty b.ty in
      sign_check l a b t;
      mk (Binop (op, conv a t, conv b t)) Ty.int l
  | _ ->
      let a = promote a and b = promote b in
      let t = Ty.common a.ty b.ty in
      mk (Binop (op, conv a t, conv b t)) t l

and sign_check l a b t =
  let nonneg_const e = match const_value e with Some v -> v >= 0 | None -> false in
  if a.ty.signed <> b.ty.signed && not t.signed then
    let s = if a.ty.signed then a else b in
    if not (nonneg_const s) then
      Diag.error_hint l "cast one side so that both have the same signedness"
        "comparison of integers of different signs: '%s' and '%s'" (Ty.show a.ty) (Ty.show b.ty)

and cond l c a b =
  let a = promote a and b = promote b in
  let t = Ty.common a.ty b.ty in
  mk (Cond (c, conv a t, conv b t)) t l

and compound env l op lhs rhs =
  let lv, ty = lvalue env lhs in
  (match lv with
   | Lelem (_, idx) when List.exists has_effect idx ->
       Diag.error l "the index of a compound assignment must have no side effects"
   | _ -> ());
  let r = expr env rhs in
  (match op with
   | A.Shl | A.Shr -> ()
   | _ -> ignore (implicit "compound assignment" r ty));
  let cur = match lv with Lvar v -> mk (Var v) ty l | Lelem (a, i) -> mk (Load (a, i)) ty l in
  let v = binop l op cur r in
  mk (Assign (lv, conv v ty)) ty l

and has_effect e =
  match e.desc with
  | Const _ | Var _ -> false
  | Conv x | Unop (_, x) -> has_effect x
  | Binop (_, a, b) -> has_effect a || has_effect b
  | Cond (a, b, c) -> has_effect a || has_effect b || has_effect c
  | Load (_, i) -> List.exists has_effect i
  | Assign _ | Incdec _ | Call _ | Read _ -> true

and lvalue env (e : A.expr) =
  match e.edesc with
  | A.Var name -> (
      match lookup env e.eloc name with
      | E_var (v, true) -> (Lvar v, v.vty)
      | E_var (v, false) ->
          Diag.error e.eloc "cannot assign to '%s' (a for loop's counter or a const)" v.name
      | E_const _ -> Diag.error e.eloc "cannot assign to the constant '%s'" name
      | _ -> Diag.error e.eloc "'%s' cannot be assigned" name)
  | A.Index _ ->
      let a, idx = index env e in
      (match a.storage with
       | Rom | Arg true ->
           Diag.error e.eloc "cannot assign to an element of const array '%s'" a.aname
       | _ -> ());
      (Lelem (a, idx), a.elt)
  | _ -> Diag.error e.eloc "expression is not assignable"

and index env (e : A.expr) =
  let rec go (e : A.expr) acc =
    match e.edesc with
    | A.Index (b, i) -> go b (promote (expr env i) :: acc)
    | A.Var name -> (
        match lookup env e.eloc name with
        | E_arr a -> (a, acc)
        | _ -> Diag.error e.eloc "'%s' is not an array" name)
    | _ -> Diag.error e.eloc "only named arrays can be indexed"
  in
  let a, idx = go e [] in
  if List.length idx <> List.length a.dims then
    Diag.error e.eloc "array '%s' has %d dimension(s), indexed with %d" a.aname
      (List.length a.dims) (List.length idx);
  (a, idx)

and read env l s =
  match lookup env l s with
  | E_stream st when st.dir = In -> mk (Read st) st.selt l
  | E_stream _ -> Diag.error l "stream '%s' is written, so it cannot also be read" s
  | _ -> Diag.error l "'%s' is not a stream" s

(* ---------- calls ---------- *)

and call env ~void_ok l f args =
  let s =
    match Hashtbl.find_opt env.sigs f with
    | Some s -> s
    | None -> Diag.error_hint l "Tayra has no standard library" "call to undeclared function '%s'" f
  in
  if List.length args <> List.length s.sparams then
    Diag.error l "'%s' takes %d argument(s), given %d" f (List.length s.sparams) (List.length args);
  let args = List.map2 (arg env f) s.sparams args in
  match s.sret with
  | A.Tn_void ->
      if not void_ok then Diag.error l "the void function '%s' used as a value" f;
      mk (Call (f, args)) Ty.int l
  | rt -> mk (Call (f, args)) (tyname env l rt) l

and arg env f (p : A.param) (a : A.expr) =
  match (p.pty, p.pdims, a.edesc) with
  | A.Tn_stream _, _, A.Var name -> (
      match lookup env a.eloc name with
      | E_stream st -> A_stream st
      | _ -> Diag.error a.eloc "'%s' expects a stream for '%s'" f p.pname)
  | _, _ :: _, A.Var name -> (
      match lookup env a.eloc name with
      | E_arr arr ->
          let dims = List.map (const_int env "an array size") p.pdims in
          let elt = tyname env p.ploc p.pty in
          if dims <> arr.dims || elt <> arr.elt then
            Diag.error a.eloc "array '%s' does not match parameter '%s' of '%s'" name p.pname f;
          if (not p.pconst) && (arr.storage = Rom || arr.storage = Arg true) then
            Diag.error a.eloc "const array '%s' passed to non-const parameter '%s'" name p.pname;
          A_array arr
      | _ -> Diag.error a.eloc "'%s' expects an array for '%s'" f p.pname)
  | (A.Tn_stream _ | _), [], _ when (match p.pty with A.Tn_stream _ -> false | _ -> true) ->
      A_scalar (implicit "argument" (expr env a) (tyname env p.ploc p.pty))
  | _ -> Diag.error a.eloc "argument '%s' of '%s' must be a name" p.pname f

(* ---------- directives ---------- *)

let key_value l w =
  match String.index_opt w '=' with
  | Some i -> (String.lowercase_ascii (String.sub w 0 i), String.sub w (i + 1)
      (String.length w - i - 1))
  | None -> Diag.error l "expected key=value in #pragma tayra, found '%s'" w

let positive l k v =
  match int_of_string_opt v with
  | Some n when n > 0 -> n
  | _ -> Diag.error l "%s must be a positive integer, not '%s'" k v

let loop_pragma_of_words l p words =
  match words with
  | [ "unroll" ] -> { p with unroll = Some Full }
  | [ "unroll"; w ] -> (
      match key_value l w with
      | "factor", v -> { p with unroll = Some (Factor (positive l "factor" v)) }
      | k, _ -> Diag.error l "unknown unroll option '%s'" k)
  | [ "pipeline" ] -> { p with pipeline = Some 1 }
  | [ "pipeline"; w ] -> (
      match key_value l w with
      | "ii", v -> { p with pipeline = Some (positive l "II" v) }
      | k, _ -> Diag.error l "unknown pipeline option '%s'" k)
  | [ "max_trip"; n ] -> { p with max_trip = Some (positive l "max_trip" n) }
  | w :: _ -> Diag.error l "'%s' is not a loop directive (or is malformed)" w
  | [] -> Diag.error l "empty #pragma tayra"

let partition_of l words =
  let dim, words = List.partition (fun w -> String.length w > 4 && String.sub w 0 4 =
      "dim=") words in
  let dim = match dim with
    | [ d ] -> positive l "dim" (String.sub d 4 (String.length d - 4))
    | _ -> 1 in
  let scheme = match words with
    | [ "complete" ] -> Complete
    | [ kind; f ] -> (
        let n = match key_value l f with "factor", v -> positive l "factor" v
          | k, _ -> Diag.error l "unknown partition option '%s'" k in
        match kind with
        | "cyclic" -> Cyclic n
        | "block" -> Block n
        | _ -> Diag.error l "partition is complete, cyclic or block, not '%s'" kind)
    | _ -> Diag.error l "malformed partition directive" in
  { scheme; dim }

let variable l w = match key_value l w with "variable", v -> v
  | _ -> Diag.error l "expected variable=NAME"

let resource l (p : func_pragma) w =
  let k, v = key_value l w in
  if not (List.mem k [ "add"; "mul"; "div"; "cmp" ]) then
    Diag.error l "unknown resource '%s' (add, mul, div or cmp)" k;
  { p with resources = (k, positive l k v) :: List.remove_assoc k p.resources }

let func_pragma_of_words l (p : func_pragma) words =
  match words with
  | [ "top" ] -> { p with top = true }
  | "resource" :: ws -> List.fold_left (resource l) p ws
  | [ "ram"; v; ports ] -> (
      match key_value l ports with
      | "ports", ("1" | "2" as n) -> { p with rams = (variable l v, int_of_string n) :: p.rams }
      | _ -> Diag.error l "ram takes ports=1 or ports=2")
  | "partition" :: v :: rest ->
      { p with partitions = (variable l v, partition_of l rest) :: p.partitions }
  | [ "clock"; w ] -> (
      match key_value l w with
      | "ns", v -> { p with clock = Some (float_of_int (positive l "ns" v)) }
      | _ -> Diag.error l "clock takes ns=N")
  | w :: _ -> Diag.error l "'%s' is not a function directive (or is malformed)" w
  | [] -> Diag.error l "empty #pragma tayra"

(* Splits the leading pragmas off a statement list. *)
let rec leading_pragmas (ss : A.stmt list) =
  match ss with
  | { sdesc = A.Pragma p; _ } :: rest -> let ps, body = leading_pragmas rest in (p :: ps, body)
  | _ -> ([], ss)

let loop_body (s : A.stmt) =
  match s.sdesc with
  | A.Block ss ->
      let ps, body = leading_pragmas ss in
      let lp = List.fold_left (fun p (pr : A.pragma) -> loop_pragma_of_words pr.ploc p pr.words)
          no_loop_pragma ps in
      (lp, body)
  | _ -> (no_loop_pragma, [ s ])

(* ---------- declarations ---------- *)

let rec flat_init env loc dims (i : A.init) =
  let size = List.fold_left ( * ) 1 dims in
  let items =
    match (dims, i) with
    | _, A.Init_expr _ -> Diag.error loc "an array needs a brace-enclosed initializer"
    | _ :: (_ :: _ as rest), A.Init_list l
      when List.for_all (function A.Init_list _ -> true | _ -> false) l ->
        let row = List.fold_left ( * ) 1 rest in
        List.concat_map (fun x -> pad loc row (flat_init env loc rest x)) l
    | _, A.Init_list l -> List.map (init_elem env loc) l
  in
  if List.length items > size then Diag.error loc "too many initializers (%d for %d)"
      (List.length items) size;
  pad loc size items

and pad _ n l = l @ List.init (n - List.length l) (fun _ -> None)

and init_elem env loc = function
  | A.Init_expr e -> Some (expr env e)
  | A.Init_list _ -> Diag.error loc "nested braces do not match the array's dimensions"

let array_init env loc elt dims init =
  let items = match init with
    | None -> Diag.error_hint loc "write = {0} to start from zeros"
                "a local array must be initialized"
    | Some i -> flat_init env loc dims i in
  Array.of_list (List.map (function
      | None -> 0
      | Some e -> (
          let e = implicit "initialization" e elt in
          match const_value e with
          | Some v -> v
          | None -> Diag.error e.loc "array initializers must be constant expressions"))
      items)

let declare_array env (d : A.decl) (dl : A.declarator) elt ~global =
  let dims = List.map (const_int env "an array size") dl.dims in
  List.iter (fun n -> if n <= 0 then Diag.error dl.dloc "array size must be positive") dims;
  if d.static && not d.const then
    Diag.error dl.dloc "static arrays must be const (a ROM); local state does not survive calls";
  let storage = if d.const then Rom else Local in
  let init = array_init env dl.dloc elt dims dl.init in
  let a = { aname = dl.dname; aid = fresh env; elt; dims; storage; init; aloc = dl.dloc } in
  bind env dl.dloc dl.dname (E_arr a);
  if global then None else Some (Decl_arr a)

let declare_scalar env (d : A.decl) (dl : A.declarator) ty =
  if d.static && not d.const then
    Diag.error dl.dloc "static variables are not supported; local state does not survive calls";
  let e = match dl.init with
    | Some (A.Init_expr e) -> implicit "initialization" (expr env e) ty
    | Some (A.Init_list _) -> Diag.error dl.dloc "a scalar takes no braces"
    | None -> Diag.error_hint dl.dloc "Tayra has no undefined values"
                "variable '%s' must be initialized" dl.dname in
  match (d.const, const_value e) with
  | true, Some v -> bind env dl.dloc dl.dname (E_const (v, ty)); None
  | _ ->
      let v = { name = dl.dname; id = fresh env; vty = ty; vloc = dl.dloc } in
      bind env dl.dloc dl.dname (E_var (v, not d.const));
      Some (Decl_var (v, e))

let declaration env loc (d : A.decl) ~global =
  let ty = tyname env loc d.dty in
  List.filter_map (fun (dl : A.declarator) ->
      if dl.dims <> [] then declare_array env d dl ty ~global
      else declare_scalar env d dl ty) d.names

(* ---------- statements ---------- *)

let canonical_hint = "write for (T i = lo; i < hi; i++) or i += k with a constant k > 0"

let rec stmts env (ss : A.stmt list) = List.concat_map (stmt env) ss

and stmt env (s : A.stmt) : stmt list =
  let l = s.sloc in
  match s.sdesc with
  | A.Decl d -> declaration env l d ~global:false
  | A.Expr { edesc = A.Call ("tayra_write", args); eloc } -> [ write env eloc args ]
  | A.Expr e -> [ Expr (expr ~void_ok:true env e) ]
  | A.If (c, t, e) ->
      let c = expr env c in
      let t = stmts (push env) [ t ] in
      let e = match e with Some e -> stmts (push env) [ e ] | None -> [] in
      [ If (c, t, e) ]
  | A.For (init, c, step, body) -> [ for_loop (push env) l init c step body ]
  | A.While (c, body) -> [ while_loop env l c body ]
  | A.Block ss -> stmts (push env) ss
  | A.Return _ -> Diag.error l "return is allowed only at the end of a function"
  | A.Pragma _ ->
      Diag.error l "#pragma tayra belongs at the start of a function or loop body"
  | A.Empty -> []

and write env l args =
  match args with
  | [ { edesc = A.Var s; eloc }; e ] -> (
      match lookup env eloc s with
      | E_stream st when st.dir = Out -> Write (st, implicit "tayra_write" (expr env e) st.selt)
      | E_stream _ -> Diag.error eloc "stream '%s' is read, so it cannot also be written" s
      | _ -> Diag.error eloc "'%s' is not a stream" s)
  | _ -> Diag.error l "tayra_write takes a stream and a value"

and for_counter env l (init : A.decl) =
  match init.names with
  | [ { dims = []; init = Some (A.Init_expr e); dname; dloc } ] when not init.static ->
      let ty = tyname env l init.dty in
      let lo = implicit "initialization" (expr env e) ty in
      let v = { name = dname; id = fresh env; vty = ty; vloc = dloc } in
      bind env dloc dname (E_var (v, true));
      (v, lo)
  | _ -> Diag.error_hint l canonical_hint "a for loop must declare one counter"

and stride_of name (step : A.expr) =
  match step.edesc with
  | A.Incdec (_, true, { edesc = A.Var n; _ }) when n = name -> Some 1
  | A.Assign (Some A.Add, { edesc = A.Var n; _ }, { edesc = A.Int_lit (k, _, _); _ })
    when n = name && k > 0 -> Some k
  | _ -> None

and for_loop env l init (c : A.expr) step body =
  let ivar, lo = for_counter env l init in
  (match c.edesc with
   | A.Binop (A.Lt, { edesc = A.Var n; _ }, _) when n = ivar.name -> ()
   | _ -> Diag.error_hint c.eloc canonical_hint "the condition must be '%s < bound'" ivar.name);
  let stride = match stride_of ivar.name step with
    | Some k -> k
    | None -> Diag.error_hint step.eloc canonical_hint "the step must be '%s++'" ivar.name in
  let cond = expr env c and step = expr env step in
  let fp, body = loop_body body in
  let benv = push env in
  bind benv l ivar.name (E_var (ivar, false));
  let body = stmts (push benv) body in
  For { ivar; lo; cond; step; stride; body; fp; floc = l }

and while_loop env l c body =
  let c = expr env c in
  let fp, body = loop_body body in
  if fp.pipeline <> None then
    Diag.error_hint l "pipeline a canonical for loop instead"
      "while loops are not pipelined in the first version of Tayra";
  if fp.unroll <> None then Diag.error l "a while loop cannot be unrolled";
  While (c, stmts (push env) body, fp, l)

(* ---------- stream directions ---------- *)

let rec calls_in_expr (e : A.expr) acc =
  match e.edesc with
  | A.Int_lit _ | A.Var _ -> acc
  | A.Unop (_, x) | A.Incdec (_, _, x) | A.Cast (_, x) -> calls_in_expr x acc
  | A.Binop (_, a, b) | A.Assign (_, a, b) | A.Index (a, b) -> calls_in_expr a (calls_in_expr b acc)
  | A.Cond (a, b, c) -> calls_in_expr a (calls_in_expr b (calls_in_expr c acc))
  | A.Call (f, args) -> List.fold_right calls_in_expr args ((f, args) :: acc)

let rec calls_in_stmt (s : A.stmt) acc =
  let e x acc = calls_in_expr x acc in
  match s.sdesc with
  | A.Decl d ->
      let rec init i acc = match i with
        | A.Init_expr x -> e x acc | A.Init_list l -> List.fold_right init l acc in
      List.fold_right (fun (dl : A.declarator) acc ->
          match dl.init with Some i -> init i acc | None -> acc) d.names acc
  | A.Expr x | A.Return (Some x) -> e x acc
  | A.If (c, t, f) ->
      e c (calls_in_stmt t (match f with Some f -> calls_in_stmt f acc | None -> acc))
  | A.For (d, c, st, b) -> calls_in_stmt { s with sdesc = A.Decl d } (e c (e st
      (calls_in_stmt b acc)))
  | A.While (c, b) -> e c (calls_in_stmt b acc)
  | A.Block ss -> List.fold_right calls_in_stmt ss acc
  | A.Return None | A.Pragma _ | A.Empty -> acc

let calls_of (f : A.func) = List.fold_right calls_in_stmt f.body []

(* (read?, written?) for the stream parameter [name] of [f]. *)
let rec stream_use env seen (f : A.func) name =
  let merge (r1, w1) (r2, w2) = (r1 || r2, w1 || w2) in
  List.fold_left (fun acc (g, args) ->
      match (g, args) with
      | "tayra_read", [ { A.edesc = A.Var n; _ } ] when n = name -> merge acc (true, false)
      | "tayra_write", { A.edesc = A.Var n; _ } :: _ when n = name -> merge acc (false, true)
      | _ -> (
          match Hashtbl.find_opt env.bodies g with
          | Some gf when not (List.mem g seen) ->
              List.fold_left2 (fun acc (p : A.param) (a : A.expr) ->
                  match a.edesc with
                  | A.Var n when n = name -> merge acc (stream_use env (g :: seen) gf p.pname)
                  | _ -> acc) acc
                (if List.length gf.params = List.length args then gf.params else [])
                (if List.length gf.params = List.length args then args else [])
          | _ -> acc))
    (false, false) (calls_of f)

(* ---------- functions ---------- *)

let param env (f : A.func) (p : A.param) =
  let l = p.ploc in
  match (p.pty, p.pdims) with
  | A.Tn_stream elt, [] ->
      let selt = match Ty.of_name elt with Some t -> t
        | None -> Diag.error l "unknown stream element type '%s'" elt in
      let dir = match stream_use env [ f.fname ] f p.pname with
        | true, true -> Diag.error l "stream '%s' is both read and written" p.pname
        | false, true -> Out
        | _ -> In in
      let s = { sname = p.pname; sid = fresh env; selt; dir; sloc = l } in
      bind env l p.pname (E_stream s);
      P_stream s
  | _, [] ->
      let v = { name = p.pname; id = fresh env; vty = tyname env l p.pty; vloc = l } in
      bind env l p.pname (E_var (v, true));
      P_scalar v
  | _, dims ->
      let dims = List.map (const_int env "an array size") dims in
      let elt = tyname env l p.pty in
      let a = { aname = p.pname; aid = fresh env; elt; dims; storage = Arg p.pconst;
                init = [||]; aloc = l } in
      bind env l p.pname (E_arr a);
      P_array a

let check_names env l what names =
  List.iter (fun n -> match lookup env l n with
      | E_arr _ -> () | _ -> Diag.error l "%s: '%s' is not an array" what n) names

let body env (f : A.func) ret =
  let ps, ss = leading_pragmas f.body in
  let fp = List.fold_left (fun p (pr : A.pragma) -> func_pragma_of_words pr.ploc p pr.words)
      no_func_pragma ps in
  let ss, last = match List.rev ss with
    | { sdesc = A.Return e; sloc } :: rest -> (List.rev rest, Some (e, sloc))
    | _ -> (ss, None) in
  let ss = stmts env ss in
  let r = match (ret, last) with
    | None, (None | Some (None, _)) -> []
    | None, Some (Some _, l) -> Diag.error l "void function '%s' returns a value" f.fname
    | Some _, (None | Some (None, _)) ->
        Diag.error f.floc "function '%s' must end with a return statement" f.fname
    | Some t, Some (Some e, _) -> [ Return (Some (implicit "return" (expr env e) t)) ] in
  (fp, ss @ r)

let func env (f : A.func) =
  let env = push env in
  let params = List.map (param env f) f.params in
  let ret = match f.ret with A.Tn_void -> None | t -> Some (tyname env f.floc t) in
  let benv = push env in
  let pragma, body = body benv f ret in
  let named = List.map fst pragma.rams @ List.map fst pragma.partitions in
  check_names benv f.floc "#pragma tayra" named;
  { fname = f.fname; params; ret; body; pragma; floc = f.floc }

(* ---------- the program ---------- *)

let collect env (prog : A.program) =
  List.iter (function
      | A.Func f ->
          if Hashtbl.mem env.bodies f.fname then
            Diag.error f.floc "redefinition of function '%s'" f.fname;
          Hashtbl.replace env.sigs f.fname { sparams = f.params; sret = f.ret };
          Hashtbl.replace env.bodies f.fname f
      | A.Proto f -> Hashtbl.replace env.sigs f.fname { sparams = f.params; sret = f.ret }
      | A.Global _ -> ()) prog

let builtin f = f = "tayra_read" || f = "tayra_write"

(* Refuses recursion (a cycle of calls) and calls of functions never defined. *)
let check_calls env (prog : A.program) =
  let rec visit path (f : A.func) =
    List.iter (fun (g, _) ->
        if not (builtin g) then
          if List.mem g path then
            let cycle = List.rev (g :: path) in
            let rec from = function x :: r when x <> g -> from r | l -> l in
            Diag.error_hint f.floc "hardware has no stack; write the recursion as a loop"
              "recursion is not supported (%s)" (String.concat " -> " (from cycle))
          else
            match Hashtbl.find_opt env.bodies g with
            | Some gf -> visit (g :: path) gf
            | None when Hashtbl.mem env.sigs g ->
                Diag.error f.floc "function '%s' is declared but never defined" g
            | None -> ())
      (calls_of f)
  in
  List.iter (function A.Func f -> visit [ f.fname ] f | _ -> ()) prog

let choose_top top funcs =
  match top with
  | Some t -> (
      match List.find_opt (fun f -> f.fname = t) funcs with
      | Some _ -> t
      | None -> Diag.error Diag.none "no function named '%s' for --top" t)
  | None -> (
      match List.filter (fun f -> f.pragma.top) funcs with
      | [ f ] -> f.fname
      | f :: _ :: _ -> Diag.error f.floc "more than one function has #pragma tayra top"
      | [] -> (
          match List.rev funcs with
          | f :: _ -> f.fname
          | [] -> Diag.error Diag.none "the program has no function"))

let check ?top (prog : A.program) =
  let env = { scopes = [ Hashtbl.create 16 ]; sigs = Hashtbl.create 16;
              bodies = Hashtbl.create 16; counter = ref 0 } in
  collect env prog;
  check_calls env prog;
  let roms = ref [] and funcs = ref [] in
  List.iter (function
      | A.Global (d, l) ->
          ignore (declaration env l d ~global:true);
          List.iter (fun (dl : A.declarator) -> match lookup env l dl.dname with
              | E_arr a -> roms := a :: !roms | _ -> ()) d.names
      | A.Func f -> funcs := func env f :: !funcs
      | A.Proto _ -> ()) prog;
  let funcs = List.rev !funcs in
  { funcs; roms = List.rev !roms; top = choose_top top funcs }
