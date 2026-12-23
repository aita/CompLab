open Cdfg

type fu = { kind : Cost.res; width : int; latency : int }
type reg = { rwidth : int; name : string }
type def = { dblock : int; dindex : int; avail : int }

type t = {
  fus : fu array;
  fu_of : (int * int, int) Hashtbl.t;
  regs : reg array;
  reg_of : (int, int) Hashtbl.t;
  plans : Pipe.plan list;
}

let piped (s : Sched.t) b = s.blocks.(b).pipe <> None
let ii_of (s : Sched.t) b = match s.blocks.(b).pipe with Some p -> p.ii | None -> max_int

(* The state a step of a block runs in: a kernel slot for a pipelined block. *)
let slot_of s b step = if piped s b then step mod ii_of s b else step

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
          | op -> List.iter (fun v -> add_use t v (b.bid, slot_of s b.bid bs.slots.(j).step))
                    (operands op))
        b.instrs;
      (match b.term with
       | Branch (c, _, _) when piped s b.bid -> add_use t c (b.bid, ii_of s b.bid - 1)
       | Branch (c, _, _) -> add_use t c (b.bid, last)
       | Return (Some v) -> add_use t v (b.bid, last)
       | _ -> ());
      List.iter (fun sid ->
          List.iter (fun (i : instr) -> match i.op with
              | Phi l -> (match List.assoc_opt b.bid l with
                  | Some v -> add_use t v (b.bid, last) | None -> ())
              | _ -> ()) f.blocks.(sid).instrs) (succs b)) f.blocks;
  t

let remat s blk (i : instr) =
  (not (piped s blk)) && match (i.op, i.dst) with
  | Ext a, Some d -> d.width >= a.width   (* a cut would keep the wider operand alive *)
  | _ -> false

(* Uses of an extension away from its wire become uses of its operand. *)
let push_remat (f : func) (s : Sched.t) t =
  let defs = defs f s in
  let instr = Hashtbl.create 64 in
  Array.iter (fun (b : block) -> List.iter (fun (i : instr) -> match i.dst with
      | Some d -> Hashtbl.replace instr d.id (b.bid, i) | None -> ()) b.instrs) f.blocks;
  let rec push (v : value) at =
    match Hashtbl.find_opt instr v.id with
    | Some (blk, ({ op = Ext a; _ } as i)) when remat s blk i ->
        let d = Hashtbl.find defs v.id in
        if at <> (d.dblock, d.avail) then (add_use t a at; push a at)
    | _ -> () in
  Hashtbl.iter (fun id ats -> match Hashtbl.find_opt instr id with
      | Some (_, { dst = Some v; _ }) -> List.iter (push v) ats
      | _ -> ()) (Hashtbl.copy t)

let uses f s = let t = uses f s in push_remat f s t; t

let needs_reg (f : func) (s : Sched.t) =
  let defs = defs f s and uses = uses f s in
  let out = ref [] in
  Array.iter (fun (b : block) -> if not (piped s b.bid) then
      List.iter (fun (i : instr) -> match (i.dst, i.op) with
          | Some _, Const _ -> ()
          | Some _, _ when remat s b.bid i -> ()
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
  let regs = List.map (fun (v : value) -> { rwidth = v.width; name =
      Printf.sprintf "v%d" v.id }) vals in
  { fus = Array.of_list (List.rev !fus); fu_of; regs = Array.of_list regs; reg_of; plans = [] }

(* ---------- sharing units ---------- *)

(* A unit under construction. *)
type unit_ = {
  ukind : Cost.res;
  ulat : int;
  mutable uwidth : int;
  mutable busy : (int * int) list;           (* (block, step) *)
  mutable inputs : (int * int) list;         (* (operand position, value id) *)
}

let operand_ids (i : instr) = match i.op with
  | Bin (_, a, b) -> [ (0, a.id); (1, b.id) ] | _ -> []

let score u i = List.length (List.filter (fun x -> List.mem x u.inputs) (operand_ids i))

let share_units cfg (f : func) (s : Sched.t) =
  let units = ref [] and fu_of = Hashtbl.create 32 in
  let shared r = Sched.limit cfg f r <> None in
  Array.iter (fun (b : block) ->
      let ops = List.filter_map (fun (j, (i : instr)) ->
          match Cost.resource i.op with
          | Some r when on_unit ~share_alu:(shared r) i -> Some (j, i, r)
          | _ -> None) (List.mapi (fun j i -> (j, i)) b.instrs) in
      let step j = s.blocks.(b.bid).slots.(j).step in
      let ops = List.stable_sort (fun (j, _, _) (k, _, _) -> compare (step j) (step k)) ops in
      List.iter (fun (j, i, r) ->
          let need = List.init (Cost.busy i) (fun x -> (b.bid, slot_of s b.bid (step j + x))) in
          let free = List.filter (fun u -> u.ukind = r && u.ulat = Cost.latency i
                                           && not (List.exists (fun p -> List.mem p u.busy) need))
              !units in
          let u = match List.sort (fun x y -> compare (score y i) (score x i)) free with
            | u :: _ -> u
            | [] -> let u = { ukind = r; ulat = Cost.latency i; uwidth = 0; busy = []; inputs =
                [] } in
                units := !units @ [ u ]; u in
          u.uwidth <- max u.uwidth (unit_width i);
          u.busy <- need @ u.busy;
          u.inputs <- operand_ids i @ u.inputs;
          let rec index k = function x :: rest -> if x == u then k else index (k + 1) rest
                                   | [] -> assert false in
          Hashtbl.replace fu_of (b.bid, j) (index 0 !units)) ops) f.blocks;
  (Array.of_list (List.map (fun u -> { kind = u.ukind; width = u.uwidth; latency =
      u.ulat }) !units),
   fu_of)

(* ---------- lifetimes ---------- *)

module IS = Set.Make (Int)

(* The states in order: 0 is IDLE, then each block's steps. *)
let state_index (f : func) (s : Sched.t) =
  let t = Hashtbl.create 64 and n = ref 1 in
  Array.iter (fun (b : block) ->
      for st = 0 to s.blocks.(b.bid).n_steps - 1 do Hashtbl.replace t (b.bid, st) !n; incr n done)
    f.blocks;
  (t, !n)

let state_succs (f : func) (s : Sched.t) idx n =
  let succ = Array.make n [] in
  succ.(0) <- [ Hashtbl.find idx (f.entry, 0) ];
  Array.iter (fun (b : block) ->
      let last = s.blocks.(b.bid).n_steps - 1 in
      for st = 0 to last do
        let me = Hashtbl.find idx (b.bid, st) in
        succ.(me) <- (if st < last then [ Hashtbl.find idx (b.bid, st + 1) ]
                      else List.map (fun t -> Hashtbl.find idx (t, 0)) (succs b));
        if piped s b.bid && st = last - 1 then succ.(me) <- Hashtbl.find idx (b.bid, 0) :: succ.(me)
      done) f.blocks;
  succ

(* Reads and writes of registers, per state. *)
let reads_writes (f : func) (s : Sched.t) idx n vals =
  let defs = defs f s and uses = uses f s in
  let reads = Array.make n IS.empty and writes = Array.make n IS.empty in
  let add a i v = a.(i) <- IS.add v a.(i) in
  let last b = Hashtbl.find idx (b, s.blocks.(b).n_steps - 1) in
  List.iter (fun ((v : value), (i : instr)) ->
      let d = Hashtbl.find defs v.id in
      let wire_at = match i.op with Phi _ | Param _ -> None | _ -> Some (d.dblock, d.avail) in
      List.iter (fun u -> if Some u <> wire_at then add reads (Hashtbl.find idx u) v.id)
        (Option.value (Hashtbl.find_opt uses v.id) ~default:[]);
      match i.op with
      | Param _ -> add writes 0 v.id
      | Phi l -> List.iter (fun (p, _) -> add writes (last p) v.id) l
      | _ -> add writes (Hashtbl.find idx (d.dblock, d.avail)) v.id) vals;
  (reads, writes)

let liveness succ reads writes n =
  let live_in = Array.make n IS.empty and live_out = Array.make n IS.empty in
  let changed = ref true in
  while !changed do
    changed := false;
    for i = n - 1 downto 0 do
      let out = List.fold_left (fun acc t -> IS.union acc live_in.(t)) IS.empty succ.(i) in
      let inn = IS.union reads.(i) (IS.diff out writes.(i)) in
      if not (IS.equal out live_out.(i) && IS.equal inn live_in.(i)) then (
        changed := true; live_out.(i) <- out; live_in.(i) <- inn)
    done
  done;
  (live_in, live_out)

let reg_values (f : func) (s : Sched.t) =
  let need = needs_reg f s in
  let instr_of = Hashtbl.create 64 in
  Array.iter (fun (b : block) -> List.iter (fun (i : instr) ->
      Option.iter (fun (d : value) -> Hashtbl.replace instr_of d.id i) i.dst) b.instrs) f.blocks;
  List.map (fun (v : value) -> (v, Hashtbl.find instr_of v.id)) need

let lifetimes f s =
  let idx, n = state_index f s in
  let vals = reg_values f s in
  let succ = state_succs f s idx n in
  let reads, writes = reads_writes f s idx n vals in
  let live_in, live_out = liveness succ reads writes n in
  List.map (fun ((v : value), _) ->
      let pts = List.concat (List.init n (fun k ->
          (if IS.mem v.id live_in.(k) then [ 2 * k ] else [])
          @ (if IS.mem v.id live_out.(k) || IS.mem v.id writes.(k) then [
              (2 * k) + 1 ] else []))) in
      (v, pts)) vals

let left_edge lts =
  let ivs = List.filter_map (fun ((v : value), pts) -> match pts with
      | [] -> Some (v, max_int - 1, max_int - 1)
      | _ -> Some (v, List.fold_left min max_int pts, List.fold_left max min_int pts)) lts in
  let ivs = List.sort (fun (_, a, _) (_, b, _) -> compare a b) ivs in
  let regs = ref [] and reg_of = Hashtbl.create 64 in
  List.iter (fun ((v : value), lo, hi) ->
      let rec find k = function
        | (last, w, names) :: rest ->
            if last < lo then (k, Some (w, names)) else find (k + 1) rest
        | [] -> (k, None) in
      let k, found = find 0 !regs in
      let entry = match found with
        | Some (w, names) -> (hi, max w v.width, names @ [ v.id ])
        | None -> (hi, v.width, [ v.id ]) in
      regs := (if found = None then !regs @ [ entry ]
               else List.mapi (fun i e -> if i = k then entry else e) !regs);
      Hashtbl.replace reg_of v.id k) ivs;
  let regs = List.map (fun (_, w, names) ->
      { rwidth = w; name = String.concat "," (List.map (Printf.sprintf "%%%d") names) }) !regs in
  (Array.of_list regs, reg_of)

let share cfg f s =
  let fus, fu_of = share_units cfg f s in
  let regs, reg_of = left_edge (lifetimes f s) in
  let plans, extra = Pipe.plan f s ~first:(Array.length regs) in
  let extra = Array.of_list (List.map (fun (w, name) -> { rwidth = w; name }) extra) in
  { fus; fu_of; regs = Array.append regs extra; reg_of; plans }
