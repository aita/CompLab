(* What the AArch64 and x86-64 encoders give the assembler (Twopass): an
   instruction's bytes and the references to symbols in it.

   Python counterpart: Sable/sable/asm/twopass.py (its Insn).
   Book: Sable/doc/18-targets.md. *)

(* A reference to a symbol from inside an instruction: the linker fills it in. *)
type fixup = { foff : int; fkind : Assembler.kind; fsym : string; faddend : int }

type code = { data : string; fixups : fixup list }

(* An instruction, its operands parsed and its form chosen. [target] is the
   label of a jump whose size depends on how far the label is (x86-64). *)
type t = { target : string option; size : bool -> int; encode : bool -> code }

(* An error in an instruction: the assembler adds the line. *)
exception Bad of string

let fail fmt = Printf.ksprintf (fun m -> raise (Bad m)) fmt

(* Immediates of any size, as the assembler reads them. *)

(* A number literal as Python's int(s, 0) reads it: its sign and magnitude,
   which may not fit in 64 bits ([huge]). *)
type imm = { neg : bool; mag : Int64.t; huge : bool; lit : string (* as written *) }

let is_digit c = c >= '0' && c <= '9'
let is_hex c = is_digit c || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')

(* [+-]?(0x[0-9a-fA-F]+|\d+) *)
let is_number s =
  let n = String.length s in
  let i = if n > 0 && (s.[0] = '+' || s.[0] = '-') then 1 else 0 in
  if n - i > 2 && s.[i] = '0' && s.[i + 1] = 'x' then
    String.for_all is_hex (String.sub s (i + 2) (n - i - 2))
  else n - i >= 1 && String.for_all is_digit (String.sub s i (n - i))

let parse_imm s =
  let n = String.length s in
  let neg = s.[0] = '-' in
  let i = if s.[0] = '+' || s.[0] = '-' then 1 else 0 in
  let hex = n - i > 2 && s.[i + 1] = 'x' in
  let digits = String.sub s (if hex then i + 2 else i) (n - (if hex then i + 2 else i)) in
  if (not hex) && String.length digits > 1 && digits.[0] = '0'
     && String.exists (fun c -> c <> '0') digits then
    fail "invalid literal for int() with base 0: '%s'" s;
  let base = if hex then 16L else 10L in
  let mag, huge =
    String.fold_left (fun (v, huge) c ->
        let d =
          Int64.of_int
            (if is_digit c then Char.code c - 48 else Char.code (Char.lowercase_ascii c) - 87)
        in
        (* v * base + d overflows 64 bits (unsigned)? *)
        let over = Int64.unsigned_compare v (Int64.unsigned_div (Int64.sub (-1L) d) base) > 0 in
        (Int64.add (Int64.mul v base) d, huge || over))
      (0L, false) digits
  in
  { neg; mag; huge; lit = s }

(* its 64 bits, two's complement (what Python's v & (2**64 - 1) leaves) *)
let bits i = if i.neg then Int64.neg i.mag else i.mag

let is_zero i = (not i.huge) && i.mag = 0L

(* -(2**(n-1)) <= v < 2**n, for n <= 63 *)
let between i n =
  (not i.huge)
  && (if i.neg && not (is_zero i) then
        Int64.unsigned_compare i.mag (Int64.shift_left 1L (n - 1)) <= 0
      else Int64.unsigned_compare i.mag (Int64.shift_left 1L n) < 0)

(* -(2**63) <= v < 2**64 *)
let in64 i =
  (not i.huge) && ((not i.neg) || is_zero i || Int64.unsigned_compare i.mag Int64.min_int <= 0)

(* the value as an OCaml int, if it is one (63 bits) *)
let to_int i =
  if i.huge || Int64.unsigned_compare i.mag 0x3FFF_FFFF_FFFF_FFFFL > 0 then None
  else Some (Int64.to_int (bits i))

(* The digits of a literal in another base, most significant first: Python's
   str() (base 10) and format(v, "#x") (base 16) of a number of any size. *)
let digits_in base i =
  let src =
    if i.lit.[0] = '+' || i.lit.[0] = '-' then String.sub i.lit 1 (String.length i.lit - 1)
    else i.lit
  in
  let from, ds =
    if String.length src > 2 && src.[1] = 'x' then (16, String.sub src 2 (String.length src - 2))
    else (10, src)
  in
  (* little-endian digits in [base]: limbs * from + d *)
  let mul_add limbs d =
    let rec go carry = function
      | [] -> if carry = 0 then [] else (carry mod base) :: go (carry / base) []
      | l :: rest -> let x = (l * from) + carry in (x mod base) :: go (x / base) rest in
    go d limbs in
  let v c = if is_digit c then Char.code c - 48 else Char.code (Char.lowercase_ascii c) - 87 in
  match List.rev (String.fold_left (fun limbs c -> mul_add limbs (v c)) [] ds) with
  | [] -> "0"
  | top -> String.concat "" (List.map (fun d -> String.make 1 "0123456789abcdef".[d]) top)

let sign i = if i.neg && not (is_zero i) then "-" else ""

(* Python's str of the value, for messages *)
let show i = sign i ^ digits_in 10 i

(* Python's format(v, "#x") *)
let show_hex i = sign i ^ "0x" ^ digits_in 16 i
