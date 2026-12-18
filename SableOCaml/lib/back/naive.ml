(* The allocator that does not allocate: every temp lives in the frame: before
   each instruction its virtual sources are loaded into the target's three
   scratch registers, after it its virtual destination is stored back from the
   first.

   Python counterpart: Sable/sable/naive.py.
   Book: Sable/doc/08-regalloc.md. *)

open Sable_ir
open Assem

(* Python numbers spill slots from one counter for the whole process; the
   ids never reach the output, only their order in [f.slots] does. *)
let spill_ids = ref 1_000_000

let new_spill_slot (f : Quad.function_) =
  let s = !spill_ids in
  incr spill_ids;
  Ordered_table.replace f.slots s { Quad.size = 8; align = 8; name = "spill" };
  s

(* The scratch registers and the frame slot of every temp. *)
type frame = {
  tg : Target.t;
  scratch : int array;
  fscratch : int array;  (** for reals *)
  phys : int;
  slots : (int, int) Hashtbl.t;
  f : Quad.function_;
}

let slot fr t =
  match Hashtbl.find_opt fr.slots t with
  | Some s -> s
  | None ->
    let s = new_spill_slot fr.f in
    Hashtbl.replace fr.slots t s;
    s

let real fr t = Hashtbl.mem fr.f.freal t

(* The loads of the virtual sources of an instruction: the k-th integer
   source goes to the k-th scratch register, the k-th real to the k-th
   floating-point one.  The loads (last first) and the new sources. *)
let load_sources fr srcs =
  let (_, _, loads), new_src =
    List.fold_left_map
      (fun (k, kf, loads) t ->
        if t < fr.phys then ((k, kf, loads), t)
        else if real fr t then
          let r = fr.fscratch.(kf) in
          ((k, kf + 1, fr.tg.spill_load r (slot fr t) true :: loads), r)
        else
          let r = fr.scratch.(k) in
          ((k + 1, kf, fr.tg.spill_load r (slot fr t) false :: loads), r))
      (0, 0, []) srcs
  in
  (loads, new_src)

(* Each temp written goes to its slot from the first scratch register of its class. *)
let store_dest fr d =
  if d < fr.phys then None
  else if real fr d then Some (fr.tg.spill_store fr.fscratch.(0) (slot fr d) true)
  else Some (fr.tg.spill_store fr.scratch.(0) (slot fr d) false)

(* An instruction with its virtual temps in scratch registers, with the
   loads before it and the stores after it. *)
let through_scratch fr i =
  let loads, new_src = load_sources fr (uses i) in
  let dst = defs i in
  let in_scratch d =
    if d < fr.phys then d else if real fr d then fr.fscratch.(0) else fr.scratch.(0)
  in
  let new_dst = List.map in_scratch dst in
  let i' =
    match i with
    | Move m -> Move { m with dst = List.hd new_dst; src = List.hd new_src }
    | Oper o -> Oper { o with dst = new_dst; src = new_src }
    | Label _ -> i
  in
  List.rev loads @ (i' :: List.filter_map (store_dest fr) dst)

let allocate ?(target = Riscv64.target) (f : Quad.function_) (code : instr list) : instr list =
  let tg : Target.t = target in
  let fr =
    { tg; scratch = Array.of_list tg.naive_scratch; fscratch = Array.of_list tg.fnaive_scratch;
      phys = Quad.phys f; slots = Hashtbl.create 64; f }
  in
  (* Scratch registers the caller expects back (x86-64's) are saved at entry
     and restored before every return; RISC-V's and AArch64's are caller-saved. *)
  let keep =
    List.filter_map
      (fun r -> if List.mem r tg.callee then Some (r, new_spill_slot f) else None)
      tg.naive_scratch
  in
  let rewrite i =
    match i with
    | Label { label; _ } ->
      let saves =
        if label = f.name then List.map (fun (r, s) -> tg.spill_store r s false) keep else []
      in
      i :: saves
    | Oper _ | Move _ ->
      let restore =
        match i with
        | Oper { asm = "ret"; _ } -> List.map (fun (r, s) -> tg.spill_load r s false) keep
        | _ -> []
      in
      restore @ through_scratch fr i
  in
  List.concat_map rewrite code
