type tok =
  | IDENT of string
  | INT of int * Ast.lit_suffix * bool
  | PUNCT of string
  | KW of string
  | PRAGMA of string list
  | EOF

type token = { tok : tok; loc : Diag.loc }

let keywords =
  [ "if"; "else"; "for"; "while"; "return"; "static"; "const"; "unsigned"; "signed"; "int";
    "_BitInt"; "bool"; "_Bool"; "void"; "do"; "switch"; "case"; "default"; "break";
    "continue"; "goto"; "struct"; "union"; "enum"; "typedef"; "float"; "double"; "long";
    "short"; "char"; "sizeof" ]

let show = function
  | IDENT s | KW s | PUNCT s -> s
  | INT (n, _, _) -> string_of_int n
  | PRAGMA _ -> "#pragma"
  | EOF -> "end of file"

(* Longest first, so that maximal munch tries them in order. *)
let puncts =
  [ "<<="; ">>="; "++"; "--"; "+="; "-="; "*="; "/="; "%="; "&="; "|="; "^="; "<<"; ">>"; "<=";
    ">="; "=="; "!="; "&&"; "||"; "->"; "+"; "-"; "*"; "/"; "%"; "&"; "|"; "^"; "~"; "!"; "<";
    ">"; "="; "?"; ":"; ";"; ","; "("; ")"; "["; "]"; "{"; "}"; "." ]

(* The scanner's state: the text, the cursor, and the position of the cursor. *)
type st = { src : string; file : string; mutable pos : int; mutable line : int;
            mutable bol : int }

let loc st = { Diag.file = st.file; line = st.line; col = st.pos - st.bol + 1 }
let peek st k = if st.pos + k < String.length st.src then st.src.[st.pos + k] else '\000'

let advance st =
  if peek st 0 = '\n' then (st.line <- st.line + 1; st.bol <- st.pos + 1);
  st.pos <- st.pos + 1

let is_ident_start c = c = '_' || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
let is_digit c = c >= '0' && c <= '9'
let is_ident c = is_ident_start c || is_digit c

(* Skips blanks and comments, but not newlines when [in_line] (a directive). *)
let rec skip_space st ~in_line =
  match peek st 0 with
  | ' ' | '\t' | '\r' -> advance st; skip_space st ~in_line
  | '\n' when not in_line -> advance st; skip_space st ~in_line
  | '\\' when peek st 1 = '\n' -> advance st; advance st; skip_space st ~in_line
  | '/' when peek st 1 = '/' ->
      while peek st 0 <> '\n' && peek st 0 <> '\000' do advance st done;
      skip_space st ~in_line
  | '/' when peek st 1 = '*' ->
      let l = loc st in
      advance st; advance st;
      while not (peek st 0 = '*' && peek st 1 = '/') do
        if peek st 0 = '\000' then Diag.error l "unterminated comment";
        advance st
      done;
      advance st; advance st; skip_space st ~in_line
  | _ -> ()

let take_while st p =
  let start = st.pos in
  while p (peek st 0) do advance st done;
  String.sub st.src start (st.pos - start)

let digit_value c =
  match c with
  | '0' .. '9' -> Char.code c - 48
  | 'a' .. 'f' -> Char.code c - 87
  | 'A' .. 'F' -> Char.code c - 55
  | _ -> 99

(* The value of the digits in [base]; an error past 62 bits. *)
let parse_digits l base digits =
  String.fold_left
    (fun acc c ->
      if c = '\'' then acc
      else
        let d = digit_value c in
        if d >= base then Diag.error l "invalid digit '%c' in integer constant" c;
        if acc > (max_int - d) / base then
          Diag.error l "integer constant is too large (Tayra's integers have at most 62 bits)";
        (acc * base) + d)
    0 digits

let suffix_of l s =
  match String.lowercase_ascii s with
  | "" -> Ast.Sfx_none
  | "u" -> Ast.Sfx_u
  | "wb" -> Ast.Sfx_wb
  | "uwb" | "wbu" -> Ast.Sfx_uwb
  | _ -> Diag.error l "unsupported integer suffix '%s'" s

let lex_number st =
  let l = loc st in
  let base =
    if peek st 0 = '0' && (peek st 1 = 'x' || peek st 1 = 'X') then (advance st; advance st; 16)
    else if peek st 0 = '0' && (peek st 1 = 'b' || peek st 1 = 'B') then (
      advance st; advance st; 2)
    else if peek st 0 = '0' && is_digit (peek st 1) then 8
    else 10
  in
  let digits = take_while st (fun c -> digit_value c < base || c = '\'') in
  if digits = "" && base <> 8 then Diag.error l "integer constant has no digits";
  let sfx = suffix_of l (take_while st is_ident) in
  { tok = INT (parse_digits l base digits, sfx, base = 10); loc = l }

let lex_punct st =
  let l = loc st in
  let fits p = String.length p <= String.length st.src - st.pos
               && String.sub st.src st.pos (String.length p) = p in
  match List.find_opt fits puncts with
  | Some p -> String.iter (fun _ -> advance st) p; { tok = PUNCT p; loc = l }
  | None -> Diag.error l "unexpected character '%c'" (peek st 0)

(* One raw token (no macro expansion); [None] at a newline when [in_line]. *)
let raw_token st ~in_line =
  skip_space st ~in_line;
  let c = peek st 0 in
  let l = loc st in
  if c = '\000' || (in_line && c = '\n') then None
  else if is_ident_start c then
    let s = take_while st is_ident in
    Some { tok = (if List.mem s keywords then KW s else IDENT s); loc = l }
  else if is_digit c then Some (lex_number st)
  else if c = '"' || c = '\'' then Diag.error l "string and character literals are not supported"
  else Some (lex_punct st)

let rest_of_line st =
  let rec go acc =
    match raw_token st ~in_line:true with None -> List.rev acc | Some t -> go (t :: acc)
  in
  go []

let header_ok h = List.mem h [ "tayra.h"; "stdint.h"; "stdbool.h"; "stdio.h" ]

let directive_include st l =
  skip_space st ~in_line:true;
  let close = match peek st 0 with '"' -> '"' | '<' -> '>' | _ -> '\000' in
  if close = '\000' then Diag.error l "malformed #include";
  advance st;
  let h = take_while st (fun c -> c <> close && c <> '\n' && c <> '\000') in
  advance st;
  if not (header_ok h) then
    Diag.error_hint l "only tayra.h and the standard integer headers may be included"
      "cannot include '%s'" h;
  ignore (rest_of_line st)

let directive_define st l macros =
  match rest_of_line st with
  | { tok = IDENT name; loc = nl } :: body ->
      if peek st 0 = '(' || (match body with
          | { tok = PUNCT "("; loc } :: _ -> loc.col = nl.col + String.length name
          | _ -> false)
      then Diag.error l "function-like macros are not supported";
      Hashtbl.replace macros name body
  | _ -> Diag.error l "malformed #define"

let directive_pragma st l =
  match rest_of_line st with
  | { tok = IDENT "tayra"; _ } :: words ->
      let rec glue = function
        | { tok = a; _ } :: { tok = PUNCT "="; _ } :: { tok = b; _ } :: rest ->
            (show a ^ "=" ^ show b) :: glue rest
        | { tok; _ } :: rest -> show tok :: glue rest
        | [] -> []
      in
      Some { tok = PRAGMA (glue words); loc = l }
  | _ -> None (* other pragmas are ignored, as a C compiler does *)

(* A directive after '#'; returns the token it stands for, if any. *)
let directive st macros =
  let l = loc st in
  advance st;
  skip_space st ~in_line:true;
  match take_while st is_ident with
  | "include" -> directive_include st l; None
  | "define" -> directive_define st l macros; None
  | "pragma" -> directive_pragma st l
  | d -> Diag.error l "unsupported preprocessor directive '#%s'" d

(* Expands constant macros, refusing self-reference. *)
let rec expand macros active t =
  match t.tok with
  | IDENT n when Hashtbl.mem macros n && not (List.mem n active) ->
      List.concat_map (fun b -> expand macros (n :: active) { b with loc = t.loc })
        (Hashtbl.find macros n)
  | _ -> [ t ]

let lex ~file src =
  let st = { src; file; pos = 0; line = 1; bol = 0 } in
  let macros = Hashtbl.create 8 in
  let rec go acc =
    skip_space st ~in_line:false;
    if peek st 0 = '#' then
      match directive st macros with Some t -> go (t :: acc) | None -> go acc
    else
      match raw_token st ~in_line:false with
      | None -> List.rev ({ tok = EOF; loc = loc st } :: acc)
      | Some t -> go (List.rev_append (expand macros [] t) acc)
  in
  go []
