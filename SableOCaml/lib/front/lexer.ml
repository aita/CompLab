(* The lexer: characters to tokens.

   Python counterpart: Sable/sable/lexer.py.
   Book: Sable/doc/01-syntax.md.
   Algorithm: a hand-written scanner (Appel, ch. 2).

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

(* Character codes, so that the code below can compare code points by name. *)
let code = Char.code
let newline = code '\n'
let quote = code '\''
let hash = code '#'
let dollar = code '$'
let underscore = code '_'
let left_brace = code '{'
let left_paren = code '('
let star = code '*'
let dot = code '.'
let plus = code '+'
let minus = code '-'
let lower_e = code 'e'
let upper_e = code 'E'

(* Integer literals: values that may be too big for Integer. *)

let int_max = Int64.max_int

(* Decimal digits to a value, None above Integer's maximum. *)
let dec_value (ds : int list) : int64 option =
  let rec go acc = function
    | [] -> Some acc
    | d :: rest ->
        let d = Int64.of_int (d - code '0') in
        (* stop before acc * 10 + d would pass the maximum *)
        if Int64.compare acc (Int64.div (Int64.sub int_max d) 10L) > 0 then None
        else go (Int64.add (Int64.mul acc 10L) d) rest
  in
  go 0L ds

(* The value of a hexadecimal digit (either case). *)
let hex_digit c =
  if c >= code '0' && c <= code '9' then c - code '0'
  else if c >= code 'a' && c <= code 'f' then c - code 'a' + 10
  else c - code 'A' + 10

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
    go (if base = 16 then hex_digit d else d - code '0') limbs
  in
  match List.rev (List.fold_left step [ 0 ] ds) with
  | top :: rest -> String.concat "" (string_of_int top :: List.map (Printf.sprintf "%04d") rest)
  | [] -> assert false

(* The lexer proper: a cursor over the code points of the text. *)

(* Made by [lex_cps] for one text; [index], [line] and [col] move as tokens
   are read. *)
type cursor = {
  points : int array;    (* the text, as code points *)
  mutable index : int;   (* the index of the next code point *)
  mutable line : int;    (* its position, for messages *)
  mutable col : int;
}

let peek cur k =
  let j = cur.index + k in
  if j < Array.length cur.points then cur.points.(j) else -1

let cur_pos cur = { line = cur.line; col = cur.col }

let advance cur n =
  for _ = 1 to n do
    if cur.index < Array.length cur.points then begin
      if cur.points.(cur.index) = newline then begin
        cur.line <- cur.line + 1;
        cur.col <- 1
      end
      else cur.col <- cur.col + 1
    end;
    cur.index <- cur.index + 1
  done

(* Advance over the characters that satisfy [pred]. *)
let rec skip_while cur pred =
  if pred (peek cur 0) then begin
    advance cur 1;
    skip_while cur pred
  end

let is_alpha c = (c >= code 'A' && c <= code 'Z') || (c >= code 'a' && c <= code 'z')
let is_digit c = c >= code '0' && c <= code '9'
let is_alnum c = is_alpha c || is_digit c
let is_hex c = is_digit c || (c >= code 'a' && c <= code 'f') || (c >= code 'A' && c <= code 'F')
let is_ident_start c = is_alpha c || c = underscore
let is_ident_char c = is_alnum c || c = underscore

(* The blanks between tokens: space, tab, CR, LF and form feed. *)
let is_blank c = c = code ' ' || c = code '\t' || c = code '\r' || c = newline || c = code '\012'

let starts_with cur (sym : string) =
  let n = String.length sym in
  cur.index + n <= Array.length cur.points
  &&
  let rec from k = k = n || (cur.points.(cur.index + k) = Char.code sym.[k] && from (k + 1)) in
  from 0

let text cur a b = utf8_of_cps cur.points a b

let skip_space cur = skip_while cur is_blank

(* Trim the lexer's blanks (skip_space), the same as Python's strip(BLANKS). *)
let strip_ascii (s : string) =
  let is_ws c = c = ' ' || c = '\t' || c = '\n' || c = '\r' || c = '\012' in
  let n = String.length s in
  let rec first i = if i < n && is_ws s.[i] then first (i + 1) else i in
  let i = first 0 in
  let rec last j = if j > i && is_ws s.[j - 1] then last (j - 1) else j in
  String.sub s i (last n - i)

(* Skip a comment; return the directive text if it was one. *)
let comment cur : string option =
  let pos = cur_pos cur in
  let close = if peek cur 0 = left_brace then "}" else "*)" in
  advance cur (if close = "}" then 1 else 2);

  (* the comment's text runs up to the first closing delimiter *)
  let body = cur.index in
  let rec skip () =
    if not (starts_with cur close) then begin
      if cur.index >= Array.length cur.points then raise (error pos "unterminated comment");
      advance cur 1;
      skip ()
    end
  in
  skip ();
  let t = text cur body cur.index in
  advance cur (String.length close);

  (* "{$R+}" is a directive *)
  if String.length t > 0 && t.[0] = '$' then
    Some (strip_ascii (String.sub t 1 (String.length t - 1)))
  else None

let code_out_of_range pos base digits =
  error pos (Printf.sprintf "character code %s is out of range" (big_decimal base digits))

(* The character a code written after '#' stands for: "#65" or "#$41". *)
let char_code cur pos : int =
  advance cur 1;
  let start = cur.index in
  if peek cur 0 = dollar then begin
    advance cur 1;
    skip_while cur is_hex;
    if start + 1 = cur.index then raise (error pos "hexadecimal digits expected after '#$'");
    let digits = Array.to_list (Array.sub cur.points (start + 1) (cur.index - start - 1)) in
    match hex_value digits with
    | Some v when Int64.compare v 255L <= 0 -> Int64.to_int v
    | _ -> raise (code_out_of_range pos 16 digits)
  end
  else begin
    skip_while cur is_digit;
    if start = cur.index then raise (error pos "character code expected after '#'");
    let digits = Array.to_list (Array.sub cur.points start (cur.index - start)) in
    match dec_value digits with
    | Some v when Int64.compare v 255L <= 0 -> Int64.to_int v
    | _ -> raise (code_out_of_range pos 10 digits)
  end

(* 'it''s' and #13#10 pieces written next to each other make one string. *)
let string_lit cur pos : string =
  let out = Buffer.create 16 in
  let add c = Buffer.add_char out (Char.chr (c land 255)) in

  (* The rest of a quoted piece, after its opening quote: '' is one quote. *)
  let rec quoted () =
    let ch = peek cur 0 in
    if ch = -1 || ch = newline then raise (error pos "unterminated string");
    if ch > 255 then begin
      let what = "cannot be in a string (codes 0..255 only)" in
      raise (error pos (Printf.sprintf "character %s %s" (show_char ch) what))
    end;
    advance cur 1;
    if ch = quote then begin
      if peek cur 0 = quote then begin
        advance cur 1;
        add quote;
        quoted ()
      end
    end
    else begin
      add ch;
      quoted ()
    end
  in

  let rec pieces () =
    if peek cur 0 = quote then begin
      advance cur 1;
      quoted ();
      pieces ()
    end
    else if peek cur 0 = hash then begin
      add (char_code cur pos);
      pieces ()
    end
  in
  pieces ();

  if Buffer.length out > 255 then raise (error pos "string constant longer than 255 characters");
  Buffer.contents out

(* A number: an integer, or a real with a fraction or an exponent (or both). *)
let number cur pos start =
  skip_while cur is_digit;
  let digits = Array.to_list (Array.sub cur.points start (cur.index - start)) in

  (* "1..10" must not swallow the first dot: a real has a digit after it *)
  let real = ref false in
  if peek cur 0 = dot && is_digit (peek cur 1) then begin
    real := true;
    advance cur 1;
    skip_while cur is_digit
  end;

  (* an exponent: e or E, an optional sign, digits *)
  let e = peek cur 0 in
  let sign = peek cur 1 = plus || peek cur 1 = minus in
  let signed_digits = is_digit (peek cur 1) || (sign && is_digit (peek cur 2)) in
  if (e = lower_e || e = upper_e) && signed_digits then begin
    real := true;
    advance cur 2;
    skip_while cur is_digit
  end;

  let t = text cur start cur.index in
  if !real then begin
    (* strtod rounds correctly, as Python's float() does *)
    let v = float_of_string t in
    if v = Float.infinity then raise (error pos "real constant out of range");
    { tok = REAL v; text = t; pos }
  end
  else { tok = INT (dec_value digits); text = t; pos }

(* The next token, after blanks and comments. *)
let rec next cur : token =
  skip_space cur;
  let pos = cur_pos cur in
  let c = peek cur 0 in
  let start = cur.index in
  let token tok = { tok; text = text cur start cur.index; pos } in

  if c = left_brace || (c = left_paren && peek cur 1 = star) then begin
    match comment cur with
    | Some d -> { tok = DIRECTIVE d; text = "{$" ^ d ^ "}"; pos }
    | None -> next cur
  end
  else if c = -1 then { tok = EOF; text = ""; pos }
  else if is_ident_start c then begin
    skip_while cur is_ident_char;
    let t = text cur start cur.index in
    let low = String.lowercase_ascii t in
    let tok = match Kw.of_string low with Some k -> KEYWORD k | None -> IDENT low in
    { tok; text = t; pos }
  end
  else if is_digit c then number cur pos start
  else if c = dollar then begin
    (* $FF: a hexadecimal integer *)
    advance cur 1;
    let h = cur.index in
    skip_while cur is_hex;
    if h = cur.index then raise (error pos "hexadecimal digits expected after '$'");
    let digits = Array.to_list (Array.sub cur.points h (cur.index - h)) in
    token (INT (hex_value digits))
  end
  else if c = quote || c = hash then begin
    let v = string_lit cur pos in
    token (STRING v)
  end
  else
    (* a symbol: the longest that matches *)
    match List.find_opt (fun sym -> starts_with cur (Sym.to_string sym)) Sym.all with
    | Some sym ->
        let text = Sym.to_string sym in
        advance cur (String.length text);
        { tok = SYM sym; text; pos }
    | None -> raise (error pos ("unexpected character " ^ show_char c))

let lex_cps (s : int array) : token list =
  let cur = { points = s; index = 0; line = 1; col = 1 } in
  let rec go acc =
    let t = next cur in
    if t.tok = EOF then List.rev (t :: acc) else go (t :: acc)
  in
  go []

let lex (text : string) : token list = lex_cps (decode_utf8 text)
