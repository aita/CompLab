open Cdfg

(* ---------- substitution ---------- *)

type st = { subst : (int, value) Hashtbl.t; consts : (int, int) Hashtbl.t; mutable changed : bool }

let rec find st v = match Hashtbl.find_opt st.subst v.id with Some w -> find st w | None -> v
let cval st v = Hashtbl.find_opt st.consts (find st v).id

let replace st (d : value) v =
  if v.id <> d.id then (Hashtbl.replace st.subst d.id v; st.changed <- true)

(* ---------- one instruction ---------- *)

let is_c st v k = cval st v = Some k

(* The value an instruction is equal to, if any (an identity). *)
let identity st (d : value) op =
  let same (x : value) = x.width = d.width && x.signed = d.signed in
  match op with
  | Bin ((Add | Sub | Or | Xor | Shl | Shr), x, y) when is_c st y 0 && same x -> Some x
  | Bin ((Add | Or | Xor), x, y) when is_c st x 0 && same y -> Some y
  | Bin ((Mul | Div), x, y) when is_c st y 1 && same x -> Some x
  | Bin (Mul, x, y) when is_c st x 1 && same y -> Some y
  | Bin ((And | Or), x, y) when x.id = y.id && same x -> Some x
  | Ext x when same x -> Some x
  | Mux (_, a, b) when a.id = b.id -> Some a
  | Mux (c, a, b) when d.width = 1 && (not d.signed) && is_c st a 1 && is_c st b 0 && same c ->
      Some c
  | Phi l -> (
      let others = List.filter (fun (_, v) -> v.id <> d.id) l in
      match others with
      | (_, v) :: rest when List.for_all (fun (_, w) -> w.id = v.id) rest -> Some v
      | _ -> None)
  | _ -> None

(* [ne (ext b) 0] and [eq (ext b) 0] for a 1-bit [b]: see through the extension. *)
let through_ext st (d : value) op defs =
  let bit x = match Hashtbl.find_opt defs (find st x).id with
    | Some (Ext b) when b.width = 1 && not b.signed && d.width = 1 -> Some b
    | _ -> None in
  match op with
  | Bin (Ne, x, z) when is_c st z 0 -> bit x
  | _ -> None

let fold st (d : value) op =
  let c = cval st in
  match op with
  | Bin (o, x, y) -> (match (c x, c y, o) with
      | Some a, Some b, _ -> Some (Hwops.bin o d x a b)
      | _, Some 0, (Mul | And) | Some 0, _, (Mul | And) -> Some 0
      | _ -> None)
  | Not x -> Option.map (Hwops.not_ d) (c x)
  | Ext x -> Option.map (Hwops.ext d) (c x)
  | Mux (s, a, b) -> (match c s with Some s -> c (if s <> 0 then a else b) | None -> None)
  | Phi ((_, v) :: rest) -> (match c v with
      | Some k when List.for_all (fun (_, w) -> c w = Some k) rest -> Some k | _ -> None)
  | _ -> None

(* ext (ext a) is one extension of [a] when the inner one keeps a's value:
   it widens (or keeps the width and the signedness), or the outer one cuts
   at most to the inner width. *)
let ext_chain st defs (d : value) op =
  match op with
  | Ext m -> (
      match Hashtbl.find_opt defs (find st m).id with
      | Some (Ext a) ->
          let keeps = (m.width > a.width && (m.signed = a.signed || not a.signed))
                      || (m.width = a.width && m.signed = a.signed) in
          let cuts = m.width < a.width && d.width <= m.width in
          if keeps || cuts then Some (Ext a) else None
      | _ -> None)
  | _ -> None

let simplify_instr st defs (i : instr) =
  let op = map_operands (find st) i.op in
  let op = match i.dst with
    | Some d -> (match ext_chain st defs d op with Some o -> st.changed <- true; o | None -> op)
    | None -> op in
  match i.dst with
  | None -> Some { i with op }
  | Some d -> (
      Hashtbl.replace defs d.id op;
      match op with
      | Const k -> Hashtbl.replace st.consts d.id k; Some { i with op }
      | _ -> (
          match fold st d op with
          | Some k ->
              st.changed <- true;
              Hashtbl.replace st.consts d.id (Hwops.norm d.width d.signed k);
              Some { dst = Some d; op = Const (Hwops.norm d.width d.signed k) }
          | None -> (
              match (identity st d op, through_ext st d op defs) with
              | Some v, _ | None, Some v -> replace st d v; None
              | None, None -> Some { i with op })))

(* ---------- control flow ---------- *)

let remove_pred (b : block) p =
  b.preds <- List.filter (( <> ) p) b.preds;
  b.instrs <- List.map (fun (i : instr) -> match i.op with
      | Phi l -> { i with op = Phi (List.filter (fun (q, _) -> q <> p) l) }
      | _ -> i) b.instrs

let fold_branch st f (b : block) =
  match b.term with
  | Branch (c, t, e) -> (
      let c = find st c in
      match cval st c with
      | Some k ->
          let keep, drop = if k <> 0 then (t, e) else (e, t) in
          if drop <> keep then remove_pred f.blocks.(drop) b.bid;
          b.term <- Jump keep; st.changed <- true
      | None -> if t = e then (b.term <- Jump t; st.changed <- true) else b.term <- Branch (c, t,
          e))
  | Return (Some v) -> b.term <- Return (Some (find st v))
  | _ -> ()

let reachable f =
  let seen = Array.make (Array.length f.blocks) false in
  let rec go i = if not seen.(i) then (seen.(i) <- true; List.iter go (succs f.blocks.(i))) in
  go f.entry;
  seen

let prune f =
  let seen = reachable f in
  Array.iter (fun b -> if seen.(b.bid) then
      List.iter (fun p -> if not seen.(p) then remove_pred b p) b.preds) f.blocks;
  Array.iter (fun b -> if not seen.(b.bid) then (b.instrs <- []; b.preds <- [];
                                                 b.term <- Return None)) f.blocks

let retarget (b : block) ~from ~to_ =
  let r x = if x = from then to_ else x in
  b.term <- (match b.term with
      | Jump t -> Jump (r t)
      | Branch (c, t, e) -> Branch (c, r t, r e)
      | t -> t)

let rename_pred (b : block) ~from ~to_ =
  b.preds <- List.map (fun p -> if p = from then to_ else p) b.preds;
  b.instrs <- List.map (fun (i : instr) -> match i.op with
      | Phi l -> { i with op = Phi (List.map (fun (q, v) -> ((if q = from then to_ else q), v)) l) }
      | _ -> i) b.instrs

let has_phi (b : block) = List.exists (fun (i : instr) -> match i.op with Phi _ -> true | _ ->
    false) b.instrs

(* A jumps to B, and A is B's only predecessor: B joins A. *)
let merge st f (a : block) =
  match a.term with
  | Jump bid when bid <> a.bid && bid <> f.entry ->
      let b = f.blocks.(bid) in
      if b.preds = [ a.bid ] && b.loop = None && not (has_phi b) then (
        a.instrs <- a.instrs @ b.instrs;
        a.term <- b.term;
        List.iter (fun s -> rename_pred f.blocks.(s) ~from:bid ~to_:a.bid) (succs b);
        b.instrs <- []; b.preds <- []; b.term <- Return None;
        st.changed <- true)
  | _ -> ()

(* An empty block that only jumps on to a block without phis is skipped. *)
let skip_empty st f (e : block) =
  match e.term with
  | Jump c when e.instrs = [] && e.bid <> f.entry && c <> e.bid && e.loop = None
                && not (has_phi f.blocks.(c)) && e.preds <> [] ->
      let target = f.blocks.(c) in
      List.iter (fun p -> retarget f.blocks.(p) ~from:e.bid ~to_:c) e.preds;
      target.preds <- List.sort_uniq compare
          (List.filter (( <> ) e.bid) target.preds @ e.preds);
      e.preds <- []; e.term <- Return None;
      st.changed <- true
  | _ -> ()

(* ---------- value numbering within a block ---------- *)

let cse st (b : block) =
  let seen = Hashtbl.create 16 in
  b.instrs <- List.filter_map (fun (i : instr) ->
      match (i.dst, i.op) with
      | Some d, (Bin _ | Not _ | Ext _ | Mux _) -> (
          let key = (d.width, d.signed, i.op) in
          match Hashtbl.find_opt seen key with
          | Some v -> replace st d v; None
          | None -> Hashtbl.replace seen key d; Some i)
      | _ -> Some i) b.instrs

(* ---------- dead code ---------- *)

let dce f =
  let live = Hashtbl.create 256 in
  let mark v = Hashtbl.replace live v.id () in
  let defs = Hashtbl.create 256 in
  Array.iter (fun b ->
      List.iter (fun (i : instr) ->
          Option.iter (fun d -> Hashtbl.replace defs d.id i) i.dst;
          if has_effect i.op then List.iter mark (operands i.op)) b.instrs;
      match b.term with Branch (c, _, _) -> mark c | Return (Some v) -> mark v | _ -> ()) f.blocks;
  let rec close todo = match todo with
    | [] -> ()
    | id :: rest -> (
        match Hashtbl.find_opt defs id with
        | Some i -> close (List.fold_left (fun acc (v : value) ->
            if Hashtbl.mem live v.id then acc else (mark v; v.id :: acc)) rest (operands i.op))
        | None -> close rest) in
  close (Hashtbl.fold (fun k () acc -> k :: acc) live []);
  Array.iter (fun b -> b.instrs <- List.filter (fun (i : instr) ->
      has_effect i.op || match i.dst with Some d -> Hashtbl.mem live d.id | None -> false)
      b.instrs) f.blocks

let renumber f =
  let seen = reachable f in
  let order = List.filter (fun i -> seen.(i)) (List.init (Array.length f.blocks) Fun.id) in
  let order = f.entry :: List.filter (( <> ) f.entry) order in
  let map = Hashtbl.create 16 in
  List.iteri (fun n o -> Hashtbl.replace map o n) order;
  let m i = Hashtbl.find map i in
  f.blocks <- Array.of_list (List.map (fun o ->
      let b = f.blocks.(o) in
      let term = match b.term with
        | Jump t -> Jump (m t) | Branch (c, t, e) -> Branch (c, m t, m e) | t -> t in
      let instrs = List.map (fun (i : instr) -> match i.op with
          | Phi l -> { i with op = Phi (List.map (fun (q, v) -> (m q, v)) l) } | _ -> i) b.instrs in
      { b with bid = m o; preds = List.map m b.preds; term; instrs }) order);
  f.entry <- 0

(* ---------- driver ---------- *)

let sweep st f =
  let defs = Hashtbl.create 256 in
  Array.iter (fun b -> b.instrs <- List.filter_map (simplify_instr st defs) b.instrs) f.blocks;
  Array.iter (fun b -> b.instrs <- List.map (fun i -> { i with op = map_operands (find st) i.op })
                 b.instrs) f.blocks;
  Array.iter (fun b -> fold_branch st f b; cse st b) f.blocks;
  prune f;
  Array.iter (fun b -> merge st f b; skip_empty st f b) f.blocks;
  prune f

let run f =
  let st = { subst = Hashtbl.create 64; consts = Hashtbl.create 64; changed = true } in
  let rounds = ref 0 in
  while st.changed && !rounds < 50 do
    st.changed <- false;
    incr rounds;
    sweep st f
  done;
  Array.iter (fun b -> b.instrs <- List.map (fun i -> { i with op = map_operands (find st) i.op })
                 b.instrs; fold_branch st f b) f.blocks;
  dce f;
  renumber f;
  let used = Hashtbl.create 8 in
  Array.iter (fun b -> List.iter (fun (i : instr) -> match i.op with
      | Load (m, _) | Store (m, _, _, _) -> Hashtbl.replace used m () | _ -> ()) b.instrs) f.blocks;
  f.mems <- List.filter (fun m -> m.kind = Mem_arg || Hashtbl.mem used m.mid) f.mems
