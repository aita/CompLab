(* The peephole optimiser (-O; doc/21-backopt.md §17): moves whose ends share
   a colour are merged away, then a window of one or two instructions slides
   over the allocated code and a table of rules rewrites it. Every rule asks
   the colours, never the temps' numbers, whether two operands are one
   register.

   Python counterpart: Sable/sable/peephole.py.
   Book: Sable/doc/21-backopt.md §17.
   Algorithm: McKeeman, "Peephole optimization" (1965). *)

open Assem

type colour = (int, int) Hashtbl.t

let reg (colour : colour) t = Option.value (Hashtbl.find_opt colour t) ~default:t

(** The temps joined by moves whose ends have one colour become one temp, the
    least of them (Python also keeps copies of rematerialised temps from being
    the name, which is never in the output); the moves go. The certificate is
    the allocator's, from before this pass and the scheduler, and does not
    cover them (doc/21-backopt.md §19). *)
let merge_moves (code : instr list) (colour : colour) : instr list =
  let parent = Hashtbl.create 64 in
  let rec find t = match Hashtbl.find_opt parent t with Some p -> find p | None -> t in
  List.iter
    (function
      | Move { dst; src; _ } when reg colour dst = reg colour src ->
        let a = find dst and b = find src in
        if a <> b then Hashtbl.replace parent (max a b) (min a b)
      | _ -> ())
    code;
  List.filter_map
    (function
      | Move { asm; dst; src } ->
        let d = find dst and s = find src in
        if d <> s then Some (Move { asm; dst = d; src = s }) else None
      | Oper o -> Some (Oper { o with dst = List.map find o.dst; src = List.map find o.src })
      | Label _ as i -> Some i)
    code

(** A decimal integer, perhaps negative, and nothing else. *)
let number s =
  let n = String.length s in
  let start = if n > 0 && s.[0] = '-' then 1 else 0 in
  if start = n then None
  else begin
    let ok = ref true in
    String.iteri (fun i c -> if i >= start && not ('0' <= c && c <= '9') then ok := false) s;
    if !ok then int_of_string_opt s else None
  end

(* The number after [prefix] in [asm], if that is all there is. *)
let after asm prefix =
  let p = String.length prefix in
  if String.length asm >= p && String.sub asm 0 p = prefix then
    number (String.sub asm p (String.length asm - p))
  else None

let fits32 n = -(1 lsl 31) <= n && n < 1 lsl 31

(* What the rules need, built once per routine by [rules_of] and read-only. *)
type rules = {
  target : Target.t;
  colour : colour;  (** the allocation: temp -> register *)
  fixed : int list;  (** the registers never rewritten (fp, zero, sp) *)
  spills : int list;  (** the spill slots of the routine *)
  load : string;  (** the assembly of a spill load (register and slot 0) *)
  store : string;  (** the assembly of a spill store (register and slot 0) *)
}

let plain r ts = List.for_all (fun t -> not (List.mem (reg r.colour t) r.fixed)) ts
(* of the floating-point registers' kind if d is in one: AArch64 spills both kinds with the
   same asm *)
let move r d s =
  let rf = if reg r.colour d >= 32 then r.target.float else r.target.int in
  Move { asm = rf.move_asm; dst = d; src = s }

(* Rules on one instruction. *)

(* An instruction that leaves its source unchanged (add 0, and -1...) becomes a move. *)
let identity r i =
  match i with
  | Oper { asm; dst = [ d ]; src = [ s ]; jumps = None; slot = None } when plain r [ d; s ] ->
    let ok =
      match r.target.machine with
      | Riscv64 ->
        List.mem asm
          [ "addi `d0, `s0, 0"; "ori `d0, `s0, 0"; "xori `d0, `s0, 0"; "slli `d0, `s0, 0";
            "srli `d0, `s0, 0"; "srai `d0, `s0, 0"; "andi `d0, `s0, -1" ]
      | Aarch64 ->
        List.mem asm
          [ "add `d0, `s0, #0"; "sub `d0, `s0, #0"; "lsl `d0, `s0, #0"; "lsr `d0, `s0, #0";
            "asr `d0, `s0, #0" ]
      | X86_64 ->
        List.mem asm
          [ "add `d0, 0"; "sub `d0, 0"; "or `d0, 0"; "xor `d0, 0"; "shl `d0, 0"; "shr `d0, 0";
            "sar `d0, 0"; "and `d0, -1"; "imul `d0, `s0, 1" ]
    in
    if ok then Some (move r d s) else None
  | _ -> None

(* Rules on two neighbouring instructions. *)

(** A spill slot read back right after it is written: the load becomes a move
    from the stored register; the store stays. *)
let reload r x y =
  match (x, y) with
  | ( Oper { asm = xa; src = [ v; xb ]; slot = Some s; _ },
      Oper { asm = ya; dst = [ w ]; src = [ yb ]; slot = Some s'; _ } )
    when xa = r.store && ya = r.load && s = s' && List.mem s r.spills
         && reg r.colour xb = reg r.colour yb ->
    Some (move r w v)
  | _ -> None

let neg = Option.map (fun n -> -n)

(** [n] if the instruction adds the constant [n] to one register into one. *)
let addend r = function
  | Oper { asm; dst = [ _ ]; src = [ _ ]; jumps = None; slot = None } -> (
    match r.target.machine with
    | Riscv64 -> after asm "addi `d0, `s0, "
    | Aarch64 -> (
      match after asm "add `d0, `s0, #" with
      | Some n -> Some n
      | None -> neg (after asm "sub `d0, `s0, #"))
    | X86_64 -> (
      match after asm "add `d0, " with
      | Some n -> Some n
      | None -> neg (after asm "sub `d0, ")))
  | _ -> None

let add_imm r d s n =
  if n = 0 then Some (move r d s)
  else
    match r.target.machine with
    | Riscv64 ->
      if -2048 <= n && n < 2048 then Some (oper (Printf.sprintf "addi `d0, `s0, %d" n) [ d ] [ s ])
      else None
    | Aarch64 ->
      if -4096 < n && n < 4096 then begin
        let asm =
          if n > 0 then Printf.sprintf "add `d0, `s0, #%d" n
          else Printf.sprintf "sub `d0, `s0, #%d" (-n)
        in
        Some (oper asm [ d ] [ s ])
      end
      else None
    | X86_64 -> if fits32 n then Some (oper (Printf.sprintf "add `d0, %d" n) [ d ] [ s ]) else None

(* Two additions of constants to one register become one. *)
let fold r x y _live =
  match (addend r x, addend r y, x, y) with
  | ( Some a, Some b,
      Oper { dst = [ xd ]; src = [ xs ]; _ },
      Oper { dst = [ yd ]; src = [ ys ]; _ } ) ->
    let c = reg r.colour xd in
    if reg r.colour ys <> c || reg r.colour yd <> c || not (plain r [ xd; xs ]) then None
    else add_imm r yd xs (a + b)
  | _ -> None

(* x86-64: a move followed by an addition to its destination becomes a lea. *)
let lea r x y _live =
  match (x, y) with
  | ( Move { dst = d; src = a; _ },
      Oper { asm; dst = [ yd ]; src = ys :: rest; jumps = None; slot = None } )
    when r.target.machine = X86_64 ->
    let c = reg r.colour d in
    if reg r.colour a = c || reg r.colour yd <> c || reg r.colour ys <> c
       || not (plain r [ d; a ]) then None
    else if asm = "add `d0, `s1" && List.length rest = 1 then
      let b = List.hd rest in
      let b = if reg r.colour b = c then a else b in
      if plain r [ b ] then Some (oper "lea `d0, [`s0+`s1]" [ yd ] [ a; b ]) else None
    else if rest <> [] then None
    else
      let n =
        match after asm "add `d0, " with Some n -> Some n | None -> neg (after asm "sub `d0, ")
      in
      begin match n with
      | Some n when n <> 0 && fits32 n ->
        let sign = if n > 0 then "+" else "-" in
        Some (oper (Printf.sprintf "lea `d0, [`s0%s%d]" sign (abs n)) [ yd ] [ a ])
      | _ -> None
      end
  | _ -> None

let index_table =
  [ ("ldr `d0, [`s0, #0]", "ldr `d0, [`s0, `s1]");
    ("ldrb `d0.w, [`s0, #0]", "ldrb `d0.w, [`s0, `s1]");
    ("str `s0, [`s1, #0]", "str `s0, [`s1, `s2]");
    ("strb `s0.w, [`s1, #0]", "strb `s0.w, [`s1, `s2]") ]

let scaled_table =
  [ ("ldr `d0, [`s0, `s1]", "ldr `d0, [`s0, `s1, lsl #3]");
    ("str `s0, [`s1, `s2]", "str `s0, [`s1, `s2, lsl #3]") ]

let rec last = function [ x ] -> x | _ :: t -> last t | [] -> invalid_arg "last"
let rec init = function [ _ ] | [] -> [] | x :: t -> x :: init t

(** [x] computes [p] from [b] and [i] (the shape); [y] loads or stores at the
    address [p] (its last source), and [p] dies there. *)
let address r x y live shape table =
  match (x, y) with
  | ( Oper { asm = xa; dst = [ p ]; src = xs; jumps = None; slot = None },
      Oper { asm = ya; dst = yd; src = ys; jumps = None; slot = None } )
    when r.target.machine = Aarch64 && xa = shape && List.mem_assoc ya table ->
    let c = reg r.colour p in
    if not (plain r (p :: xs)) || reg r.colour (last ys) <> c then None
    else
      let ok =
        match yd with
        | w :: _ -> reg r.colour w = c || not (Liveness.IS.mem p live)
        | [] -> not (Liveness.IS.mem p live || List.exists (fun t -> reg r.colour t = c) (init ys))
      in
      if ok then Some (oper (List.assoc ya table) yd (init ys @ xs)) else None
  | _ -> None

(* AArch64: an address computed by add, then used once, becomes a
   register-offset load or store. *)
let index r x y live =
  match y with
  | Oper { dst; src; _ } when List.length src = if dst <> [] then 1 else 2 ->
    address r x y live "add `d0, `s0, `s1" index_table
  | _ -> None

(* AArch64: the same for an index shifted left by 3, with lsl #3. *)
let scaled r x y live =
  match (x, y) with
  | Oper { dst = [ xd ]; _ }, Oper { dst; src; _ }
    when List.length src = if dst <> [] then 2 else 3 ->
    if reg r.colour (List.nth src (List.length src - 2)) = reg r.colour xd then None
    else address r x y live "lsl `d0, `s0, #3" scaled_table
  | _ -> None

(* The rules' view of the target and the allocation. *)
let rules_of (tg : Target.t) colour spills =
  (* the stack pointer, where it is an ordinary register number *)
  let sp = match tg.machine with Riscv64 -> [ 2 ] | X86_64 -> [ 5 ] | Aarch64 -> [] in
  let asm_of = function Oper { asm; _ } -> asm | _ -> "" in
  { target = tg; colour; fixed = (tg.fp :: Option.to_list tg.zero) @ sp; spills;
    load = asm_of (tg.spill_load 0 0 false); store = asm_of (tg.spill_store 0 0 false) }

(* Join the last two instructions of [out] (last first) as long as a rule
   joins them; [count] counts the rules applied. *)
let rec join_tail r pairs here count out =
  match out with
  | y :: x :: rest when (match (x, y) with Label _, _ | _, Label _ -> false | _ -> true) -> (
    match reload r x y with
    | Some z ->
      incr count;
      join_tail r pairs here count (z :: x :: rest)
    | None -> (
      match List.find_map (fun rule -> rule x y here) pairs with
      | Some z ->
        incr count;
        join_tail r pairs here count (z :: rest)
      | None -> out))
  | _ -> out

(** The rewritten code and the number of rewrites. *)
let peephole (code : instr list) (colour : colour) (tg : Target.t) (spills : int list)
    : instr list * int =
  let code = Array.of_list (merge_moves code colour) in
  let live = if tg.machine = Aarch64 then Liveness.liveness code else [||] in
  let r = rules_of tg colour spills in
  let pairs = [ fold r; lea r; index r; scaled r ] in
  let count = ref 0 in
  (* the output, last first *)
  let out = ref [] in
  Array.iteri
    (fun k i ->
      let i =
        match identity r i with
        | Some y ->
          incr count;
          y
        | None -> i
      in
      let here = if Array.length live > 0 then live.(k) else Liveness.IS.empty in
      out := join_tail r pairs here count (i :: !out))
    code;
  (* the moves the rules made whose ends share a register go too *)
  (merge_moves (List.rev !out) colour, !count)
