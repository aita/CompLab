(* Machine instructions over temps, in the form of Appel's Assem module
   (port of Sable/sable/assem.py).  Temps 0..31 are x0..x31; virtual temps
   start at 32.  In the format, `d0 names the first destination and `s1 the
   second source. *)

let names =
  [| "zero"; "ra"; "sp"; "gp"; "tp"; "t0"; "t1"; "t2"; "s0"; "s1"; "a0"; "a1"; "a2"; "a3"; "a4"; "a5"; "a6"; "a7";
     "s2"; "s3"; "s4"; "s5"; "s6"; "s7"; "s8"; "s9"; "s10"; "s11"; "t3"; "t4"; "t5"; "t6" |]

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
  | Oper of { asm : string; dst : int list; src : int list; jumps : string list option; slot : int option }
      (** [jumps] None: falls through.  A conditional branch lists both targets. *)
  | Move of { asm : string; dst : int; src : int }
  | Label of { asm : string; label : string }

let oper ?jumps ?slot asm dst src = Oper { asm; dst; src; jumps; slot }

let defs = function Oper { dst; _ } -> dst | Move { dst; _ } -> [ dst ] | Label _ -> []
let uses = function Oper { src; _ } -> src | Move { src; _ } -> [ src ] | Label _ -> []

let asm_text = function Oper { asm; _ } | Move { asm; _ } | Label { asm; _ } -> asm

let reg_name ?colour t =
  (* a negative temp (only from hand-written Quad JSON) indexes from the end, as Python's list does *)
  if t < 32 then names.(if t < 0 then Array.length names + t else t)
  else
    match Option.bind colour (fun c -> Hashtbl.find_opt c t) with
    | Some r -> names.(r)
    | None -> "%" ^ string_of_int t

(** Replace `dN and `sN by [reg width t] for the Nth destination or source
    [t]; with [~widths], a suffix .x names another width of the register
    (the regex `([sd])(\d+)(?:\.([a-z]))?). *)
let substitute ?(widths = false) (reg : char option -> int -> string) asm (d : int list) (s : int list) =
  let n = String.length asm in
  let b = Buffer.create (n + 16) in
  let digit c = '0' <= c && c <= '9' in
  let rec digits j = if j < n && digit asm.[j] then digits (j + 1) else j in
  let rec go i =
    if i < n then
      if asm.[i] = '`' && i + 2 < n && (asm.[i + 1] = 'd' || asm.[i + 1] = 's') && digit asm.[i + 2] then begin
        let j = digits (i + 2) in
        let t = List.nth (if asm.[i + 1] = 'd' then d else s) (int_of_string (String.sub asm (i + 2) (j - i - 2))) in
        let width, j =
          if widths && j + 1 < n && asm.[j] = '.' && 'a' <= asm.[j + 1] && asm.[j + 1] <= 'z' then (Some asm.[j + 1], j + 2)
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

let format_instr ?colour i = format_with (fun _ t -> reg_name ?colour t) i
