(* The allocator that does not allocate: every temp lives in the frame
   (port of Sable/sable/naive.py). *)

open Sable_ir
open Assem

(* Python numbers spill slots from one counter for the whole process; the
   ids never reach the output, only their order in [f.slots] does. *)
let spill_ids = ref 1_000_000

let new_spill_slot (f : Quad.function_) =
  let s = !spill_ids in
  incr spill_ids;
  Odict.replace f.slots s { Quad.size = 8; align = 8; name = "spill" };
  s

let allocate (f : Quad.function_) (code : instr list) : instr list =
  let slots = Hashtbl.create 64 in
  let slot t =
    match Hashtbl.find_opt slots t with
    | Some s -> s
    | None -> let s = new_spill_slot f in Hashtbl.replace slots t s; s
  in
  let scratch = [| num "t0"; num "t1"; num "t2" |] in
  let out = ref [] in
  let push i = out := i :: !out in
  List.iter
    (fun i ->
      match i with
      | Label _ -> push i
      | _ ->
        let k = ref 0 in
        let new_src =
          List.map
            (fun t ->
              if t < 32 then t
              else begin
                let r = scratch.(!k) in
                incr k;
                push (oper ~slot:(slot t) "ld `d0, {off}(`s0)" [ r ] [ fp ]);
                r
              end)
            (uses i)
        in
        let dst = defs i in
        let new_dst = List.map (fun d -> if d < 32 then d else scratch.(0)) dst in
        (match i with
         | Move m -> push (Move { m with dst = List.hd new_dst; src = List.hd new_src })
         | Oper o -> push (Oper { o with dst = new_dst; src = new_src })
         | Label _ -> ());
        List.iter (fun d -> if d >= 32 then push (oper ~slot:(slot d) "sd `s0, {off}(`s1)" [] [ scratch.(0); fp ])) dst)
    code;
  List.rev !out
