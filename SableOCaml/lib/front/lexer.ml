(* The lexer: characters to tokens (Sable/sable/lexer.py).

   Identifiers and reserved words are case-insensitive, so both are folded to
   lower case here and the original spelling is kept for messages. A comment
   that starts with "{$" is a compiler directive and becomes a token of its
   own; the parser consumes directives wherever they appear.

   The text is read as code points (Source.decode_utf8), so a column is a
   character as in Python. Letters and digits are the ASCII ones. *)

open Source

(* An integer literal's value; [None] when it is above Integer's maximum
   (Python keeps the big number; the semantic analysis then reports it). *)
type tok =
  | IDENT of string        (* lower case *)
  | INT of int64 option
  | STRING of string       (* the decoded text, one byte per character *)
  | DIRECTIVE of string    (* {$R+} -> "R+" *)
  | KEYWORD of string      (* lower case *)
  | SYM of string
  | EOF

type token = { tok : tok; text : string; pos : pos }

let keywords =
  [ "and"; "array"; "begin"; "case"; "const"; "div"; "do"; "downto"; "else"; "end";
    "for"; "forward"; "function"; "if"; "implementation"; "in"; "interface"; "mod";
    "nil"; "not"; "of"; "or"; "packed"; "procedure"; "program"; "record"; "repeat";
    "set"; "shl"; "shr"; "string"; "then"; "to"; "type"; "unit"; "until"; "uses";
    "var"; "while"; "with"; "xor" ]

let is_keyword w = List.mem w keywords

(* Longest first, so that maximal munch is a plain scan of this list. *)
let symbols =
  [ ":="; "<="; ">="; "<>"; ".."; "+"; "-"; "*"; "/"; "="; "<"; ">"; "("; ")";
    "["; "]"; ","; ";"; ":"; "."; "^"; "@" ]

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
  (* little-endian base-10^4 limbs *)
  let limbs = ref [| 0 |] in
  List.iter
    (fun d ->
      let v = if base = 16 then hex_digit d else d - 48 in
      let carry = ref v in
      let a = Array.copy !limbs in
      for k = 0 to Array.length a - 1 do
        let x = (a.(k) * base) + !carry in
        a.(k) <- x mod 10000;
        carry := x / 10000
      done;
      let extra = ref [] in
      while !carry > 0 do
        extra := (!carry mod 10000) :: !extra;
        carry := !carry / 10000
      done;
      limbs := Array.append a (Array.of_list (List.rev !extra)))
    ds;
  let a = !limbs in
  let n = Array.length a in
  let b = Buffer.create 16 in
  Buffer.add_string b (string_of_int a.(n - 1));
  for k = n - 2 downto 0 do Buffer.add_string b (Printf.sprintf "%04d" a.(k)) done;
  Buffer.contents b

(* ------------------------------------------------------------ the lexer *)

type st = { s : int array; mutable i : int; mutable line : int; mutable col : int }

let peek st k =
  let j = st.i + k in
  if j < Array.length st.s then st.s.(j) else -1

let cur_pos st = { line = st.line; col = st.col }

let advance st n =
  for _ = 1 to n do
    if st.i < Array.length st.s then begin
      if st.s.(st.i) = 10 then (st.line <- st.line + 1; st.col <- 1)
      else st.col <- st.col + 1
    end;
    st.i <- st.i + 1
  done

let is_alpha c = (c >= 65 && c <= 90) || (c >= 97 && c <= 122)
let is_digit c = c >= 48 && c <= 57
let is_alnum c = is_alpha c || is_digit c
let is_hex c = is_digit c || (c >= 97 && c <= 102) || (c >= 65 && c <= 70)

let starts_with st (sym : string) =
  let n = String.length sym in
  let ok = ref (st.i + n <= Array.length st.s) in
  let k = ref 0 in
  while !ok && !k < n do
    if st.s.(st.i + !k) <> Char.code sym.[!k] then ok := false;
    incr k
  done;
  !ok

let text st a b = utf8_of_cps st.s a b

let skip_space st =
  let rec go () =
    match peek st 0 with
    | 32 | 9 | 13 | 10 | 12 -> advance st 1; go ()
    | _ -> ()
  in
  go ()

let strip_ascii (s : string) =
  let is_ws c = c = ' ' || c = '\t' || c = '\n' || c = '\r' || c = '\012' || c = '\011' in
  let n = String.length s in
  let i = ref 0 and j = ref n in
  while !i < n && is_ws s.[!i] do incr i done;
  while !j > !i && is_ws s.[!j - 1] do decr j done;
  String.sub s !i (!j - !i)

(* Skip a comment; return the directive text if it was one. *)
let comment st : string option =
  let p = cur_pos st in
  let close =
    if peek st 0 = 123 then (advance st 1; "}") else (advance st 2; "*)")
  in
  let body = st.i in
  while not (starts_with st close) do
    if st.i >= Array.length st.s then raise (error p "unterminated comment");
    advance st 1
  done;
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
        while is_hex (peek st 0) do advance st 1 done;
        if d + 1 = st.i then raise (error p "hexadecimal digits expected after '#$'");
        let ds = Array.to_list (Array.sub st.s (d + 1) (st.i - d - 1)) in
        (match hex_value ds with
         | Some v when Int64.compare v 255L <= 0 -> add (Int64.to_int v)
         | _ ->
             raise (error p (Printf.sprintf "character code %s is out of range" (big_decimal 16 ds))))
      end
      else begin
        while is_digit (peek st 0) do advance st 1 done;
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
      while is_alnum (peek st 0) || peek st 0 = 95 do advance st 1 done;
      let t = text st start st.i in
      let low = String.lowercase_ascii t in
      { tok = (if is_keyword low then KEYWORD low else IDENT low); text = t; pos = p }
    end
    else if is_digit c then begin
      while is_digit (peek st 0) do advance st 1 done;
      let ds = Array.to_list (Array.sub st.s start (st.i - start)) in
      { tok = INT (dec_value ds); text = text st start st.i; pos = p }
    end
    else if c = 36 then begin
      advance st 1;
      let h = st.i in
      while is_hex (peek st 0) do advance st 1 done;
      if h = st.i then raise (error p "hexadecimal digits expected after '$'");
      let ds = Array.to_list (Array.sub st.s h (st.i - h)) in
      { tok = INT (hex_value ds); text = text st start st.i; pos = p }
    end
    else if c = 39 || c = 35 then begin
      let v = string_lit st p in
      { tok = STRING v; text = text st start st.i; pos = p }
    end
    else
      match List.find_opt (starts_with st) symbols with
      | Some sym -> advance st (String.length sym); { tok = SYM sym; text = sym; pos = p }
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
