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

let mk_e pos d = { eid = fresh (); epos = pos; e = d }
let mk_s pos d = { sid = fresh (); spos = pos; s = d }

(* Limits that keep every recursive pass well inside its stack (Python's
   MAX_DEPTH and MAX_HEIGHT): the nesting of statements, expressions, types
   and routines while parsing, and the height of an expression's tree (a long
   chain like 1 + x + x + ... is a tree as deep as it is long). *)
let max_depth = 256
let max_height = 1000

type parser = {
  toks : token array;
  mutable index : int;   (* of the current token *)
  mutable rcheck : bool; (* {$R+} is in force *)
  mutable depth : int;   (* the nesting now *)
  mutable height : int;  (* the height of the expression parsed last *)
}

let tok parser = parser.toks.(parser.index)

let skip_directives parser =
  let rec go () =
    match (tok parser).tok with
    | DIRECTIVE d ->
        let text = String.uppercase_ascii d in
        List.iter
          (fun part ->
            let part = strip_ascii part in
            if part = "R+" || part = "R-" then parser.rcheck <- part = "R+")
          (String.split_on_char ',' text);
        parser.index <- parser.index + 1;
        go ()
    | _ -> ()
  in
  go ()

let advance parser =
  let t = tok parser in
  if t.tok <> EOF then parser.index <- parser.index + 1;
  skip_directives parser;
  t

(* Move past the current token, which the caller has looked at. *)
let skip parser = ignore (advance parser)

let fail ?pos parser msg = error (match pos with Some at -> at | None -> (tok parser).pos) msg

let enter parser =
  parser.depth <- parser.depth + 1;
  if parser.depth > max_depth then raise (fail parser "too deeply nested")

let leave parser = parser.depth <- parser.depth - 1

(* The height of a new node; too high is an error at the node. *)
let grow parser h pos =
  if h > max_height then raise (fail ~pos parser "expression too complex");
  h

let at_kw parser words = match (tok parser).tok with KEYWORD w -> List.mem w words | _ -> false
let at_sym parser syms = match (tok parser).tok with SYM s -> List.mem s syms | _ -> false
let at_ident parser = match (tok parser).tok with IDENT _ -> true | _ -> false

let expected parser what =
  fail parser (Printf.sprintf "'%s' expected but %s found" what (show_token (tok parser)))

let kw parser word =
  if not (at_kw parser [ word ]) then raise (expected parser (Kw.to_string word));
  advance parser

let sym parser s =
  if not (at_sym parser [ s ]) then raise (expected parser (Sym.to_string s));
  advance parser

(* If the current token is the keyword or the symbol, move past it. *)
let accept_kw parser word = at_kw parser [ word ] && (skip parser; true)
let accept_sym parser s = at_sym parser [ s ] && (skip parser; true)

let skip_kw parser word = ignore (kw parser word)
let skip_sym parser s = ignore (sym parser s)

(* The operator a token is at each precedence level, if any. *)
let rel_op = function
  | SYM Sym.Eq -> Some Eq
  | SYM Sym.Ne -> Some Ne
  | SYM Sym.Lt -> Some Lt
  | SYM Sym.Le -> Some Le
  | SYM Sym.Gt -> Some Gt
  | SYM Sym.Ge -> Some Ge
  | KEYWORD Kw.In -> Some In
  | _ -> None

let add_op = function
  | SYM Sym.Plus -> Some Add
  | SYM Sym.Minus -> Some Sub
  | KEYWORD Kw.Or -> Some Or
  | KEYWORD Kw.Xor -> Some Xor
  | _ -> None

let mul_op = function
  | SYM Sym.Star -> Some Mul
  | SYM Sym.Slash -> Some RDiv
  | KEYWORD Kw.Div -> Some Div
  | KEYWORD Kw.Mod -> Some Mod
  | KEYWORD Kw.And -> Some And
  | KEYWORD Kw.Shl -> Some Shl
  | KEYWORD Kw.Shr -> Some Shr
  | _ -> None

let ident parser : name =
  let t = tok parser in
  match t.tok with
  | IDENT v -> skip parser; { npos = t.pos; id = v; text = t.text }
  | _ -> raise (fail parser (Printf.sprintf "identifier expected but %s found" (show_token t)))

(* The rest of item {sep item}, after [acc] (reversed): the items in order. *)
let rec more parser sep item acc =
  if accept_sym parser sep then begin
    let x = item parser in
    more parser sep item (x :: acc)
  end
  else List.rev acc

(* The same where an item may be empty (when [present parser] is false). *)
let rec more_opt parser sep present item acc =
  if accept_sym parser sep then begin
    more_opt parser sep present item (if present parser then item parser :: acc else acc)
  end
  else List.rev acc

(* item {sep item} *)
let sep_by parser sep item =
  let first = item parser in
  more parser sep item [ first ]

(* The same for expressions: also the highest of their heights (parser.height after each). *)
let sep_by_h parser sep item first =
  let rec go acc h =
    if accept_sym parser sep then begin
      let x = item parser in
      go (x :: acc) (max h parser.height)
    end
    else (List.rev acc, h)
  in
  go [ first ] parser.height

let ident_list parser = sep_by parser Sym.Comma ident

(* Expressions: one function per precedence level. *)

(* A chain of operators of one level, left-associative. *)
let rec chain parser op_of operand e =
  match op_of (tok parser).tok with
  | Some op ->
      let t = advance parser in
      let h = parser.height in
      let r = operand parser in
      parser.height <- grow parser (max h parser.height + 1) t.pos;
      chain parser op_of operand (mk_e t.pos (Binary (op, e, r)))
  | None -> e

(* A literal is one token and a tree of height 1. *)
let literal parser pos d =
  skip parser;
  parser.height <- 1;
  mk_e pos d

let rec expr parser : expr =
  enter parser;
  let left = simple_expr parser in
  let e =
    match rel_op (tok parser).tok with
    | Some op ->
        let t = advance parser in
        let h = parser.height in
        let r = simple_expr parser in
        parser.height <- grow parser (max h parser.height + 1) t.pos;
        mk_e t.pos (Binary (op, left, r))
    | None -> left
  in
  leave parser;
  e

and simple_expr parser =
  let pos = (tok parser).pos in
  let sign =
    match (tok parser).tok with
    | SYM Sym.Plus -> skip parser; Some Pos
    | SYM Sym.Minus -> skip parser; Some Neg
    | _ -> None
  in
  let e = term parser in
  let e =
    match sign with
    | Some s -> parser.height <- grow parser (parser.height + 1) pos; mk_e pos (Unary (s, e))
    | None -> e
  in
  chain parser add_op term e

and term parser =
  chain parser mul_op factor (factor parser)

and factor parser =
  let t = tok parser in
  let pos = t.pos in
  match t.tok with
  | INT v -> literal parser pos (IntLit v)
  | REAL v -> literal parser pos (RealLit v)
  | STRING s -> literal parser pos (StrLit s)
  | KEYWORD Kw.Nil -> literal parser pos NilLit
  (* string names its type, as in SizeOf(string) *)
  | IDENT _ | KEYWORD Kw.String -> designator parser
  | SYM Sym.Lparen ->
      (* factor = "(" expr {"," expr} ")": one expression is a parenthesised
         expression, several are an aggregate. *)
      skip parser;
      let e = expr parser in
      if at_sym parser [ Sym.Comma ] then begin
        let items, h = sep_by_h parser Sym.Comma expr e in
        skip_sym parser Sym.Rparen;
        parser.height <- grow parser (h + 1) pos;
        mk_e pos (InitList items)
      end
      else (skip_sym parser Sym.Rparen; e)
  | KEYWORD Kw.Not ->
      skip parser;
      enter parser;
      let x = factor parser in
      leave parser;
      parser.height <- grow parser (parser.height + 1) pos;
      mk_e pos (Unary (Not, x))
  | SYM Sym.At ->
      skip parser;
      let d = designator parser in
      parser.height <- grow parser (parser.height + 1) pos;
      mk_e pos (AddrOf d)
  | SYM Sym.Lbrack ->
      skip parser;
      let elems, h =
        if at_sym parser [ Sym.Rbrack ] then ([], 0)
        else begin
          let first = set_elem parser in
          sep_by_h parser Sym.Comma set_elem first
        end
      in
      skip_sym parser Sym.Rbrack;
      parser.height <- grow parser (h + 1) pos;
      mk_e pos (SetCons elems)
  | _ -> raise (fail parser (Printf.sprintf "expression expected but %s found" (show_token t)))

(* Sets st.height to the higher of the two expressions. *)
and set_elem parser =
  let lo = expr parser in
  if accept_sym parser Sym.Dotdot then begin
    let h = parser.height in
    let hi = expr parser in
    parser.height <- max h parser.height;
    (lo, Some hi)
  end
  else (lo, None)

and designator parser =
  let n =
    if at_kw parser [ Kw.String ] then
      let t = advance parser in
      { npos = t.pos; id = "string"; text = t.text }
    else ident parser
  in
  let rec go e h =
    let pos = (tok parser).pos in
    match (tok parser).tok with
    | SYM Sym.Dot ->
        skip parser;
        let f = ident parser in
        let e = mk_e pos (Field (e, f.id, f.text)) in
        go e (grow parser (h + 1) pos)
    | SYM Sym.Lbrack ->
        let rc = parser.rcheck in
        skip parser;
        (* a[i, j] = a[i][j] *)
        let rec indices e h =
          let ix = expr parser in
          let e = mk_e pos (Index (e, ix, rc)) in
          let h = grow parser (max h parser.height + 1) pos in
          if accept_sym parser Sym.Comma then indices e h else (e, h)
        in
        let e, h = indices e h in
        skip_sym parser Sym.Rbrack;
        go e h
    | SYM Sym.Caret ->
        skip parser;
        let e = mk_e pos (Deref (e, parser.rcheck)) in
        go e (grow parser (h + 1) pos)
    | SYM Sym.Lparen ->
        let rc = parser.rcheck in
        skip parser;
        let first = arg parser in
        let args, ha = sep_by_h parser Sym.Comma arg first in
        skip_sym parser Sym.Rparen;
        let e = mk_e pos (Call (e, args, rc)) in
        go e (grow parser (max h ha + 1) pos)
    | _ -> parser.height <- h; e
  in
  go (mk_e n.npos (Name n)) 1

(* Sets st.height to the highest of the expression, its width and its decimals. *)
and arg parser =
  let pos = (tok parser).pos in
  let e = expr parser in
  let width, decimals =
    if accept_sym parser Sym.Colon then begin
      let h = parser.height in
      let w = expr parser in
      let h = max h parser.height in
      let d, h =
        if accept_sym parser Sym.Colon then begin
          let d = expr parser in
          (Some d, max h parser.height)
        end
        else (None, h)
      in
      parser.height <- h;
      (Some w, d)
    end
    else (None, None)
  in
  { apos = pos; aexpr = e; width; decimals }

(* Type expressions. *)

let simple_type parser =
  let pos = (tok parser).pos in
  if at_sym parser [ Sym.Lparen ] then begin
    (* conflict 2: always an enumeration *)
    skip parser;
    let names = ident_list parser in
    skip_sym parser Sym.Rparen;
    { tpos = pos; t = TEnum names }
  end
  else begin
    let lo = simple_expr parser in
    if accept_sym parser Sym.Dotdot then begin
      { tpos = pos; t = TSubrange (lo, simple_expr parser) }
    end
    else
      match lo.e with
      | Name n -> { tpos = pos; t = TName (n.id, None) }
      | Field ({ e = Name b; _ }, f, _) -> { tpos = pos; t = TName (f, Some b.id) }   (* U.T *)
      | _ -> raise (fail ~pos parser "type expected")
  end

let rec type_ parser : type_expr =
  enter parser;
  let t = type_inner parser in
  leave parser;
  t

(* A type: string, array, record, set, pointer, or a simple type. The
   helpers below come after the keyword that starts them; [pos] is its. *)
and type_inner parser : type_expr =
  let pos = (tok parser).pos in
  if accept_kw parser Kw.String then string_type parser pos
  else begin
    if accept_kw parser Kw.Packed && not (at_kw parser [ Kw.Array ]) then
      raise (fail parser "'array' expected after 'packed'");
    if accept_kw parser Kw.Array then array_type parser pos
    else if accept_kw parser Kw.Record then record_type parser pos
    else if accept_kw parser Kw.Set then begin
      skip_kw parser Kw.Of;
      { tpos = pos; t = TSet (simple_type parser) }
    end
    else if accept_sym parser Sym.Caret then pointer_type parser pos
    else simple_type parser
  end

(* string or string[n] *)
and string_type parser pos =
  if accept_sym parser Sym.Lbrack then begin
    let n = expr parser in
    skip_sym parser Sym.Rbrack;
    { tpos = pos; t = TString (Some n) }
  end
  else { tpos = pos; t = TString None }

(* array [I, J] of T is array [I] of array [J] of T. *)
and array_type parser pos =
  skip_sym parser Sym.Lbrack;
  let indices = sep_by parser Sym.Comma simple_type in
  skip_sym parser Sym.Rbrack;
  skip_kw parser Kw.Of;
  let elem = type_ parser in
  List.fold_right (fun index el -> { tpos = pos; t = TArray (index, el) }) indices elem

and record_type parser pos =
  let field parser =
    let names = ident_list parser in
    skip_sym parser Sym.Colon;
    let t = type_ parser in
    (names, t)
  in
  (* fields separated by ";", which may also end the list *)
  let fields =
    if at_ident parser then more_opt parser Sym.Semi at_ident field [ field parser ] else []
  in
  skip_kw parser Kw.End;
  { tpos = pos; t = TRecord fields }

(* ^T, ^U.T or ^string *)
and pointer_type parser pos =
  if accept_kw parser Kw.String then { tpos = pos; t = TPointer ("string", None) }
  else begin
    let n = ident parser in
    (* ^U.T *)
    if accept_sym parser Sym.Dot then { tpos = pos; t = TPointer ((ident parser).id, Some n.id) }
    else { tpos = pos; t = TPointer (n.id, None) }
  end

let type_ref parser =
  let pos = (tok parser).pos in
  if accept_kw parser Kw.String then { tpos = pos; t = TString None }
  else begin
    let n = ident parser in
    (* U.T *)
    if accept_sym parser Sym.Dot then { tpos = pos; t = TName ((ident parser).id, Some n.id) }
    else { tpos = pos; t = TName (n.id, None) }
  end

(* Statements. *)

let case_label parser =
  let lo = expr parser in
  if accept_sym parser Sym.Dotdot then (lo, Some (expr parser)) else (lo, None)

let rec compound parser : stmt =
  let pos = (kw parser Kw.Begin).pos in
  let stmts = stmt_seq parser in
  skip_kw parser Kw.End;
  mk_s pos (Compound stmts)

and stmt_seq parser =
  List.filter (fun s -> s.s <> Empty) (sep_by parser Sym.Semi stmt)

and stmt parser : stmt =
  enter parser;
  let s = stmt_inner parser in
  leave parser;
  s

and stmt_inner parser : stmt =
  let t = tok parser in
  let pos = t.pos in
  match t.tok with
  | IDENT _ ->
      let target = designator parser in
      if at_sym parser [ Sym.Becomes ] then begin
        let rc = parser.rcheck in
        skip parser;
        mk_s pos (Assign (target, expr parser, rc))
      end
      else mk_s pos (CallStmt target)
  | KEYWORD Kw.Begin -> compound parser
  | KEYWORD Kw.If -> if_stmt parser pos
  | KEYWORD Kw.Case -> case parser
  | KEYWORD Kw.While ->
      skip parser;
      let cond = expr parser in
      skip_kw parser Kw.Do;
      mk_s pos (While (cond, stmt parser))
  | KEYWORD Kw.Repeat ->
      skip parser;
      let body = stmt_seq parser in
      skip_kw parser Kw.Until;
      mk_s pos (Repeat (body, expr parser))
  | KEYWORD Kw.For -> for_stmt parser pos
  | KEYWORD Kw.With ->
      skip parser;
      let recs = sep_by parser Sym.Comma designator in
      skip_kw parser Kw.Do;
      mk_s pos (With (recs, stmt parser))
  | _ -> mk_s pos Empty

and if_stmt parser pos =
  skip parser;
  let cond = expr parser in
  skip_kw parser Kw.Then;
  let th = stmt parser in
  (* conflict 1: the innermost if takes the else *)
  let el = if accept_kw parser Kw.Else then Some (stmt parser) else None in
  mk_s pos (If (cond, th, el))

and for_stmt parser pos =
  skip parser;
  let v = ident parser in
  let var = mk_e v.npos (Name v) in
  skip_sym parser Sym.Becomes;
  let lo = expr parser in
  let down =
    if at_kw parser [ Kw.To; Kw.Downto ] then (advance parser).tok = KEYWORD Kw.Downto
    else raise (fail parser "'to' or 'downto' expected")
  in
  let hi = expr parser in
  skip_kw parser Kw.Do;
  mk_s pos (For (var, lo, hi, down, stmt parser))

and case parser =
  let pos = (kw parser Kw.Case).pos in
  let e = expr parser in
  skip_kw parser Kw.Of;
  let first = case_arm parser in
  let more_arms parser = not (at_kw parser [ Kw.Else; Kw.End ]) in
  let arms = more_opt parser Sym.Semi more_arms case_arm [ first ] in
  let el = if accept_kw parser Kw.Else then Some (stmt_seq parser) else None in
  skip_kw parser Kw.End;
  mk_s pos (Case (e, arms, el))

and case_arm parser =
  let pos = (tok parser).pos in
  let labels = sep_by parser Sym.Comma case_label in
  skip_sym parser Sym.Colon;
  { cpos = pos; labels; body = stmt parser }

(* Declarations, blocks, programs and units. *)

let const_decl parser =
  let name = ident parser in
  if accept_sym parser Sym.Colon then begin
    let ty = type_ parser in
    skip_sym parser Sym.Eq;
    (* typedConst = expr: an aggregate (1, 2, 3) is a factor *)
    let init = expr parser in
    skip_sym parser Sym.Semi;
    ConstDecl { cdpos = name.npos; cname = name; ctype = Some ty; value = init }
  end
  else begin
    skip_sym parser Sym.Eq;
    let value = expr parser in
    skip_sym parser Sym.Semi;
    ConstDecl { cdpos = name.npos; cname = name; ctype = None; value }
  end

let type_decl parser =
  let name = ident parser in
  skip_sym parser Sym.Eq;
  let ty = type_ parser in
  skip_sym parser Sym.Semi;
  TypeDecl { tdpos = name.npos; tname = name; ty }

let var_decl parser =
  let names = ident_list parser in
  skip_sym parser Sym.Colon;
  let ty = type_ parser in
  skip_sym parser Sym.Semi;
  VarDecl { vdpos = (List.hd names).npos; vnames = names; vtype = ty }

let param_group parser =
  let pos = (tok parser).pos in
  let mode =
    if at_kw parser [ Kw.Var; Kw.Const ] then
      if (advance parser).tok = KEYWORD Kw.Var then Var else Const
    else Val
  in
  let names = ident_list parser in
  skip_sym parser Sym.Colon;
  { ppos = pos; mode; pnames = names; ptype = type_ref parser }

(* "procedure" ident [params] | "function" ident [params] ":" typeRef *)
let heading parser =
  let is_fn = (advance parser).tok = KEYWORD Kw.Function in
  let name = ident parser in
  let params =
    if accept_sym parser Sym.Lparen then begin
      let ps = sep_by parser Sym.Semi param_group in
      skip_sym parser Sym.Rparen;
      ps
    end
    else []
  in
  (* the body of a forward function may leave out the result type *)
  let result =
    if is_fn && not (at_sym parser [ Sym.Semi ]) then begin
      skip_sym parser Sym.Colon;
      Some (type_ref parser)
    end
    else None
  in
  (name, params, result, is_fn)

(* {"const" ... | "type" ... | "var" ... | routine}: the declarations in order. *)
let decl_part parser routine =
  let rec many item acc = if at_ident parser then many item (item parser :: acc) else acc in
  let section item acc =
    skip parser;
    many item (item parser :: acc)
  in
  let rec go acc =
    if at_kw parser [ Kw.Const ] then go (section const_decl acc)
    else if at_kw parser [ Kw.Type ] then go (section type_decl acc)
    else if at_kw parser [ Kw.Var ] then go (section var_decl acc)
    else if at_kw parser [ Kw.Procedure; Kw.Function ] then go (routine parser :: acc)
    else List.rev acc
  in
  go []

let rec routine parser =
  let name, params, result, is_fn = heading parser in
  skip_sym parser Sym.Semi;
  let body =
    if accept_kw parser Kw.Forward then None
    else begin
      enter parser;
      let b = block parser in
      leave parser;
      Some b
    end
  in
  skip_sym parser Sym.Semi;
  Routine { rpos = name.npos; rname = name; params; result; rbody = body; is_fn }

and decls parser = decl_part parser routine

and block parser : block =
  let pos = (tok parser).pos in
  let ds = decls parser in
  { bpos = pos; decls = ds; body = compound parser }

(* Nothing may follow the final '.'. *)
let eof parser =
  if (tok parser).tok <> EOF then
    let found = show_token (tok parser) in
    raise (fail parser (Printf.sprintf "end of file expected but %s found" found))

let uses_clause parser =
  skip parser;
  let names = ident_list parser in
  skip_sym parser Sym.Semi;
  names

let program parser : program =
  let pos = (kw parser Kw.Program).pos in
  let name = ident parser in
  if accept_sym parser Sym.Lparen then begin
    ignore (ident_list parser);
    skip_sym parser Sym.Rparen
  end;
  skip_sym parser Sym.Semi;
  let uses = if at_kw parser [ Kw.Uses ] then uses_clause parser else [] in
  let b = block parser in
  skip_sym parser Sym.Dot;
  eof parser;
  { ppos_ = pos; pname = name.text; uses; block = b }

(* The interface: constants, types, variables and routine headings. *)
let interface_decls parser =
  decl_part parser (fun parser ->
      let name, params, result, is_fn = heading parser in
      skip_sym parser Sym.Semi;
      Routine { rpos = name.npos; rname = name; params; result; rbody = None; is_fn })

(* With [iface_only] the parse stops at "implementation": a user of the
   unit reads no further (Python's iface_only). *)
let unit_ ?(iface_only = false) parser : unit_ =
  let pos = (kw parser Kw.Unit).pos in
  let name = ident parser in
  skip_sym parser Sym.Semi;
  skip_kw parser Kw.Interface;
  let iuses = if at_kw parser [ Kw.Uses ] then uses_clause parser else [] in
  let intf = interface_decls parser in
  skip_kw parser Kw.Implementation;
  if iface_only then { upos = pos; uname = name; iuses; intf; impl = []; init = None }
  else begin
    let impl = decls parser in
    let init =
      if at_kw parser [ Kw.Begin ] then Some (compound parser)
      else (skip_kw parser Kw.End; None)
    in
    skip_sym parser Sym.Dot;
    eof parser;
    { upos = pos; uname = name; iuses; intf; impl; init }
  end

let make text =
  let toks = Array.of_list (lex text) in
  let parser = { toks; index = 0; rcheck = false; depth = 0; height = 0 } in
  skip_directives parser;
  parser

let parse (text : string) : program = program (make text)

let parse_comp_unit ?(iface_only = false) (text : string) : comp_unit =
  let parser = make text in
  if at_kw parser [ Kw.Unit ] then Unit (unit_ ~iface_only parser) else Program (program parser)
