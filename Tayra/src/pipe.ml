open Cdfg

type chain = { v : value; ta : int; regs : int array; iq : (int * int) array }

type plan = {
  block : int; ii : int; stages : int; valid : int array;
  chains : (int * chain) list; roots : (int * Modulo.root) list;
}

let find plans b = List.find_opt (fun p -> p.block = b) plans

(* The chain index each read needs, for the values of block [b]. *)
let needs (f : func) (b : block) (bs : Sched.block) ii roots =
  let instrs = Array.of_list b.instrs in
  let ta = Hashtbl.create 32 in
  Array.iteri (fun j (i : instr) -> match (i.dst, i.op) with
      | Some d, (Phi _ | Const _ | Param _) -> ignore (d, j)
      | Some d, _ -> Hashtbl.replace ta d.id (bs.slots.(j).step + Cost.latency i)
      | None, _ -> ()) instrs;
  let k = Hashtbl.create 32 in
  let need id x = Hashtbl.replace k id (max x (Option.value
      (Hashtbl.find_opt k id) ~default:(-1))) in
  let read_at t (v : value) =
    match (Hashtbl.find_opt ta v.id, List.assoc_opt v.id roots) with
    | Some a, _ -> if t <> a then need v.id ((t - a - 1) / ii)
    | None, Some (r : Modulo.root) ->
        let a = Hashtbl.find ta r.y.id in
        need r.y.id ((t + (r.depth * ii) - a - 1) / ii)
    | None, None -> () in
  let read_after (v : value) =
    if Hashtbl.mem ta v.id then need v.id 0
    else match List.assoc_opt v.id roots with Some r -> need r.y.id 0 | None -> () in
  Array.iteri (fun j (i : instr) ->
      if not (Sched.unscheduled i) then List.iter (read_at bs.slots.(j).step)
          (operands i.op)) instrs;
  (match b.term with Branch (c, _, _) -> read_at (ii - 1) c | _ -> ());
  Array.iter (fun (o : block) ->
      if o.bid <> b.bid then (
        List.iter (fun (i : instr) -> match i.op with
            | Phi l -> List.iter (fun (_, v) -> read_after v) l
            | op -> List.iter read_after (operands op)) o.instrs;
        match o.term with Branch (c, _, _) -> read_after c | Return (Some v) -> read_after v
                        | _ -> ())) f.blocks;
  (ta, k)

let plan_block f (b : block) (bs : Sched.block) (p : Sched.pipe) next =
  let roots = match Modulo.roots f b with Ok r -> r | Error e -> failwith ("Pipe: " ^ e) in
  let ta, k = needs f b bs p.ii roots in
  let regs = ref [] in
  let new_reg w name = regs := !regs @ [ (w, name) ]; let r = !next in incr next; r in
  let valid = Array.init p.stages (fun s -> new_reg 1 (Printf.sprintf "valid%d" s)) in
  let values = Array.to_list (Array.of_list b.instrs) |> List.filter_map (fun (i : instr) ->
      i.dst) in
  let chains = List.filter_map (fun (v : value) ->
      match (Hashtbl.find_opt ta v.id, Hashtbl.find_opt k v.id) with
      | Some a, Some kmax ->
          let rs = Array.init (kmax + 1) (fun j -> new_reg v.width
              (Printf.sprintf "%%%d[%d]" v.id j)) in
          let is_root = List.exists (fun (_, (r : Modulo.root)) -> r.y.id = v.id) roots in
          let s = if is_root then a / p.ii else 0 in
          let iq = Array.init s (fun j ->
              (new_reg v.width (Printf.sprintf "%%%d.iq%d" v.id j),
               new_reg 1 (Printf.sprintf "%%%d.iqv%d" v.id j))) in
          Some (v.id, { v; ta = a; regs = rs; iq })
      | _ -> None) values in
  ({ block = b.bid; ii = p.ii; stages = p.stages; valid; chains; roots }, !regs)

let plan (f : func) (s : Sched.t) ~first =
  let next = ref first in
  let out = Array.to_list (Array.mapi (fun k (bs : Sched.block) ->
      match bs.pipe with
      | Some p -> Some (plan_block f f.blocks.(k) bs p next)
      | None -> None) s.blocks) |> List.filter_map Fun.id in
  (List.map fst out, List.concat_map snd out)

let in_pipe plans (f : func) id =
  List.exists (fun p ->
      List.exists (fun (i : instr) -> match i.dst with Some d -> d.id = id | None -> false)
        f.blocks.(p.block).instrs) plans
