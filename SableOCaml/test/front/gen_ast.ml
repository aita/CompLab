(* Random ASTs, well-formed by construction: printing one (Ast_print) and
   parsing the text gives it back, up to positions and node numbers.
   Every Index, Deref, Call and Assign of one statement records the same {$R±}. *)

open Sable_front
open Ast

let pos0 = Source.nowhere
let rint st n = Random.State.int st n
let pick st l = List.nth l (rint st (List.length l))
let chance st n = rint st n = 0

let pool = [ "a"; "b"; "x"; "y1"; "foo"; "Bar"; "count"; "_t"; "Q_2"; "zz"; "Rec"; "sel"; "lst"; "TT" ]

let recase st s =
  String.map (fun c -> if chance st 3 then Char.uppercase_ascii c else c) s

let name st =
  let t = recase st (pick st pool) in
  { npos = pos0; id = String.lowercase_ascii t; text = t }

let mk d = { eid = 0; epos = pos0; e = d }
let mks d = { sid = 0; spos = pos0; s = d }

let int_lit st =
  match rint st 4 with
  | 0 -> Int64.of_int (rint st 10)
  | 1 -> Int64.of_int (rint st 100000)
  | 2 -> Int64.max_int
  | _ -> Random.State.int64 st Int64.max_int

let str_lit st =
  let n = rint st 6 in
  String.init n (fun _ -> if chance st 5 then Char.chr (rint st 256) else Char.chr (32 + rint st 95))

let rec designator st d rc : expr =
  if d <= 0 || chance st 2 then mk (Name (name st))
  else
    let b = designator st (d - 1) rc in
    match rint st 4 with
    | 0 -> let f = name st in mk (Field (b, f.id, f.text))
    | 1 -> mk (Index (b, expr st (d - 1) rc, rc))
    | 2 -> mk (Deref (b, rc))
    | _ -> mk (Call (b, List.init (1 + rint st 3) (fun _ -> arg st (d - 1) rc), rc))

and arg st d rc = { apos = pos0; aexpr = expr st d rc; width = (if chance st 4 then Some (expr st d rc) else None); decimals = None }

and expr st d rc : expr =
  if d <= 0 then
    match rint st 4 with
    | 0 -> mk (IntLit (Some (int_lit st)))
    | 1 -> mk (StrLit (str_lit st))
    | 2 -> mk NilLit
    | _ -> mk (Name (name st))
  else
    let sub () = expr st (d - 1 - rint st 2) rc in
    match rint st 12 with
    | 0 | 1 -> designator st d rc
    | 2 -> mk (Unary (pick st [ Not; Neg; Pos ], sub ()))
    | 3 | 4 | 5 ->
        let op =
          pick st [ Eq; Ne; Lt; Le; Gt; Ge; In; Add; Sub; Or; Xor; Mul; Div; Mod; And; Shl; Shr ]
        in
        mk (Binary (op, sub (), sub ()))
    | 6 -> mk (SetCons (List.init (rint st 3) (fun _ -> (sub (), if chance st 2 then Some (sub ()) else None))))
    | 7 -> mk (AddrOf (designator st (d - 1) rc))
    | 8 -> mk (InitList (List.init (2 + rint st 2) (fun _ -> sub ())))
    | _ -> expr st 0 rc

(* A subrange's bound must not print starting with "(" (that is an enumeration). *)
let printed e = let p = { Ast_print.b = Buffer.create 16; hex = (fun _ -> false) } in Ast_print.expr ~at:1 p e; Buffer.contents p.b
let bound st d =
  let e = expr st d false in
  let s = printed e in
  if String.length s > 0 && s.[0] = '(' then mk (IntLit (Some 1L)) else e

let rec simple_type st d : type_expr =
  let t =
    match rint st 4 with
    | 0 -> TEnum (List.init (1 + rint st 3) (fun _ -> name st))
    | 1 -> TSubrange (bound st d, bound st d)
    | 2 -> TName ((name st).id, Some (name st).id)
    | _ -> TName ((name st).id, None)
  in
  { tpos = pos0; t }

and type_ st d : type_expr =
  if d <= 0 then simple_type st 0
  else
    let t =
      match rint st 7 with
      | 0 -> TString (if chance st 2 then Some (expr st 1 false) else None)
      | 1 -> TArray (simple_type st (d - 1), type_ st (d - 1))
      | 2 ->
          TRecord
            (List.init (rint st 3) (fun _ -> (List.init (1 + rint st 2) (fun _ -> name st), type_ st (d - 1))))
      | 3 -> TSet (simple_type st (d - 1))
      | 4 -> TPointer ((name st).id, if chance st 3 then Some (name st).id else None)
      | _ -> (simple_type st (d - 1)).t
    in
    { tpos = pos0; t }

let type_ref st =
  { tpos = pos0;
    t = (match rint st 3 with 0 -> TString None | 1 -> TName ((name st).id, Some (name st).id) | _ -> TName ((name st).id, None)) }

(* A statement that ends in an "if" without "else" would take an else meant for an outer if. *)
let rec open_ (s : stmt) =
  match s.s with
  | If (_, _, None) -> true
  | If (_, _, Some e) -> open_ e
  | While (_, b) | For (_, _, _, _, b) | With (_, b) -> open_ b
  | _ -> false

let rec stmt ?(empty = true) st d : stmt =
  let rc = chance st 2 in
  let e () = expr st (rint st 3) rc in
  let sub () = stmt st (d - 1) in
  let list () = List.init (rint st 3) (fun _ -> stmt ~empty:false st (d - 1)) in
  if d <= 0 then
    match rint st (if empty then 3 else 2) with
    | 0 -> mks (Assign (designator st 2 rc, e (), rc))
    | 1 -> mks (CallStmt (designator st 2 rc))
    | _ -> mks Empty
  else
    match rint st 9 with
    | 0 -> mks (Compound (list ()))
    | 1 ->
        let th = sub () in
        let el = if chance st 2 then Some (sub ()) else None in
        let th = if el <> None && open_ th then mks (Compound [ th ]) else th in
        mks (If (e (), th, el))
    | 2 -> mks (While (e (), sub ()))
    | 3 -> mks (Repeat (list (), e ()))
    | 4 -> mks (For (mk (Name (name st)), e (), e (), chance st 2, sub ()))
    | 5 ->
        let arms =
          List.init (1 + rint st 3) (fun _ ->
              { cpos = pos0; labels = List.init (1 + rint st 2) (fun _ -> (e (), if chance st 3 then Some (e ()) else None));
                body = sub () })
        in
        mks (Case (e (), arms, if chance st 2 then Some (list ()) else None))
    | 6 -> mks (With (List.init (1 + rint st 2) (fun _ -> designator st 2 rc), sub ()))
    | _ -> stmt ~empty st 0

let compound st d = mks (Compound (List.init (rint st 4) (fun _ -> stmt ~empty:false st d)))

let param st = { ppos = pos0; mode = pick st [ Val; Var; Const ]; pnames = List.init (1 + rint st 2) (fun _ -> name st); ptype = type_ref st }

let rec decl ?(iface = false) st d : decl =
  match rint st (if d > 0 then 5 else 3) with
  | 0 ->
      let cname = name st in
      if chance st 2 then ConstDecl { cdpos = pos0; cname; ctype = None; value = expr st 2 false }
      else ConstDecl { cdpos = pos0; cname; ctype = Some (type_ st 2); value = expr st 2 false }
  | 1 -> TypeDecl { tdpos = pos0; tname = name st; ty = type_ st 2 }
  | 2 -> VarDecl { vdpos = pos0; vnames = List.init (1 + rint st 2) (fun _ -> name st); vtype = type_ st 2 }
  | _ ->
      let is_fn = chance st 2 in
      Routine
        { rpos = pos0; rname = name st;
          params = (if chance st 2 then [] else List.init (1 + rint st 2) (fun _ -> param st));
          result = (if is_fn then Some (type_ref st) else None);
          rbody = (if iface || chance st 4 then None else Some (block st (d - 1))); is_fn }

and block st d : block =
  { bpos = pos0; decls = List.init (rint st 4) (fun _ -> decl st d); body = compound st (d + 1) }

let program st : program =
  { ppos_ = pos0; pname = (name st).text; uses = List.init (rint st 3) (fun _ -> name st); block = block st 2 }

let unit_ st : unit_ =
  { upos = pos0; uname = name st; iuses = List.init (rint st 2) (fun _ -> name st);
    intf = List.init (rint st 4) (fun _ -> decl ~iface:true st 1);
    impl = List.init (rint st 4) (fun _ -> decl st 1);
    init = (if chance st 2 then Some (compound st 2) else None) }

(* ------------------------------------------------- equality up to positions *)

let rec ne (e : expr) : expr =
  let d =
    match e.e with
    | Name n -> Name (nn n)
    | Field (b, f, t) -> Field (ne b, f, t)
    | Index (b, i, rc) -> Index (ne b, ne i, rc)
    | Deref (b, rc) -> Deref (ne b, rc)
    | Call (f, args, rc) -> Call (ne f, List.map (fun a -> { apos = pos0; aexpr = ne a.aexpr; width = Option.map ne a.width; decimals = Option.map ne a.decimals }) args, rc)
    | Unary (op, x) -> Unary (op, ne x)
    | Binary (op, l, r) -> Binary (op, ne l, ne r)
    | SetCons el -> SetCons (List.map (fun (a, b) -> (ne a, Option.map ne b)) el)
    | AddrOf x -> AddrOf (ne x)
    | InitList l -> InitList (List.map ne l)
    | d -> d
  in
  { eid = 0; epos = pos0; e = d }

and nn (n : name) = { n with npos = pos0 }

let rec ns (s : stmt) : stmt =
  let d =
    match s.s with
    | Assign (t, v, rc) -> Assign (ne t, ne v, rc)
    | CallStmt c -> CallStmt (ne c)
    | Compound l -> Compound (List.map ns l)
    | If (c, t, e) -> If (ne c, ns t, Option.map ns e)
    | Case (e, arms, el) ->
        Case
          ( ne e,
            List.map (fun a -> { cpos = pos0; labels = List.map (fun (x, y) -> (ne x, Option.map ne y)) a.labels; body = ns a.body }) arms,
            Option.map (List.map ns) el )
    | While (c, b) -> While (ne c, ns b)
    | Repeat (b, c) -> Repeat (List.map ns b, ne c)
    | For (v, lo, hi, d, b) -> For (ne v, ne lo, ne hi, d, ns b)
    | With (r, b) -> With (List.map ne r, ns b)
    | Empty -> Empty
  in
  { sid = 0; spos = pos0; s = d }

let rec nt (t : type_expr) : type_expr =
  let d =
    match t.t with
    | TString e -> TString (Option.map ne e)
    | TEnum l -> TEnum (List.map nn l)
    | TSubrange (a, b) -> TSubrange (ne a, ne b)
    | TArray (a, b) -> TArray (nt a, nt b)
    | TRecord g -> TRecord (List.map (fun (l, t) -> (List.map nn l, nt t)) g)
    | TSet b -> TSet (nt b)
    | d -> d
  in
  { tpos = pos0; t = d }

let rec nd (d : decl) : decl =
  match d with
  | ConstDecl c -> ConstDecl { cdpos = pos0; cname = nn c.cname; ctype = Option.map nt c.ctype; value = ne c.value }
  | TypeDecl t -> TypeDecl { tdpos = pos0; tname = nn t.tname; ty = nt t.ty }
  | VarDecl v -> VarDecl { vdpos = pos0; vnames = List.map nn v.vnames; vtype = nt v.vtype }
  | Routine r ->
      Routine
        { rpos = pos0; rname = nn r.rname;
          params = List.map (fun g -> { ppos = pos0; mode = g.mode; pnames = List.map nn g.pnames; ptype = nt g.ptype }) r.params;
          result = Option.map nt r.result; rbody = Option.map nb r.rbody; is_fn = r.is_fn }

and nb (b : block) = { bpos = pos0; decls = List.map nd b.decls; body = ns b.body }

let norm_program (p : program) = { ppos_ = pos0; pname = p.pname; uses = List.map nn p.uses; block = nb p.block }

let norm_unit (u : unit_) =
  { upos = pos0; uname = nn u.uname; iuses = List.map nn u.iuses; intf = List.map nd u.intf;
    impl = List.map nd u.impl; init = Option.map ns u.init }
