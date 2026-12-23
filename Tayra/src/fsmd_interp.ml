open Fsmd
module C = Cdfg

let mask w v = if w >= 63 then v else v land ((1 lsl w) - 1)
let sext w v = let v = mask w v in if w < 63 && v land (1 lsl (w - 1)) <> 0 then v -
    (1 lsl w) else v

(* A unit's state: the multiplier's pipeline, the divider's registers. *)
type unit_st = {
  pipe : int array;
  mutable n : int; mutable d : int; mutable quo : int; mutable rem : int;
  mutable sa : bool; mutable sb : bool;
}

type st = {
  m : Fsmd.t;
  regs : int array;
  units : unit_st array;
  mems : int array array;
  q : (int * int, int) Hashtbl.t;           (* (memory, port) -> read data *)
  ins : (int, int Queue.t) Hashtbl.t;
  outs : (int, int list) Hashtbl.t;         (* reversed *)
  params : int array;
}

let div_out (fu : Bind.fu) u o =
  let w = fu.width in
  if o = 0 then mask w (if u.sa <> u.sb then - u.quo else u.quo)
  else mask w (if u.sa then - (mask w u.rem) else mask w u.rem)

let fu_value st (inputs : (int * (int * int * int) Lazy.t) list) u o =
  let fu = st.m.fus.(u) and us = st.units.(u) in
  match fu.kind with
  | Cost.R_mul -> us.pipe.(fu.latency - 1)
  | Cost.R_div -> div_out fu us o
  | Cost.R_add -> (
      match List.assoc_opt u inputs with
      | Some l -> let a, b, sel = Lazy.force l in mask fu.width (if sel land 1 =
          1 then a - b else a + b)
      | None -> 0)
  | Cost.R_cmp -> (
      match List.assoc_opt u inputs with
      | Some l ->
          let a, b, sel = Lazy.force l in
          let x = sext fu.width a and y = sext fu.width b in
          Bool.to_int (match sel with 0 -> a = b | 1 -> a <> b | 2 -> x < y | _ -> x <= y)
      | None -> 0)
  | _ -> 0

(* Evaluates a node; [inputs] are the combinational units' operands. *)
let rec eval st inputs n =
  let ev = eval st inputs in
  match n with
  | N_const (_, v) -> v
  | N_reg r -> mask st.m.regs.(r).rwidth st.regs.(r)
  | N_fu (u, o) -> fu_value st (Lazy.force inputs) u o
  | N_mem (k, p) -> Option.value (Hashtbl.find_opt st.q (k, p)) ~default:0
  | N_stream s -> (match Hashtbl.find_opt st.ins s with
      | Some q when not (Queue.is_empty q) -> Queue.peek q | _ -> 0)
  | N_param p -> st.params.(p)
  | N_not (w, a) -> mask w (lnot (ev a))
  | N_ext (signed, from, to_, a) ->
      let v = ev a in
      if to_ <= from then mask to_ v else if signed then mask to_ (sext from v) else v
  | N_mux (_, c, a, b) -> if ev c <> 0 then ev a else ev b
  | N_bin (op, signed, w, a, b) -> bin op signed w (Fsmd.width st.m a) (ev a) (ev b)

and bin op signed w wa a b =
  let s x = if signed then sext wa x else x in
  match op with
  | C.Add -> mask w (a + b) | C.Sub -> mask w (a - b) | C.Mul -> mask w (a * b)
  | C.And -> a land b | C.Or -> a lor b | C.Xor -> a lxor b
  | C.Shl -> if b >= w || b < 0 then 0 else mask w (a lsl b)
  | C.Shr -> if signed then mask w (sext wa a asr min b 62) else if b >= 62
      || b < 0 then 0 else a lsr b
  | C.Eq -> Bool.to_int (a = b) | C.Ne -> Bool.to_int (a <> b)
  | C.Lt -> Bool.to_int (s a < s b) | C.Le -> Bool.to_int (s a <= s b)
  | C.Div | C.Mod -> failwith "Fsmd_interp: inline division"

(* The operands of the units used in a state, each evaluated on demand. *)
let unit_inputs st (s : state) =
  let rec inputs = lazy (List.map (fun (i : fu_input) ->
      (i.fu, lazy (eval st inputs i.a, eval st inputs i.b, i.sel))) s.fu_in) in
  inputs

(* One clock edge for the units ([en] high). Every input is read before
   any unit moves: they are all sampled at the same edge. *)
let step_units st (s : state) inputs =
  let sampled = Array.mapi (fun u _ -> match List.assoc_opt u (Lazy.force inputs) with
      | Some l -> let a, b, _ = Lazy.force l in (a, b, true)
      | None -> (0, 0, false)) st.m.fus in
  Array.iteri (fun u (fu : Bind.fu) ->
      let us = st.units.(u) in
      let a, b, go = sampled.(u) in
      let w = fu.width in
      match fu.kind with
      | Cost.R_mul ->
          for k = fu.latency - 1 downto 1 do us.pipe.(k) <- us.pipe.(k - 1) done;
          us.pipe.(0) <- mask w (a * b)
      | Cost.R_div ->
          let neg x = sext w x < 0 in
          let na = if neg a then mask w (- a) else a and nb = if neg b then mask w (- b) else b in
          let n_in = if go then na else us.n and d_in = if go then nb else us.d in
          let rem_in = if go then 0 else us.rem and q_in = if go then 0 else us.quo in
          let shifted = (mask w rem_in lsl 1) lor ((n_in lsr (w - 1)) land 1) in
          let ge = shifted >= d_in in
          if go then (us.sa <- neg a; us.sb <- neg b; us.d <- nb);
          us.n <- mask w (n_in lsl 1);
          us.quo <- mask w ((q_in lsl 1) lor Bool.to_int ge);
          us.rem <- (if ge then shifted - d_in else shifted)
      | _ -> ()) st.m.fus;
  ignore s

let guard st inputs = function Some g -> eval st inputs g <> 0 | None -> true

(* One cycle in state [s]: the next state, or the same one when stalled. *)
let cycle st (s : state) result =
  let inputs = unit_inputs st s in
  let ev = eval st inputs in
  let has_data k = match Hashtbl.find_opt st.ins k with Some q -> not (Queue.is_empty q) | None ->
      false in
  let stalled = List.exists (fun (k, p) -> guard st inputs p && not (has_data k)) s.recvs in
  if stalled then `Stay
  else (
    let sets = List.filter_map (fun (r, n, g) -> if guard st inputs g then Some (r,
        ev n) else None) s.sets in
    let reads = List.map (fun (r : mem_req) -> ((r.mem, r.port), r.mem, ev r.addr)) s.mem_reqs in
    let writes = List.filter_map (fun (r : mem_req) -> match r.write with
        | Some (d, p) when guard st inputs p -> Some (r.mem, ev r.addr, ev d) | _ ->
            None) s.mem_reqs in
    let pops = List.filter (fun (_, p) -> guard st inputs p) s.recvs in
    let pushes = List.filter_map (fun (k, d, p) -> if guard st inputs p then Some (k,
        ev d) else None) s.sends in
    let next = match s.next with
      | Goto t -> `To t
      | If (c, a, b) -> `To (if ev c <> 0 then a else b)
      | Finish r -> result := Option.map ev r; `Done in
    step_units st s inputs;
    List.iter (fun (key, k, a) ->
        let mem = st.mems.(k) in
        Hashtbl.replace st.q key (if a >= 0 && a < Array.length mem then mem.(a) else 0)) reads;
    List.iter (fun (k, a, d) -> let mem = st.mems.(k) in
                if a >= 0 && a < Array.length mem then mem.(a) <- d) writes;
    List.iter (fun (k, _) -> ignore (Queue.pop (Hashtbl.find st.ins k))) pops;
    List.iter (fun (k, d) -> Hashtbl.replace st.outs k
                  (d :: Option.value (Hashtbl.find_opt st.outs k) ~default:[])) pushes;
    List.iter (fun (r, v) -> st.regs.(r) <- v) sets;
    next)

let pattern w v = mask w v

let start st (m : Fsmd.t) inputs =
  let scalars = List.filter_map (fun (p, i) -> match (p, i) with
      | Tast.P_scalar _, Interp.Scalar n -> Some n | _ -> None)
          (List.combine m.func.source.params inputs) in
  List.iteri (fun k n -> st.params.(k) <- pattern (List.nth m.func.params k).pwidth n) scalars;
  List.iter (fun (r, n) -> st.regs.(r) <- eval st (lazy []) n) m.params

let run ?(limit = 20_000_000) (m : Fsmd.t) inputs =
  let f = m.func in
  let mems = Cdfg_interp.initial_mems f inputs in
  List.iter (fun (x : C.mem) -> mems.(x.mid) <- Array.map (pattern x.mwidth) mems.(x.mid)) f.mems;
  let ins = Hashtbl.create 4 in
  let streams = List.filter_map (fun (p, i) -> match (p, i) with
      | Tast.P_stream _, Interp.Stream l -> Some l | _ -> None)
          (List.combine f.source.params inputs) in
  List.iter2 (fun (cs : C.stream) l ->
      Hashtbl.replace ins cs.sid (Queue.of_seq (List.to_seq (List.map (pattern cs.swidth) l))))
    f.streams streams;
  let st = { m; regs = Array.make (Array.length m.regs) 0;
             units = Array.map (fun (fu : Bind.fu) -> { pipe = Array.make (max 1 fu.latency) 0; n =
                 0;
                                                        d = 0; quo = 0; rem = 0; sa = false; sb =
                                                            false })
                 m.fus;
             mems; q = Hashtbl.create 8; ins; outs = Hashtbl.create 4;
             params = Array.make (List.length f.params) 0 } in
  start st m inputs;
  let result = ref None in
  let rec go sid cycles =
    if cycles > limit then failwith "Fsmd_interp: the machine does not finish";
    match cycle st m.states.(sid) result with
    | `Stay -> go sid (cycles + 1)
    | `To t -> go t (cycles + 1)
    | `Done -> cycles + 1
  in
  let cycles = go m.entry 1 in
  let ret = match (f.ret, !result) with
    | Some (w, s), Some v -> Some (Hwops.norm w s v) | _ -> None in
  List.iter (fun (x : C.mem) -> mems.(x.mid) <- Array.map
      (Hwops.norm x.mwidth x.msigned) mems.(x.mid))
    f.mems;
  let outs = Hashtbl.fold (fun k l acc ->
      let s = List.find (fun (x : C.stream) -> x.sid = k) f.streams in
      (k, List.rev_map (Hwops.norm s.swidth s.ssigned) l) :: acc) st.outs [] in
  (Cdfg_interp.collect f mems ret outs, cycles)
