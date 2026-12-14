(* Loop optimisations on SSA: invariant code motion, range-check
   elimination and strength reduction (port of Sable/sable/loop/opts.py). *)

open Sable_ir
open Quad
open Forest

let defsite (f : function_) : (temp, block_id * quad) Hashtbl.t =
  let out = Hashtbl.create 64 in
  List.iter
    (fun b ->
      List.iter (fun p -> Hashtbl.replace out p.pdst (b.id, Phi p)) b.phis;
      List.iter (fun q -> List.iter (fun t -> Hashtbl.replace out t (b.id, q)) (defs q)) b.body)
    (blocks f);
  out

let sorted_blocks l = List.sort compare (Pyset.elements l.blocks)

(* -------------------------------------------------------------- LICM *)

let licm (f : function_) (loops : loop list) : int =
  let moved = ref 0 in
  List.iter
    (fun l ->
      let pre = block f (Option.get l.preheader) in
      let inside = Hashtbl.create 64 in
      Pyset.iter
        (fun b ->
          let blk = block f b in
          List.iter (fun p -> Hashtbl.replace inside p.pdst ()) blk.phis;
          List.iter (fun q -> List.iter (fun t -> Hashtbl.replace inside t ()) (defs q)) blk.body)
        l.blocks;
      let invariant = function Imm _ -> true | Temp t -> not (Hashtbl.mem inside t) in
      let changed = ref true in
      while !changed do
        changed := false;
        List.iter
          (fun b ->
            let blk = block f b in
            blk.body <-
              List.filter
                (fun q ->
                  match q with
                  | (Bin _ | Addr _ | FrameAddr _) when List.for_all invariant (operands q) ->
                    pre.body <- pre.body @ [ q ];
                    Hashtbl.remove inside (List.hd (defs q));
                    incr moved;
                    changed := true;
                    false
                  | _ -> true)
                blk.body)
          (sorted_blocks l)
      done)
    loops;
  !moved

(* ----------------------------------------------- induction variables *)

type basic_iv = {
  phi : phi;
  init : operand;
  step : int64;
  inc : temp;
  inc_block : block_id;
  loop : loop;
  mutable whole : (int64 * int64) option;
  mutable after : (int64 * int64) option;
  mutable test_ok : block_id option;
}

(** Find the exit test that bounds a ±1 induction variable. *)
let bound_iv (f : function_) (iv : basic_iv) (d : Dom.t) =
  match iv.init with
  | Imm c0 when iv.step = 1L || iv.step = -1L ->
    let i = iv.phi.pdst in
    let exception Done in
    (try
       Pyset.iter
         (fun b ->
           match (block f b).term with
           | Branch { rel; a = Temp a; b = Imm n; then_; else_ } when a = i ->
             List.iter
               (fun (rel, stay) ->
                 if Pyset.mem iv.loop.blocks stay && List.length (Dom.preds d stay) = 1
                    && Dom.dominates d stay iv.inc_block then begin
                   let set w a = iv.whole <- Some w; iv.after <- Some a; iv.test_ok <- Some stay; raise Done in
                   if iv.step = 1L && rel = NE && c0 <= n then set (c0, n) (c0, Int64.pred n)
                   else if iv.step = 1L && rel = LT && c0 <= n then set (c0, n) (c0, Int64.pred n)
                   else if iv.step = -1L && rel = NE && c0 >= n then set (n, c0) (Int64.succ n, c0)
                   else if iv.step = -1L && rel = GT && c0 >= n then set (n, c0) (Int64.succ n, c0)
                 end)
               [ (rel, then_); (negate rel, else_) ]
           | _ -> ())
         iv.loop.blocks
     with Done -> ())
  | _ -> ()

let basic_ivs (f : function_) (l : loop) (d : Dom.t) : basic_iv list =
  match l.latches, l.preheader with
  | [ latch ], Some pre ->
    let where = defsite f in
    List.filter_map
      (fun phi ->
        let keys = List.sort_uniq compare (List.map fst phi.pargs) in
        if keys <> List.sort_uniq compare [ pre; latch ] then None
        else
          match phi_get phi latch with
          | Temp inc when Hashtbl.mem where inc -> (
            let ib, q = Hashtbl.find where inc in
            match q with
            | Bin { op; a; b; _ } when Pyset.mem l.blocks ib -> (
              let me = Temp phi.pdst in
              let step =
                match op, a, b with
                | ADD, a, Imm s when a = me -> Some s
                | ADD, Imm s, b when b = me -> Some s
                | SUB, a, Imm s when a = me -> Some (Int64.neg s)
                | _ -> None
              in
              match step with
              | None -> None
              | Some step ->
                let iv = { phi; init = phi_get phi pre; step; inc; inc_block = ib; loop = l; whole = None;
                           after = None; test_ok = None } in
                bound_iv f iv d;
                Some iv)
            | _ -> None)
          | _ -> None)
      (block f l.header).phis
  | _ -> []

let checkelim (f : function_) (loops : loop list) (d : Dom.t) : int =
  let removed = ref 0 in
  List.iter
    (fun l ->
      let ivs = Hashtbl.create 8 in
      List.iter (fun iv -> if iv.whole <> None then Hashtbl.replace ivs iv.phi.pdst iv) (basic_ivs f l d);
      if Hashtbl.length ivs > 0 then begin
        let where = defsite f in
        let rec rng o b =
          match o with
          | Imm v -> Some (v, v)
          | Temp t when Hashtbl.mem ivs t ->
            let iv = Hashtbl.find ivs t in
            if Dom.dominates d (Option.get iv.test_ok) b then iv.after else iv.whole
          | Temp t when Hashtbl.mem where t -> (
            match snd (Hashtbl.find where t) with
            | Bin { op = (ADD | SUB) as op; a; b = Imm k; _ } -> (
              match rng a b with
              | Some (lo, hi) ->
                let k = if op = ADD then k else Int64.neg k in
                Some (Int64.add lo k, Int64.add hi k)
              | None -> None)
            | Bin { op = SUB; a = Imm c; b = x; _ } -> (
              match rng x b with Some (lo, hi) -> Some (Int64.sub c hi, Int64.sub c lo) | None -> None)
            | _ -> None)
          | _ -> None
        in
        Pyset.iter
          (fun b ->
            let blk = block f b in
            blk.body <-
              List.filter
                (fun q ->
                  match q with
                  | Check { rel = LEU; a; b = Imm hi; _ } -> (
                    match rng a b with
                    | Some (lo, top) when 0L <= lo && top <= hi -> incr removed; false
                    | _ -> true)
                  | _ -> true)
                blk.body)
          l.blocks
      end)
    loops;
  !removed

(* ------------------------------------------------ strength reduction *)

let strength_reduce (f : function_) (loops : loop list) (d : Dom.t) : int =
  let count = ref 0 in
  List.iter
    (fun l ->
      let ivs = Hashtbl.create 8 in
      List.iter (fun iv -> Hashtbl.replace ivs iv.phi.pdst iv) (basic_ivs f l d);
      if Hashtbl.length ivs > 0 then begin
        let preid = Option.get l.preheader in
        let pre = block f preid in
        let latch = List.hd l.latches in
        List.iter
          (fun b ->
            let blk = block f b in
            (* Python enumerates the live list while inserting into it: index by index *)
            let k = ref 0 in
            while !k < List.length blk.body do
              let q = List.nth blk.body !k in
              (match q with
               | Bin { dst; op = (MUL | SHL) as op; a = Temp a; b = Imm v } when Hashtbl.mem ivs a ->
                 let c = if op = MUL then v else Int64.shift_left 1L (Int64.to_int v land 63) in
                 let iv = Hashtbl.find ivs a in
                 let start = new_temp f in
                 pre.body <- pre.body @ [ Bin { dst = start; op = MUL; a = iv.init; b = Imm c } ];
                 let p = new_temp f in
                 let nxt = new_temp f in
                 let hb = block f l.header in
                 hb.phis <- hb.phis @ [ { pdst = p; pargs = [ (preid, Temp start); (latch, Temp nxt) ] } ];
                 let ib = block f iv.inc_block in
                 let rec index j = function
                   | [] -> failwith "strength_reduce: no increment"
                   | x :: r -> if List.mem iv.inc (defs x) then j else index (j + 1) r
                 in
                 let at = index 0 ib.body in
                 let ins = Bin { dst = nxt; op = ADD; a = Temp p; b = Imm (Int64.mul c iv.step) } in
                 (* replace q first: an earlier increment in the same block would shift it *)
                 blk.body <- List.mapi (fun j x -> if j = !k then Copy { dst; src = Temp p } else x) blk.body;
                 ib.body <- List.concat (List.mapi (fun j x -> if j = at then [ x; ins ] else [ x ]) ib.body);
                 incr count
               | _ -> ());
              incr k
            done)
          (sorted_blocks l)
      end)
    loops;
  !count
