(* Dominators (Cooper, Harvey and Kennedy), the dominator tree and dominance
   frontiers (port of Sable/sable/ssa/dom.py).  Frontiers are [Probe_set]s,
   built in Python's order, because SSA construction iterates over them. *)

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
let children d b = try Hashtbl.find d.children b with Not_found -> []
let preds d b = try Hashtbl.find d.preds b with Not_found -> []

let preorder d =
  let out = ref [] in
  let rec go = function
    | [] -> ()
    | b :: rest -> out := b :: !out; go (children d b @ rest)
  in
  go [ d.entry ];
  List.rev !out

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
  let idom = Hashtbl.create 16 in
  Hashtbl.replace idom f.entry f.entry;
  let n x = Hashtbl.find num x in
  let intersect a b =
    let a = ref a and b = ref b in
    while !a <> !b do
      while n !a > n !b do a := Hashtbl.find idom !a done;
      while n !b > n !a do b := Hashtbl.find idom !b done
    done;
    !a
  in
  let rest = match rpo with [] -> [] | _ :: r -> r in
  let changed = ref true in
  while !changed do
    changed := false;
    List.iter
      (fun b ->
        match List.filter (Hashtbl.mem idom) (Hashtbl.find preds b) with
        | [] -> assert false
        | first :: others ->
          let nw = List.fold_left (fun acc p -> intersect p acc) first others in
          if Hashtbl.find_opt idom b <> Some nw then begin
            Hashtbl.replace idom b nw;
            changed := true
          end)
      rest
  done;
  let children = Hashtbl.create 16 in
  List.iter (fun b -> Hashtbl.replace children b []) rpo;
  List.iter
    (fun b ->
      let p = Hashtbl.find idom b in
      Hashtbl.replace children p (Hashtbl.find children p @ [ b ]))
    rest;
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
  let pre = Hashtbl.create 16 and size = Hashtbl.create 16 in
  let counter = ref 0 in
  let rec walk = function
    | [] -> ()
    | `Enter n :: rest ->
      Hashtbl.replace pre n !counter;
      incr counter;
      walk (List.map (fun c -> `Enter c) (Hashtbl.find children n) @ (`Leave n :: rest))
    | `Leave n :: rest ->
      Hashtbl.replace size n (!counter - Hashtbl.find pre n);
      walk rest
  in
  walk [ `Enter f.entry ];
  { rpo; idom; children; frontier; preds; entry = f.entry; pre; size }
