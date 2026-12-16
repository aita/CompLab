(* The lexer: characters to tokens (Sable/sable/lexer.py).

   Identifiers and reserved words are case-insensitive, so both are folded to
   lower case here and the original spelling is kept for messages. A comment
   that starts with "{$" is a compiler directive and becomes a token of its
   own; the parser consumes directives wherever they appear.

   The text is read as code points (Source.decode_utf8), so a column is a
   character as in Python. Letters and digits are the ASCII ones. *)

open Source

(* The reserved words, in the order of Python's KEYWORDS. *)
module Kw = struct
  type t =
    | And | Array | Begin | Case | Const | Div | Do | Downto | Else | End
    | For | Forward | Function | If | Implementation | In | Interface | Mod
    | Nil | Not | Of | Or | Packed | Procedure | Program | Record | Repeat
    | Set | Shl | Shr | String | Then | To | Type | Unit | Until | Uses
    | Var | While | With | Xor

  let all =
    [ And; Array; Begin; Case; Const; Div; Do; Downto; Else; End; For; Forward; Function; If;
      Implementation; In; Interface; Mod; Nil; Not; Of; Or; Packed; Procedure; Program; Record;
      Repeat; Set; Shl; Shr; String; Then; To; Type; Unit; Until; Uses; Var; While; With; Xor ]

  (* lower case, as the lexer folds it *)
  let to_string = function
    | And -> "and" | Array -> "array" | Begin -> "begin" | Case -> "case" | Const -> "const"
    | Div -> "div" | Do -> "do" | Downto -> "downto" | Else -> "else" | End -> "end"
    | For -> "for" | Forward -> "forward" | Function -> "function" | If -> "if"
    | Implementation -> "implementation" | In -> "in" | Interface -> "interface" | Mod -> "mod"
    | Nil -> "nil" | Not -> "not" | Of -> "of" | Or -> "or" | Packed -> "packed"
    | Procedure -> "procedure" | Program -> "program" | Record -> "record" | Repeat -> "repeat"
    | Set -> "set" | Shl -> "shl" | Shr -> "shr" | String -> "string" | Then -> "then"
    | To -> "to" | Type -> "type" | Unit -> "unit" | Until -> "until" | Uses -> "uses"
    | Var -> "var" | While -> "while" | With -> "with" | Xor -> "xor"

  let of_string w = List.find_opt (fun k -> to_string k = w) all
end

(* The symbols, longest first, so that maximal munch is a plain scan of [all]. *)
module Sym = struct
  type t =
    | Becomes | Le | Ge | Ne | Dotdot | Plus | Minus | Star | Slash | Eq | Lt | Gt
    | Lparen | Rparen | Lbrack | Rbrack | Comma | Semi | Colon | Dot | Caret | At

  let all =
    [ Becomes; Le; Ge; Ne; Dotdot; Plus; Minus; Star; Slash; Eq; Lt; Gt; Lparen; Rparen;
      Lbrack; Rbrack; Comma; Semi; Colon; Dot; Caret; At ]

  let to_string = function
    | Becomes -> ":=" | Le -> "<=" | Ge -> ">=" | Ne -> "<>" | Dotdot -> ".." | Plus -> "+"
    | Minus -> "-" | Star -> "*" | Slash -> "/" | Eq -> "=" | Lt -> "<" | Gt -> ">"
    | Lparen -> "(" | Rparen -> ")" | Lbrack -> "[" | Rbrack -> "]" | Comma -> ","
    | Semi -> ";" | Colon -> ":" | Dot -> "." | Caret -> "^" | At -> "@"
end

(* An integer literal's value is [None] when it is above Integer's maximum
   (Python keeps the big number; the semantic analysis then reports it). *)
type tok =
  | IDENT of string        (* lower case *)
  | INT of int64 option
  | REAL of float          (* 1.5, 2e10, 1.0E-3: the nearest double *)
  | STRING of string       (* the decoded text, one byte per character *)
  | DIRECTIVE of string    (* {$R+} -> "R+" *)
  | KEYWORD of Kw.t
  | SYM of Sym.t
  | EOF

type token = { tok : tok; text : string; pos : pos }

let show_token t = if t.tok = EOF then "end of file" else py_repr t.text

(* A character in a message: Python's repr up to U+00FF, U+XXXX above. *)
let show_char c = if c <= 255 then py_repr_cps [ c ] else Printf.sprintf "U+%04X" c

(* ------------------------------------------------------------ numbers *)

let int_max = Int64.max_int

(* Decimal digits to a value, None above Integer's maximum. *)
let dec_value (ds : int list) : int64 option =
  let rec go acc = function
    | [] -> Some acc
    | d :: rest ->
        let d = Int64.of_int (d - 48) in
        if Int64.compare acc (Int64.div (Int64.sub int_max d) 10L) > 0 then None
        else go (Int64.add (Int64.mul acc 10L) d) rest
  in
  go 0L ds

let hex_digit c =
  if c >= 48 && c <= 57 then c - 48
  else if c >= 97 && c <= 102 then c - 87
  else c - 55

let hex_value (ds : int list) : int64 option =
  let rec go acc = function
    | [] -> Some acc
    | d :: rest ->
        if Int64.compare acc (Int64.shift_right int_max 4) > 0 then None
        else go (Int64.add (Int64.shift_left acc 4) (Int64.of_int (hex_digit d))) rest
  in
  go 0L ds

(* A big number in decimal, for "character code N is out of range". *)
let big_decimal (base : int) (ds : int list) : string =
  (* little-endian base-10^4 limbs: multiply by the base and add the digit *)
  let step limbs d =
    let rec go carry = function
      | [] -> if carry = 0 then [] else (carry mod 10000) :: go (carry / 10000) []
      | l :: rest ->
          let x = (l * base) + carry in
          (x mod 10000) :: go (x / 10000) rest
    in
    go (if base = 16 then hex_digit d else d - 48) limbs
  in
  match List.rev (List.fold_left step [ 0 ] ds) with
  | top :: rest -> String.concat "" (string_of_int top :: List.map (Printf.sprintf "%04d") rest)
  | [] -> assert false

(* ------------------------------------------------------------ the lexer *)

type st = { s : int array; mutable i : int; mutable line : int; mutable col : int }

let peek st k =
  let j = st.i + k in
  if j < Array.length st.s then st.s.(j) else -1

let cur_pos st = { line = st.line; col = st.col }

let advance st n =
  for _ = 1 to n do
    if st.i < Array.length st.s then begin
      if st.s.(st.i) = 10 then begin
        st.line <- st.line + 1;
        st.col <- 1
      end
      else st.col <- st.col + 1
    end;
    st.i <- st.i + 1
  done

(* Advance over the characters that satisfy [p]. *)
let rec skip_while st p = if p (peek st 0) then (advance st 1; skip_while st p)

let is_alpha c = (c >= 65 && c <= 90) || (c >= 97 && c <= 122)
let is_digit c = c >= 48 && c <= 57
let is_alnum c = is_alpha c || is_digit c
let is_hex c = is_digit c || (c >= 97 && c <= 102) || (c >= 65 && c <= 70)

let starts_with st (sym : string) =
  let n = String.length sym in
  st.i + n <= Array.length st.s
  && (let rec go k = k = n || (st.s.(st.i + k) = Char.code sym.[k] && go (k + 1)) in
      go 0)

let text st a b = utf8_of_cps st.s a b

let skip_space st =
  let rec go () =
    match peek st 0 with
    | 32 | 9 | 13 | 10 | 12 -> advance st 1; go ()
    | _ -> ()
  in
  go ()

(* Trim the lexer's blanks (skip_space), the same as Python's strip(BLANKS). *)
let strip_ascii (s : string) =
  let is_ws c = c = ' ' || c = '\t' || c = '\n' || c = '\r' || c = '\012' in
  let n = String.length s in
  let rec first i = if i < n && is_ws s.[i] then first (i + 1) else i in
  let i = first 0 in
  let rec last j = if j > i && is_ws s.[j - 1] then last (j - 1) else j in
  String.sub s i (last n - i)

(* Skip a comment; return the directive text if it was one. *)
let comment st : string option =
  let p = cur_pos st in
  let close =
    if peek st 0 = 123 then (advance st 1; "}") else (advance st 2; "*)")
  in
  let body = st.i in
  let rec skip () =
    if not (starts_with st close) then begin
      if st.i >= Array.length st.s then raise (error p "unterminated comment");
      advance st 1;
      skip ()
    end
  in
  skip ();
  let t = text st body st.i in
  advance st (String.length close);
  if String.length t > 0 && t.[0] = '$' then
    Some (strip_ascii (String.sub t 1 (String.length t - 1)))
  else None

(* 'it''s' and #13#10 pieces written next to each other make one string. *)
let string_lit st p : string =
  let out = Buffer.create 16 in
  let add c = Buffer.add_char out (Char.chr (c land 255)) in
  let rec loop () =
    if peek st 0 = 39 then begin
      advance st 1;
      let rec inner () =
        let ch = peek st 0 in
        if ch = -1 || ch = 10 then raise (error p "unterminated string");
        if ch > 255 then
          raise (error p (Printf.sprintf "character %s cannot be in a string (codes 0..255 only)" (show_char ch)));
        advance st 1;
        if ch = 39 then begin
          if peek st 0 = 39 then (advance st 1; add 39; inner ())
        end
        else (add ch; inner ())
      in
      inner ();
      loop ()
    end
    else if peek st 0 = 35 then begin
      advance st 1;
      let d = st.i in
      if peek st 0 = 36 then begin
        advance st 1;
        skip_while st is_hex;
        if d + 1 = st.i then raise (error p "hexadecimal digits expected after '#$'");
        let ds = Array.to_list (Array.sub st.s (d + 1) (st.i - d - 1)) in
        (match hex_value ds with
         | Some v when Int64.compare v 255L <= 0 -> add (Int64.to_int v)
         | _ ->
             raise (error p (Printf.sprintf "character code %s is out of range" (big_decimal 16 ds))))
      end
      else begin
        skip_while st is_digit;
        if d = st.i then raise (error p "character code expected after '#'");
        let ds = Array.to_list (Array.sub st.s d (st.i - d)) in
        match dec_value ds with
        | Some v when Int64.compare v 255L <= 0 -> add (Int64.to_int v)
        | _ -> raise (error p (Printf.sprintf "character code %s is out of range" (big_decimal 10 ds)))
      end;
      loop ()
    end
  in
  loop ();
  if Buffer.length out > 255 then raise (error p "string constant longer than 255 characters");
  Buffer.contents out

let rec next st : token =
  skip_space st;
  let p = cur_pos st in
  let c = peek st 0 in
  if c = 123 || (c = 40 && peek st 1 = 42) then begin
    match comment st with
    | Some d -> { tok = DIRECTIVE d; text = "{$" ^ d ^ "}"; pos = p }
    | None -> next st
  end
  else begin
    let start = st.i in
    if c = -1 then { tok = EOF; text = ""; pos = p }
    else if is_alpha c || c = 95 then begin
      skip_while st (fun c -> is_alnum c || c = 95);
      let t = text st start st.i in
      let low = String.lowercase_ascii t in
      { tok = (match Kw.of_string low with Some k -> KEYWORD k | None -> IDENT low); text = t; pos = p }
    end
    else if is_digit c then begin
      skip_while st is_digit;
      let ds = Array.to_list (Array.sub st.s start (st.i - start)) in
      (* "1..10" must not swallow the first dot: a real has a digit after it *)
      let real = ref false in
      if peek st 0 = 46 && is_digit (peek st 1) then begin
        real := true; advance st 1; skip_while st is_digit
      end;
      let e = peek st 0 in
      if (e = 101 || e = 69)
         && (is_digit (peek st 1) || ((peek st 1 = 43 || peek st 1 = 45) && is_digit (peek st 2))) then begin
        real := true; advance st 2; skip_while st is_digit
      end;
      let t = text st start st.i in
      if !real then begin
        (* strtod rounds correctly, as Python's float() does *)
        let v = float_of_string t in
        if v = Float.infinity then raise (error p "real constant out of range");
        { tok = REAL v; text = t; pos = p }
      end
      else { tok = INT (dec_value ds); text = t; pos = p }
    end
    else if c = 36 then begin
      advance st 1;
      let h = st.i in
      skip_while st is_hex;
      if h = st.i then raise (error p "hexadecimal digits expected after '$'");
      let ds = Array.to_list (Array.sub st.s h (st.i - h)) in
      { tok = INT (hex_value ds); text = text st start st.i; pos = p }
    end
    else if c = 39 || c = 35 then begin
      let v = string_lit st p in
      { tok = STRING v; text = text st start st.i; pos = p }
    end
    else
      match List.find_opt (fun sym -> starts_with st (Sym.to_string sym)) Sym.all with
      | Some sym ->
          let text = Sym.to_string sym in
          advance st (String.length text);
          { tok = SYM sym; text; pos = p }
      | None -> raise (error p ("unexpected character " ^ show_char c))
  end

let lex_cps (s : int array) : token list =
  let st = { s; i = 0; line = 1; col = 1 } in
  let rec go acc =
    let t = next st in
    if t.tok = EOF then List.rev (t :: acc) else go (t :: acc)
  in
  go []

let lex (text : string) : token list = lex_cps (decode_utf8 text)
