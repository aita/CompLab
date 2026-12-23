open Ast
module L = Lexer

type st = { toks : L.token array; mutable i : int }

let cur st = st.toks.(st.i)
let tok st = (cur st).tok
let here st = (cur st).loc
let bump st = if st.i < Array.length st.toks - 1 then st.i <- st.i + 1

let fail st what = Diag.error (here st) "expected %s before '%s'" what (L.show (tok st))
let expect st p = if tok st = L.PUNCT p then bump st else fail st ("'" ^ p ^ "'")
let accept st p = if tok st = L.PUNCT p then (bump st; true) else false

let ident st =
  match tok st with L.IDENT s -> bump st; s | _ -> fail st "an identifier"

let width_ok n lo = match int_of_string_opt n with Some w -> w >= lo && w <= 62 | None -> false

let is_int_typedef s =
  let n = String.length s in
  (n >= 2 && s.[0] = 'u' && width_ok (String.sub s 1 (n - 1)) 1)
  || (n >= 2 && s.[0] = 'i' && width_ok (String.sub s 1 (n - 1)) 2)
  || List.mem s [ "int8_t"; "int16_t"; "int32_t"; "uint8_t"; "uint16_t"; "uint32_t" ]

let is_stream_name s =
  String.length s > 13 && String.sub s 0 13 = "tayra_stream_"

let starts_type st =
  match tok st with
  | L.KW ("unsigned" | "signed" | "int" | "_BitInt" | "bool" | "_Bool" | "void" | "static"
         | "const" | "long" | "short" | "char" | "float" | "double" | "struct" | "union"
         | "enum") -> true
  | L.IDENT s -> is_int_typedef s || is_stream_name s
  | _ -> false

let unsupported st what hint = Diag.error_hint (here st) hint "%s are not supported" what

let rec bitint_width st =
  bump st; expect st "("; let e = expr st in expect st ")"; e

(* The base type after the qualifiers. *)
and base_type st =
  match tok st with
  | L.KW "unsigned" -> (
      bump st;
      match tok st with
      | L.KW "_BitInt" -> Tn_bitint (false, bitint_width st)
      | L.KW "int" -> bump st; Tn_named "unsigned"
      | _ -> Tn_named "unsigned")
  | L.KW "signed" -> (
      bump st;
      match tok st with
      | L.KW "_BitInt" -> Tn_bitint (true, bitint_width st)
      | L.KW "int" -> bump st; Tn_named "int"
      | _ -> Tn_named "int")
  | L.KW "_BitInt" -> Tn_bitint (true, bitint_width st)
  | L.KW "int" -> bump st; Tn_named "int"
  | L.KW ("bool" | "_Bool") -> bump st; Tn_named "bool"
  | L.KW "void" -> bump st; Tn_void
  | L.IDENT s when is_stream_name s -> bump st; Tn_stream (String.sub s 13 (String.length s - 13))
  | L.IDENT s when is_int_typedef s -> bump st; Tn_named s
  | L.KW ("long" | "short" | "char") ->
      unsupported st "long, short and char" "use _BitInt(N), uN/iN or the <stdint.h> types"
  | L.KW ("float" | "double") -> unsupported st "floating-point types" "use integers"
  | L.KW ("struct" | "union" | "enum") ->
      unsupported st "structures, unions and enumerations" "use scalars and arrays"
  | _ -> fail st "a type"

(* Qualifiers, then the base type: (static, const, type). *)
and qual_type st =
  let static = ref false and const = ref false in
  let rec quals () =
    match tok st with
    | L.KW "static" -> bump st; static := true; quals ()
    | L.KW "const" -> bump st; const := true; quals ()
    | _ -> ()
  in
  quals ();
  let t = base_type st in
  quals ();
  (!static, !const, t)

and dims st =
  if accept st "[" then (let e = expr st in expect st "]"; e :: dims st) else []

and init st =
  if accept st "{" then (
    let rec items acc =
      if accept st "}" then List.rev acc
      else
        let x = init st in
        if not (accept st ",") then (expect st "}"; List.rev (x :: acc)) else items (x :: acc)
    in
    Init_list (items []))
  else Init_expr (assign st)

and declarator st =
  let dloc = here st in
  let dname = ident st in
  let dims = dims st in
  let init = if accept st "=" then Some (init st) else None in
  { dname; dims; init; dloc }

and declaration st =
  let static, const, dty = qual_type st in
  let rec names acc =
    let d = declarator st in
    if accept st "," then names (d :: acc) else List.rev (d :: acc)
  in
  let names = names [] in
  expect st ";";
  { dty; static; const; names }

(* ---------- expressions ---------- *)

and mk eloc edesc = { edesc; eloc }

and binop_of = function
  | "||" -> Some (Lor, 1) | "&&" -> Some (Land, 2) | "|" -> Some (Bor, 3)
  | "^" -> Some (Bxor, 4) | "&" -> Some (Band, 5) | "==" -> Some (Eq, 6)
  | "!=" -> Some (Ne, 6) | "<" -> Some (Lt, 7) | "<=" -> Some (Le, 7) | ">" -> Some (Gt, 7)
  | ">=" -> Some (Ge, 7) | "<<" -> Some (Shl, 8) | ">>" -> Some (Shr, 8) | "+" -> Some (Add, 9)
  | "-" -> Some (Sub, 9) | "*" -> Some (Mul, 10) | "/" -> Some (Div, 10)
  | "%" -> Some (Mod, 10) | _ -> None

and binary st min =
  let rec loop lhs =
    match tok st with
    | L.PUNCT p -> (
        match binop_of p with
        | Some (op, prec) when prec >= min ->
            let l = here st in
            bump st;
            let rhs = binary st (prec + 1) in
            loop (mk l (Binop (op, lhs, rhs)))
        | _ -> lhs)
    | _ -> lhs
  in
  loop (unary st)

and cond st =
  let c = binary st 1 in
  if tok st = L.PUNCT "?" then (
    let l = here st in
    bump st;
    let a = expr st in
    expect st ":";
    let b = cond st in
    mk l (Cond (c, a, b)))
  else c

and assign_op = function
  | "=" -> Some None | "+=" -> Some (Some Add) | "-=" -> Some (Some Sub)
  | "*=" -> Some (Some Mul) | "/=" -> Some (Some Div) | "%=" -> Some (Some Mod)
  | "<<=" -> Some (Some Shl) | ">>=" -> Some (Some Shr) | "&=" -> Some (Some Band)
  | "|=" -> Some (Some Bor) | "^=" -> Some (Some Bxor) | _ -> None

and assign st =
  let lhs = cond st in
  match tok st with
  | L.PUNCT p -> (
      match assign_op p with
      | Some op ->
          let l = here st in
          bump st;
          mk l (Assign (op, lhs, assign st))
      | None -> lhs)
  | _ -> lhs

and expr st = assign st

and unary st =
  let l = here st in
  let pre op = bump st; mk l (Unop (op, unary st)) in
  match tok st with
  | L.PUNCT "-" -> pre Neg
  | L.PUNCT "+" -> pre Plus
  | L.PUNCT "!" -> pre Lnot
  | L.PUNCT "~" -> pre Bnot
  | L.PUNCT ("++" | "--" as p) -> bump st; mk l (Incdec (true, p = "++", unary st))
  | L.PUNCT ("&" | "*") -> unsupported st "pointers" "use arrays and streams"
  | L.KW "sizeof" -> unsupported st "sizeof expressions" "write the size as a constant"
  | L.PUNCT "(" when starts_type { st with i = st.i + 1 } ->
      bump st;
      let _, _, t = qual_type st in
      expect st ")";
      mk l (Cast (t, unary st))
  | _ -> postfix st (primary st)

and postfix st e =
  let l = here st in
  match tok st with
  | L.PUNCT "[" -> bump st; let i = expr st in expect st "]"; postfix st (mk l (Index (e, i)))
  | L.PUNCT ("++" | "--" as p) -> bump st; postfix st (mk l (Incdec (false, p = "++", e)))
  | L.PUNCT ("." | "->") -> unsupported st "structures" "use scalars and arrays"
  | _ -> e

and args st =
  if accept st ")" then []
  else
    let rec go acc =
      let a = assign st in
      if accept st "," then go (a :: acc) else (expect st ")"; List.rev (a :: acc))
    in
    go []

and primary st =
  let l = here st in
  match tok st with
  | L.INT (n, sfx, dec) -> bump st; mk l (Int_lit (n, sfx, dec))
  | L.IDENT name ->
      bump st;
      if accept st "(" then builtin l name (args st) else mk l (Var name)
  | L.PUNCT "(" -> bump st; let e = expr st in expect st ")"; e
  | _ -> fail st "an expression"

(* TAYRA_BIT and TAYRA_SLICE, expanded as tayra.h defines them. *)
and builtin l name args =
  let one = mk l (Int_lit (1, Sfx_none, true)) in
  match (name, args) with
  | "TAYRA_BIT", [ x; i ] -> mk l (Cast (Tn_named "u1", mk l (Binop (Shr, x, i))))
  | "TAYRA_SLICE", [ x; hi; lo ] ->
      let w = mk l (Binop (Add, mk l (Binop (Sub, hi, lo)), one)) in
      mk l (Cast (Tn_bitint (false, w), mk l (Binop (Shr, x, lo))))
  | ("TAYRA_BIT" | "TAYRA_SLICE"), _ -> Diag.error l "wrong number of arguments to %s" name
  | _ -> mk l (Call (name, args))

(* ---------- statements ---------- *)

let rec stmt st =
  let l = here st in
  let mk sdesc = { sdesc; sloc = l } in
  match tok st with
  | L.PUNCT "{" -> bump st; mk (Block (block st))
  | L.PUNCT ";" -> bump st; mk Empty
  | L.PRAGMA words -> bump st; mk (Pragma { words; ploc = l })
  | L.KW "if" ->
      bump st; expect st "(";
      let c = expr st in
      expect st ")";
      let t = stmt st in
      let e = if tok st = L.KW "else" then (bump st; Some (stmt st)) else None in
      mk (If (c, t, e))
  | L.KW "while" ->
      bump st; expect st "(";
      let c = expr st in
      expect st ")";
      mk (While (c, stmt st))
  | L.KW "for" -> for_stmt st l
  | L.KW "return" ->
      bump st;
      if accept st ";" then mk (Return None)
      else (let e = expr st in expect st ";"; mk (Return (Some e)))
  | L.KW ("do" | "switch" | "break" | "continue" | "goto" | "case" | "default" as k) ->
      Diag.error_hint l "the first version of Tayra has if, for and while only"
        "'%s' is not supported" k
  | _ when starts_type st -> mk (Decl (declaration st))
  | _ -> let e = expr st in expect st ";"; mk (Expr e)

and for_stmt st l =
  bump st; expect st "(";
  if not (starts_type st) then
    Diag.error_hint (here st) "write for (int i = lo; i < hi; i++)"
      "a for loop must declare its counter";
  let init = declaration st in
  let c = expr st in
  expect st ";";
  let step = expr st in
  expect st ")";
  { sdesc = For (init, c, step, stmt st); sloc = l }

and block st =
  let rec go acc = if accept st "}" then List.rev acc else go (stmt st :: acc) in
  go []

let param st =
  let ploc = here st in
  let _, pconst, pty = qual_type st in
  let pty =
    match pty with
    | Tn_stream _ -> if not (accept st "*") then fail st "'*' after a stream type"; pty
    | _ -> pty
  in
  let pname = ident st in
  { pty; pname; pdims = dims st; pconst; ploc }

let params st =
  expect st "(";
  if accept st ")" then []
  else if tok st = L.KW "void" && st.toks.(st.i + 1).tok = L.PUNCT ")" then (bump st; bump st; [])
  else
    let rec go acc =
      let p = param st in
      if accept st "," then go (p :: acc) else (expect st ")"; List.rev (p :: acc))
    in
    go []

let item st =
  let l = here st in
  match tok st with
  | L.PRAGMA _ -> Diag.error l "#pragma tayra belongs at the start of a function or loop body"
  | _ ->
      let save = st.i in
      let static, const, ty = qual_type st in
      let name = ident st in
      if tok st = L.PUNCT "(" then (
        let params = params st in
        if static then Diag.error l "static functions are not needed; drop 'static'";
        ignore const;
        if accept st ";" then Proto { fname = name; ret = ty; params; body = []; floc = l }
        else (
        expect st "{";
        Func { fname = name; ret = ty; params; body = block st; floc = l }))
      else (
        st.i <- save;
        let d = declaration st in
        if not (d.static && d.const) then
          Diag.error_hint l "only static const arrays (ROMs) may be global"
            "global variables are not supported";
        Global (d, l))

let parse ~file src =
  let st = { toks = Array.of_list (L.lex ~file src); i = 0 } in
  let rec go acc = if tok st = L.EOF then List.rev acc else go (item st :: acc) in
  go []
