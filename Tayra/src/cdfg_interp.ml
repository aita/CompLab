open Cdfg

let array_inputs (f : func) inputs =
  List.filter_map (fun (p, i) -> match (p, i) with
      | Tast.P_array a, Interp.Array m -> Some (a.aname, m) | _ -> None)
    (List.combine f.source.params inputs)

let initial_mems f inputs =
  let args = array_inputs f inputs in
  let n = List.fold_left (fun acc m -> max acc (m.mid + 1)) 0 f.mems in
  let mems = Array.make n [||] in
  List.iter (fun m -> mems.(m.mid) <- (match m.kind with
      | Mem_rom c -> Array.copy c
      | Mem_local | Mem_arg -> Array.make m.depth 0)) f.mems;
  List.iter (fun m ->
      match (m.kind, List.assoc_opt m.origin.array args) with
      | Mem_arg, Some data ->
          Array.iteri (fun flat v ->
              let bank, addr = Lower.locate m.origin.dims m.origin.part flat in
              if bank = m.origin.bank then mems.(m.mid).(addr) <- Hwops.norm m.mwidth m.msigned v)
            data
      | _ -> ()) f.mems;
  mems

let scalar_inputs f inputs =
  List.filter_map (fun (p, i) -> match (p, i) with
      | Tast.P_scalar _, Interp.Scalar n -> Some n | _ -> None)
    (List.combine f.source.params inputs)
  |> Array.of_list

let stream_inputs f inputs =
  List.filter_map (fun (p, i) -> match (p, i) with
      | Tast.P_stream _, Interp.Stream l -> Some l | _ -> None)
    (List.combine f.source.params inputs)
  |> List.mapi (fun k l -> (k, Queue.of_seq (List.to_seq l)))

let collect f mems ret outs =
  let arrays = List.filter_map (function
      | Tast.P_array a when a.storage = Tast.Arg false ->
          let data = Array.init (Tast.size a) (fun flat ->
              let bank, addr = Lower.locate a.dims
                  (List.assoc_opt a.aname f.pragma.partitions) flat in
              let m = List.find (fun m -> m.kind = Mem_arg && m.origin.array = a.aname
                                          && m.origin.bank = bank) f.mems in
              mems.(m.mid).(addr)) in
          Some (a.aname, data)
      | _ -> None) f.source.params in
  let streams = List.filter_map (fun s ->
      if s.dir = Tast.Out then Some (s.sname, Option.value (List.assoc_opt s.sid outs) ~default:[])
      else None) f.streams in
  { Interp.ret; arrays; streams }

(* The machine state of one run. *)
type st = {
  vals : (int, int) Hashtbl.t;
  mems : int array array;
  params : int array;
  ins : (int * int Queue.t) list;
  outs : (int, int list) Hashtbl.t;     (* reversed *)
}

let get st (v : value) = try Hashtbl.find st.vals v.id with Not_found -> 0
let on st = function None -> true | Some p -> get st p <> 0

let exec st (i : instr) =
  let set x = match i.dst with Some d -> Hashtbl.replace st.vals d.id x | None -> () in
  let d () = Option.get i.dst in
  match i.op with
  | Const c -> set c
  | Param k -> let d = d () in set (Hwops.norm d.width d.signed st.params.(k))
  | Bin (o, a, b) -> set (Hwops.bin o (d ()) a (get st a) (get st b))
  | Not a -> set (Hwops.not_ (d ()) (get st a))
  | Ext a -> set (Hwops.ext (d ()) (get st a))
  | Mux (c, a, b) -> set (if get st c <> 0 then get st a else get st b)
  | Load (m, a) ->
      let mem = st.mems.(m) and k = get st a in
      set (if k >= 0 && k < Array.length mem then mem.(k) else 0)
  | Store (m, a, v, p) ->
      let mem = st.mems.(m) and k = get st a in
      if on st p && k >= 0 && k < Array.length mem then mem.(k) <- get st v
  | Recv (s, p) ->
      if on st p then (
        let q = List.assoc s st.ins in
        if Queue.is_empty q then failwith "read from an empty stream";
        set (Queue.pop q))
      else set 0
  | Send (s, v, p) ->
      if on st p then
        Hashtbl.replace st.outs s (get st v :: Option.value
            (Hashtbl.find_opt st.outs s) ~default:[])
  | Phi _ -> ()

(* Phis read their operands all at once, on the edge from [prev]. *)
let enter st (b : block) prev =
  let vals = List.filter_map (fun (i : instr) -> match (i.op, i.dst) with
      | Phi l, Some d -> Some (d.id, match List.assoc_opt prev l with Some v -> get st v | None ->
          0)
      | _ -> None) b.instrs in
  List.iter (fun (id, x) -> Hashtbl.replace st.vals id x) vals

let run ?(fuel = 50_000_000) f inputs =
  let st = { vals = Hashtbl.create 256; mems = initial_mems f inputs;
             params = scalar_inputs f inputs; ins = stream_inputs f inputs;
             outs = Hashtbl.create 4 } in
  let rec go bid prev fuel =
    if fuel = 0 then failwith "out of fuel";
    let b = f.blocks.(bid) in
    enter st b prev;
    List.iter (exec st) b.instrs;
    match b.term with
    | Jump t -> go t bid (fuel - 1)
    | Branch (c, t, e) -> go (if get st c <> 0 then t else e) bid (fuel - 1)
    | Return r -> Option.map (get st) r
  in
  let ret = go f.entry (-1) fuel in
  let outs = Hashtbl.fold (fun k l acc -> (k, List.rev l) :: acc) st.outs [] in
  collect f st.mems ret outs
