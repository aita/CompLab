(* The allocator that does not allocate: every temp lives in the frame
   (port of Sable/sable/naive.py): before each instruction its virtual sources
   are loaded into the target's three scratch registers, after it its virtual
   destination is stored back from the first. *)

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
  (* Scratch registers the caller expects back (x86-64's) are saved at entry
     and restored before every return; RISC-V's and AArch64's are caller-saved. *)
  let keep = List.filter_map (fun r -> if List.mem r tg.callee then Some (r, new_spill_slot f) else None) tg.naive_scratch in
  let rewrite i =
    match i with
    | Label { label; _ } -> i :: (if label = f.name then List.map (fun (r, s) -> tg.spill_store r s) keep else [])
    | Oper _ | Move _ ->
      let restore = match i with Oper { asm = "ret"; _ } -> List.map (fun (r, s) -> tg.spill_load r s) keep | _ -> [] in
      (* the k-th virtual source goes to the k-th scratch register *)
      let (_, loads), new_src =
        List.fold_left_map
          (fun (k, loads) t ->
            if t < 32 then ((k, loads), t)
            else
              let r = scratch.(k) in
              ((k + 1, tg.spill_load r (slot t) :: loads), r))
          (0, []) (uses i)
      in
      let dst = defs i in
      let new_dst = List.map (fun d -> if d < 32 then d else scratch.(0)) dst in
      let i' =
        match i with
        | Move m -> Move { m with dst = List.hd new_dst; src = List.hd new_src }
        | Oper o -> Oper { o with dst = new_dst; src = new_src }
        | Label _ -> i
      in
      let stores = List.filter_map (fun d -> if d >= 32 then Some (tg.spill_store scratch.(0) (slot d)) else None) dst in
      restore @ List.rev loads @ (i' :: stores)
  in
  List.concat_map rewrite code
