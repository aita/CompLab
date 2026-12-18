(* Shaping the control-flow graph: unreachable blocks, critical edges, order.

   Python counterpart: Sable/sable/cfg.py.
   Book: Sable/doc/03-quad.md, Sable/doc/07-select.md. *)

open Sable_ir
open Quad

module IS = Set.Make (Int)

(** Blocks reachable from the entry, in reverse postorder.  The depth-first
    search keeps its own stack of (block, next successor to visit). *)
let reachable (f : function_) : block_id list =
  let seen = Hashtbl.create 16 in
  Hashtbl.replace seen f.entry ();
  let rec dfs post = function
    | [] -> post
    | (b, k) :: rest ->
      (match List.nth_opt (successors (block f b).term) k with
       | None -> dfs (b :: post) rest
       | Some s when Hashtbl.mem seen s -> dfs post ((b, k + 1) :: rest)
       | Some s ->
         Hashtbl.replace seen s ();
         dfs post ((s, 0) :: (b, k + 1) :: rest))
  in
  dfs [] [ (f.entry, 0) ]

let remove_unreachable (f : function_) : block_id list =
  let keep = IS.of_list (reachable f) in
  let gone = List.filter (fun b -> not (IS.mem b keep)) (Ordered_table.keys f.blocks) in
  List.iter (Ordered_table.remove f.blocks) gone;
  List.iter
    (fun b ->
      List.iter (fun p -> p.pargs <- List.filter (fun (k, _) -> IS.mem k keep) p.pargs) b.phis)
    (blocks f);
  gone

(** A block that is only [jump B] is bypassed (not the entry, and only without φs). *)
let thread_jumps (f : function_) =
  let final b =
    let seen = Hashtbl.create 8 in
    let rec go b =
      let blk = block f b in
      match blk.term with
      | Jump { target }
        when b <> f.entry && blk.body = [] && blk.phis = [] && not (Hashtbl.mem seen b) ->
        Hashtbl.replace seen b ();
        if (block f target).phis <> [] then b else go target
      | _ -> b
    in
    go b
  in
  List.iter
    (fun blk ->
      match blk.term with
      | Jump r -> r.target <- final r.target
      | Branch r ->
        let t = final r.then_ in
        let e = final r.else_ in
        r.then_ <- t;
        r.else_ <- e;
        if t = e then blk.term <- Jump { target = t }
      | Ret _ -> ())
    (blocks f)

let split_critical_edges (f : function_) : (block_id * block_id * block_id) list =
  let preds = predecessors f in
  (* the edge b -> s, if s has other predecessors, through a new block *)
  let split b s =
    if List.length (Hashtbl.find preds s) > 1 then begin
      let m = new_block f in
      m.term <- Jump { target = s };
      List.iter
        (fun p ->
          match List.assoc_opt b p.pargs with
          | Some v ->
            phi_remove p b;
            phi_set p m.id v
          | None -> ())
        (block f s).phis;
      let renamed = List.map (fun x -> if x = b then m.id else x) (Hashtbl.find preds s) in
      Hashtbl.replace preds s renamed;
      Some m.id
    end else None
  in
  List.concat_map
    (fun blk ->
      match blk.term with
      | Branch r ->
        let edge s set = Option.map (fun m -> set m; (blk.id, s, m)) (split blk.id s) in
        (* the then edge first: it numbers the new block first *)
        let t = edge r.then_ (fun m -> r.then_ <- m) in
        let e = edge r.else_ (fun m -> r.else_ <- m) in
        List.filter_map Fun.id [ t; e ]
      | _ -> [])
    (blocks f)

let tidy f =
  thread_jumps f;
  ignore (remove_unreachable f)

(** An order for the blocks in which as many jumps as possible fall through. *)
let layout (f : function_) : block_id list =
  let placed = Hashtbl.create 16 in
  let rec chain order b =
    if Hashtbl.mem placed b then order
    else begin
      Hashtbl.replace placed b ();
      match (block f b).term with
      | Branch { else_; _ } -> chain (b :: order) else_
      | Jump { target } -> chain (b :: order) target
      | Ret _ -> b :: order
    end
  in
  List.rev (List.fold_left chain [] (reachable f))
