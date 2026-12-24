(* Leaving SSA: φs become parallel copies on edges, then ordinary moves.

   Python counterpart: Sable/sable/ssa/destruct.py.
   Book: Sable/doc/04-ssa.md §7, §8; Sable/doc/21-backopt.md §7.
   Algorithm: Briggs et al. (1998) and Boissinot et al. (2009): φs as parallel copies on split
   edges. *)

open Sable_ir
open Quad

(** Put a parallel copy [(d, s)] in sequence; [fresh] breaks the cycles. *)
let sequentialize (par : (temp * operand) list) (fresh : temp) : (temp * operand) list =
  let rec remove_first x = function
    | [] -> []
    | y :: r -> if y = x then r else y :: remove_first x r
  in
  let rec go out = function
    | [] -> List.rev out
    | (d0, s0) :: rest as pending ->
      let reads =
        List.filter_map (fun (_, s) -> match s with Temp t -> Some t | Imm _ -> None) pending
      in
      (match List.find_opt (fun (d, _) -> not (List.mem d reads)) pending with
       | Some c -> go (c :: out) (remove_first c pending)
       (* a cycle: the first copy's source goes to [fresh], and the copy reads it from there *)
       | None -> go ((fresh, s0) :: out) ((d0, Temp fresh) :: rest))
  in
  go [] (List.filter (fun (d, s) -> s <> Temp d) par)

(* Where the copies of the edge [pred -> into] go: at the end of [pred] if it
   jumps, else at the start of [into], which then has no other way in (a φ with
   one argument, which copy propagation would have removed: --skip copyprop). *)
let place f preds pred into moves =
  let blk = block f pred in
  match blk.term with
  | Jump _ -> blk.body <- blk.body @ moves
  | _ when Hashtbl.find preds into = [ pred ] ->
      let b = block f into in
      b.body <- moves @ b.body
  | _ -> failwith (Printf.sprintf "B%d ends in a branch but feeds φs" pred)

let destruct (f : function_) =
  ignore (Cfg.split_critical_edges f);
  let copies : (block_id * block_id, (temp * operand) list) Ordered_table.t =
    Ordered_table.create ()
  in
  List.iter
    (fun b ->
      List.iter
        (fun p ->
          List.iter
            (fun (pred, a) ->
              let l = Option.value ~default:[] (Ordered_table.find_opt copies (pred, b.id)) in
              Ordered_table.replace copies (pred, b.id) (l @ [ (p.dst, a) ]))
            p.args)
        b.phis;
      b.phis <- [])
    (blocks f);
  let preds = predecessors f in
  Ordered_table.iter
    (fun (pred, into) par ->
      let fresh = new_temp f in
      let seq = sequentialize par fresh in
      place f preds pred into (List.map (fun (d, s) -> Copy { dst = d; src = s }) seq))
    copies

module IS = Layout.IS

(* The facts [merge_latch_copies] asks about, for one round. *)
type latch_facts = {
  dinfo : Dom.t;  (** the dominators *)
  live_out : (block_id, IS.t) Hashtbl.t;  (** the temps live at the end of each block *)
  def_sites : (temp, (block_id * int) list) Hashtbl.t;  (** (block, index), last first *)
}

let latch_facts (f : function_) =
  let dinfo = Dom.dominators f in
  let _, live_out = Layout.liveness f in
  let def_sites = Hashtbl.create 64 in
  List.iter
    (fun b ->
      List.iteri
        (fun k q -> List.iter (fun t -> Tbl.push def_sites t (b.id, k)) (Quad.defs q))
        b.body)
    (blocks f);
  { dinfo; live_out; def_sites }

let defs_of facts t = List.rev (Tbl.list facts.def_sites t)

(* The temps live after the k-th instruction of b. *)
let live_after (f : function_) facts b k =
  let blk = block f b in
  let at_end =
    IS.union (Tbl.find_or facts.live_out b ~default:IS.empty) (IS.of_list (term_uses blk.term))
  in
  let tail = List.filteri (fun i _ -> i > k) blk.body in
  List.fold_left
    (fun live q -> IS.union (IS.diff live (IS.of_list (Quad.defs q))) (IS.of_list (Quad.uses q)))
    at_end (List.rev tail)

(* Whether [v] may be named [d]: [v] is defined once, [d] is not live there,
   and [v] is not live where [d] is defined (but by a copy of [v]). *)
let mergeable (f : function_) facts d v =
  if List.mem v f.params || f.link = Some v then false
  else
    match defs_of facts v with
    | [ (vb, vk) ] ->
      let no_clash (b, k) =
        match List.nth (block f b).body k with
        | Copy { src = Temp s; _ } when s = v -> true
        | _ -> not (IS.mem v (live_after f facts b k))
      in
      (not (IS.mem d (live_after f facts vb vk))) && List.for_all no_clash (defs_of facts d)
    | _ -> false

(* The last copy of a latch that can be merged, if [b] is a latch. *)
let latch_copy (f : function_) facts b =
  let in_rpo b = List.mem b facts.dinfo.rpo in
  match b.term with
  | Jump { target } when in_rpo target && in_rpo b.id && Dom.dominates facts.dinfo target b.id ->
    let rec scan = function
      | Copy { dst; src = Temp s } :: _ when s <> dst && mergeable f facts dst s -> Some (dst, s)
      | Copy _ :: rest -> scan rest
      | _ -> None
    in
    scan (List.rev b.body)
  | _ -> None

(* Name [v] [d] throughout, and drop the copies that became [d := d]. *)
let rename_into (f : function_) ~v ~d =
  let ren o = if o = Temp v then Temp d else o in
  let rename_def = function
    | Bin r when r.dst = v -> r.dst <- d
    | Copy r when r.dst = v -> r.dst <- d
    | Load r when r.dst = v -> r.dst <- d
    | FrameAddr r when r.dst = v -> r.dst <- d
    | Addr r when r.dst = v -> r.dst <- d
    | Call r when r.dst = Some v -> r.dst <- Some d
    | _ -> ()
  in
  List.iter
    (fun b ->
      List.iter
        (fun q ->
          map_operands ren q;
          rename_def q)
        b.body;
      map_term_operands ren b.term;
      b.body <- List.filter (function Copy { dst; src = Temp s } -> s <> dst | _ -> true) b.body)
    (blocks f)

(** Out of SSA at -O (doc/21-backopt.md §7, G): a copy [d := v] at the end of
    a loop's latch, where [v] has one definition and the two never interfere,
    is removed by naming [v] [d] throughout (destruct.py's merge_latch_copies);
    returns how many. *)
let merge_latch_copies (f : function_) : int =
  (* one merge, in the first latch that has a mergeable copy *)
  let round () =
    let facts = latch_facts f in
    match List.find_map (latch_copy f facts) (blocks f) with
    | None -> false
    | Some (d, v) ->
      rename_into f ~v ~d;
      true
  in
  let rec go merged n = if n < 64 && round () then go (merged + 1) (n + 1) else merged in
  go 0 0
