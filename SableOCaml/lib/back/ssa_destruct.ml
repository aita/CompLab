(* Leaving SSA: φs become parallel copies on edges, then ordinary moves
   (port of Sable/sable/ssa/destruct.py). *)

open Sable_ir
open Quad

(** Put a parallel copy [(d, s)] in sequence; [fresh] breaks the cycles. *)
let sequentialize (par : (temp * operand) list) (fresh : temp) : (temp * operand) list =
  let pending = ref (List.filter (fun (d, s) -> s <> Temp d) par) in
  let out = ref [] in
  let rec remove_first x = function [] -> [] | y :: r -> if y = x then r else y :: remove_first x r in
  while !pending <> [] do
    let reads = List.filter_map (fun (_, s) -> match s with Temp t -> Some t | Imm _ -> None) !pending in
    match List.find_opt (fun (d, _) -> not (List.mem d reads)) !pending with
    | Some ((d, s) as c) ->
      out := (d, s) :: !out;
      pending := remove_first c !pending
    | None -> (
      match !pending with
      | (d, s) :: rest ->
        out := (fresh, s) :: !out;
        pending := (d, Temp fresh) :: rest
      | [] -> ())
  done;
  List.rev !out

let destruct (f : function_) =
  ignore (Cfg.split_critical_edges f);
  let copies : (block_id, (temp * operand) list) Ordered_table.t = Ordered_table.create () in
  List.iter
    (fun b ->
      List.iter
        (fun p ->
          List.iter
            (fun (pred, a) ->
              let l = Option.value ~default:[] (Ordered_table.find_opt copies pred) in
              Ordered_table.replace copies pred (l @ [ (p.pdst, a) ]))
            p.pargs)
        b.phis;
      b.phis <- [])
    (blocks f);
  Ordered_table.iter
    (fun pred par ->
      let blk = block f pred in
      (match blk.term with
       | Jump _ -> ()
       | _ -> failwith (Printf.sprintf "B%d ends in a branch but feeds φs" pred));
      let fresh = new_temp f in
      let seq = sequentialize par fresh in
      blk.body <- blk.body @ List.map (fun (d, s) -> Copy { dst = d; src = s }) seq)
    copies

(** Out of SSA at -O (doc/21-backopt.md §10, G): a copy [d := v] at the end of
    a loop's latch, where [v] has one definition and the two never interfere,
    is removed by naming [v] [d] throughout (destruct.py's merge_latch_copies);
    returns how many. *)
let merge_latch_copies (f : function_) : int =
  let module IS = Layout.IS in
  let merged = ref 0 in
  let stop = ref false in
  let round = ref 0 in
  while (not !stop) && !round < 64 do
    incr round;
    let dinfo = Dom.dominators f in
    let _, live_out = Layout.liveness f in
    let defs = Hashtbl.create 64 in
    List.iter
      (fun b ->
        List.iteri
          (fun k q ->
            List.iter (fun t -> Hashtbl.replace defs t ((b.id, k) :: (try Hashtbl.find defs t with Not_found -> []))) (Quad.defs q))
          b.body)
      (blocks f);
    let defs_of t = List.rev (try Hashtbl.find defs t with Not_found -> []) in
    let after b k =
      let blk = block f b in
      let live = ref (IS.union (try Hashtbl.find live_out b with Not_found -> IS.empty) (IS.of_list (term_uses blk.term))) in
      let tail = List.filteri (fun i _ -> i > k) blk.body in
      List.iter
        (fun q ->
          live := IS.diff !live (IS.of_list (Quad.defs q));
          live := IS.union !live (IS.of_list (Quad.uses q)))
        (List.rev tail);
      !live
    in
    let mergeable d v =
      if List.mem v f.params || f.link = Some v then false
      else
        match defs_of v with
        | [ (vb, vk) ] ->
          (not (IS.mem d (after vb vk)))
          && List.for_all
               (fun (b, k) ->
                 match List.nth (block f b).body k with
                 | Copy { src = Temp s; _ } when s = v -> true
                 | _ -> not (IS.mem v (after b k)))
               (defs_of d)
        | _ -> false
    in
    let in_rpo b = List.mem b dinfo.rpo in
    let found = ref None in
    List.iter
      (fun b ->
        if !found = None then
          match b.term with
          | Jump { target } when in_rpo target && in_rpo b.id && Dom.dominates dinfo target b.id ->
            let rec scan = function
              | Copy { dst; src = Temp s } :: rest ->
                if s <> dst && mergeable dst s then found := Some (dst, s) else scan rest
              | Copy _ :: rest -> scan rest
              | _ -> ()
            in
            scan (List.rev b.body)
          | _ -> ())
      (blocks f);
    match !found with
    | None -> stop := true
    | Some (d, v) ->
      let ren o = if o = Temp v then Temp d else o in
      List.iter
        (fun b ->
          List.iter
            (fun q ->
              map_operands ren q;
              match q with
              | Bin r when r.dst = v -> r.dst <- d
              | Copy r when r.dst = v -> r.dst <- d
              | Load r when r.dst = v -> r.dst <- d
              | FrameAddr r when r.dst = v -> r.dst <- d
              | Addr r when r.dst = v -> r.dst <- d
              | Call r when r.dst = Some v -> r.dst <- Some d
              | _ -> ())
            b.body;
          map_term_operands ren b.term;
          b.body <- List.filter (function Copy { dst; src = Temp s } -> s <> dst | _ -> true) b.body)
        (blocks f);
      incr merged
  done;
  !merged
