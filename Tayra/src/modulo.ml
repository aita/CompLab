open Cdfg

type edge = { src : int; dst : int; delay : int; dist : int; chained : bool }

(* ---------- affine addresses ---------- *)

type aff = { base : int option; coef : int; off : int }

let affine (defs : (int, instr) Hashtbl.t) phis =
  let rec go (v : value) =
    match Hashtbl.find_opt defs v.id with
    | Some { op = Const k; _ } -> Some { base = None; coef = 0; off = k }
    | Some { op = Phi _; _ } when List.mem v.id phis -> Some { base = Some v.id; coef = 1; off = 0 }
    | Some { op = Ext a; _ } -> go a
    | Some { op = Bin (op, a, b); _ } -> (
        match (go a, go b, op) with
        | Some x, Some y, (Add | Sub) when x.base = y.base || x.coef = 0 || y.coef = 0 ->
            let sg = if op = Add then 1 else -1 in
            Some { base = (if x.coef <> 0 then x.base else y.base); coef = x.coef + (sg * y.coef);
                   off = x.off + (sg * y.off) }
        | Some x, Some { coef = 0; off = k; _ }, Mul -> Some { x with coef = x.coef * k; off =
            x.off * k }
        | Some { coef = 0; off = k; _ }, Some y, Mul -> Some { y with coef = y.coef * k; off =
            y.off * k }
        | Some x, Some { coef = 0; off = k; _ }, Shl when k >= 0 && k < 30 ->
            Some { x with coef = x.coef lsl k; off = x.off lsl k }
        | _ -> None)
    | _ -> None
  in
  go

(* The iteration distance from access [a] to a later iteration's access [b]
   of the same memory: [Some d] when they can touch the same address. *)
let distance aff stride (va : value) (vb : value) =
  match (aff va, aff vb) with
  | Some x, Some y when x.coef = 0 && y.coef = 0 -> if x.off = y.off then Some 1 else None
  | Some x, Some y when x.base = y.base && x.coef = y.coef && x.coef <> 0 -> (
      match Option.bind x.base stride with
      | Some s when s <> 0 ->
          let step = x.coef * s and diff = x.off - y.off in
          if diff mod step = 0 && diff / step >= 1 then Some (diff / step) else None
      | _ -> Some 1)
  | _ -> Some 1

(* ---------- phi roots ---------- *)

type root = { y : value; yi : int; depth : int; init : value }

let phi_entries (b : block) =
  List.filter_map (fun (i : instr) -> match (i.op, i.dst) with
      | Phi l, Some d ->
          let inside = List.assoc_opt b.bid l in
          let outside = List.find_opt (fun (q, _) -> q <> b.bid) l in
          Some (d, inside, Option.map snd outside)
      | _ -> None) b.instrs

let used_outside (f : func) (b : block) (p : value) =
  Array.exists (fun (bb : block) -> bb.bid <> b.bid && (
      List.exists (fun (i : instr) -> List.exists (fun (v : value) -> v.id = p.id) (operands i.op))
        bb.instrs
      || match bb.term with Branch (c, _, _) -> c.id = p.id | Return (Some v) -> v.id = p.id
                           | _ -> false)) f.blocks

let roots (f : func) (b : block) =
  let instrs = Array.of_list b.instrs in
  let pos = Hashtbl.create 32 in
  Array.iteri (fun j (i : instr) -> match (i.dst, i.op) with
      | Some d, Phi _ -> Hashtbl.replace pos d.id (`Phi j)
      | Some d, _ -> Hashtbl.replace pos d.id (`Op j)
      | None, _ -> ()) instrs;
  let entries = phi_entries b in
  let rec resolve seen (p : value) =
    if List.mem p.id seen then Error "a cycle of phis"
    else
      match List.find_opt (fun ((d : value), _, _) -> d.id = p.id) entries with
      | Some (_, Some (e : value), Some init) -> (
          match Hashtbl.find_opt pos e.id with
          | Some (`Op j) when Sched.unscheduled instrs.(j) ->
              Error "a loop-carried value is a constant"
          | Some (`Op j) -> Ok { y = e; yi = j; depth = 1; init }
          | Some (`Phi _) -> Result.map (fun r -> { r with depth = r.depth + 1; init })
                               (resolve (p.id :: seen) e)
          | None -> Error "a loop-carried value is not computed in the loop")
      | _ -> Error "a phi without an entry from the loop and one from outside"
  in
  let rec all acc = function
    | [] -> Ok (List.rev acc)
    | ((p : value), _, _) :: rest -> (
        match resolve [] p with
        | Error e -> Error e
        | Ok r ->
            if List.exists (fun (_, (q : root)) -> q.y.id = r.y.id && q.depth = r.depth
                                                   && q.init.id <> r.init.id) acc then
              Error "two loop-carried values would share one delay slot"
            else if r.depth > 1 && used_outside f b p then
              Error "a value delayed over several iterations is read after the loop"
            else all ((p.id, r) :: acc) rest)
  in
  all [] entries

(* ---------- dependences ---------- *)

let edges (f : func) (b : block) =
  let instrs = Array.of_list b.instrs in
  let n = Array.length instrs in
  let defs = Hashtbl.create 64 and pos = Hashtbl.create 64 in
  Array.iter (fun (bb : block) -> List.iter (fun (i : instr) ->
      Option.iter (fun (d : value) -> Hashtbl.replace defs d.id i) i.dst) bb.instrs) f.blocks;
  Array.iteri (fun j (i : instr) -> Option.iter (fun (d : value) ->
      Hashtbl.replace pos d.id j) i.dst) instrs;
  let intra = List.concat (Array.to_list (Array.mapi (fun j l ->
      List.map (fun (i, d, ch) -> { src = i; dst = j; delay = d; dist = 0; chained = ch }) l)
      (Sched.deps f b))) in
  let phis = List.filter_map (fun (i : instr) -> match (i.op, i.dst) with
      | Phi l, Some d -> Some (d, List.assoc_opt b.bid l) | _ -> None) b.instrs in
  match roots f b with
  | Error e -> Error e
  | Ok rts ->
    let carried = List.concat_map (fun (pid, (r : root)) ->
        let lat = Cost.latency instrs.(r.yi) in
        List.concat (Array.to_list (Array.mapi (fun u (i : instr) ->
            if (not (Sched.unscheduled i)) && List.exists (fun (v : value) -> v.id = pid)
                (operands i.op)
            then [ { src = r.yi; dst = u; delay = lat + 1; dist = r.depth; chained =
                false } ] else [])
            instrs))) rts in
    let phi_ids = List.map (fun ((p : value), _) -> p.id) phis in
    let aff = affine defs phi_ids in
    let stride p = match List.find_opt (fun ((q : value), _) -> q.id = p) phis with
      | Some (_, Some y) -> (match aff y with
          | Some { base = Some q; coef = 1; off } when q = p -> Some off | _ -> None)
      | _ -> None in
    let mem = ref [] in
    for a = 0 to n - 1 do
      for c = 0 to n - 1 do
        let add delay d = mem := { src = a; dst = c; delay; dist = d; chained = false } :: !mem in
        match (instrs.(a).op, instrs.(c).op) with
        | Store (m, x, _, _), Load (m', y) when m = m' ->
            Option.iter (add 1) (distance aff stride x y)
        | Load (m, x), Store (m', y, _, _) when m = m' -> Option.iter (add 0)
            (distance aff stride x y)
        | Store (m, x, _, _), Store (m', y, _, _) when m = m' ->
            Option.iter (add 1) (distance aff stride x y)
        | (Recv (s, _) | Send (s, _, _)), (Recv (s', _) | Send (s', _, _)) when s = s' -> add 1 1
        | _ -> ()
      done
    done;
    Ok (intra @ carried @ !mem)

(* ---------- MII ---------- *)

let res_mii cfg f (b : block) =
  let use = Hashtbl.create 16 in
  List.iter (fun (i : instr) -> match Cost.resource i.op with
      | Some r -> Hashtbl.replace use r (Cost.busy i + Option.value
          (Hashtbl.find_opt use r) ~default:0)
      | None -> ()) b.instrs;
  Hashtbl.fold (fun r u acc -> match Sched.limit cfg f r with
      | Some k -> max acc ((u + k - 1) / k) | None -> acc) use 1

(* Longest paths with weights delay - ii * dist; [None] on a positive cycle. *)
let longest n edges ii =
  let neg = min_int / 4 in
  let d = Array.make_matrix n n neg in
  List.iter (fun e -> let w = e.delay - (ii * e.dist) in
              if w > d.(e.src).(e.dst) then d.(e.src).(e.dst) <- w) edges;
  for k = 0 to n - 1 do
    for i = 0 to n - 1 do
      if d.(i).(k) > neg then
        for j = 0 to n - 1 do
          if d.(k).(j) > neg
              && d.(i).(k) + d.(k).(j) > d.(i).(j) then d.(i).(j) <- d.(i).(k) + d.(k).(j)
        done
    done
  done;
  if List.exists (fun i -> d.(i).(i) > 0) (List.init n Fun.id) then None else Some d

let rec_mii n edges =
  let rec go ii = if ii > 1000 then ii else match longest n edges ii with Some _ -> ii | None ->
      go (ii + 1) in
  go 1

(* ---------- iterative modulo scheduling ---------- *)

(* The state of one attempt at a given II. *)
type st = {
  instrs : instr array;
  ii : int;
  time : int option array;
  prev : int array;
  mrt : (Cost.res * int, int list) Hashtbl.t;
  preds : edge list array;
  succs : edge list array;
}

let delay_of is_const st j = Cost.delay ~is_const st.instrs.(j)

(* The start (ns) of [j] at time [t]: after its chained predecessors that
   run in the same cycle. *)
let rec start_at is_const st j t =
  List.fold_left (fun acc e ->
      if e.chained && st.time.(e.src) = Some t then
        max acc (start_at is_const st e.src t +. delay_of is_const st e.src)
      else acc) 0. st.preds.(j)

let slots_of st j t = List.init (Cost.busy st.instrs.(j)) (fun x -> (t + x) mod st.ii)

let occupants st r s = Option.value (Hashtbl.find_opt st.mrt (r, s)) ~default:[]

let fits cfg f is_const st j t =
  let res_ok = match Cost.resource st.instrs.(j).op with
    | None -> true
    | Some r -> (match Sched.limit cfg f r with
        | None -> true
        | Some k -> List.for_all (fun s -> List.length (occupants st r s) < k) (slots_of st j t)) in
  let start = start_at is_const st j t in
  res_ok && (start = 0. || start +. delay_of is_const st j <= cfg.Sched.clock)

let unplace st j =
  match st.time.(j) with
  | None -> ()
  | Some t ->
      (match Cost.resource st.instrs.(j).op with
       | Some r -> List.iter (fun s -> Hashtbl.replace st.mrt (r, s)
                                 (List.filter (( <> ) j) (occupants st r s))) (slots_of st j t)
       | None -> ());
      st.time.(j) <- None

let place cfg f is_const st j t =
  (* Evict resource conflicts. *)
  (match Cost.resource st.instrs.(j).op with
   | Some r -> (match Sched.limit cfg f r with
       | Some k -> List.iter (fun s ->
           while List.length (occupants st r s) >= k do unplace st (List.hd
               (occupants st r s)) done)
           (slots_of st j t)
       | None -> ())
   | None -> ());
  st.time.(j) <- Some t;
  st.prev.(j) <- t;
  (match Cost.resource st.instrs.(j).op with
   | Some r -> List.iter (fun s -> Hashtbl.replace st.mrt (r, s) (j :: occupants st r s))
       (slots_of st j t)
   | None -> ());
  (* Evict the neighbours whose dependence or chain timing now fails. *)
  List.iter (fun e -> match st.time.(e.dst) with
      | Some ts when e.dst <> j && ts < t + e.delay - (st.ii * e.dist) -> unplace st e.dst
      | Some ts when e.dst <> j && e.chained && ts = t ->
          let s = start_at is_const st e.dst ts in
          if s > 0. && s +. delay_of is_const st e.dst > cfg.Sched.clock then unplace st e.dst
      | _ -> ()) st.succs.(j);
  List.iter (fun e -> match st.time.(e.src) with
      | Some tp when e.src <> j && t < tp + e.delay - (st.ii * e.dist) -> unplace st e.src
      | _ -> ()) st.preds.(j);
  (* A forced placement may not fit after its chained predecessors: evict them. *)
  let s = start_at is_const st j t in
  if s > 0. && s +. delay_of is_const st j > cfg.Sched.clock then
    List.iter (fun e -> if e.chained && st.time.(e.src) =
        Some t then unplace st e.src) st.preds.(j);
  (* Chains lengthen transitively: evict whatever in this cycle no longer fits. *)
  let again = ref true in
  while !again do
    again := false;
    Array.iteri (fun k tk -> match tk with
        | Some tk when tk = t && k <> j ->
            let s = start_at is_const st k tk in
            if s > 0. && s +. delay_of is_const st k > cfg.Sched.clock then (unplace st k;
                again := true)
        | _ -> ()) st.time
  done

let heights n edges ii =
  let h = Array.make n 0 in
  for _ = 0 to n do
    List.iter (fun e -> h.(e.src) <- max h.(e.src) (h.(e.dst) + e.delay - (ii * e.dist))) edges
  done;
  h

let ims cfg f is_const instrs edges ii =
  let n = Array.length instrs in
  let preds = Array.make n [] and succs = Array.make n [] in
  List.iter (fun e -> preds.(e.dst) <- e :: preds.(e.dst);
      succs.(e.src) <- e :: succs.(e.src)) edges;
  let st = { instrs; ii; time = Array.make n None; prev = Array.make n (-1);
             mrt = Hashtbl.create 32; preds; succs } in
  let todo j = (not (Sched.unscheduled instrs.(j))) && st.time.(j) = None in
  let h = heights n edges ii in
  let budget = ref (8 * n + 16) in
  let rec loop () =
    match List.filter todo (List.init n Fun.id) with
    | [] -> true
    | _ when !budget <= 0 -> false
    | cands ->
        decr budget;
        let j = List.fold_left (fun a c -> if h.(c) > h.(a) then c else a) (List.hd cands) cands in
        let estart = List.fold_left (fun acc e -> match st.time.(e.src) with
            | Some tp -> max acc (tp + e.delay - (ii * e.dist)) | None -> acc) 0 preds.(j) in
        let rec first t = if t >= estart + ii then None
          else if fits cfg f is_const st j t then Some t else first (t + 1) in
        let t = match first estart with
          | Some t -> t
          | None -> if st.prev.(j) < 0 || estart > st.prev.(j) then estart else st.prev.(j) + 1 in
        place cfg f is_const st j t;
        loop ()
  in
  if loop () then Some (Array.map (Option.value ~default:0) st.time, st) else None

(* ---------- the result ---------- *)

let finish_block cfg is_const (b : block) instrs times st (req, res, recm) =
  let ii = st.ii in
  let slots = Array.mapi (fun j (_ : instr) ->
      let t = times.(j) in
      let s = if Sched.unscheduled instrs.(j) then 0. else start_at is_const st j t in
      { Sched.step = t; start = s; finish = s +. Cost.delay ~is_const instrs.(j) }) instrs in
  let len = Array.fold_left max 0 (Array.mapi (fun j (i : instr) ->
      if Sched.unscheduled i then 0
      else times.(j) + (match i.dst with Some _ -> Cost.latency i | None -> 0)) instrs) + 1 in
  ignore cfg; ignore b;
  { Sched.slots; n_steps = ii + 1; asap = Array.make (Array.length instrs) 0;
    alap = Array.make (Array.length instrs) 0;
    pipe = Some { ii; stages = (len + ii - 1) / ii; res_mii = res; rec_mii = recm; requested =
        req } }

(* The loop test is ready within the first II cycles. *)
let deadline_ok (b : block) instrs times ii =
  match b.term with
  | Branch (c, _, _) -> (
      let ok = ref true in
      Array.iteri (fun j (i : instr) -> match i.dst with
          | Some d when d.id = c.id -> ok := times.(j) + Cost.latency instrs.(j) <= ii - 1
          | _ -> ()) instrs;
      !ok)
  | _ -> true

let pipeline cfg f (b : block) req =
  match edges f b with
  | Error why -> Diag.warn Diag.none "loop at B%d is not pipelined: %s" b.bid why; None
  | Ok es ->
      let instrs = Array.of_list b.instrs in
      let consts = Sched.const_table f in
      let is_const (v : value) = Hashtbl.mem consts v.id in
      let res = res_mii cfg f b and recm = rec_mii (Array.length instrs) es in
      let mii = max req (max res recm) in
      let rec go ii =
        if ii > mii + 64 then None
        else
          match ims cfg f is_const instrs es ii with
          | Some (times, st) when deadline_ok b instrs times ii ->
              Some (finish_block cfg is_const b instrs times st (req, res, recm))
          | _ -> go (ii + 1) in
      let r = go mii in
      (match r with
       | Some { pipe = Some p; _ } when p.ii > req ->
           Diag.warn Diag.none "loop at B%d: II=%d requested, II=%d achieved (ResMII %d, RecMII %d)"
             b.bid req p.ii res recm
       | None -> Diag.warn Diag.none "loop at B%d: no modulo schedule found" b.bid
       | _ -> ());
      r

let apply cfg (f : func) (s : Sched.t) =
  let blocks = Array.mapi (fun k (bs : Sched.block) ->
      let b = f.blocks.(k) in
      match (b.loop, b.term) with
      | Some { pipeline = Some req; _ }, Branch (_, t, _) when t = b.bid -> (
          match pipeline cfg f b req with Some p -> p | None -> bs)
      | _ -> bs) s.blocks in
  { s with blocks }
