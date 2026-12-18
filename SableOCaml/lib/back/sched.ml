(* Instruction scheduling (-O; doc/21-backopt.md §18): list scheduling of the
   straight-line runs of the allocated code, with a dependence graph between
   registers (through the colours) and memory, critical-path priority, and the
   latencies of a simple in-order core. A run's new order is kept only if the
   model says it ends sooner. Like Python, nothing checks the scheduled code
   (Lean's sablec re-checks its colouring); the certificate is the allocator's
   (doc/21-backopt.md §19).

   Python counterpart: Sable/sable/sched.py.
   Book: Sable/doc/21-backopt.md §18.
   Algorithm: list scheduling (Muchnick, ch. 17; Cooper and Torczon, ch. 12). *)

open Assem

let load_lat = 3 and mul_lat = 3 and div_lat = 12

let riscv_loads = [ "ld"; "lw"; "lwu"; "lh"; "lhu"; "lb"; "lbu"; "fld" ]
let riscv_stores = [ "sd"; "sw"; "sh"; "sb"; "fsd" ]
let muls = [ "mul"; "mulh"; "mulhu"; "mulhsu"; "mulw"; "madd"; "msub"; "smulh"; "umulh" ]
let divs = [ "div"; "divu"; "rem"; "remu"; "divw"; "remw"; "sdiv"; "udiv" ]
let stops = [ "call"; "jal"; "jalr"; "bl"; "blr"; "ret"; "ecall"; "syscall" ]

(** Python's [str.split()]: the words, split at blanks. *)
let words s =
  let spaced = String.map (fun c -> if c = '\t' || c = '\r' then ' ' else c) s in
  List.filter (fun w -> w <> "") (String.split_on_char ' ' spaced)

let lines asm = List.filter (fun w -> w <> []) (List.map words (String.split_on_char '\n' asm))

let contains s sub =
  let n = String.length s and m = String.length sub in
  let rec go i = i + m <= n && (String.sub s i m = sub || go (i + 1)) in
  go 0

let starts s p = String.length s >= String.length p && String.sub s 0 (String.length p) = p
let ends s p =
  String.length s >= String.length p
  && String.sub s (String.length s - String.length p) (String.length p) = p

(* An instruction no other moves across: a label, a jump, a call. *)
let barrier = function
  | Label _ -> true
  | Move _ -> false
  | Oper { asm; jumps; _ } ->
    jumps <> None || contains asm "__rt_"
    || List.exists (fun w -> List.mem (List.hd w) stops || ends (List.hd w) ":") (lines asm)

(* How an instruction touches memory. *)
type access = No_memory | Load | Store

(** Whether the instruction stores (that wins), loads, or neither. *)
let memory (tg : Target.t) = function
  | Oper { asm; _ } ->
    let ops = List.map List.hd (lines asm) in
    let is_load, is_store =
      match tg.machine with
      | Riscv64 -> ((fun op -> List.mem op riscv_loads), fun op -> List.mem op riscv_stores)
      | Aarch64 | X86_64 -> ((fun op -> starts op "ld"), fun op -> starts op "st")
    in
    if List.exists is_store ops then Store
    else if List.exists is_load ops then Load
    else No_memory
  | _ -> No_memory

let latency tg i =
  match i with
  | Oper { asm; _ } ->
    List.fold_left
      (fun n w ->
        let op = List.hd w in
        max n (if List.mem op muls then mul_lat else if List.mem op divs then div_lat else 1))
      (if memory tg i = Load then load_lat else 1)
      (lines asm)
  | _ -> 1

module IS = Set.Make (Int)

(* The dependences of a run: for each instruction, the later ones that
   depend on it, and the earlier ones it depends on, each with the delay. *)
type edges = (int * int) list array

(* The dependences between the instructions of [run]: j reads what k writes
   (k's latency), or any other conflict of registers or memory (1). *)
let dependences (run : instr array) (tg : Target.t) colour lat : edges * edges =
  let n = Array.length run in
  let reg t = Option.value (Hashtbl.find_opt colour t) ~default:t in
  let regs_of i = (IS.of_list (List.map reg (defs i)), IS.of_list (List.map reg (uses i))) in
  let regs = Array.map regs_of run in
  let mem = Array.map (memory tg) run in
  let slot = Array.map (function Oper { slot; _ } -> slot | _ -> None) run in
  let meets a b = not (IS.is_empty (IS.inter a b)) in
  (* two memory accesses, one a store, conflict unless they are to two
     different spill slots *)
  let memory_conflict k j =
    mem.(k) <> No_memory && mem.(j) <> No_memory
    && (mem.(k) = Store || mem.(j) = Store)
    && not (match (slot.(k), slot.(j)) with Some a, Some b -> a <> b | _ -> false)
  in
  let delay k j =
    let defs_k, uses_k = regs.(k) and defs_j, uses_j = regs.(j) in
    if meets defs_k uses_j then Some lat.(k)
    else if meets defs_k defs_j || meets uses_k defs_j || memory_conflict k j then Some 1
    else None
  in
  let succ = Array.make n [] and pred = Array.make n [] in
  for j = 0 to n - 1 do
    for k = 0 to j - 1 do
      match delay k j with
      | Some e ->
        (* consed, so newest first; reversed below (an append here made
           building the graph cubic) *)
        succ.(k) <- (j, e) :: succ.(k);
        pred.(j) <- (k, e) :: pred.(j)
      | None -> ()
    done
  done;
  (Array.map List.rev succ, Array.map List.rev pred)

(* How many cycles an order takes, in the model. *)
let finish_time order (pred : edges) lat =
  let start = Array.make (Array.length lat) 0 in
  let t = ref 0 and fin = ref 0 in
  List.iter
    (fun j ->
      let s = List.fold_left (fun m (p, e) -> max m (start.(p) + e)) !t pred.(j) in
      start.(j) <- s;
      t := s + 1;
      fin := max !fin (s + lat.(j)))
    order;
  !fin

(* List scheduling: each cycle, the ready instruction of highest priority,
   the longest path to the end of the run. *)
let list_schedule (succ : edges) (pred : edges) lat =
  let n = Array.length lat in
  let prio = Array.make n 0 in
  for j = n - 1 downto 0 do
    prio.(j) <- List.fold_left (fun m (s, e) -> max m (e + prio.(s))) lat.(j) succ.(j)
  done;
  let waiting = Array.map List.length pred and earliest = Array.make n 0 in
  let fin = Array.make n false in
  let order = ref [] and count = ref 0 and cycle = ref 0 in
  while !count < n do
    let free = List.filter (fun j -> (not fin.(j)) && waiting.(j) = 0) (List.init n Fun.id) in
    match List.filter (fun j -> earliest.(j) <= !cycle) free with
    | [] -> cycle := List.fold_left (fun m j -> min m earliest.(j)) max_int free
    | first :: rest ->
      let pick = List.fold_left (fun p j -> if prio.(j) > prio.(p) then j else p) first rest in
      order := pick :: !order;
      incr count;
      fin.(pick) <- true;
      List.iter
        (fun (s, e) ->
          waiting.(s) <- waiting.(s) - 1;
          earliest.(s) <- max earliest.(s) (!cycle + e))
        succ.(pick);
      incr cycle
  done;
  List.rev !order

(** The run in its new order, if the model says it is faster, and how many
    instructions left their places. *)
let schedule_run (run : instr array) (tg : Target.t) colour : instr array * int =
  let n = Array.length run in
  if n < 2 then (run, 0)
  else begin
    let lat = Array.map (latency tg) run in
    let succ, pred = dependences run tg colour lat in
    let order = list_schedule succ pred lat in
    if finish_time order pred lat < finish_time (List.init n Fun.id) pred lat then begin
      let moved =
        List.length (List.filter (fun (p, j) -> p <> j) (List.mapi (fun p j -> (p, j)) order))
      in
      (Array.of_list (List.map (fun j -> run.(j)) order), moved)
    end
    else (run, 0)
  end

(** The scheduled code and the number of instructions that moved. Not on
    x86-64 (out-of-order cores; the measured time was no better). *)
let schedule (code : instr list) (tg : Target.t) colour : instr list * int =
  match tg.machine with
  | X86_64 -> (code, 0)
  | Riscv64 | Aarch64 ->
      let out = ref [] and run = ref [] and moved = ref 0 in
      let flush () =
        let nw, m = schedule_run (Array.of_list (List.rev !run)) tg colour in
        moved := !moved + m;
        out := List.rev_append (Array.to_list nw) !out;
        run := []
      in
      List.iter
        (fun i ->
          if barrier i then begin
            flush ();
            out := i :: !out
          end
          else run := i :: !run)
        code;
      flush ();
      (List.rev !out, !moved)
