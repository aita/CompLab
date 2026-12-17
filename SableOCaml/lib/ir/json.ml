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

let parse (s : string) : t =
  let n = String.length s in
  let i = ref 0 in
  let peek () = if !i < n then s.[!i] else '\000' in
  let rec ws () = if !i < n && (match s.[!i] with ' ' | '\t' | '\n' | '\r' -> true | _ -> false) then (incr i; ws ()) in
  let expect c = ws (); if peek () <> c then error "expected '%c' at %d" c !i; incr i in
  let lit w v = if !i + String.length w <= n && String.sub s !i (String.length w) = w then (i := !i + String.length w; v) else error "bad literal at %d" !i in
  let add_utf8 b cp =
    if cp < 0x80 then Buffer.add_char b (Char.chr cp)
    else if cp < 0x800 then (Buffer.add_char b (Char.chr (0xc0 lor (cp lsr 6))); Buffer.add_char b (Char.chr (0x80 lor (cp land 0x3f))))
    else if cp < 0x10000 then (Buffer.add_char b (Char.chr (0xe0 lor (cp lsr 12))); Buffer.add_char b (Char.chr (0x80 lor ((cp lsr 6) land 0x3f))); Buffer.add_char b (Char.chr (0x80 lor (cp land 0x3f))))
    else (Buffer.add_char b (Char.chr (0xf0 lor (cp lsr 18))); Buffer.add_char b (Char.chr (0x80 lor ((cp lsr 12) land 0x3f))); Buffer.add_char b (Char.chr (0x80 lor ((cp lsr 6) land 0x3f))); Buffer.add_char b (Char.chr (0x80 lor (cp land 0x3f))))
  in
  let hex4 () =
    if !i + 4 > n then error "bad \\u escape";
    let v = int_of_string ("0x" ^ String.sub s !i 4) in
    i := !i + 4; v
  in
  let str () =
    expect '"';
    let b = Buffer.create 16 in
    let rec go () =
      if !i >= n then error "unterminated string";
      let c = s.[!i] in
      incr i;
      match c with
      | '"' -> ()
      | '\\' ->
        let e = peek () in
        incr i;
        (match e with
         | '"' -> Buffer.add_char b '"' | '\\' -> Buffer.add_char b '\\' | '/' -> Buffer.add_char b '/'
         | 'b' -> Buffer.add_char b '\b' | 'f' -> Buffer.add_char b '\012' | 'n' -> Buffer.add_char b '\n'
         | 'r' -> Buffer.add_char b '\r' | 't' -> Buffer.add_char b '\t'
         | 'u' ->
           let u = hex4 () in
           if u >= 0xd800 && u < 0xdc00 && !i + 1 < n && s.[!i] = '\\' && s.[!i + 1] = 'u' then begin
             i := !i + 2;
             let l = hex4 () in
             add_utf8 b (0x10000 + ((u - 0xd800) lsl 10) + (l - 0xdc00))
           end else add_utf8 b u
         | _ -> error "bad escape at %d" !i);
        go ()
      | c -> Buffer.add_char b c; go ()
    in
    go ();
    Buffer.contents b
  in
  let rec value () =
    ws ();
    match peek () with
    | 'n' -> lit "null" Null
    | 't' -> lit "true" (Bool true)
    | 'f' -> lit "false" (Bool false)
    | '"' -> String (str ())
    | '[' ->
      incr i; ws ();
      if peek () = ']' then (incr i; List [])
      else
        let rec items acc =
          let v = value () in
          ws ();
          match peek () with
          | ',' -> incr i; items (v :: acc)
          | ']' -> incr i; List (List.rev (v :: acc))
          | _ -> error "expected ',' or ']' at %d" !i
        in
        items []
    | '{' ->
      incr i; ws ();
      if peek () = '}' then (incr i; Assoc [])
      else
        let rec members acc =
          ws ();
          let k = str () in
          expect ':';
          let v = value () in
          ws ();
          match peek () with
          | ',' -> incr i; members ((k, v) :: acc)
          | '}' -> incr i; Assoc (List.rev ((k, v) :: acc))
          | _ -> error "expected ',' or '}' at %d" !i
        in
        members []
    | '-' | '0' .. '9' ->
      let st = !i in
      let digits () =
        let d = !i in
        while !i < n && (match s.[!i] with '0' .. '9' -> true | _ -> false) do incr i done;
        if !i = d then error "bad number at %d" st
      in
      if peek () = '-' then incr i;
      digits ();
      let integer = ref true in
      if peek () = '.' then (integer := false; incr i; digits ());
      if peek () = 'e' || peek () = 'E' then begin
        integer := false;
        incr i;
        if peek () = '+' || peek () = '-' then incr i;
        digits ()
      end;
      let text = String.sub s st (!i - st) in
      (match Int64.of_string_opt text with Some v when !integer -> Int v | _ -> Number text)
    | c -> error "unexpected '%c' at %d" c !i
  in
  let v = value () in
  ws ();
  if !i <> n then error "trailing text at %d" !i;
  v

(* Writing, as Python's json.dumps writes. *)

(* The code point of the UTF-8 sequence that starts at [i], and its length;
   a byte that starts no complete sequence stands for itself. *)
let decode_utf8 s i =
  let n = String.length s in
  let c = Char.code s.[i] in
  let cont k = Char.code s.[i + k] land 0x3f in
  if c land 0xe0 = 0xc0 && i + 1 < n then (((c land 0x1f) lsl 6) lor cont 1, 2)
  else if c land 0xf0 = 0xe0 && i + 2 < n then (((c land 0x0f) lsl 12) lor (cont 1 lsl 6) lor cont 2, 3)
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
    List.iteri (fun k (key, v) -> if k > 0 then Buffer.add_string b ", "; escape b key; Buffer.add_string b ": "; write b v) l;
    Buffer.add_char b '}'

let to_string v = let b = Buffer.create 4096 in write b v; Buffer.contents b

(* Reading values out of a parsed document; a wrong shape raises [Error]. *)

let member k = function
  | Assoc l -> (match List.assoc_opt k l with Some v -> v | None -> error "missing key %s" k)
  | _ -> error "not an object (looking for %s)" k

let member_opt k = function Assoc l -> List.assoc_opt k l | _ -> None
let to_int = function Int v -> Int64.to_int v | _ -> error "expected an integer"
let to_int64 = function Int v -> v | Number _ -> error "number out of range" | _ -> error "expected an integer"

(* the integer [text] (digits, perhaps after a minus) modulo 2^64 *)
let wrap_integer text =
  let neg = text.[0] = '-' in
  let v = ref 0L in
  String.iter (fun c -> if c <> '-' then v := Int64.add (Int64.mul !v 10L) (Int64.of_int (Char.code c - 48))) text;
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
    let v = if shift >= 64 then 0L else Int64.shift_left (Int64.of_float (Float.ldexp m 53)) shift in
    if x < 0. then Int64.neg v else v
  end

let to_wrapped_int64 = function
  | Int v -> v
  | Number text when String.exists (function '.' | 'e' | 'E' -> true | _ -> false) text -> wrap_float text
  | Number text -> wrap_integer text
  | _ -> error "expected a number"
let to_string_v = function String s -> s | _ -> error "expected a string"
let to_list = function List l -> l | _ -> error "expected a list"
let to_bool = function Bool b -> b | _ -> error "expected a boolean"
let to_option f = function Null -> None | v -> Some (f v)
