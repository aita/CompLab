(* Dominators, the dominator tree and dominance frontiers.

   Python counterpart: Sable/sable/ssa/dom.py.  Book: Sable/doc/04-ssa.md §2, §3.
   Algorithms: Cooper, Harvey and Kennedy, "A Simple, Fast Dominance
   Algorithm" (2001) for the immediate dominators; Cytron et al. (1991) for
   the frontiers.  Entry point: [dominators].

   Frontiers are [Probe_set]s, built in Python's order, because SSA
   construction iterates over them. *)

open Sable_ir
open Quad

type t = {
  rpo : block_id list;
  idom : (block_id, block_id) Hashtbl.t;  (** the entry maps to itself *)
  children : (block_id, block_id list) Hashtbl.t;
  frontier : (block_id, Probe_set.t) Hashtbl.t;
  preds : (block_id, block_id list) Hashtbl.t;
  entry : block_id;
  pre : (block_id, int) Hashtbl.t;  (** preorder number in the dominator tree *)
  size : (block_id, int) Hashtbl.t;  (** number of blocks in the subtree *)
}

let dominates d a b =
  let pa = Hashtbl.find d.pre a and pb = Hashtbl.find d.pre b in
  pa <= pb && pb < pa + Hashtbl.find d.size a

let strictly_dominates d a b = a <> b && dominates d a b
let children d b = Tbl.list d.children b
let preds d b = Tbl.list d.preds b

(* Dominance frontiers (Cytron et al.): for each join point b, every block
   from a predecessor up to (not including) b's immediate dominator has b in
   its frontier.  The entry, when it has predecessors (before
   [Ssa_build.ensure_entry_has_no_preds]), is walked up to itself. *)
let dominance_frontiers (f : function_) rpo preds idom =
  let frontier = Hashtbl.create 16 in
  List.iter (fun b -> Hashtbl.replace frontier b (Probe_set.create ())) rpo;
  let fr r = Hashtbl.find frontier r in
  List.iter
    (fun b ->
      let ps = Hashtbl.find preds b in
      if b = f.entry then
        List.iter
          (fun p ->
            let rec up r =
              Probe_set.add (fr r) b;
              if r <> b then up (Hashtbl.find idom r)
            in
            up p)
          ps
      else if List.length ps >= 2 then
        List.iter
          (fun p ->
            let stop = Hashtbl.find idom b in
            let rec up r = if r <> stop then (Probe_set.add (fr r) b; up (Hashtbl.find idom r)) in
            up p)
          ps)
    rpo;
  frontier

(* Preorder numbers and subtree sizes of the dominator tree, with an
   explicit stack: [a] dominates [b] iff b's number lies in a's range. *)
let number_tree entry children =
  let pre = Hashtbl.create 16 and size = Hashtbl.create 16 in
  let rec walk counter = function
    | [] -> ()
    | `Enter n :: rest ->
      Hashtbl.replace pre n counter;
      let enter = List.map (fun c -> `Enter c) (Hashtbl.find children n) in
      walk (counter + 1) (enter @ (`Leave n :: rest))
    | `Leave n :: rest ->
      Hashtbl.replace size n (counter - Hashtbl.find pre n);
      walk counter rest
  in
  walk 0 [ `Enter entry ];
  (pre, size)

(* Cooper, Harvey and Kennedy: iterate over the nodes in reverse postorder,
   each node's idom the intersection of its processed predecessors'.  Any
   graph will do: the post-dominators are this on the reversed CFG (Adce). *)
let immediate_dominators rpo preds entry =
  let num = Hashtbl.create 16 in
  List.iteri (fun i b -> Hashtbl.replace num b i) rpo;
  let idom = Hashtbl.create 16 in
  Hashtbl.replace idom entry entry;
  let n x = Hashtbl.find num x in
  (* walk the finger with the later number up the tree until they meet *)
  let rec intersect a b =
    if a = b then a
    else if n a > n b then intersect (Hashtbl.find idom a) b
    else intersect a (Hashtbl.find idom b)
  in
  let rest = match rpo with [] -> [] | _ :: r -> r in
  let rec fixpoint () =
    let changed =
      List.fold_left
        (fun changed b ->
          match List.filter (Hashtbl.mem idom) (Hashtbl.find preds b) with
          | [] -> assert false
          | first :: others ->
            let nw = List.fold_left (fun acc p -> intersect p acc) first others in
            if Hashtbl.find_opt idom b <> Some nw then (Hashtbl.replace idom b nw; true)
            else changed)
        false rest
    in
    if changed then fixpoint ()
  in
  fixpoint ();
  idom

(** The dominator information of [f]'s reachable blocks. *)
let dominators (f : function_) : t =
  let rpo = Cfg.reachable f in
  let num = Hashtbl.create 16 in
  List.iteri (fun i b -> Hashtbl.replace num b i) rpo;
  let all_preds = predecessors f in
  let preds = Hashtbl.create 16 in
  List.iter
    (fun b ->
      if Hashtbl.mem num b then
        Hashtbl.replace preds b (List.filter (Hashtbl.mem num) (Hashtbl.find all_preds b)))
    (Ordered_table.keys f.blocks);

  let idom = immediate_dominators rpo preds f.entry in
  let rest = match rpo with [] -> [] | _ :: r -> r in
  let children = Hashtbl.create 16 in
  List.iter (fun b -> Hashtbl.replace children b []) rpo;
  List.iter (fun b -> Tbl.push children (Hashtbl.find idom b) b) (List.rev rest);
  let frontier = dominance_frontiers f rpo preds idom in
  let pre, size = number_tree f.entry children in
  { rpo; idom; children; frontier; preds; entry = f.entry; pre; size }
