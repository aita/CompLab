open Cdfg

let max_id (f : func) =
  Array.fold_left (fun acc (b : block) ->
      List.fold_left (fun acc (i : instr) ->
          List.fold_left (fun acc (v : value) -> max acc v.id)
            (match i.dst with Some d -> max acc d.id | None -> acc) (operands i.op)) acc b.instrs)
    0 f.blocks

type st = { f : func; mutable next : int; mutable entry_consts : instr list }

let fresh st w s = st.next <- st.next + 1; { id = st.next; width = w; signed = s }

let emit st acc op w s = let v = fresh st w s in (v, acc @ [ { dst = Some v; op } ])

let const st k w =
  let v = fresh st w false in
  st.entry_consts <- st.entry_consts @ [ { dst = Some v; op = Const k } ];
  v

let has_phi (b : block) = List.exists (fun (i : instr) -> match i.op with Phi _ -> true | _ -> false) b.instrs

(* An arm's instructions under predicate [p]. *)
let predicate st p (instrs : instr list) =
  List.fold_left (fun acc (i : instr) ->
      let both q = match q with
        | None -> (Some p, acc)
        | Some q -> let v, acc = emit st acc (Bin (And, p, q)) 1 false in (Some v, acc) in
      match i.op with
      | Store (m, a, d, q) -> let q, acc = both q in acc @ [ { i with op = Store (m, a, d, q) } ]
      | Send (s, d, q) -> let q, acc = both q in acc @ [ { i with op = Send (s, d, q) } ]
      | Recv (s, q) -> let q, acc = both q in acc @ [ { i with op = Recv (s, q) } ]
      | _ -> acc @ [ i ]) [] instrs

(* The join's phis: operands from [t] and [e] (blocks or the head itself)
   become one operand from [h]. *)
let merge_phis st (j : block) h c t e =
  let muxes = ref [] in
  j.instrs <- List.map (fun (i : instr) -> match (i.op, i.dst) with
      | Phi l, Some d ->
          let vt = List.assoc t l and ve = List.assoc e l in
          let m, code = emit st [] (Mux (c, vt, ve)) d.width d.signed in
          muxes := !muxes @ code;
          let rest = List.filter (fun (q, _) -> q <> t && q <> e) l in
          { i with op = Phi (rest @ [ (h, m) ]) }
      | _ -> i) j.instrs;
  j.preds <- List.filter (fun p -> p <> t && p <> e) j.preds @ [ h ];
  !muxes

let simple (f : func) (b : block) h = b.preds = [ h ] && b.loop = None && not (has_phi b) && b.bid <> f.entry

let size (b : block) = List.length b.instrs

let convert st limit (h : block) =
  let f = st.f in
  match h.term with
  | Branch (c, t, e) when t <> e && t <> h.bid && e <> h.bid -> (
      let bt = f.blocks.(t) and be = f.blocks.(e) in
      let jump (b : block) = match b.term with Jump x -> Some x | _ -> None in
      let notc () = let z = const st 0 1 in emit st [] (Bin (Eq, c, z)) 1 false in
      match (jump bt, jump be) with
      (* diamond *)
      | Some jt, Some je when jt = je && jt <> h.bid && simple f bt h.bid && simple f be h.bid
                             && size bt + size be <= limit ->
          let nc, code = notc () in
          let body = predicate st c bt.instrs @ code @ predicate st nc be.instrs in
          let mux = merge_phis st f.blocks.(jt) h.bid c t e in
          h.instrs <- h.instrs @ body @ mux;
          h.term <- Jump jt;
          List.iter (fun (b : block) -> b.instrs <- []; b.preds <- []; b.term <- Return None) [ bt; be ];
          true
      (* triangles: one arm goes straight to the join *)
      | Some jt, _ when jt = e && simple f bt h.bid && size bt <= limit ->
          let body = predicate st c bt.instrs in
          let mux = merge_phis st be h.bid c t h.bid in
          h.instrs <- h.instrs @ body @ mux;
          h.term <- Jump e;
          bt.instrs <- []; bt.preds <- []; bt.term <- Return None;
          true
      | _, Some je when je = t && simple f be h.bid && size be <= limit ->
          let nc, code = notc () in
          let body = code @ predicate st nc be.instrs in
          let mux = merge_phis st bt h.bid c h.bid e in
          h.instrs <- h.instrs @ body @ mux;
          h.term <- Jump t;
          be.instrs <- []; be.preds <- []; be.term <- Return None;
          true
      | _ -> false)
  | _ -> false

let run ?(limit = 64) (f : func) =
  let st = { f; next = max_id f; entry_consts = [] } in
  let changed = ref false in
  let again = ref true in
  while !again do
    again := false;
    (* Innermost first: a head whose arms branch no further. *)
    for k = Array.length f.blocks - 1 downto 0 do
      if convert st limit f.blocks.(k) then (again := true; changed := true)
    done
  done;
  let e = f.blocks.(f.entry) in
  e.instrs <- st.entry_consts @ e.instrs;
  !changed
