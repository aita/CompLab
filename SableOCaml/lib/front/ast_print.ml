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

(* Made for one [program] or [unit_] call. *)
type printer = {
  buf : Buffer.t;              (* the text so far *)
  hex : int64 -> bool;         (* which integers are printed in hex *)
}

let add out s = Buffer.add_string out.buf s

(* The items, [sep] between two. *)
let separated out sep print items =
  List.iteri
    (fun k x ->
      if k > 0 then add out sep;
      print x)
    items

(* [prefix] then x, if there is an x. *)
let option out prefix print = function
  | Some x ->
      add out prefix;
      print x
  | None -> ()

let rec expr ?(at = 0) out (e : expr) =
  if level e < at then begin
    add out "(";
    expr_ out e;
    add out ")"
  end
  else expr_ out e

and expr_ out (e : expr) =
  match e.e with
  | IntLit (Some v) -> add out (int_text ~hex:(out.hex v) v)
  | IntLit None -> add out "99999999999999999999"
  | RealLit v -> add out (Sable_ir.Pyfloat.repr v)
  | StrLit s -> add out (str_lit s)
  | NilLit -> add out "nil"
  | Name n -> add out n.text
  | Field (b, _, text) ->
      designator out b;
      add out ("." ^ text)
  | Index (b, i, _) ->
      designator out b;
      add out "[";
      expr out i;
      add out "]"
  | Deref (b, _) ->
      designator out b;
      add out "^"
  | Call (f, args, _) ->
      designator out f;
      add out "(";
      separated out ", " (argument out) args;
      add out ")"
  | Unary (Not, x) ->
      add out "not ";
      expr ~at:3 out x
  | Unary (op, x) ->
      add out (unop_text op);
      expr ~at:2 out x
  | Binary (op, l, r) ->
      let lv = level e in
      expr ~at:(max lv 1) out l;   (* relational operators do not associate *)
      add out (" " ^ binop_text op ^ " ");
      expr ~at:(lv + 1) out r
  | SetCons elems ->
      add out "[";
      separated out ", " (range out) elems;
      add out "]"
  | AddrOf x ->
      add out "@";
      designator out x
  | InitList items ->
      add out "(";
      separated out ", " (expr out) items;
      add out ")"

(* x, x:w or x:w:d *)
and argument out a =
  expr out a.expr;
  option out ":" (expr out) a.width;
  option out ":" (expr out) a.decimals

(* A case label or a set element: lo or lo .. hi *)
and range out (lo, hi) =
  expr out lo;
  option out " .. " (expr out) hi

(* A designator's base is printed as it is: the generator makes them of names,
   fields, indexes, dereferences and calls only. *)
and designator out (e : expr) = expr_ out e

let names out (ns : name list) = add out (String.concat ", " (List.map (fun n -> n.text) ns))

let rec type_ out (t : type_expr) =
  match t.t with
  | TName (n, None) -> add out n
  | TName (n, Some u) -> add out (u ^ "." ^ n)
  | TString None -> add out "string"
  | TString (Some e) ->
      add out "string[";
      expr out e;
      add out "]"
  | TEnum ns ->
      add out "(";
      names out ns;
      add out ")"
  | TSubrange (lo, hi) ->
      expr ~at:1 out lo;
      add out " .. ";
      expr ~at:1 out hi
  | TArray (ix, el) ->
      add out "array[";
      type_ out ix;
      add out "] of ";
      type_ out el
  | TRecord groups ->
      let group (ns, ft) =
        names out ns;
        add out ": ";
        type_ out ft;
        add out "; "
      in
      add out "record ";
      List.iter group groups;
      add out "end"
  | TSet b ->
      add out "set of ";
      type_ out b
  | TPointer (n, None) -> add out ("^" ^ n)
  | TPointer (n, Some u) -> add out ("^" ^ u ^ "." ^ n)

let nl out ind =
  add out "\n";
  add out (String.make (2 * ind) ' ')

let directive out rc = add out (if rc then "{$R+}" else "{$R-}")

(* The range checking an expression records, if any: its first node that has it. *)
let rec expr_rc (e : expr) =
  let either a b = match a with Some _ -> a | None -> b () in
  match e.e with
  | Index (_, _, rc) | Deref (_, rc) -> Some rc
  | Field (b, _, _) -> expr_rc b
  | Call (f, _, rc) -> either (expr_rc f) (fun () -> Some rc)
  | Unary (_, x) | AddrOf x -> expr_rc x
  | Binary (_, l, r) -> either (expr_rc l) (fun () -> expr_rc r)
  | SetCons el ->
      List.find_map (fun (a, b) -> either (expr_rc a) (fun () -> Option.bind b expr_rc)) el
  | InitList items -> List.find_map expr_rc items
  | _ -> None

(* The range checking a statement's own expressions record (None when none). *)
let stmt_rc (s : stmt) =
  let first l = List.find_map expr_rc l in
  let label_exprs arm = List.concat_map (fun (x, y) -> x :: Option.to_list y) arm.labels in
  match s.s with
  | Assign (_, _, rc) -> Some rc
  | CallStmt c -> expr_rc c
  | If (c, _, _) | While (c, _) -> expr_rc c
  | Repeat (_, c) -> expr_rc c
  | For (_, lo, hi, _, _) -> first [ lo; hi ]
  | Case (e, arms, _) -> first (e :: List.concat_map label_exprs arms)
  | With (recs, _) -> first recs
  | Compound _ | Empty -> None

let stmt_directive out s = match stmt_rc s with Some rc -> directive out rc | None -> ()

let rec stmt out ind (s : stmt) =
  stmt_directive out s;
  match s.s with
  | Assign (t, v, _) ->
      designator out t;
      add out " := ";
      expr out v
  | CallStmt c -> designator out c
  | Compound ss -> compound out ind ss
  | If (c, th, el) -> (
      add out "if ";
      expr out c;
      add out " then";
      body out ind th;
      match el with
      | Some e ->
          nl out ind;
          add out "else";
          body out ind e
      | None -> ())
  | While (c, b) ->
      add out "while ";
      expr out c;
      add out " do";
      body out ind b
  | Repeat (b, c) ->
      add out "repeat";
      lines out ind b;
      nl out ind;
      add out "until ";
      stmt_directive out s;
      expr out c
  | For (v, lo, hi, down, b) ->
      add out "for ";
      designator out v;
      add out " := ";
      expr out lo;
      add out (if down then " downto " else " to ");
      expr out hi;
      add out " do";
      body out ind b
  | Case (e, arms, el) -> case out ind s e arms el
  | With (recs, b) ->
      add out "with ";
      separated out ", " (designator out) recs;
      add out " do";
      body out ind b
  | Empty -> ()

(* The statement of an if, while, for or with, on a line of its own. *)
and body out ind s =
  nl out (ind + 1);
  stmt out (ind + 1) s

(* Statements one per line, separated by ";". *)
and lines out ind ss =
  List.iteri
    (fun k x ->
      if k > 0 then add out ";";
      body out ind x)
    ss

and case out ind s e arms el =
  add out "case ";
  expr out e;
  add out " of";
  List.iter
    (fun arm ->
      nl out (ind + 1);
      stmt_directive out s;
      separated out ", " (range out) arm.labels;
      add out ": ";
      stmt out (ind + 2) arm.body;
      add out ";")
    arms;
  (match el with
   | Some ss ->
       nl out ind;
       add out "else";
       lines out ind ss
   | None -> ());
  nl out ind;
  add out "end"

and compound out ind ss =
  add out "begin";
  lines out ind ss;
  nl out ind;
  add out "end"

let heading out (r : routine) =
  add out (if r.is_fn then "function " else "procedure ");
  add out r.name.text;
  let group g =
    (match g.mode with Val -> () | Var -> add out "var " | Const -> add out "const ");
    names out g.names;
    add out ": ";
    type_ out g.ty
  in
  if r.params <> [] then begin
    add out "(";
    separated out "; " group r.params;
    add out ")"
  end;
  option out ": " (type_ out) r.result;
  add out ";"

let rec decl out ind ~iface (d : decl) =
  nl out ind;
  directive out false;
  match d with
  | ConstDecl { name; ty; value; _ } ->
      add out "const ";
      add out name.text;
      option out ": " (type_ out) ty;
      add out " = ";
      expr out value;
      add out ";"
  | TypeDecl { name; ty; _ } ->
      add out ("type " ^ name.text ^ " = ");
      type_ out ty;
      add out ";"
  | VarDecl { names = ns; ty; _ } ->
      add out "var ";
      names out ns;
      add out ": ";
      type_ out ty;
      add out ";"
  | Routine r -> (
      heading out r;
      if not iface then
        match r.body with
        | None -> add out " forward;"
        | Some b ->
            block out (ind + 1) b;
            add out ";")

and block out ind (b : block) =
  List.iter (decl out ind ~iface:false) b.decls;
  nl out ind;
  match b.body.s with Compound ss -> compound out ind ss | _ -> stmt out ind b.body

let uses out (ns : name list) =
  if ns <> [] then begin
    add out " uses ";
    names out ns;
    add out ";"
  end

let program ?(hex = fun _ -> false) (prog : program) =
  let out = { buf = Buffer.create 1024; hex } in
  add out ("program " ^ prog.name ^ ";");
  uses out prog.uses;
  block out 0 prog.block;
  add out ".\n";
  Buffer.contents out.buf

let unit_ ?(hex = fun _ -> false) (u : unit_) =
  let out = { buf = Buffer.create 1024; hex } in
  add out ("unit " ^ u.name.text ^ ";\ninterface");
  uses out u.uses;
  List.iter (decl out 0 ~iface:true) u.intf;
  add out "\nimplementation";
  List.iter (decl out 0 ~iface:false) u.impl;
  (match u.init with
   | Some { s = Compound ss; _ } ->
       nl out 0;
       compound out 0 ss
   | Some s ->
       nl out 0;
       add out "begin ";
       stmt out 1 s;
       add out " end"
   | None -> add out "\nend");
  add out ".\n";
  Buffer.contents out.buf
