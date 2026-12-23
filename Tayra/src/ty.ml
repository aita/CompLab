type kind = Bitint | Std | Boolean
type t = { width : int; signed : bool; kind : kind }

let max_width = 62
let int = { width = 32; signed = true; kind = Std }
let unsigned = { width = 32; signed = false; kind = Std }
let bool = { width = 1; signed = false; kind = Boolean }
let bitint signed width = { width; signed; kind = Bitint }

let show t =
  match t.kind with
  | Boolean -> "bool"
  | Bitint -> Printf.sprintf "%c%d" (if t.signed then 'i' else 'u') t.width
  | Std when t.width = 32 -> if t.signed then "int" else "unsigned int"
  | Std -> Printf.sprintf "%sint%d_t" (if t.signed then "" else "u") t.width

let of_name s =
  let n = String.length s in
  let w = if n >= 2 then int_of_string_opt (String.sub s 1 (n - 1)) else None in
  match (s, w) with
  | ("int" | "int32_t"), _ -> Some int
  | ("unsigned" | "uint32_t"), _ -> Some unsigned
  | "bool", _ -> Some bool
  | ("int8_t" | "int16_t"), _ -> Some { int with width = int_of_string (String.sub s 3 (n - 5)) }
  | ("uint8_t" | "uint16_t"), _ ->
      Some { unsigned with width = int_of_string (String.sub s 4 (n - 6)) }
  | _, Some w when s.[0] = 'u' && w >= 1 && w <= max_width -> Some (bitint false w)
  | _, Some w when s.[0] = 'i' && w >= 2 && w <= max_width -> Some (bitint true w)
  | _ -> None

let promote t =
  match t.kind with
  | Bitint -> t
  | Std | Boolean -> if t.width < 32 then int else t

(* C23 6.3.1.1: wider types rank higher; a standard type outranks a
   bit-precise type of the same width; bool ranks lowest. *)
let rank t = match t.kind with Boolean -> (0, 0) | Std -> (t.width, 1) | Bitint -> (t.width, 0)

let common a b =
  if a = b then a
  else if a.signed = b.signed then if compare (rank a) (rank b) >= 0 then a else b
  else
    let u, s = if a.signed then (b, a) else (a, b) in
    if compare (rank u) (rank s) >= 0 then u
    else if s.width > u.width then s
    else { s with signed = false }

let range t =
  if t.signed then (-(1 lsl (t.width - 1)), (1 lsl (t.width - 1)) - 1)
  else (0, (1 lsl t.width) - 1)

let fits_value v t = let lo, hi = range t in v >= lo && v <= hi

let fits_type a b =
  let alo, ahi = range a and blo, bhi = range b in
  alo >= blo && ahi <= bhi

let convert t v =
  if t.kind = Boolean then if v <> 0 then 1 else 0
  else
    let m = v land ((1 lsl t.width) - 1) in
    if t.signed && m land (1 lsl (t.width - 1)) <> 0 then m - (1 lsl t.width) else m
