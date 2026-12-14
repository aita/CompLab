(* Positions in the source text, and the one exception every stage raises
   (Sable/sable/source.py). *)

type pos = { line : int; col : int }

let nowhere = { line = 0; col = 0 }

let show_pos p = Printf.sprintf "%d:%d" p.line p.col

(* One or more diagnostics. The front end collects; later stages raise one. *)
exception Compile_error of (pos * string) list

let error pos msg = Compile_error [ (pos, msg) ]

(* Python's [sorted(errors, key=lambda e: (e[0].line, e[0].col))]: stable. *)
let sort_diags ds =
  List.stable_sort
    (fun ((a : pos), _) ((b : pos), _) -> compare (a.line, a.col) (b.line, b.col))
    ds

let format_diags ds =
  String.concat "\n" (List.map (fun (p, m) -> show_pos p ^ ": " ^ m) ds)

(* ------------------------------------------------------------ text *)

(* Python reads a source with [Path.read_text()]: UTF-8, universal newlines.
   We decode into code points so that columns count characters as Python's do.
   A byte that is not valid UTF-8 is taken as the code point of its value. *)
let decode_utf8 (s : string) : int array =
  let n = String.length s in
  let out = ref [] in
  let i = ref 0 in
  let byte k = Char.code s.[k] in
  let cont k = k < n && byte k land 0xC0 = 0x80 in
  while !i < n do
    let c = byte !i in
    if c < 0x80 then (out := c :: !out; incr i)
    else if c land 0xE0 = 0xC0 && cont (!i + 1) && c >= 0xC2 then begin
      out := ((c land 0x1F) lsl 6) lor (byte (!i + 1) land 0x3F) :: !out;
      i := !i + 2
    end
    else if c land 0xF0 = 0xE0 && cont (!i + 1) && cont (!i + 2) then begin
      out := ((c land 0x0F) lsl 12) lor ((byte (!i + 1) land 0x3F) lsl 6)
             lor (byte (!i + 2) land 0x3F) :: !out;
      i := !i + 3
    end
    else if c land 0xF8 = 0xF0 && cont (!i + 1) && cont (!i + 2) && cont (!i + 3) then begin
      out := ((c land 0x07) lsl 18) lor ((byte (!i + 1) land 0x3F) lsl 12)
             lor ((byte (!i + 2) land 0x3F) lsl 6) lor (byte (!i + 3) land 0x3F) :: !out;
      i := !i + 4
    end
    else (out := c :: !out; incr i)
  done;
  (* universal newlines: "\r\n" and "\r" become "\n" *)
  let rec nl acc = function
    | 13 :: 10 :: rest -> nl (10 :: acc) rest
    | 13 :: rest -> nl (10 :: acc) rest
    | c :: rest -> nl (c :: acc) rest
    | [] -> List.rev acc
  in
  Array.of_list (nl [] (List.rev !out))

let encode_utf8 (b : Buffer.t) (c : int) =
  if c < 0x80 then Buffer.add_char b (Char.chr c)
  else if c < 0x800 then begin
    Buffer.add_char b (Char.chr (0xC0 lor (c lsr 6)));
    Buffer.add_char b (Char.chr (0x80 lor (c land 0x3F)))
  end
  else if c < 0x10000 then begin
    Buffer.add_char b (Char.chr (0xE0 lor (c lsr 12)));
    Buffer.add_char b (Char.chr (0x80 lor ((c lsr 6) land 0x3F)));
    Buffer.add_char b (Char.chr (0x80 lor (c land 0x3F)))
  end
  else begin
    Buffer.add_char b (Char.chr (0xF0 lor (c lsr 18)));
    Buffer.add_char b (Char.chr (0x80 lor ((c lsr 12) land 0x3F)));
    Buffer.add_char b (Char.chr (0x80 lor ((c lsr 6) land 0x3F)));
    Buffer.add_char b (Char.chr (0x80 lor (c land 0x3F)))
  end

let utf8_of_cps (a : int array) (i : int) (j : int) : string =
  let b = Buffer.create (j - i) in
  for k = i to j - 1 do encode_utf8 b a.(k) done;
  Buffer.contents b

(* Python's str.isprintable, closely enough for messages. *)
let printable c =
  if c < 0x20 || c = 0x7f then false
  else if c < 0x7f then true
  else if c <= 0xA0 || c = 0xAD then false
  else if c = 0x1680 || (c >= 0x2000 && c <= 0x200F) || (c >= 0x2028 && c <= 0x202F)
          || (c >= 0x205F && c <= 0x206F) || c = 0x3000 || c = 0xFEFF
          || (c >= 0xD800 && c <= 0xDFFF) || (c >= 0xFFF9 && c <= 0xFFFB) then false
  else true

(* Python's repr of a str (given as code points). *)
let py_repr_cps (cs : int list) : string =
  let q = if List.mem 39 cs && not (List.mem 34 cs) then 34 else 39 in
  let b = Buffer.create 16 in
  Buffer.add_char b (Char.chr q);
  List.iter
    (fun c ->
      if c = q || c = 92 then (Buffer.add_char b '\\'; Buffer.add_char b (Char.chr c))
      else if c = 9 then Buffer.add_string b "\\t"
      else if c = 10 then Buffer.add_string b "\\n"
      else if c = 13 then Buffer.add_string b "\\r"
      else if printable c then encode_utf8 b c
      else if c < 0x100 then Buffer.add_string b (Printf.sprintf "\\x%02x" c)
      else if c < 0x10000 then Buffer.add_string b (Printf.sprintf "\\u%04x" c)
      else Buffer.add_string b (Printf.sprintf "\\U%08x" c))
    cs;
  Buffer.add_char b (Char.chr q);
  Buffer.contents b

let py_repr (s : string) : string = py_repr_cps (Array.to_list (decode_utf8 s))
