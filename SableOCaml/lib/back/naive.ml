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

let allocate ?(target = Riscv64.target) (f : Quad.function_) (code : instr list) : instr list =
  let tg : Target.t = target in
  let slots = Hashtbl.create 64 in
  let slot t =
    match Hashtbl.find_opt slots t with
    | Some s -> s
    | None ->
      let s = new_spill_slot f in
      Hashtbl.replace slots t s;
      s
  in
  let scratch = Array.of_list tg.naive_scratch in
  let fscratch = Array.of_list tg.fnaive_scratch in
  let phys = Quad.phys f in
  let real t = Hashtbl.mem f.freal t in
  (* Scratch registers the caller expects back (x86-64's) are saved at entry
     and restored before every return; RISC-V's and AArch64's are caller-saved. *)
  let keep = List.filter_map (fun r -> if List.mem r tg.callee then Some (r, new_spill_slot f) else None) tg.naive_scratch in
  let rewrite i =
    match i with
    | Label { label; _ } -> i :: (if label = f.name then List.map (fun (r, s) -> tg.spill_store r s false) keep else [])
    | Oper _ | Move _ ->
      let restore = match i with Oper { asm = "ret"; _ } -> List.map (fun (r, s) -> tg.spill_load r s false) keep | _ -> [] in
      (* the k-th virtual source goes to the k-th scratch register *)
      let (_, _, loads), new_src =
        List.fold_left_map
          (fun (k, kf, loads) t ->
            if t < phys then ((k, kf, loads), t)
            else if real t then
              (* a real: the floating-point scratch registers *)
              let r = fscratch.(kf) in
              ((k, kf + 1, tg.spill_load r (slot t) true :: loads), r)
            else
              let r = scratch.(k) in
              ((k + 1, kf, tg.spill_load r (slot t) false :: loads), r))
          (0, 0, []) (uses i)
      in
      let dst = defs i in
      let new_dst = List.map (fun d -> if d < phys then d else if real d then fscratch.(0) else scratch.(0)) dst in
      let i' =
        match i with
        | Move m -> Move { m with dst = List.hd new_dst; src = List.hd new_src }
        | Oper o -> Oper { o with dst = new_dst; src = new_src }
        | Label _ -> i
      in
      (* each temp written goes to its slot from the first scratch register of its class *)
      let store d =
        if d < phys then None
        else if real d then Some (tg.spill_store fscratch.(0) (slot d) true)
        else Some (tg.spill_store scratch.(0) (slot d) false) in
      let stores = List.filter_map store dst in
      restore @ List.rev loads @ (i' :: stores)
  in
  List.concat_map rewrite code
