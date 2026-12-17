(* Leaving SSA: φs become parallel copies on edges, then ordinary moves.

   Python counterpart: Sable/sable/ssa/destruct.py.
   Book: Sable/doc/04-ssa.md §7, §8; Sable/doc/21-backopt.md §7.
   Algorithm: Briggs et al. (1998) and Boissinot et al. (2009): φs as parallel copies on split edges. *)

open Sable_ir
open Quad

(** Put a parallel copy [(d, s)] in sequence; [fresh] breaks the cycles. *)
let sequentialize (par : (temp * operand) list) (fresh : temp) : (temp * operand) list =
  let rec remove_first x = function [] -> [] | y :: r -> if y = x then r else y :: remove_first x r in
  let rec go out = function
    | [] -> List.rev out
    | (d0, s0) :: rest as pending ->
      let reads = List.filter_map (fun (_, s) -> match s with Temp t -> Some t | Imm _ -> None) pending in
      (match List.find_opt (fun (d, _) -> not (List.mem d reads)) pending with
       | Some c -> go (c :: out) (remove_first c pending)
       (* a cycle: the first copy's source goes to [fresh], and the copy reads it from there *)
       | None -> go ((fresh, s0) :: out) ((d0, Temp fresh) :: rest))
  in
  go [] (List.filter (fun (d, s) -> s <> Temp d) par)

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

(** Out of SSA at -O (doc/21-backopt.md §7, G): a copy [d := v] at the end of
    a loop's latch, where [v] has one definition and the two never interfere,
    is removed by naming [v] [d] throughout (destruct.py's merge_latch_copies);
    returns how many. *)
let merge_latch_copies (f : function_) : int =
  let module IS = Layout.IS in
  let round () =
    let dinfo = Dom.dominators f in
    let _, live_out = Layout.liveness f in
    let defs = Hashtbl.create 64 in
    List.iter
      (fun b -> List.iteri (fun k q -> List.iter (fun t -> Tbl.push defs t (b.id, k)) (Quad.defs q)) b.body)
      (blocks f);
    let defs_of t = List.rev (Tbl.list defs t) in
    (* live after the k-th instruction of b *)
    let after b k =
      let blk = block f b in
      let live = IS.union (Tbl.find_or live_out b ~default:IS.empty) (IS.of_list (term_uses blk.term)) in
      let tail = List.filteri (fun i _ -> i > k) blk.body in
      List.fold_left
        (fun live q -> IS.union (IS.diff live (IS.of_list (Quad.defs q))) (IS.of_list (Quad.uses q)))
        live (List.rev tail)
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
    (* the last copy of a latch that can be merged, in the first latch that has one *)
    let latch_copy b =
      match b.term with
      | Jump { target } when in_rpo target && in_rpo b.id && Dom.dominates dinfo target b.id ->
        let rec scan = function
          | Copy { dst; src = Temp s } :: _ when s <> dst && mergeable dst s -> Some (dst, s)
          | Copy _ :: rest -> scan rest
          | _ -> None
        in
        scan (List.rev b.body)
      | _ -> None
    in
    match List.find_map latch_copy (blocks f) with
    | None -> false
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
      true
  in
  let rec go merged n = if n < 64 && round () then go (merged + 1) (n + 1) else merged in
  go 0 0
