(* The AST printed back as Sable source, such that parsing the text gives the
   same tree up to positions and node numbers. Used by the parser's
   round-trip property (test/front) and for debugging.

   Python counterpart: (none: OCaml tests only).
   Book: Sable/doc/01-syntax.md, Sable/doc/16-props.md.

   Precedence levels: 0 an expression (relational), 1 a simple expression
   (adding operators, and a leading sign), 2 a term (multiplying operators),
   3 a factor. A sub-expression whose level is below the one its place needs
   is parenthesised. Every statement and declaration is preceded by a
   {$R+} or {$R-} directive giving the range checking its own nodes record. *)

open Ast

let int_text ?(hex = false) (v : int64) =
  if hex then Printf.sprintf "$%LX" v else Int64.to_string v

(* A string literal: printable ASCII in quotes ('' for '), the rest as #n. *)
let str_lit (s : string) =
  if s = "" then "''"
  else begin
    let b = Buffer.create (String.length s + 2) in
    (* inq: inside quotes *)
    let inq =
      String.fold_left
        (fun inq ch ->
          let c = Char.code ch in
          if c >= 32 && c < 127 then begin
            if not inq then Buffer.add_char b '\'';
            if ch = '\'' then Buffer.add_string b "''" else Buffer.add_char b ch;
            true
          end
          else begin
            if inq then Buffer.add_char b '\'';
            Buffer.add_string b (Printf.sprintf "#%d" c);
            false
          end)
        false s
    in
    if inq then Buffer.add_char b '\'';
    Buffer.contents b
  end

let level (e : expr) =
  match e.e with
  | Binary ((Eq | Ne | Lt | Le | Gt | Ge | In), _, _) -> 0
  | Binary ((Add | Sub | Or | Xor), _, _) | Unary ((Pos | Neg), _) -> 1
  | Binary ((Mul | Div | Mod | And | Shl | Shr), _, _) -> 2
  | _ -> 3

type printer = { b : Buffer.t; hex : int64 -> bool }

let add p s = Buffer.add_string p.b s

let rec expr ?(at = 0) p (e : expr) =
  if level e < at then (add p "("; expr_ p e; add p ")") else expr_ p e

and expr_ p (e : expr) =
  match e.e with
  | IntLit (Some v) -> add p (int_text ~hex:(p.hex v) v)
  | IntLit None -> add p "99999999999999999999"
  | RealLit v -> add p (Sable_ir.Pyfloat.repr v)
  | StrLit s -> add p (str_lit s)
  | NilLit -> add p "nil"
  | Name n -> add p n.text
  | Field (b, _, text) -> designator p b; add p "."; add p text
  | Index (b, i, _) -> designator p b; add p "["; expr p i; add p "]"
  | Deref (b, _) -> designator p b; add p "^"
  | Call (f, args) ->
      designator p f;
      add p "(";
      List.iteri
        (fun k a ->
          if k > 0 then add p ", ";
          expr p a.aexpr;
          (match a.width with Some w -> add p ":"; expr p w | None -> ());
          match a.decimals with Some d -> add p ":"; expr p d | None -> ())
        args;
      add p ")"
  | Unary (Not, x) -> add p "not "; expr ~at:3 p x
  | Unary (op, x) -> add p (unop_text op); expr ~at:2 p x
  | Binary (op, l, r) ->
      let lv = level e in
      expr ~at:(max lv 1) p l;   (* relational operators do not associate *)
      add p (" " ^ binop_text op ^ " ");
      expr ~at:(lv + 1) p r
  | SetCons elems ->
      add p "[";
      List.iteri
        (fun k (lo, hi) ->
          if k > 0 then add p ", ";
          expr p lo;
          match hi with Some h -> add p " .. "; expr p h | None -> ())
        elems;
      add p "]"
  | AddrOf x -> add p "@"; designator p x
  | InitList items ->
      add p "(";
      List.iteri (fun k x -> if k > 0 then add p ", "; expr p x) items;
      add p ")"

(* A designator's base is printed as it is: the generator makes them of names,
   fields, indexes, dereferences and calls only. *)
and designator p (e : expr) = expr_ p e

let names p (ns : name list) = add p (String.concat ", " (List.map (fun n -> n.text) ns))

let rec type_ p (t : type_expr) =
  match t.t with
  | TName (n, None) -> add p n
  | TName (n, Some u) -> add p (u ^ "." ^ n)
  | TString None -> add p "string"
  | TString (Some e) -> add p "string["; expr p e; add p "]"
  | TEnum ns -> add p "("; names p ns; add p ")"
  | TSubrange (lo, hi) -> expr ~at:1 p lo; add p " .. "; expr ~at:1 p hi
  | TArray (ix, el) -> add p "array["; type_ p ix; add p "] of "; type_ p el
  | TRecord groups ->
      add p "record ";
      List.iter (fun (ns, ft) -> names p ns; add p ": "; type_ p ft; add p "; ") groups;
      add p "end"
  | TSet b -> add p "set of "; type_ p b
  | TPointer (n, None) -> add p ("^" ^ n)
  | TPointer (n, Some u) -> add p ("^" ^ u ^ "." ^ n)

let nl p ind = add p "\n"; add p (String.make (2 * ind) ' ')
let directive p rc = add p (if rc then "{$R+}" else "{$R-}")

(* The range checking a statement's own expressions record (false when none). *)
let rec stmt_rc (s : stmt) =
  let rec e_rc (e : expr) =
    match e.e with
    | Index (_, _, rc) | Deref (_, rc) -> Some rc
    | Field (b, _, _) -> e_rc b
    | Call (f, args) -> (
        match e_rc f with
        | Some _ as r -> r
        | None ->
            (* the first of each argument's value, width and decimals that has one *)
            let in_arg a =
              match e_rc a.aexpr with
              | Some _ as r -> r
              | None -> (
                  match Option.bind a.width e_rc with
                  | Some _ as r -> r
                  | None -> Option.bind a.decimals e_rc) in
            List.find_map in_arg args)
    | Unary (_, x) | AddrOf x -> e_rc x
    | Binary (_, l, r) -> (match e_rc l with Some _ as x -> x | None -> e_rc r)
    | SetCons el ->
        List.find_map (fun (a, b) -> match e_rc a with Some _ as x -> x | None -> Option.bind b e_rc) el
    | InitList items -> List.find_map e_rc items
    | _ -> None
  in
  let first l = List.find_map e_rc l in
  match s.s with
  | Assign (_, _, rc) -> Some rc
  | CallStmt c -> e_rc c
  | If (c, _, _) | While (c, _) -> e_rc c
  | Repeat (_, c) -> e_rc c
  | For (_, lo, hi, _, _) -> first [ lo; hi ]
  | Case (e, arms, _) ->
      first (e :: List.concat_map (fun a -> List.concat_map (fun (x, y) -> x :: Option.to_list y) a.labels) arms)
  | With (recs, _) -> first recs
  | Compound _ | Empty -> None

and stmt p ind (s : stmt) =
  (match stmt_rc s with Some rc -> directive p rc | None -> ());
  match s.s with
  | Assign (t, v, _) -> designator p t; add p " := "; expr p v
  | CallStmt c -> designator p c
  | Compound ss -> compound p ind ss
  | If (c, th, el) -> (
      add p "if "; expr p c; add p " then"; nl p (ind + 1); stmt p (ind + 1) th;
      match el with Some e -> nl p ind; add p "else"; nl p (ind + 1); stmt p (ind + 1) e | None -> ())
  | While (c, b) -> add p "while "; expr p c; add p " do"; nl p (ind + 1); stmt p (ind + 1) b
  | Repeat (b, c) ->
      add p "repeat";
      List.iteri (fun k x -> if k > 0 then add p ";"; nl p (ind + 1); stmt p (ind + 1) x) b;
      nl p ind; add p "until ";
      (match stmt_rc s with Some rc -> directive p rc | None -> ());
      expr p c
  | For (v, lo, hi, down, b) ->
      add p "for "; designator p v; add p " := "; expr p lo;
      add p (if down then " downto " else " to "); expr p hi; add p " do";
      nl p (ind + 1); stmt p (ind + 1) b
  | Case (e, arms, el) ->
      add p "case "; expr p e; add p " of";
      List.iter
        (fun arm ->
          nl p (ind + 1);
          (match stmt_rc s with Some rc -> directive p rc | None -> ());
          List.iteri
            (fun k (lo, hi) ->
              if k > 0 then add p ", ";
              expr p lo;
              match hi with Some h -> add p " .. "; expr p h | None -> ())
            arm.labels;
          add p ": "; stmt p (ind + 2) arm.body; add p ";")
        arms;
      (match el with
       | Some ss ->
           nl p ind; add p "else";
           List.iteri (fun k x -> if k > 0 then add p ";"; nl p (ind + 1); stmt p (ind + 1) x) ss
       | None -> ());
      nl p ind; add p "end"
  | With (recs, b) ->
      add p "with ";
      List.iteri (fun k r -> if k > 0 then add p ", "; designator p r) recs;
      add p " do"; nl p (ind + 1); stmt p (ind + 1) b
  | Empty -> ()

and compound p ind ss =
  add p "begin";
  List.iteri (fun k x -> if k > 0 then add p ";"; nl p (ind + 1); stmt p (ind + 1) x) ss;
  nl p ind; add p "end"

let heading p (r : routine) =
  add p (if r.result = None then "procedure " else "function ");
  add p r.rname.text;
  if r.params <> [] then begin
    add p "(";
    List.iteri
      (fun k g ->
        if k > 0 then add p "; ";
        (match g.mode with Val -> () | Var -> add p "var " | Const -> add p "const ");
        names p g.pnames; add p ": "; type_ p g.ptype)
      r.params;
    add p ")"
  end;
  (match r.result with Some t -> add p ": "; type_ p t | None -> ());
  add p ";"

let rec decl p ind ~iface (d : decl) =
  nl p ind;
  directive p false;
  match d with
  | ConstDecl { cname; ctype; value; _ } ->
      add p "const "; add p cname.text;
      (match ctype with Some t -> add p ": "; type_ p t | None -> ());
      add p " = "; expr p value; add p ";"
  | TypeDecl { tname; ty; _ } -> add p "type "; add p tname.text; add p " = "; type_ p ty; add p ";"
  | VarDecl { vnames; vtype; _ } -> add p "var "; names p vnames; add p ": "; type_ p vtype; add p ";"
  | Routine r -> (
      heading p r;
      if not iface then
        match r.rbody with
        | None -> add p " forward;"
        | Some b -> block p (ind + 1) b; add p ";")

and block p ind (b : block) =
  List.iter (decl p ind ~iface:false) b.decls;
  nl p ind;
  (match b.body.s with Compound ss -> compound p ind ss | _ -> stmt p ind b.body)

let uses p (ns : name list) = if ns <> [] then (add p " uses "; names p ns; add p ";")

let program ?(hex = fun _ -> false) (prog : program) =
  let p = { b = Buffer.create 1024; hex } in
  add p ("program " ^ prog.pname ^ ";");
  uses p prog.uses;
  block p 0 prog.block;
  add p ".\n";
  Buffer.contents p.b

let unit_ ?(hex = fun _ -> false) (u : unit_) =
  let p = { b = Buffer.create 1024; hex } in
  add p ("unit " ^ u.uname.text ^ ";\ninterface");
  uses p u.iuses;
  List.iter (decl p 0 ~iface:true) u.intf;
  add p "\nimplementation";
  List.iter (decl p 0 ~iface:false) u.impl;
  (match u.init with
   | Some { s = Compound ss; _ } -> nl p 0; compound p 0 ss
   | Some s -> nl p 0; add p "begin "; stmt p 1 s; add p " end"
   | None -> add p "\nend");
  add p ".\n";
  Buffer.contents p.b
