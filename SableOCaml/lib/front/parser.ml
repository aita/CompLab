(* The parser: one function per grammar rule, recursive descent, LL(1)
   (Sable/sable/parser.py).

   The grammar has exactly two LL(1) conflicts and both are resolved here the
   way Turbo Pascal resolves them:
     1. at the end of "if e then s" an "else" always belongs to that "if"
        (the innermost one), also inside a "case" arm;
     2. at the start of a type a "(" always begins an enumeration.
   Whether a name is a variable, a function or a type is not decided here. *)

open Source
open Lexer
open Ast

(* Node numbers: unique across every parse of a run, so that the side tables
   of several units can never confuse two nodes. *)
let counter = ref 0
let fresh () = incr counter; !counter

let mk_e p d = { eid = fresh (); epos = p; e = d }
let mk_s p d = { sid = fresh (); spos = p; s = d }

(* Limits that keep every recursive pass well inside its stack (Python's
   MAX_DEPTH and MAX_HEIGHT): the nesting of statements, expressions, types
   and routines while parsing, and the height of an expression's tree (a long
   chain like 1 + x + x + ... is a tree as deep as it is long). *)
let max_depth = 256
let max_height = 1000

type st = {
  toks : token array;
  mutable i : int;
  mutable rcheck : bool;
  mutable depth : int;   (* the nesting now *)
  mutable h : int;       (* the height of the expression parsed last *)
}

let tok st = st.toks.(st.i)

let skip_directives st =
  let rec go () =
    match (tok st).tok with
    | DIRECTIVE d ->
        let text = String.uppercase_ascii d in
        List.iter
          (fun part ->
            let part = strip_ascii part in
            if part = "R+" || part = "R-" then st.rcheck <- part = "R+")
          (String.split_on_char ',' text);
        st.i <- st.i + 1;
        go ()
    | _ -> ()
  in
  go ()

let advance st =
  let t = tok st in
  if t.tok <> EOF then st.i <- st.i + 1;
  skip_directives st;
  t

let fail ?pos st msg = error (match pos with Some p -> p | None -> (tok st).pos) msg

let enter st =
  st.depth <- st.depth + 1;
  if st.depth > max_depth then raise (fail st "too deeply nested")

let leave st = st.depth <- st.depth - 1

(* The height of a new node; too high is an error at the node. *)
let grow st h p =
  if h > max_height then raise (fail ~pos:p st "expression too complex");
  h

let at_kw st words = match (tok st).tok with KEYWORD w -> List.mem w words | _ -> false
let at_sym st syms = match (tok st).tok with SYM s -> List.mem s syms | _ -> false
let at_ident st = match (tok st).tok with IDENT _ -> true | _ -> false

let kw st word =
  if not (at_kw st [ word ]) then
    raise (fail st (Printf.sprintf "'%s' expected but %s found" word (show_token (tok st))));
  advance st

let sym st s =
  if not (at_sym st [ s ]) then
    raise (fail st (Printf.sprintf "'%s' expected but %s found" s (show_token (tok st))));
  advance st

let ident st : name =
  let t = tok st in
  match t.tok with
  | IDENT v -> ignore (advance st); { npos = t.pos; id = v; text = t.text }
  | _ -> raise (fail st (Printf.sprintf "identifier expected but %s found" (show_token t)))

let ident_list st =
  let first = ident st in
  let rec go acc = if at_sym st [ "," ] then (ignore (advance st); go (ident st :: acc)) else List.rev acc in
  go [ first ]

let real_div = "'/' is real division, and Sable has no Real; use 'div'"

(* ------------------------------------------------------------ expressions *)

let rec expr st : expr =
  enter st;
  let left = simple_expr st in
  let e =
    if at_sym st [ "="; "<>"; "<"; "<="; ">"; ">=" ] || at_kw st [ "in" ] then begin
      let t = advance st in
      let op = match t.tok with SYM s | KEYWORD s -> s | _ -> assert false in
      let h = st.h in
      let r = simple_expr st in
      st.h <- grow st (max h st.h + 1) t.pos;
      mk_e t.pos (Binary (op, left, r))
    end
    else left
  in
  leave st;
  e

and simple_expr st =
  let p = (tok st).pos in
  let sign =
    if at_sym st [ "+"; "-" ] then (match (advance st).tok with SYM s -> Some s | _ -> None) else None
  in
  let e = term st in
  let e =
    match sign with
    | Some s -> st.h <- grow st (st.h + 1) p; mk_e p (Unary (s, e))
    | None -> e
  in
  let rec go e =
    if at_sym st [ "+"; "-" ] || at_kw st [ "or"; "xor" ] then begin
      let t = advance st in
      let op = match t.tok with SYM s | KEYWORD s -> s | _ -> assert false in
      let h = st.h in
      let r = term st in
      st.h <- grow st (max h st.h + 1) t.pos;
      go (mk_e t.pos (Binary (op, e, r)))
    end
    else e
  in
  go e

and term st =
  let rec go e =
    if at_sym st [ "*" ] || at_kw st [ "div"; "mod"; "and"; "shl"; "shr" ] then begin
      let t = advance st in
      let op = match t.tok with SYM s | KEYWORD s -> s | _ -> assert false in
      let h = st.h in
      let r = factor st in
      st.h <- grow st (max h st.h + 1) t.pos;
      go (mk_e t.pos (Binary (op, e, r)))
    end
    else e
  in
  let e = go (factor st) in
  if at_sym st [ "/" ] then raise (fail st real_div);
  e

and factor st =
  let t = tok st in
  let p = t.pos in
  match t.tok with
  | INT v -> ignore (advance st); st.h <- 1; mk_e p (IntLit v)
  | STRING s -> ignore (advance st); st.h <- 1; mk_e p (StrLit s)
  | KEYWORD "nil" -> ignore (advance st); st.h <- 1; mk_e p NilLit
  | IDENT _ -> designator st
  | SYM "(" ->
      (* factor = "(" expr {"," expr} ")": one expression is a parenthesised
         expression, several are an aggregate. *)
      ignore (advance st);
      let e = expr st in
      if at_sym st [ "," ] then begin
        let h = ref st.h in
        let rec go acc =
          if at_sym st [ "," ] then begin
            ignore (advance st);
            let x = expr st in
            h := max !h st.h;
            go (x :: acc)
          end
          else List.rev acc
        in
        let items = go [ e ] in
        ignore (sym st ")");
        st.h <- grow st (!h + 1) p;
        mk_e p (InitList items)
      end
      else (ignore (sym st ")"); e)
  | KEYWORD "not" ->
      ignore (advance st);
      enter st;
      let x = factor st in
      leave st;
      st.h <- grow st (st.h + 1) p;
      mk_e p (Unary ("not", x))
  | SYM "@" ->
      ignore (advance st);
      let d = designator st in
      st.h <- grow st (st.h + 1) p;
      mk_e p (AddrOf d)
  | SYM "[" ->
      ignore (advance st);
      let h = ref 0 in
      let elems =
        if at_sym st [ "]" ] then []
        else begin
          let first = set_elem st in
          h := st.h;
          let rec go acc =
            if at_sym st [ "," ] then begin
              ignore (advance st);
              let x = set_elem st in
              h := max !h st.h;
              go (x :: acc)
            end
            else List.rev acc
          in
          go [ first ]
        end
      in
      ignore (sym st "]");
      st.h <- grow st (!h + 1) p;
      mk_e p (SetCons elems)
  | SYM "/" -> raise (fail st real_div)
  | _ -> raise (fail st (Printf.sprintf "expression expected but %s found" (show_token t)))

(* Sets st.h to the higher of the two expressions. *)
and set_elem st =
  let lo = expr st in
  if at_sym st [ ".." ] then begin
    ignore (advance st);
    let h = st.h in
    let hi = expr st in
    st.h <- max h st.h;
    (lo, Some hi)
  end
  else (lo, None)

and designator st =
  let n = ident st in
  let e = mk_e n.npos (Name n) in
  let h = ref 1 in
  let rec go e =
    let p = (tok st).pos in
    if at_sym st [ "." ] then begin
      ignore (advance st);
      let f = ident st in
      let e = mk_e p (Field (e, f.id, f.text)) in
      h := grow st (!h + 1) p;
      go e
    end
    else if at_sym st [ "[" ] then begin
      let rc = st.rcheck in
      ignore (advance st);
      let ix = expr st in
      let e = ref (mk_e p (Index (e, ix, rc))) in
      h := grow st (max !h st.h + 1) p;
      while at_sym st [ "," ] do
        ignore (advance st);
        let ix = expr st in
        e := mk_e p (Index (!e, ix, rc));
        h := grow st (max !h st.h + 1) p
      done;
      ignore (sym st "]");
      go !e
    end
    else if at_sym st [ "^" ] then begin
      ignore (advance st);
      let e = mk_e p (Deref (e, st.rcheck)) in
      h := grow st (!h + 1) p;
      go e
    end
    else if at_sym st [ "(" ] then begin
      ignore (advance st);
      let first = arg st in
      let ha = ref st.h in
      let rec args acc =
        if at_sym st [ "," ] then begin
          ignore (advance st);
          let a = arg st in
          ha := max !ha st.h;
          args (a :: acc)
        end
        else List.rev acc
      in
      let a = args [ first ] in
      ignore (sym st ")");
      let e = mk_e p (Call (e, a)) in
      h := grow st (max !h !ha + 1) p;
      go e
    end
    else (st.h <- !h; e)
  in
  go e

(* Sets st.h to the higher of the expression and its width. *)
and arg st =
  let p = (tok st).pos in
  let e = expr st in
  let width =
    if at_sym st [ ":" ] then begin
      ignore (advance st);
      let h = st.h in
      let w = expr st in
      st.h <- max h st.h;
      Some w
    end
    else None
  in
  { apos = p; aexpr = e; width }

(* ------------------------------------------------------------------ types *)

let rec type_ st : type_expr =
  enter st;
  let t = type_inner st in
  leave st;
  t

and type_inner st : type_expr =
  let p = (tok st).pos in
  if at_kw st [ "string" ] then begin
    ignore (advance st);
    if at_sym st [ "[" ] then begin
      ignore (advance st);
      let n = expr st in
      ignore (sym st "]");
      { tpos = p; t = TString (Some n) }
    end
    else { tpos = p; t = TString None }
  end
  else begin
    if at_kw st [ "packed" ] then begin
      ignore (advance st);
      if not (at_kw st [ "array" ]) then raise (fail st "'array' expected after 'packed'")
    end;
    if at_kw st [ "array" ] then begin
      ignore (advance st);
      ignore (sym st "[");
      let first = simple_type st in
      let rec dims acc =
        if at_sym st [ "," ] then (ignore (advance st); dims (simple_type st :: acc)) else List.rev acc
      in
      let ds = dims [ first ] in
      ignore (sym st "]");
      ignore (kw st "of");
      let elem = type_ st in
      List.fold_right (fun d el -> { tpos = p; t = TArray (d, el) }) ds elem
    end
    else if at_kw st [ "record" ] then begin
      ignore (advance st);
      let fields = ref [] in
      if at_ident st then begin
        let names = ident_list st in
        ignore (sym st ":");
        fields := [ (names, type_ st) ];
        while at_sym st [ ";" ] do
          ignore (advance st);
          if at_ident st then begin
            let names = ident_list st in
            ignore (sym st ":");
            let t = type_ st in
            fields := (names, t) :: !fields
          end
        done
      end;
      ignore (kw st "end");
      { tpos = p; t = TRecord (List.rev !fields) }
    end
    else if at_kw st [ "set" ] then begin
      ignore (advance st);
      ignore (kw st "of");
      { tpos = p; t = TSet (simple_type st) }
    end
    else if at_sym st [ "^" ] then begin
      ignore (advance st);
      let n = ident st in
      if at_sym st [ "." ] then begin
        (* ^U.T *)
        ignore (advance st);
        { tpos = p; t = TPointer ((ident st).id, Some n.id) }
      end
      else { tpos = p; t = TPointer (n.id, None) }
    end
    else simple_type st
  end

and simple_type st =
  let p = (tok st).pos in
  if at_sym st [ "(" ] then begin
    (* conflict 2: always an enumeration *)
    ignore (advance st);
    let names = ident_list st in
    ignore (sym st ")");
    { tpos = p; t = TEnum names }
  end
  else begin
    let lo = simple_expr st in
    if at_sym st [ ".." ] then begin
      ignore (advance st);
      { tpos = p; t = TSubrange (lo, simple_expr st) }
    end
    else
      match lo.e with
      | Name n -> { tpos = p; t = TName (n.id, None) }
      | Field ({ e = Name b; _ }, f, _) -> { tpos = p; t = TName (f, Some b.id) }   (* U.T *)
      | _ -> raise (fail ~pos:p st "type expected")
  end

let type_ref st =
  let p = (tok st).pos in
  if at_kw st [ "string" ] then (ignore (advance st); { tpos = p; t = TString None })
  else begin
    let n = ident st in
    if at_sym st [ "." ] then begin
      (* U.T *)
      ignore (advance st);
      { tpos = p; t = TName ((ident st).id, Some n.id) }
    end
    else { tpos = p; t = TName (n.id, None) }
  end

(* ------------------------------------------------------------- statements *)

let rec compound st : stmt =
  let p = (kw st "begin").pos in
  let stmts = stmt_seq st in
  ignore (kw st "end");
  mk_s p (Compound stmts)

and stmt_seq st =
  let first = stmt st in
  let rec go acc = if at_sym st [ ";" ] then (ignore (advance st); go (stmt st :: acc)) else List.rev acc in
  List.filter (fun s -> s.s <> Empty) (go [ first ])

and stmt st : stmt =
  enter st;
  let s = stmt_inner st in
  leave st;
  s

and stmt_inner st : stmt =
  let t = tok st in
  let p = t.pos in
  match t.tok with
  | IDENT _ ->
      let target = designator st in
      if at_sym st [ ":=" ] then begin
        let rc = st.rcheck in
        ignore (advance st);
        mk_s p (Assign (target, expr st, rc))
      end
      else mk_s p (CallStmt target)
  | KEYWORD "begin" -> compound st
  | KEYWORD "if" ->
      ignore (advance st);
      let cond = expr st in
      ignore (kw st "then");
      let th = stmt st in
      (* conflict 1: the innermost if takes the else *)
      let el = if at_kw st [ "else" ] then (ignore (advance st); Some (stmt st)) else None in
      mk_s p (If (cond, th, el))
  | KEYWORD "case" -> case st
  | KEYWORD "while" ->
      ignore (advance st);
      let cond = expr st in
      ignore (kw st "do");
      mk_s p (While (cond, stmt st))
  | KEYWORD "repeat" ->
      ignore (advance st);
      let body = stmt_seq st in
      ignore (kw st "until");
      mk_s p (Repeat (body, expr st))
  | KEYWORD "for" ->
      ignore (advance st);
      let v = ident st in
      let var = mk_e v.npos (Name v) in
      ignore (sym st ":=");
      let lo = expr st in
      let down =
        if at_kw st [ "to"; "downto" ] then (advance st).tok = KEYWORD "downto"
        else raise (fail st "'to' or 'downto' expected")
      in
      let hi = expr st in
      ignore (kw st "do");
      mk_s p (For (var, lo, hi, down, stmt st))
  | KEYWORD "with" ->
      ignore (advance st);
      let first = designator st in
      let rec go acc =
        if at_sym st [ "," ] then (ignore (advance st); go (designator st :: acc)) else List.rev acc
      in
      let recs = go [ first ] in
      ignore (kw st "do");
      mk_s p (With (recs, stmt st))
  | _ -> mk_s p Empty

and case st =
  let p = (kw st "case").pos in
  let e = expr st in
  ignore (kw st "of");
  let arms = ref [ case_arm st ] in
  while at_sym st [ ";" ] do
    ignore (advance st);
    if not (at_kw st [ "else"; "end" ]) then arms := case_arm st :: !arms
  done;
  let el = if at_kw st [ "else" ] then (ignore (advance st); Some (stmt_seq st)) else None in
  ignore (kw st "end");
  mk_s p (Case (e, List.rev !arms, el))

and case_arm st =
  let p = (tok st).pos in
  let first = case_label st in
  let rec go acc =
    if at_sym st [ "," ] then (ignore (advance st); go (case_label st :: acc)) else List.rev acc
  in
  let labels = go [ first ] in
  ignore (sym st ":");
  { cpos = p; labels; body = stmt st }

and case_label st =
  let lo = expr st in
  if at_sym st [ ".." ] then (ignore (advance st); (lo, Some (expr st))) else (lo, None)

(* --------------------------------------------------------- declarations *)

let const_decl st =
  let name = ident st in
  if at_sym st [ ":" ] then begin
    ignore (advance st);
    let ty = type_ st in
    ignore (sym st "=");
    (* typedConst = expr: an aggregate (1, 2, 3) is a factor *)
    let init = expr st in
    ignore (sym st ";");
    ConstDecl { cdpos = name.npos; cname = name; ctype = Some ty; value = init }
  end
  else begin
    ignore (sym st "=");
    let value = expr st in
    ignore (sym st ";");
    ConstDecl { cdpos = name.npos; cname = name; ctype = None; value }
  end

let type_decl st =
  let name = ident st in
  ignore (sym st "=");
  let ty = type_ st in
  ignore (sym st ";");
  TypeDecl { tdpos = name.npos; tname = name; ty }

let var_decl st =
  let names = ident_list st in
  ignore (sym st ":");
  let ty = type_ st in
  ignore (sym st ";");
  VarDecl { vdpos = (List.hd names).npos; vnames = names; vtype = ty }

let param_group st =
  let p = (tok st).pos in
  let mode =
    if at_kw st [ "var"; "const" ] then (if (advance st).tok = KEYWORD "var" then Var else Const)
    else Val
  in
  let names = ident_list st in
  ignore (sym st ":");
  { ppos = p; mode; pnames = names; ptype = type_ref st }

(* "procedure" ident [params] | "function" ident [params] ":" typeRef *)
let heading st =
  let is_fn = (advance st).tok = KEYWORD "function" in
  let name = ident st in
  let params =
    if at_sym st [ "(" ] then begin
      ignore (advance st);
      let first = param_group st in
      let rec go acc =
        if at_sym st [ ";" ] then (ignore (advance st); go (param_group st :: acc)) else List.rev acc
      in
      let ps = go [ first ] in
      ignore (sym st ")");
      ps
    end
    else []
  in
  let result = if is_fn then (ignore (sym st ":"); Some (type_ref st)) else None in
  (name, params, result)

let rec routine st =
  let name, params, result = heading st in
  ignore (sym st ";");
  let body =
    if at_kw st [ "forward" ] then (ignore (advance st); None)
    else begin
      enter st;
      let b = block st in
      leave st;
      Some b
    end
  in
  ignore (sym st ";");
  Routine { rpos = name.npos; rname = name; params; result; rbody = body }

and decls st =
  let out = ref [] in
  let rec go () =
    if at_kw st [ "const" ] then begin
      ignore (advance st);
      out := const_decl st :: !out;
      while at_ident st do out := const_decl st :: !out done;
      go ()
    end
    else if at_kw st [ "type" ] then begin
      ignore (advance st);
      out := type_decl st :: !out;
      while at_ident st do out := type_decl st :: !out done;
      go ()
    end
    else if at_kw st [ "var" ] then begin
      ignore (advance st);
      out := var_decl st :: !out;
      while at_ident st do out := var_decl st :: !out done;
      go ()
    end
    else if at_kw st [ "procedure"; "function" ] then begin
      out := routine st :: !out;
      go ()
    end
  in
  go ();
  List.rev !out

and block st : block =
  let p = (tok st).pos in
  let ds = decls st in
  { bpos = p; decls = ds; body = compound st }

(* Nothing may follow the final '.'. *)
let eof st =
  if (tok st).tok <> EOF then
    raise (fail st (Printf.sprintf "end of file expected but %s found" (show_token (tok st))))

let uses_clause st =
  ignore (advance st);
  let names = ident_list st in
  ignore (sym st ";");
  names

let program st : program =
  let p = (kw st "program").pos in
  let name = ident st in
  if at_sym st [ "(" ] then begin
    ignore (advance st);
    ignore (ident_list st);
    ignore (sym st ")")
  end;
  ignore (sym st ";");
  let uses = if at_kw st [ "uses" ] then uses_clause st else [] in
  let b = block st in
  ignore (sym st ".");
  eof st;
  { ppos_ = p; pname = name.text; uses; block = b }

(* The interface: constants, types, variables and routine headings. *)
let interface_decls st =
  let out = ref [] in
  let rec go () =
    if at_kw st [ "const" ] then begin
      ignore (advance st);
      out := const_decl st :: !out;
      while at_ident st do out := const_decl st :: !out done;
      go ()
    end
    else if at_kw st [ "type" ] then begin
      ignore (advance st);
      out := type_decl st :: !out;
      while at_ident st do out := type_decl st :: !out done;
      go ()
    end
    else if at_kw st [ "var" ] then begin
      ignore (advance st);
      out := var_decl st :: !out;
      while at_ident st do out := var_decl st :: !out done;
      go ()
    end
    else if at_kw st [ "procedure"; "function" ] then begin
      let name, params, result = heading st in
      ignore (sym st ";");
      out := Routine { rpos = name.npos; rname = name; params; result; rbody = None } :: !out;
      go ()
    end
  in
  go ();
  List.rev !out

(* With [iface_only] the parse stops at "implementation": a user of the
   unit reads no further (Python's iface_only). *)
let unit_ ?(iface_only = false) st : unit_ =
  let p = (kw st "unit").pos in
  let name = ident st in
  ignore (sym st ";");
  ignore (kw st "interface");
  let iuses = if at_kw st [ "uses" ] then uses_clause st else [] in
  let intf = interface_decls st in
  ignore (kw st "implementation");
  if iface_only then { upos = p; uname = name; iuses; intf; impl = []; init = None } else
  let impl = decls st in
  let init =
    if at_kw st [ "begin" ] then Some (compound st)
    else (ignore (kw st "end"); None)
  in
  ignore (sym st ".");
  eof st;
  { upos = p; uname = name; iuses; intf; impl; init }

let make text =
  let st = { toks = Array.of_list (lex text); i = 0; rcheck = false; depth = 0; h = 0 } in
  skip_directives st;
  st

let parse (text : string) : program = program (make text)

let parse_comp_unit ?(iface_only = false) (text : string) : comp_unit =
  let st = make text in
  if at_kw st [ "unit" ] then Unit (unit_ ~iface_only st) else Program (program st)
