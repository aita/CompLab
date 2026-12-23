open Cdfg

type st = { f : func; mutable next : int; mutable extra : block list }

let fresh st (v : value) = st.next <- st.next + 1; { v with id = st.next }

let is_phi (i : instr) = match i.op with Phi _ -> true | _ -> false

(* [instrs] copied with operands renamed through [map] and fresh results,
   which are added to [map]. *)
let clone st map instrs =
  List.map (fun (i : instr) ->
      let op = map_operands (fun v -> Option.value (Hashtbl.find_opt map v.id) ~default:v) i.op in
      let dst = Option.map (fun d -> let d' = fresh st d in Hashtbl.replace map d.id d';
          d') i.dst in
      { dst; op }) instrs

let new_block st instrs term preds =
  let bid = Array.length st.f.blocks + List.length st.extra in
  let b = { bid; instrs; term; preds; loop = None } in
  st.extra <- st.extra @ [ b ];
  b

let rename_uses (f : func) skip map =
  let r v = Option.value (Hashtbl.find_opt map v.id) ~default:v in
  Array.iter (fun (b : block) -> if not (List.mem b.bid skip) then (
      b.instrs <- List.map (fun (i : instr) -> { i with op = map_operands r i.op }) b.instrs;
      b.term <- (match b.term with
          | Branch (c, t, e) -> Branch (r c, t, e) | Return (Some v) -> Return (Some (r v)) | t ->
              t)))
    f.blocks

let why (h : block) msg = Diag.warn Diag.none "loop at B%d is not pipelined: %s" h.bid msg

(* The shape check; returns (preheader, body, exit, test). *)
let shape (f : func) (h : block) =
  match h.term with
  | Branch (c, b, x) when b <> h.bid && x <> h.bid -> (
      let body = f.blocks.(b) and exit = f.blocks.(x) in
      let pre = List.filter (( <> ) b) h.preds in
      if body.term <> Jump h.bid || body.preds <> [ h.bid ] then
        Error "its body is not one block (inner loops, or branches left after if-conversion)"
      else if List.exists (fun i -> has_effect i.op) h.instrs then Error "its test has side effects"
      else if exit.preds <> [ h.bid ] then Error "its exit is shared"
      else
        match pre with [ p ] -> Ok (p, body, exit, c) | _ -> Error "it has several entries")
  | _ -> Error "its header does not branch to a body and an exit"

(* X: phis for the header's values read after the loop. *)
let exit_phis st (h : block) (body : block) (exit : block) (g : block) at0 atl hvals =
  let mx = Hashtbl.create 16 in
  let xphis = List.map (fun (hv : value) ->
      let r = fresh st hv in
      Hashtbl.replace mx hv.id r;
      { dst = Some r; op = Phi [ (g.bid, at0 hv); (body.bid, atl hv) ] }) hvals in
  rename_uses st.f [ h.bid; body.bid ] mx;
  exit.instrs <- xphis @ exit.instrs;
  exit.preds <- [ g.bid; body.bid ]

let rotate st (h : block) =
  let f = st.f in
  match shape f h with
  | Error msg -> why h msg; false
  | Ok (p, body, exit, c) ->
      let hphis = List.filter is_phi h.instrs and hcode = List.filter (fun i -> not
          (is_phi i)) h.instrs in
      let entry_of l q = List.assoc q l in
      let phis = List.map (fun (i : instr) -> match i.op with
          | Phi l -> (Option.get i.dst, entry_of l p, entry_of l body.bid) | _ ->
              assert false) hphis in
      (* G: the header's code on the initial values. *)
      let m0 = Hashtbl.create 16 in
      List.iter (fun (d, x, _) -> Hashtbl.replace m0 d.id x) phis;
      let gcode = clone st m0 hcode in
      let at m (v : value) = Option.value (Hashtbl.find_opt m v.id) ~default:v in
      let g = new_block st gcode (Branch (at m0 c, body.bid, exit.bid)) [ p ] in
      (* L: phis for the header's values, the body, then the header's code
         for the next iteration. *)
      let hvals = List.map (fun (d, _, _) -> d) phis @ List.filter_map (fun (i : instr) ->
          i.dst) hcode in
      let mb = Hashtbl.create 16 in
      let qs = List.map (fun (h : value) -> let q = fresh st h in Hashtbl.replace mb h.id q; (h,
          q)) hvals in
      let body_code = List.map (fun (i : instr) ->
          { i with op = map_operands (at mb) i.op }) body.instrs in
      let ml = Hashtbl.create 16 in
      List.iter (fun (d, _, y) -> Hashtbl.replace ml d.id (at mb y)) phis;
      let lcode = clone st ml hcode in
      let lphis = List.map (fun ((hv : value), (q : value)) ->
          { dst = Some q; op = Phi [ (g.bid, at m0 hv); (body.bid, at ml hv) ] }) qs in
      body.instrs <- lphis @ body_code @ lcode;
      body.term <- Branch (at ml c, body.bid, exit.bid);
      body.preds <- [ g.bid; body.bid ];
      body.loop <- h.loop;
      exit_phis st h body exit g (at m0) (at ml) hvals;
      let pb = f.blocks.(p) in
      pb.term <- (match pb.term with
          | Jump t when t = h.bid -> Jump g.bid
          | Branch (k, t, e) -> Branch (k, (if t = h.bid then g.bid else t), if e =
              h.bid then g.bid else e)
          | t -> t);
      h.instrs <- []; h.preds <- []; h.term <- Return None; h.loop <- None;
      true

let run (f : func) =
  let st = { f; next = Ifconv_ids.max_id f; extra = [] } in
  let heads = List.filter (fun (b : block) -> match b.loop with
      | Some { pipeline = Some _; _ } -> true | _ -> false) (Array.to_list f.blocks) in
  List.iter (fun (h : block) ->
      if not (rotate st h) then h.loop <- Option.map (fun l -> { l with pipeline =
          None }) h.loop) heads;
  f.blocks <- Array.append f.blocks (Array.of_list st.extra);
  Opt.run f
