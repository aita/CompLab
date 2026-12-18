(* The parser: one function per grammar rule, recursive descent, LL(1).

   Python counterpart: Sable/sable/parser.py.
   Book: Sable/doc/01-syntax.md.
   Algorithm: recursive descent, LL(1) (Appel, ch. 3).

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

let expected st what = fail st (Printf.sprintf "'%s' expected but %s found" what (show_token (tok st)))

let kw st word =
  if not (at_kw st [ word ]) then raise (expected st (Kw.to_string word));
  advance st

let sym st s =
  if not (at_sym st [ s ]) then raise (expected st (Sym.to_string s));
  advance st

(* The operator a token is at each precedence level, if any. *)
let rel_op = function
  | SYM Sym.Eq -> Some Eq | SYM Sym.Ne -> Some Ne | SYM Sym.Lt -> Some Lt | SYM Sym.Le -> Some Le
  | SYM Sym.Gt -> Some Gt | SYM Sym.Ge -> Some Ge | KEYWORD Kw.In -> Some In
  | _ -> None

let add_op = function
  | SYM Sym.Plus -> Some Add | SYM Sym.Minus -> Some Sub | KEYWORD Kw.Or -> Some Or | KEYWORD Kw.Xor -> Some Xor
  | _ -> None

let mul_op = function
  | SYM Sym.Star -> Some Mul | SYM Sym.Slash -> Some RDiv | KEYWORD Kw.Div -> Some Div | KEYWORD Kw.Mod -> Some Mod
  | KEYWORD Kw.And -> Some And | KEYWORD Kw.Shl -> Some Shl | KEYWORD Kw.Shr -> Some Shr
  | _ -> None

let ident st : name =
  let t = tok st in
  match t.tok with
  | IDENT v -> ignore (advance st); { npos = t.pos; id = v; text = t.text }
  | _ -> raise (fail st (Printf.sprintf "identifier expected but %s found" (show_token t)))

(* The rest of item {sep item}, after [acc] (reversed): the items in order. *)
let rec more st sep item acc =
  if at_sym st [ sep ] then begin
    ignore (advance st);
    let x = item st in
    more st sep item (x :: acc)
  end
  else List.rev acc

(* The same where an item may be empty (when [present st] is false). *)
let rec more_opt st sep present item acc =
  if at_sym st [ sep ] then begin
    ignore (advance st);
    more_opt st sep present item (if present st then item st :: acc else acc)
  end
  else List.rev acc

(* item {sep item} *)
let sep_by st sep item =
  let first = item st in
  more st sep item [ first ]

(* The same for expressions: also the highest of their heights (st.h after each). *)
let sep_by_h st sep item first =
  let rec go acc h =
    if at_sym st [ sep ] then begin
      ignore (advance st);
      let x = item st in
      go (x :: acc) (max h st.h)
    end
    else (List.rev acc, h)
  in
  go [ first ] st.h

let ident_list st = sep_by st Sym.Comma ident

(* Expressions: one function per precedence level. *)

let rec expr st : expr =
  enter st;
  let left = simple_expr st in
  let e =
    match rel_op (tok st).tok with
    | Some op ->
        let t = advance st in
        let h = st.h in
        let r = simple_expr st in
        st.h <- grow st (max h st.h + 1) t.pos;
        mk_e t.pos (Binary (op, left, r))
    | None -> left
  in
  leave st;
  e

(* A chain of operators of one level, left-associative. *)
and chain st op_of operand e =
  match op_of (tok st).tok with
  | Some op ->
      let t = advance st in
      let h = st.h in
      let r = operand st in
      st.h <- grow st (max h st.h + 1) t.pos;
      chain st op_of operand (mk_e t.pos (Binary (op, e, r)))
  | None -> e

and simple_expr st =
  let p = (tok st).pos in
  let sign =
    match (tok st).tok with
    | SYM Sym.Plus -> ignore (advance st); Some Pos
    | SYM Sym.Minus -> ignore (advance st); Some Neg
    | _ -> None
  in
  let e = term st in
  let e =
    match sign with
    | Some s -> st.h <- grow st (st.h + 1) p; mk_e p (Unary (s, e))
    | None -> e
  in
  chain st add_op term e

and term st =
  chain st mul_op factor (factor st)

(* A literal is one token and a tree of height 1. *)
and literal st p d =
  ignore (advance st);
  st.h <- 1;
  mk_e p d

and factor st =
  let t = tok st in
  let p = t.pos in
  match t.tok with
  | INT v -> literal st p (IntLit v)
  | REAL v -> literal st p (RealLit v)
  | STRING s -> literal st p (StrLit s)
  | KEYWORD Kw.Nil -> literal st p NilLit
  | IDENT _ | KEYWORD Kw.String -> designator st     (* string names its type, as in SizeOf(string) *)
  | SYM Sym.Lparen ->
      (* factor = "(" expr {"," expr} ")": one expression is a parenthesised
         expression, several are an aggregate. *)
      ignore (advance st);
      let e = expr st in
      if at_sym st [ Sym.Comma ] then begin
        let items, h = sep_by_h st Sym.Comma expr e in
        ignore (sym st Sym.Rparen);
        st.h <- grow st (h + 1) p;
        mk_e p (InitList items)
      end
      else (ignore (sym st Sym.Rparen); e)
  | KEYWORD Kw.Not ->
      ignore (advance st);
      enter st;
      let x = factor st in
      leave st;
      st.h <- grow st (st.h + 1) p;
      mk_e p (Unary (Not, x))
  | SYM Sym.At ->
      ignore (advance st);
      let d = designator st in
      st.h <- grow st (st.h + 1) p;
      mk_e p (AddrOf d)
  | SYM Sym.Lbrack ->
      ignore (advance st);
      let elems, h =
        if at_sym st [ Sym.Rbrack ] then ([], 0)
        else begin
          let first = set_elem st in
          sep_by_h st Sym.Comma set_elem first
        end
      in
      ignore (sym st Sym.Rbrack);
      st.h <- grow st (h + 1) p;
      mk_e p (SetCons elems)
  | _ -> raise (fail st (Printf.sprintf "expression expected but %s found" (show_token t)))

(* Sets st.h to the higher of the two expressions. *)
and set_elem st =
  let lo = expr st in
  if at_sym st [ Sym.Dotdot ] then begin
    ignore (advance st);
    let h = st.h in
    let hi = expr st in
    st.h <- max h st.h;
    (lo, Some hi)
  end
  else (lo, None)

and designator st =
  let n =
    if at_kw st [ Kw.String ] then
      let t = advance st in
      { npos = t.pos; id = "string"; text = t.text }
    else ident st
  in
  let rec go e h =
    let p = (tok st).pos in
    match (tok st).tok with
    | SYM Sym.Dot ->
        ignore (advance st);
        let f = ident st in
        let e = mk_e p (Field (e, f.id, f.text)) in
        go e (grow st (h + 1) p)
    | SYM Sym.Lbrack ->
        let rc = st.rcheck in
        ignore (advance st);
        (* a[i, j] = a[i][j] *)
        let rec index e h =
          let ix = expr st in
          let e = mk_e p (Index (e, ix, rc)) in
          let h = grow st (max h st.h + 1) p in
          if at_sym st [ Sym.Comma ] then (ignore (advance st); index e h) else (e, h)
        in
        let e, h = index e h in
        ignore (sym st Sym.Rbrack);
        go e h
    | SYM Sym.Caret ->
        ignore (advance st);
        let e = mk_e p (Deref (e, st.rcheck)) in
        go e (grow st (h + 1) p)
    | SYM Sym.Lparen ->
        let rc = st.rcheck in
        ignore (advance st);
        let first = arg st in
        let args, ha = sep_by_h st Sym.Comma arg first in
        ignore (sym st Sym.Rparen);
        let e = mk_e p (Call (e, args, rc)) in
        go e (grow st (max h ha + 1) p)
    | _ -> st.h <- h; e
  in
  go (mk_e n.npos (Name n)) 1

(* Sets st.h to the highest of the expression, its width and its decimals. *)
and arg st =
  let p = (tok st).pos in
  let e = expr st in
  let width, decimals =
    if at_sym st [ Sym.Colon ] then begin
      ignore (advance st);
      let h = st.h in
      let w = expr st in
      let h = max h st.h in
      let d, h =
        if at_sym st [ Sym.Colon ] then begin
          ignore (advance st);
          let d = expr st in
          (Some d, max h st.h)
        end
        else (None, h)
      in
      st.h <- h;
      (Some w, d)
    end
    else (None, None)
  in
  { apos = p; aexpr = e; width; decimals }

(* Type expressions. *)

let rec type_ st : type_expr =
  enter st;
  let t = type_inner st in
  leave st;
  t

and type_inner st : type_expr =
  let p = (tok st).pos in
  if at_kw st [ Kw.String ] then begin
    ignore (advance st);
    if at_sym st [ Sym.Lbrack ] then begin
      ignore (advance st);
      let n = expr st in
      ignore (sym st Sym.Rbrack);
      { tpos = p; t = TString (Some n) }
    end
    else { tpos = p; t = TString None }
  end
  else begin
    if at_kw st [ Kw.Packed ] then begin
      ignore (advance st);
      if not (at_kw st [ Kw.Array ]) then raise (fail st "'array' expected after 'packed'")
    end;
    if at_kw st [ Kw.Array ] then begin
      ignore (advance st);
      ignore (sym st Sym.Lbrack);
      let ds = sep_by st Sym.Comma simple_type in
      ignore (sym st Sym.Rbrack);
      ignore (kw st Kw.Of);
      let elem = type_ st in
      List.fold_right (fun d el -> { tpos = p; t = TArray (d, el) }) ds elem
    end
    else if at_kw st [ Kw.Record ] then begin
      ignore (advance st);
      let field st =
        let names = ident_list st in
        ignore (sym st Sym.Colon);
        let t = type_ st in
        (names, t)
      in
      (* fields separated by ";", which may also end the list *)
      let fields = if at_ident st then more_opt st Sym.Semi at_ident field [ field st ] else [] in
      ignore (kw st Kw.End);
      { tpos = p; t = TRecord fields }
    end
    else if at_kw st [ Kw.Set ] then begin
      ignore (advance st);
      ignore (kw st Kw.Of);
      { tpos = p; t = TSet (simple_type st) }
    end
    else if at_sym st [ Sym.Caret ] then begin
      ignore (advance st);
      if at_kw st [ Kw.String ] then (ignore (advance st); { tpos = p; t = TPointer ("string", None) })
      else begin
        let n = ident st in
        if at_sym st [ Sym.Dot ] then begin
          (* ^U.T *)
          ignore (advance st);
          { tpos = p; t = TPointer ((ident st).id, Some n.id) }
        end
        else { tpos = p; t = TPointer (n.id, None) }
      end
    end
    else simple_type st
  end

and simple_type st =
  let p = (tok st).pos in
  if at_sym st [ Sym.Lparen ] then begin
    (* conflict 2: always an enumeration *)
    ignore (advance st);
    let names = ident_list st in
    ignore (sym st Sym.Rparen);
    { tpos = p; t = TEnum names }
  end
  else begin
    let lo = simple_expr st in
    if at_sym st [ Sym.Dotdot ] then begin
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
  if at_kw st [ Kw.String ] then (ignore (advance st); { tpos = p; t = TString None })
  else begin
    let n = ident st in
    if at_sym st [ Sym.Dot ] then begin
      (* U.T *)
      ignore (advance st);
      { tpos = p; t = TName ((ident st).id, Some n.id) }
    end
    else { tpos = p; t = TName (n.id, None) }
  end

(* Statements. *)

let rec compound st : stmt =
  let p = (kw st Kw.Begin).pos in
  let stmts = stmt_seq st in
  ignore (kw st Kw.End);
  mk_s p (Compound stmts)

and stmt_seq st =
  List.filter (fun s -> s.s <> Empty) (sep_by st Sym.Semi stmt)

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
      if at_sym st [ Sym.Becomes ] then begin
        let rc = st.rcheck in
        ignore (advance st);
        mk_s p (Assign (target, expr st, rc))
      end
      else mk_s p (CallStmt target)
  | KEYWORD Kw.Begin -> compound st
  | KEYWORD Kw.If ->
      ignore (advance st);
      let cond = expr st in
      ignore (kw st Kw.Then);
      let th = stmt st in
      (* conflict 1: the innermost if takes the else *)
      let el = if at_kw st [ Kw.Else ] then (ignore (advance st); Some (stmt st)) else None in
      mk_s p (If (cond, th, el))
  | KEYWORD Kw.Case -> case st
  | KEYWORD Kw.While ->
      ignore (advance st);
      let cond = expr st in
      ignore (kw st Kw.Do);
      mk_s p (While (cond, stmt st))
  | KEYWORD Kw.Repeat ->
      ignore (advance st);
      let body = stmt_seq st in
      ignore (kw st Kw.Until);
      mk_s p (Repeat (body, expr st))
  | KEYWORD Kw.For ->
      ignore (advance st);
      let v = ident st in
      let var = mk_e v.npos (Name v) in
      ignore (sym st Sym.Becomes);
      let lo = expr st in
      let down =
        if at_kw st [ Kw.To; Kw.Downto ] then (advance st).tok = KEYWORD Kw.Downto
        else raise (fail st "'to' or 'downto' expected")
      in
      let hi = expr st in
      ignore (kw st Kw.Do);
      mk_s p (For (var, lo, hi, down, stmt st))
  | KEYWORD Kw.With ->
      ignore (advance st);
      let recs = sep_by st Sym.Comma designator in
      ignore (kw st Kw.Do);
      mk_s p (With (recs, stmt st))
  | _ -> mk_s p Empty

and case st =
  let p = (kw st Kw.Case).pos in
  let e = expr st in
  ignore (kw st Kw.Of);
  let first = case_arm st in
  let arms = more_opt st Sym.Semi (fun st -> not (at_kw st [ Kw.Else; Kw.End ])) case_arm [ first ] in
  let el = if at_kw st [ Kw.Else ] then (ignore (advance st); Some (stmt_seq st)) else None in
  ignore (kw st Kw.End);
  mk_s p (Case (e, arms, el))

and case_arm st =
  let p = (tok st).pos in
  let labels = sep_by st Sym.Comma case_label in
  ignore (sym st Sym.Colon);
  { cpos = p; labels; body = stmt st }

and case_label st =
  let lo = expr st in
  if at_sym st [ Sym.Dotdot ] then (ignore (advance st); (lo, Some (expr st))) else (lo, None)

(* Declarations, blocks, programs and units. *)

let const_decl st =
  let name = ident st in
  if at_sym st [ Sym.Colon ] then begin
    ignore (advance st);
    let ty = type_ st in
    ignore (sym st Sym.Eq);
    (* typedConst = expr: an aggregate (1, 2, 3) is a factor *)
    let init = expr st in
    ignore (sym st Sym.Semi);
    ConstDecl { cdpos = name.npos; cname = name; ctype = Some ty; value = init }
  end
  else begin
    ignore (sym st Sym.Eq);
    let value = expr st in
    ignore (sym st Sym.Semi);
    ConstDecl { cdpos = name.npos; cname = name; ctype = None; value }
  end

let type_decl st =
  let name = ident st in
  ignore (sym st Sym.Eq);
  let ty = type_ st in
  ignore (sym st Sym.Semi);
  TypeDecl { tdpos = name.npos; tname = name; ty }

let var_decl st =
  let names = ident_list st in
  ignore (sym st Sym.Colon);
  let ty = type_ st in
  ignore (sym st Sym.Semi);
  VarDecl { vdpos = (List.hd names).npos; vnames = names; vtype = ty }

let param_group st =
  let p = (tok st).pos in
  let mode =
    if at_kw st [ Kw.Var; Kw.Const ] then (if (advance st).tok = KEYWORD Kw.Var then Var else Const)
    else Val
  in
  let names = ident_list st in
  ignore (sym st Sym.Colon);
  { ppos = p; mode; pnames = names; ptype = type_ref st }

(* "procedure" ident [params] | "function" ident [params] ":" typeRef *)
let heading st =
  let is_fn = (advance st).tok = KEYWORD Kw.Function in
  let name = ident st in
  let params =
    if at_sym st [ Sym.Lparen ] then begin
      ignore (advance st);
      let ps = sep_by st Sym.Semi param_group in
      ignore (sym st Sym.Rparen);
      ps
    end
    else []
  in
  (* the body of a forward function may leave out the result type *)
  let result =
    if is_fn && not (at_sym st [ Sym.Semi ]) then (ignore (sym st Sym.Colon); Some (type_ref st)) else None
  in
  (name, params, result, is_fn)

(* {"const" ... | "type" ... | "var" ... | routine}: the declarations in order. *)
let decl_part st routine =
  let rec many item acc = if at_ident st then many item (item st :: acc) else acc in
  let section item acc =
    ignore (advance st);
    many item (item st :: acc)
  in
  let rec go acc =
    if at_kw st [ Kw.Const ] then go (section const_decl acc)
    else if at_kw st [ Kw.Type ] then go (section type_decl acc)
    else if at_kw st [ Kw.Var ] then go (section var_decl acc)
    else if at_kw st [ Kw.Procedure; Kw.Function ] then go (routine st :: acc)
    else List.rev acc
  in
  go []

let rec routine st =
  let name, params, result, is_fn = heading st in
  ignore (sym st Sym.Semi);
  let body =
    if at_kw st [ Kw.Forward ] then (ignore (advance st); None)
    else begin
      enter st;
      let b = block st in
      leave st;
      Some b
    end
  in
  ignore (sym st Sym.Semi);
  Routine { rpos = name.npos; rname = name; params; result; rbody = body; is_fn }

and decls st = decl_part st routine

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
  ignore (sym st Sym.Semi);
  names

let program st : program =
  let p = (kw st Kw.Program).pos in
  let name = ident st in
  if at_sym st [ Sym.Lparen ] then begin
    ignore (advance st);
    ignore (ident_list st);
    ignore (sym st Sym.Rparen)
  end;
  ignore (sym st Sym.Semi);
  let uses = if at_kw st [ Kw.Uses ] then uses_clause st else [] in
  let b = block st in
  ignore (sym st Sym.Dot);
  eof st;
  { ppos_ = p; pname = name.text; uses; block = b }

(* The interface: constants, types, variables and routine headings. *)
let interface_decls st =
  decl_part st (fun st ->
      let name, params, result, is_fn = heading st in
      ignore (sym st Sym.Semi);
      Routine { rpos = name.npos; rname = name; params; result; rbody = None; is_fn })

(* With [iface_only] the parse stops at "implementation": a user of the
   unit reads no further (Python's iface_only). *)
let unit_ ?(iface_only = false) st : unit_ =
  let p = (kw st Kw.Unit).pos in
  let name = ident st in
  ignore (sym st Sym.Semi);
  ignore (kw st Kw.Interface);
  let iuses = if at_kw st [ Kw.Uses ] then uses_clause st else [] in
  let intf = interface_decls st in
  ignore (kw st Kw.Implementation);
  if iface_only then { upos = p; uname = name; iuses; intf; impl = []; init = None }
  else begin
    let impl = decls st in
    let init =
      if at_kw st [ Kw.Begin ] then Some (compound st)
      else (ignore (kw st Kw.End); None)
    in
    ignore (sym st Sym.Dot);
    eof st;
    { upos = p; uname = name; iuses; intf; impl; init }
  end

let make text =
  let st = { toks = Array.of_list (lex text); i = 0; rcheck = false; depth = 0; h = 0 } in
  skip_directives st;
  st

let parse (text : string) : program = program (make text)

let parse_comp_unit ?(iface_only = false) (text : string) : comp_unit =
  let st = make text in
  if at_kw st [ Kw.Unit ] then Unit (unit_ ~iface_only st) else Program (program st)
