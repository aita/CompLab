open Cdfg

type config = { clock : float; chaining : bool; limits : (string * int) list }
type slot = { step : int; start : float; finish : float }
type pipe = { ii : int; stages : int; res_mii : int; rec_mii : int; requested : int }
type block = { slots : slot array; n_steps : int; asap : int array; alap : int array;
    pipe : pipe option }
type t = { blocks : block array; clock : float }

let unscheduled (i : instr) = match i.op with Phi _ | Const _ | Param _ -> true | _ -> false

let const_table (f : func) =
  let t = Hashtbl.create 64 in
  Array.iter (fun (b : Cdfg.block) -> List.iter (fun (i : instr) -> match (i.op, i.dst) with
      | Const _, Some d -> Hashtbl.replace t d.id () | _ -> ()) b.instrs) f.blocks;
  t

(* ---------- dependences ---------- *)

let data_deps instrs =
  let def = Hashtbl.create 32 in
  Array.mapi (fun j (ins : instr) ->
      let ds = if unscheduled ins then [] else
          List.filter_map (fun (v : value) -> match Hashtbl.find_opt def v.id with
              | Some i -> let lat = Cost.latency instrs.(i) in Some (i, lat, lat = 0)
              | None -> None) (operands ins.op) in
      (match ins.dst with Some d when not (unscheduled ins) -> Hashtbl.replace def d.id j
                        | _ -> ());
      ds) instrs

(* Memory order: a load after a store waits a step (the write lands at the
   end of the store's step); a store may share the step of an earlier load
   (reads see the old value); two stores take separate steps. Stream
   operations keep their order, one per step. *)
let order_deps instrs =
  let n = Array.length instrs in
  let out = Array.make n [] in
  for j = 0 to n - 1 do
    for i = 0 to j - 1 do
      let d = match (instrs.(i).op, instrs.(j).op) with
        | Store (m, _, _, _), Load (m', _) when m = m' -> Some 1
        | Load (m, _), Store (m', _, _, _) when m = m' -> Some 0
        | Store (m, _, _, _), Store (m', _, _, _) when m = m' -> Some 1
        | (Recv (s, _) | Send (s, _, _)), (Recv (s', _) | Send (s', _, _)) when s = s' -> Some 1
        | _ -> None in
      Option.iter (fun d -> out.(j) <- (i, d, false) :: out.(j)) d
    done
  done;
  out

let deps _f (b : Cdfg.block) =
  let instrs = Array.of_list b.instrs in
  let d = data_deps instrs and o = order_deps instrs in
  Array.mapi (fun j l -> l @ o.(j)) d

(* ---------- ASAP and ALAP ---------- *)

let asap_alap instrs deps =
  let n = Array.length instrs in
  let asap = Array.make n 0 in
  Array.iteri (fun j l ->
      List.iter (fun (i, d, _) -> asap.(j) <- max asap.(j) (asap.(i) + d)) l) deps;
  let len = Array.fold_left max 0 (Array.mapi (fun i a -> a + Cost.latency instrs.(i)) asap) in
  let alap = Array.make n len in
  for j = n - 1 downto 0 do
    List.iter (fun (i, d, _) -> alap.(i) <- min alap.(i) (alap.(j) - d)) deps.(j)
  done;
  Array.iteri (fun i a -> alap.(i) <- min a (len - Cost.latency instrs.(i))) alap;
  (asap, alap)

(* ---------- list scheduling ---------- *)

let limit cfg (f : func) r =
  match r with
  | Cost.R_port m -> Some (List.find (fun x -> x.mid = m) f.mems).ports
  | Cost.R_stream _ -> Some 1
  | r -> List.assoc_opt (Cost.res_name r) cfg.limits

(* The state of one block's scheduling. *)
type st = {
  instrs : instr array;
  slots : slot option array;
  used : (Cost.res * int, int) Hashtbl.t;     (* (resource, step) -> units in use *)
}

let fits cfg f st j step =
  match Cost.resource st.instrs.(j).op with
  | None -> true
  | Some r -> (
      match limit cfg f r with
      | None -> true
      | Some k ->
          List.for_all (fun s -> Option.value (Hashtbl.find_opt st.used (r, s)) ~default:0 < k)
            (List.init (Cost.busy st.instrs.(j)) (fun x -> step + x)))

let take st j step =
  match Cost.resource st.instrs.(j).op with
  | None -> ()
  | Some r -> List.iter (fun s ->
      Hashtbl.replace st.used (r, s) (1 + Option.value (Hashtbl.find_opt st.used (r,
          s)) ~default:0))
      (List.init (Cost.busy st.instrs.(j)) (fun x -> step + x))

(* The earliest step for [j], and its start time if placed in that step. *)
let earliest st deps j =
  List.fold_left (fun (step, start) (i, d, chained) ->
      match st.slots.(i) with
      | None -> (max_int, 0.)
      | Some s ->
          let e = s.step + d in
          let t = if chained then s.finish else 0. in
          if e > step then (e, t) else if e = step then (step, max start t) else (step, start))
    (0, 0.) deps.(j)

let try_place cfg f st deps is_const cur j =
  let e, start = earliest st deps j in
  if e > cur then false
  else
    let start = if e < cur then 0. else start in
    let dl = Cost.delay ~is_const st.instrs.(j) in
    let timing_ok = start = 0. || (cfg.chaining && start +. dl <= cfg.clock) in
    if timing_ok && fits cfg f st j cur then (
      take st j cur;
      st.slots.(j) <- Some { step = cur; start; finish = start +. dl };
      true)
    else false

let block cfg f (b : Cdfg.block) =
  let instrs = Array.of_list b.instrs in
  let n = Array.length instrs in
  let deps = deps f b in
  let asap, alap = asap_alap instrs deps in
  let consts = const_table f in
  let is_const (v : value) = Hashtbl.mem consts v.id in
  let st = { instrs; slots = Array.make n None; used = Hashtbl.create 32 } in
  Array.iteri (fun j i -> if unscheduled i then
                  st.slots.(j) <- Some { step = 0; start = 0.; finish = 0. }) instrs;
  let nsucc = Array.make n 0 in
  Array.iter (List.iter (fun (i, _, _) -> nsucc.(i) <- nsucc.(i) + 1)) deps;
  let order = List.sort (fun a c -> compare (alap.(a), - nsucc.(a), a) (alap.(c), - nsucc.(c), c))
      (List.init n Fun.id) in
  let cur = ref 0 in
  while Array.exists Option.is_none st.slots do
    (* Repeat within a step: placing one operation can let a chained one follow. *)
    let progress = ref true in
    while !progress do
      progress := false;
      List.iter (fun j -> if st.slots.(j) = None && try_place cfg f st deps is_const !cur j then
                    progress := true) order
    done;
    incr cur;
    if !cur > 1_000_000 then failwith "Sched: no progress"
  done;
  let slots = Array.map Option.get st.slots in
  let last = Array.fold_left max 0 (Array.mapi (fun j s ->
      if unscheduled instrs.(j) then 0
      else match instrs.(j).dst with
        | Some _ -> s.step + Cost.latency instrs.(j)
        | None -> s.step) slots) in
  { slots; n_steps = last + 1; asap; alap; pipe = None }

let schedule cfg f = { blocks = Array.map (block cfg f) f.blocks; clock = cfg.clock }

let default_config (f : func) =
  let p = f.pragma in
  let lim k d = match List.assoc_opt k p.resources with Some n -> Some (k, n) | None -> d in
  let limits = List.filter_map Fun.id
      [ lim "mul" (Some ("mul", 1)); lim "div" (Some ("div", 1)); lim "add" None;
          lim "cmp" None ] in
  { clock = Option.value p.clock ~default:Cost.default_clock; chaining = true; limits }
