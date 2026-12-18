(* Machine instructions over temps, in the form of Appel's Assem module.
   Temps 0..31 are x0..x31; virtual temps start at 32.  In the format, `d0
   names the first destination and `s1 the second source.

   Python counterpart: Sable/sable/assem.py.
   Book: Sable/doc/07-select.md.
   Algorithm: Appel's Assem module (Modern Compiler Implementation, ch. 9). *)

let names =
  [| "zero"; "ra"; "sp"; "gp"; "tp"; "t0"; "t1"; "t2"; "s0"; "s1"; "a0"; "a1"; "a2"; "a3"; "a4";
     "a5"; "a6"; "a7"; "s2"; "s3"; "s4"; "s5"; "s6"; "s7"; "s8"; "s9"; "s10"; "s11"; "t3"; "t4";
     "t5"; "t6" |]

(* The D extension's registers are temps 32..63 in a routine of a module that
   uses reals (Function.fregs): f0..f31, by their ABI names. *)
let fnames =
  [| "ft0"; "ft1"; "ft2"; "ft3"; "ft4"; "ft5"; "ft6"; "ft7"; "fs0"; "fs1"; "fa0"; "fa1"; "fa2";
     "fa3"; "fa4"; "fa5"; "fa6"; "fa7"; "fs2"; "fs3"; "fs4"; "fs5"; "fs6"; "fs7"; "fs8"; "fs9";
     "fs10"; "fs11"; "ft8"; "ft9"; "ft10"; "ft11" |]

let fnum n =
  let rec go i = if fnames.(i) = n then 32 + i else go (i + 1) in
  go 0

let fargs = List.init 8 (fun i -> fnum (Printf.sprintf "fa%d" i))
let ftemps = List.init 12 (fun i -> fnum (Printf.sprintf "ft%d" i))
let fcallee = List.init 12 (fun i -> fnum (Printf.sprintf "fs%d" i))

let num n =
  let rec go i = if names.(i) = n then i else go (i + 1) in
  go 0

let zero = 0 and ra = 1 and sp = 2 and fp = 8 and t2 = 7 and t6 = 31
let args = List.init 8 (fun i -> num (Printf.sprintf "a%d" i))
let temps = List.init 6 (fun i -> num (Printf.sprintf "t%d" i))  (* t0..t5 (t6 is reserved) *)
let callee = num "s1" :: List.init 10 (fun i -> num (Printf.sprintf "s%d" (i + 2)))  (* s1..s11 *)
let caller = temps @ args
let allocatable = temps @ List.rev args @ callee

(** The first [k] colours: a0..a7 always, then t0.., then s1.. *)
let colours k =
  if k >= List.length allocatable then allocatable
  else if k < 9 then invalid_arg "K must be at least 9: a0..a7 are needed for every call"
  else
    let rest = List.filteri (fun i _ -> i < k - 8) (temps @ callee) in
    List.filter (fun r -> List.mem r args || List.mem r rest) allocatable

type instr =
  | Oper of {
      asm : string;
      dst : int list;
      src : int list;
      jumps : string list option;
      slot : int option;
    }
      (** [jumps] None: falls through.  A conditional branch lists both targets. *)
  | Move of { asm : string; dst : int; src : int }
  | Label of { asm : string; label : string }

let oper ?jumps ?slot asm dst src = Oper { asm; dst; src; jumps; slot }

let defs = function Oper { dst; _ } -> dst | Move { dst; _ } -> [ dst ] | Label _ -> []
let uses = function Oper { src; _ } -> src | Move { src; _ } -> [ src ] | Label _ -> []

let asm_text = function Oper { asm; _ } | Move { asm; _ } | Label { asm; _ } -> asm

(* Temps below [phys] are registers (64: the routine has the D extension's too). *)
let reg_name ?colour ?(phys = 32) t =
  let name r =
    if r < 32 then names.(if r < 0 then Array.length names + r else r) else fnames.(r - 32)
  in
  (* a negative temp (only from hand-written Quad JSON) indexes from the end, as Python's list
     does *)
  if t < phys then name t
  else
    match Option.bind colour (fun c -> Hashtbl.find_opt c t) with
    | Some r -> name r
    | None -> "%" ^ string_of_int t

(** Replace `dN and `sN by [reg width t] for the Nth destination or source
    [t]; with [~widths], a suffix .x names another width of the register
    (the regex `([sd])(\d+)(?:\.([a-z]))?). *)
let substitute ?(widths = false) (reg : char option -> int -> string) asm (d : int list)
    (s : int list) =
  let n = String.length asm in
  let b = Buffer.create (n + 16) in
  let digit c = '0' <= c && c <= '9' in
  let rec digits j = if j < n && digit asm.[j] then digits (j + 1) else j in
  let rec go i =
    if i < n then
      if asm.[i] = '`' && i + 2 < n && (asm.[i + 1] = 'd' || asm.[i + 1] = 's') && digit asm.[i + 2]
      then begin
        let j = digits (i + 2) in
        let k = int_of_string (String.sub asm (i + 2) (j - i - 2)) in
        let t = List.nth (if asm.[i + 1] = 'd' then d else s) k in
        let width, j =
          if widths && j + 1 < n && asm.[j] = '.' && 'a' <= asm.[j + 1] && asm.[j + 1] <= 'z' then
            (Some asm.[j + 1], j + 2)
          else (None, j)
        in
        Buffer.add_string b (reg width t);
        go j
      end else begin
        Buffer.add_char b asm.[i];
        go (i + 1)
      end
  in
  go 0;
  Buffer.contents b

(** An instruction as text, with [reg] naming the registers. *)
let format_with ?widths reg i =
  match i with
  | Label { label; _ } -> label ^ ":"
  | _ -> "    " ^ substitute ?widths reg (asm_text i) (defs i) (uses i)

let format_instr ?colour ?phys i = format_with (fun _ t -> reg_name ?colour ?phys t) i
