open Cdfg

type itv = { lo : int; hi : int }

let full (v : value) = let lo, hi = Ty.range { Ty.width = v.width; signed = v.signed; kind =
    Ty.Bitint } in
  if v.width = 1 && v.signed then { lo = -1; hi = 0 } else { lo; hi }

let join a b = { lo = min a.lo b.lo; hi = max a.hi b.hi }
let fits (v : value) i = let f = full v in i.lo >= f.lo && i.hi <= f.hi
let big = 1 lsl 40

(* The interval of [op] at type [d], or the whole type when it may wrap. *)
let transfer (d : value) get op =
  let clip i = if fits d i then i else full d in
  let small i = abs i.lo < big && abs i.hi < big in
  match op with
  | Const k -> let k = Hwops.norm d.width d.signed k in { lo = k; hi = k }
  | Bin (Add, a, b) -> let x = get a and y = get b in clip { lo = x.lo + y.lo; hi = x.hi + y.hi }
  | Bin (Sub, a, b) -> let x = get a and y = get b in clip { lo = x.lo - y.hi; hi = x.hi - y.lo }
  | Bin (Mul, a, b) ->
      let x = get a and y = get b in
      if small x && small y then
        let ps = [ x.lo * y.lo; x.lo * y.hi; x.hi * y.lo; x.hi * y.hi ] in
        clip { lo = List.fold_left min max_int ps; hi = List.fold_left max min_int ps }
      else full d
  | Bin (And, a, b) ->
      let x = get a and y = get b in
      if x.lo >= 0 && y.lo >= 0 then { lo = 0; hi = min x.hi y.hi }
      else if x.lo >= 0 then { lo = 0; hi = x.hi } else if y.lo >= 0 then { lo = 0; hi =
          y.hi } else full d
  | Bin ((Or | Xor), a, b) ->
      let x = get a and y = get b in
      if x.lo >= 0 && y.lo >= 0 then
        let rec ones n = if n >= max x.hi y.hi then n else ones ((2 * n) + 1) in
        clip { lo = 0; hi = ones 0 }
      else full d
  | Bin (Shl, a, b) -> (
      let x = get a and y = get b in
      if y.lo = y.hi && y.lo >= 0 && y.lo < 30 && small x then
        clip { lo = x.lo lsl y.lo; hi = x.hi lsl y.lo } else full d)
  | Bin (Shr, a, b) -> (
      let x = get a and y = get b in
      if y.lo = y.hi && y.lo >= 0 && y.lo < 62 then { lo = x.lo asr y.lo; hi = x.hi asr y.lo }
      else if x.lo >= 0 then { lo = 0; hi = x.hi } else full d)
  | Bin (Mod, a, b) ->
      let x = get a and y = get b in
      if x.lo >= 0 && y.lo >= 1 then { lo = 0; hi = min x.hi (y.hi - 1) } else full d
  | Bin (Div, a, b) ->
      let x = get a and y = get b in
      if x.lo >= 0 && y.lo >= 1 then { lo = 0; hi = x.hi } else full d
  | Bin ((Eq | Ne | Lt | Le), _, _) -> { lo = 0; hi = 1 }
  | Ext a -> let x = get a in if fits d x then x else full d
  | Mux (_, a, b) -> join (get a) (get b)
  | Not _ | Param _ | Load _ | Recv _ | Phi _ | Store _ | Send _ -> full d

(* ---------- ranges with edge refinement and widening ---------- *)

(* What a branch says about a value on one of its edges. *)
let refine (f : func) defs (src : int) (dst : int) (v : value) i get =
  match f.blocks.(src).term with
  | Branch (c, t, e) when t <> e -> (
      let taken = dst = t in
      match Hashtbl.find_opt defs c.id with
      | Some (Bin (op, a, b)) -> (
          let k x = let r = get x in if r.lo = r.hi then Some r.lo else None in
          let cap lo hi = { lo = max i.lo lo; hi = min i.hi hi } in
          match (op, taken) with
          | Lt, true when a.id = v.id -> (match k b with Some n -> cap min_int (n - 1) | None -> i)
          | Le, true when a.id = v.id -> (match k b with Some n -> cap min_int n | None -> i)
          | Lt, false when a.id = v.id -> (match k b with Some n -> cap n max_int | None -> i)
          | Lt, true when b.id = v.id -> (match k a with Some n -> cap (n + 1) max_int | None -> i)
          | _ -> i)
      | _ -> i)
  | _ -> i

let thresholds (f : func) =
  let ts = ref [] in
  Array.iter (fun b -> List.iter (fun (i : instr) -> match i.op with
      | Const k -> ts := k :: (k + 1) :: (k - 1) :: !ts | _ -> ()) b.instrs) f.blocks;
  List.sort_uniq compare !ts

let widen ts old nw (v : value) =
  let f = full v in
  let lo = if nw.lo < old.lo then
      List.fold_left (fun acc t -> if t <= nw.lo && t > acc then t else acc) f.lo ts else old.lo in
  let hi = if nw.hi > old.hi then
      List.fold_left (fun acc t -> if t >= nw.hi && t < acc then t else acc) f.hi ts else old.hi in
  { lo = max lo f.lo; hi = min hi f.hi }

let ranges (f : func) =
  let r = Hashtbl.create 256 and defs = Hashtbl.create 256 in
  Array.iter (fun b -> List.iter (fun (i : instr) ->
      Option.iter (fun (d : value) -> Hashtbl.replace defs d.id i.op) i.dst) b.instrs) f.blocks;
  let get (v : value) = match Hashtbl.find_opt r v.id with Some i -> i | None -> full v in
  let ts = thresholds f in
  let rounds = ref 0 and changed = ref true in
  while !changed && !rounds < 100 do
    changed := false;
    incr rounds;
    Array.iter (fun (b : block) -> List.iter (fun (i : instr) -> match i.dst with
        | None -> ()
        | Some d ->
            let nw = match i.op with
              | Phi l ->
                  let ins = List.filter_map (fun (p, (x : value)) ->
                      if Hashtbl.mem r x.id then Some (refine f defs p b.bid x (get x) get)
                      else None) l in
                  (match ins with [] -> full d | i0 :: rest -> List.fold_left join i0 rest)
              | op -> transfer d get op in
            match Hashtbl.find_opt r d.id with
            | None -> Hashtbl.replace r d.id nw; changed := true
            | Some old ->
                let j = join old nw in
                if j <> old then (
                  let j = match i.op with Phi _ when !rounds > 2 -> widen ts old j d | _ -> j in
                  Hashtbl.replace r d.id j; changed := true)) b.instrs) f.blocks
  done;
  r

(* ---------- demanded bits ---------- *)

let demanded (f : func) =
  let dm = Hashtbl.create 256 in
  let get (v : value) = Option.value (Hashtbl.find_opt dm v.id) ~default:0 in
  let need (v : value) k =
    let k = min v.width k in
    if k > get v then (Hashtbl.replace dm v.id k; true) else false in
  let changed = ref true in
  while !changed do
    changed := false;
    let ( |= ) v k = if need v k then changed := true in
    Array.iter (fun (b : block) ->
        (match b.term with Branch (c, _, _) -> c |= c.width | Return (Some v) -> v |= v.width | _ ->
            ());
        List.iter (fun (i : instr) ->
            let k = match i.dst with Some d -> get d | None -> 0 in
            match i.op with
            | Bin ((Add | Sub | Mul | And | Or | Xor), a, c) -> a |= k; c |= k
            | Bin (Shl, a, c) -> a |= k; c |= c.width
            | Not a -> a |= k
            | Mux (c, a, e) -> c |= c.width; a |= k; e |= k
            | Phi l -> List.iter (fun (_, v) -> v |= k) l
            | Ext a -> if k <= a.width then a |= k else a |= a.width
            | op -> List.iter (fun (v : value) -> v |= v.width) (operands op)) b.instrs) f.blocks
  done;
  dm

(* ---------- rewriting ---------- *)

let bits_unsigned n = let rec go k = if n < 1 lsl k then k else go (k + 1) in max 1 (go 0)

(* The narrow type a value fits in: (width, signed). *)
let narrow_type (i : itv) =
  if i.lo >= 0 then (bits_unsigned i.hi, false)
  else (1 + max (bits_unsigned (- i.lo - 1)) (bits_unsigned (max i.hi 0)), true)

type st = { mutable next : int; mutable appends : (int * instr list) list }

let fresh st w s = st.next <- st.next + 1; { id = st.next; width = w; signed = s }

let narrowable = function
  | Bin ((Add | Sub | Mul | And | Or | Xor | Shl), _, _) | Not _ | Mux _ | Phi _ -> true
  | _ -> false

(* The instructions that compute [d] in [w] bits, ending with [d] itself
   redefined as the extension; phi operands are cut in their blocks. *)
let rewrite st (b : block) (i : instr) (d : value) (w, s) =
  let cut acc (x : value) =
    if x.width = w then (x, acc)
    else let y = fresh st w s in (y, acc @ [ { dst = Some y; op = Ext x } ]) in
  let n = fresh st w s in
  match i.op with
  | Phi l ->
      let l = List.map (fun (p, x) ->
          let y, code = cut [] x in
          st.appends <- st.appends @ [ (p, code) ];
          (p, y)) l in
      [ { dst = Some n; op = Phi l } ], [ { dst = Some d; op = Ext n } ]
  | op ->
      ignore b;
      let acc = ref [] in
      let op = map_operands (fun x ->
          match op with
          | Mux (c, _, _) when x.id = c.id -> x
          | Bin (Shl, _, k) when x.id = k.id -> x
          | _ -> let y, code = cut !acc x in acc := code; y) op in
      [], !acc @ [ { dst = Some n; op }; { dst = Some d; op = Ext n } ]

(* A comparison of operands that fit a narrower common type. *)
let narrow_compare st ranges (i : instr) =
  match i.op with
  | Bin ((Eq | Ne | Lt | Le) as o, a, c) -> (
      match (Hashtbl.find_opt ranges a.id, Hashtbl.find_opt ranges c.id) with
      | Some x, Some y ->
          let w, s = narrow_type (join x y) in
          if w < a.width then
            let a' = fresh st w s and c' = fresh st w s in
            Some [ { dst = Some a'; op = Ext a }; { dst = Some c'; op = Ext c };
                   { i with op = Bin (o, a', c') } ]
          else None
      | _ -> None)
  | _ -> None

let run (f : func) =
  let ranges = ranges f and dm = demanded f in
  let st = { next = Ifconv_ids.max_id f; appends = [] } in
  let changed = ref false in
  Array.iter (fun (b : block) ->
      let phis = ref [] in
      let body = List.concat_map (fun (i : instr) ->
          match (i.dst, narrow_compare st ranges i) with
          | _, Some code -> changed := true; code
          | Some d, None when narrowable i.op -> (
              let by_range = Option.map narrow_type (Hashtbl.find_opt ranges d.id) in
              let need = Option.value (Hashtbl.find_opt dm d.id) ~default:d.width in
              let w, s = match by_range with
                | Some (w, s) when w <= need -> (w, s)
                | _ -> (max 1 need, false) in
              if w >= d.width then [ i ]
              else (
                changed := true;
                let p, code = rewrite st b i d (w, s) in
                phis := !phis @ p;
                code))
          | _ -> [ i ]) b.instrs in
      (* New phis first, then the old phis' extensions and the rest. *)
      let is_phi (i : instr) = match i.op with Phi _ -> true | _ -> false in
      b.instrs <- !phis @ List.filter is_phi body @ List.filter (fun i -> not (is_phi i)) body)
    f.blocks;
  List.iter (fun (p, code) -> let pb = f.blocks.(p) in pb.instrs <- pb.instrs @ code) st.appends;
  !changed
