(* A small JSON reader and writer, enough for the Quad JSON (Sable/lean/QUAD.md).
   Integers are read as [int64]; other numbers (beyond 64 bits, or with a
   fraction or an exponent) are kept as written.  The writer prints like
   Python's [json.dumps] with its default separators ", " and ": " and
   [ensure_ascii], so that files can be compared with Python's.

   Python counterpart: (Python's json module).
   Book: Sable/doc/03-quad.md; Sable/lean/QUAD.md. *)

type t =
  | Null
  | Bool of bool
  | Int of int64
  | Number of string
  | String of string
  | List of t list
  | Assoc of (string * t) list

exception Error of string

let error fmt = Printf.ksprintf (fun s -> raise (Error s)) fmt

(* Reading: a recursive-descent parser of the JSON text. *)

(* The text being read, and the position of the next character in it; made by [parse],
   advanced by the readers. *)
type reader = {
  text : string;
  mutable pos : int;  (** the index of the next character *)
}

let at_end input = input.pos >= String.length input.text

(* The next character, or NUL at the end of the text. *)
let peek input = if at_end input then '\000' else input.text.[input.pos]

let advance input = input.pos <- input.pos + 1

let is_space = function ' ' | '\t' | '\n' | '\r' -> true | _ -> false
let is_digit = function '0' .. '9' -> true | _ -> false

let rec skip_spaces input =
  if (not (at_end input)) && is_space input.text.[input.pos] then begin
    advance input;
    skip_spaces input
  end

(* Skip spaces, then the character [c]. *)
let expect input c =
  skip_spaces input;
  if peek input <> c then error "expected '%c' at %d" c input.pos;
  advance input

(* The literal [word] (null, true or false), which reads as [value]. *)
let literal input word value =
  let len = String.length word in
  let fits = input.pos + len <= String.length input.text in
  if fits && String.sub input.text input.pos len = word then begin
    input.pos <- input.pos + len;
    value
  end
  else error "bad literal at %d" input.pos

(* Append the UTF-8 encoding of the code point [cp]. *)
let add_utf8 buf cp =
  let byte n = Buffer.add_char buf (Char.chr n) in
  let continuation shift = byte (0x80 lor ((cp lsr shift) land 0x3f)) in
  if cp < 0x80 then byte cp
  else if cp < 0x800 then begin
    byte (0xc0 lor (cp lsr 6));
    continuation 0
  end
  else if cp < 0x10000 then begin
    byte (0xe0 lor (cp lsr 12));
    continuation 6;
    continuation 0
  end
  else begin
    byte (0xf0 lor (cp lsr 18));
    continuation 12;
    continuation 6;
    continuation 0
  end

(* The four hexadecimal digits of a \u escape. *)
let hex4 input =
  if input.pos + 4 > String.length input.text then error "bad \\u escape";
  let v = int_of_string ("0x" ^ String.sub input.text input.pos 4) in
  input.pos <- input.pos + 4;
  v

(* After \u: one code point, or a surrogate pair written as two escapes. *)
let unicode_escape input buf =
  let high = hex4 input in
  let text = input.text in
  let n = String.length text in
  if high >= 0xd800 && high < 0xdc00 && input.pos + 1 < n
     && text.[input.pos] = '\\' && text.[input.pos + 1] = 'u'
  then begin
    input.pos <- input.pos + 2;
    let low = hex4 input in
    add_utf8 buf (0x10000 + ((high - 0xd800) lsl 10) + (low - 0xdc00))
  end
  else add_utf8 buf high

(* The character after a backslash. *)
let escape_sequence input buf =
  let e = peek input in
  advance input;
  match e with
  | '"' -> Buffer.add_char buf '"'
  | '\\' -> Buffer.add_char buf '\\'
  | '/' -> Buffer.add_char buf '/'
  | 'b' -> Buffer.add_char buf '\b'
  | 'f' -> Buffer.add_char buf '\012'
  | 'n' -> Buffer.add_char buf '\n'
  | 'r' -> Buffer.add_char buf '\r'
  | 't' -> Buffer.add_char buf '\t'
  | 'u' -> unicode_escape input buf
  | _ -> error "bad escape at %d" input.pos

(* A string in double quotes, its escapes decoded. *)
let read_string input =
  expect input '"';
  let buf = Buffer.create 16 in
  let rec chars () =
    if at_end input then error "unterminated string";
    let c = input.text.[input.pos] in
    advance input;
    match c with
    | '"' -> ()
    | '\\' ->
        escape_sequence input buf;
        chars ()
    | c ->
        Buffer.add_char buf c;
        chars ()
  in
  chars ();
  Buffer.contents buf

(* A number: an [Int] if it is an integer that fits 64 bits, else its text. *)
let read_number input =
  let start = input.pos in
  let digits () =
    let first = input.pos in
    while (not (at_end input)) && is_digit input.text.[input.pos] do advance input done;
    if input.pos = first then error "bad number at %d" start
  in
  if peek input = '-' then advance input;
  digits ();
  let integer = ref true in
  if peek input = '.' then begin
    integer := false;
    advance input;
    digits ()
  end;
  if peek input = 'e' || peek input = 'E' then begin
    integer := false;
    advance input;
    if peek input = '+' || peek input = '-' then advance input;
    digits ()
  end;
  let text = String.sub input.text start (input.pos - start) in
  match Int64.of_string_opt text with
  | Some v when !integer -> Int v
  | _ -> Number text

let rec read_value input =
  skip_spaces input;
  match peek input with
  | 'n' -> literal input "null" Null
  | 't' -> literal input "true" (Bool true)
  | 'f' -> literal input "false" (Bool false)
  | '"' -> String (read_string input)
  | '[' -> read_list input
  | '{' -> read_object input
  | '-' | '0' .. '9' -> read_number input
  | c -> error "unexpected '%c' at %d" c input.pos

(* [v, ...], from the '['. *)
and read_list input =
  advance input;
  skip_spaces input;
  if peek input = ']' then begin
    advance input;
    List []
  end
  else
    let rec items acc =
      let v = read_value input in
      skip_spaces input;
      match peek input with
      | ',' ->
          advance input;
          items (v :: acc)
      | ']' ->
          advance input;
          List (List.rev (v :: acc))
      | _ -> error "expected ',' or ']' at %d" input.pos
    in
    items []

(* {"key": v, ...}, from the '{'. *)
and read_object input =
  advance input;
  skip_spaces input;
  if peek input = '}' then begin
    advance input;
    Assoc []
  end
  else
    let rec members acc =
      skip_spaces input;
      let key = read_string input in
      expect input ':';
      let v = read_value input in
      skip_spaces input;
      match peek input with
      | ',' ->
          advance input;
          members ((key, v) :: acc)
      | '}' ->
          advance input;
          Assoc (List.rev ((key, v) :: acc))
      | _ -> error "expected ',' or '}' at %d" input.pos
    in
    members []

(* The one value of a JSON text. *)
let parse (s : string) : t =
  let input = { text = s; pos = 0 } in
  let v = read_value input in
  skip_spaces input;
  if input.pos <> String.length s then error "trailing text at %d" input.pos;
  v

(* Writing, as Python's json.dumps writes. *)

(* The code point of the UTF-8 sequence that starts at [i], and its length;
   a byte that starts no complete sequence stands for itself. *)
let decode_utf8 s i =
  let n = String.length s in
  let c = Char.code s.[i] in
  let cont k = Char.code s.[i + k] land 0x3f in
  if c land 0xe0 = 0xc0 && i + 1 < n then (((c land 0x1f) lsl 6) lor cont 1, 2)
  else if c land 0xf0 = 0xe0 && i + 2 < n then
    (((c land 0x0f) lsl 12) lor (cont 1 lsl 6) lor cont 2, 3)
  else if c land 0xf8 = 0xf0 && i + 3 < n then
    (((c land 0x07) lsl 18) lor (cont 1 lsl 12) lor (cont 2 lsl 6) lor cont 3, 4)
  else (c, 1)

(* json.dumps with ensure_ascii: a string in quotes, every non-ASCII
   character as \uXXXX (a surrogate pair past the BMP) *)
let escape b s =
  let u cp = Printf.bprintf b "\\u%04x" cp in
  let rec go i =
    if i < String.length s then begin
      let c = s.[i] in
      let next =
        match c with
        | '"' -> Buffer.add_string b "\\\""; i + 1
        | '\\' -> Buffer.add_string b "\\\\"; i + 1
        | '\n' -> Buffer.add_string b "\\n"; i + 1
        | '\r' -> Buffer.add_string b "\\r"; i + 1
        | '\t' -> Buffer.add_string b "\\t"; i + 1
        | '\b' -> Buffer.add_string b "\\b"; i + 1
        | '\012' -> Buffer.add_string b "\\f"; i + 1
        | c when Char.code c < 0x20 -> u (Char.code c); i + 1
        | c when Char.code c < 0x80 -> Buffer.add_char b c; i + 1
        | _ ->
          let cp, len = decode_utf8 s i in
          if cp >= 0x10000 then begin
            let v = cp - 0x10000 in
            u (0xd800 lor (v lsr 10));
            u (0xdc00 lor (v land 0x3ff))
          end else u cp;
          i + len
      in
      go next
    end
  in
  Buffer.add_char b '"';
  go 0;
  Buffer.add_char b '"'

let rec write b = function
  | Null -> Buffer.add_string b "null"
  | Bool x -> Buffer.add_string b (if x then "true" else "false")
  | Int v -> Buffer.add_string b (Int64.to_string v)
  | Number text -> Buffer.add_string b text
  | String s -> escape b s
  | List l ->
    Buffer.add_char b '[';
    List.iteri (fun k v -> if k > 0 then Buffer.add_string b ", "; write b v) l;
    Buffer.add_char b ']'
  | Assoc l ->
    Buffer.add_char b '{';
    List.iteri
      (fun k (key, v) ->
        if k > 0 then Buffer.add_string b ", ";
        escape b key;
        Buffer.add_string b ": ";
        write b v)
      l;
    Buffer.add_char b '}'

let to_string v = let b = Buffer.create 4096 in write b v; Buffer.contents b

(* Reading values out of a parsed document; a wrong shape raises [Error]. *)

let member k = function
  | Assoc l -> (match List.assoc_opt k l with Some v -> v | None -> error "missing key %s" k)
  | _ -> error "not an object (looking for %s)" k

let member_opt k = function Assoc l -> List.assoc_opt k l | _ -> None
let to_int = function Int v -> Int64.to_int v | _ -> error "expected an integer"
let to_int64 = function
  | Int v -> v
  | Number _ -> error "number out of range"
  | _ -> error "expected an integer"

(* the integer [text] (digits, perhaps after a minus) modulo 2^64 *)
let wrap_integer text =
  let neg = text.[0] = '-' in
  let v = ref 0L in
  let add_digit c = v := Int64.add (Int64.mul !v 10L) (Int64.of_int (Char.code c - 48)) in
  String.iter (fun c -> if c <> '-' then add_digit c) text;
  if neg then Int64.neg !v else !v

(* Python's int(x) of a float, modulo 2^64: toward zero; beyond 2^63 the
   float is an integer, m * 2^e with m of 53 bits *)
let wrap_float text =
  let x = Float.trunc (float_of_string text) in
  if not (Float.is_finite x) then error "cannot convert float infinity to integer"
  else if Float.abs x < 0x1p63 then Int64.of_float x
  else begin
    let m, e = Float.frexp (Float.abs x) in
    let shift = e - 53 in
    let mantissa = Int64.of_float (Float.ldexp m 53) in
    let v = if shift >= 64 then 0L else Int64.shift_left mantissa shift in
    if x < 0. then Int64.neg v else v
  end

let to_wrapped_int64 = function
  | Int v -> v
  | Number text when String.exists (function '.' | 'e' | 'E' -> true | _ -> false) text ->
      wrap_float text
  | Number text -> wrap_integer text
  | _ -> error "expected a number"
let to_string_v = function String s -> s | _ -> error "expected a string"
let to_list = function List l -> l | _ -> error "expected a list"
let to_bool = function Bool b -> b | _ -> error "expected a boolean"
let to_option f = function Null -> None | v -> Some (f v)
