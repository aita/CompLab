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

let reg_name ?colour t =
  if t < 32 then names.(t)
  else
    match colour with
    | Some c when Hashtbl.mem c t -> names.(Hashtbl.find c t)
    | _ -> "%" ^ string_of_int t

(** Replace `dN and `sN by register names. *)
let substitute asm (d : int list) (s : int list) (name : int -> string) =
  let b = Buffer.create (String.length asm + 16) in
  let n = String.length asm in
  let i = ref 0 in
  while !i < n do
    let c = asm.[!i] in
    if c = '`' && !i + 2 < n + 1 && !i + 1 < n && (asm.[!i + 1] = 'd' || asm.[!i + 1] = 's')
       && !i + 2 < n && asm.[!i + 2] >= '0' && asm.[!i + 2] <= '9' then begin
      let j = ref (!i + 2) in
      while !j < n && asm.[!j] >= '0' && asm.[!j] <= '9' do incr j done;
      let k = int_of_string (String.sub asm (!i + 2) (!j - !i - 2)) in
      let lst = if asm.[!i + 1] = 'd' then d else s in
      Buffer.add_string b (name (List.nth lst k));
      i := !j
    end else begin
      Buffer.add_char b c;
      incr i
    end
  done;
  Buffer.contents b

let format_instr ?colour i =
  match i with
  | Label { label; _ } -> label ^ ":"
  | _ -> "    " ^ substitute (match i with Oper o -> o.asm | Move m -> m.asm | Label l -> l.asm) (defs i) (uses i)
             (fun t -> reg_name ?colour t)
