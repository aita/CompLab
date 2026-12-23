open Cdfg

type fu = { kind : Cost.res; width : int; latency : int }
type reg = { rwidth : int; name : string }
type def = { dblock : int; dindex : int; avail : int }

type t = {
  fus : fu array;
  fu_of : (int * int, int) Hashtbl.t;
  regs : reg array;
  reg_of : (int, int) Hashtbl.t;
}

let defs (f : func) (s : Sched.t) =
  let t = Hashtbl.create 256 in
  Array.iter (fun (b : block) ->
      List.iteri (fun j (i : instr) -> match i.dst with
          | Some d ->
              let sl = s.blocks.(b.bid).slots.(j) in
              let avail = if Sched.unscheduled i then 0 else sl.step + Cost.latency i in
              Hashtbl.replace t d.id { dblock = b.bid; dindex = j; avail }
          | None -> ()) b.instrs) f.blocks;
  t

let add_use t (v : value) at =
  Hashtbl.replace t v.id (at :: Option.value (Hashtbl.find_opt t v.id) ~default:[])

let uses (f : func) (s : Sched.t) =
  let t = Hashtbl.create 256 in
  Array.iter (fun (b : block) ->
      let bs = s.blocks.(b.bid) in
      let last = bs.n_steps - 1 in
      List.iteri (fun j (i : instr) -> match i.op with
          | Phi _ -> ()
          | op -> List.iter (fun v -> add_use t v (b.bid, bs.slots.(j).step)) (operands op))
        b.instrs;
      (match b.term with
       | Branch (c, _, _) -> add_use t c (b.bid, last)
       | Return (Some v) -> add_use t v (b.bid, last)
       | _ -> ());
      List.iter (fun sid ->
          List.iter (fun (i : instr) -> match i.op with
              | Phi l -> (match List.assoc_opt b.bid l with
                  | Some v -> add_use t v (b.bid, last) | None -> ())
              | _ -> ()) f.blocks.(sid).instrs) (succs b)) f.blocks;
  t

let needs_reg (f : func) (s : Sched.t) =
  let defs = defs f s and uses = uses f s in
  let out = ref [] in
  Array.iter (fun (b : block) ->
      List.iter (fun (i : instr) -> match (i.dst, i.op) with
          | Some _, Const _ -> ()
          | Some d, (Phi _ | Param _) -> out := d :: !out
          | Some d, _ ->
              let df = Hashtbl.find defs d.id in
              let here = (df.dblock, df.avail) in
              let us = Option.value (Hashtbl.find_opt uses d.id) ~default:[] in
              if List.exists (fun u -> u <> here) us then out := d :: !out
          | None, _ -> ()) b.instrs) f.blocks;
  List.rev !out

let on_unit ~share_alu (i : instr) =
  match Cost.resource i.op with
  | Some (Cost.R_mul | Cost.R_div) -> true
  | Some (Cost.R_add | Cost.R_cmp) -> share_alu
  | _ -> false

let unit_width (i : instr) =
  match i.op with
  | Bin ((Eq | Ne | Lt | Le | Div | Mod), a, _) -> a.width + 1
  | _ -> (Option.get i.dst).width

let trivial (f : func) (s : Sched.t) =
  let fus = ref [] and fu_of = Hashtbl.create 16 in
  Array.iter (fun (b : block) ->
      List.iteri (fun j (i : instr) ->
          if on_unit ~share_alu:false i then (
            Hashtbl.replace fu_of (b.bid, j) (List.length !fus);
            fus := { kind = Option.get (Cost.resource i.op); width = unit_width i;
                     latency = Cost.latency i } :: !fus)) b.instrs) f.blocks;
  let vals = needs_reg f s in
  let reg_of = Hashtbl.create 64 in
  List.iteri (fun k (v : value) -> Hashtbl.replace reg_of v.id k) vals;
  let regs = List.map (fun (v : value) -> { rwidth = v.width; name = Printf.sprintf "v%d" v.id }) vals in
  { fus = Array.of_list (List.rev !fus); fu_of; regs = Array.of_list regs; reg_of }
