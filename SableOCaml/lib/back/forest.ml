(* Natural loops, the loop-nesting forest, and preheaders.  A loop's blocks are a [Probe_set], as in
   Python, because the induction-variable code takes the first exit test
   it finds in that set.

   Python counterpart: Sable/sable/loop/forest.py.
   Book: Sable/doc/06-loops.md §1-§3.
   Algorithm: natural loops and the loop-nesting forest (Appel, ch. 18.1). *)

open Sable_ir
open Quad

(* A natural loop, built by [find_loops] and extended by [insert_preheader]. *)
type loop = {
  header : block_id;
  blocks : Probe_set.t;  (** every block of the loop, the header included *)
  mutable latches : block_id list;  (** the sources of its back edges *)
  mutable parent : loop option;  (** the loop that contains it *)
  mutable children : loop list;  (** the loops directly inside it *)
  mutable preheader : block_id option;  (** the block that alone enters the header from outside *)
}

let depth l =
  let rec go d = function None -> d | Some p -> go (d + 1) p.parent in
  go 1 l.parent

(* The loop of header [h] in [by_header], made the first time. *)
let loop_of by_header h =
  match Ordered_table.find_opt by_header h with
  | Some l -> l
  | None ->
    let l =
      { header = h; blocks = Probe_set.of_list [ h ]; latches = []; parent = None; children = [];
        preheader = None }
    in
    Ordered_table.replace by_header h l;
    l

(* Add the back edge [latch -> header] to its loop: the latch, and the blocks
   that reach it without passing the header. *)
let add_back_edge by_header (d : Dom.t) latch header =
  let lp = loop_of by_header header in
  lp.latches <- latch :: lp.latches;  (* newest first until the end *)
  let rec grow = function
    | [] -> ()
    | x :: rest when Probe_set.mem lp.blocks x -> grow rest
    | x :: rest ->
      Probe_set.add lp.blocks x;
      (* work.extend(preds): the last pred is popped first *)
      grow (List.rev_append (Dom.preds d x) rest)
  in
  grow [ latch ]

(* Each loop's parent: the smallest loop after it that holds its header. *)
let rec nest = function
  | [] -> ()
  | l :: outers ->
    (match List.find_opt (fun o -> Probe_set.mem o.blocks l.header && o != l) outers with
     | Some o ->
       l.parent <- Some o;
       o.children <- l :: o.children  (* newest first until the end *)
     | None -> ());
    nest outers

(** All natural loops, innermost first. *)
let find_loops (f : function_) (d : Dom.t) : loop list =
  let by_header : (block_id, loop) Ordered_table.t = Ordered_table.create () in
  List.iter
    (fun b ->
      List.iter
        (fun s -> if Dom.dominates d s b then add_back_edge by_header d b s)
        (successors (block f b).term))
    d.rpo;
  let by_size a b = compare (Probe_set.length a.blocks) (Probe_set.length b.blocks) in
  let loops = List.stable_sort by_size (Ordered_table.values by_header) in
  nest loops;
  List.iter
    (fun l ->
      l.latches <- List.rev l.latches;
      l.children <- List.rev l.children)
    loops;
  List.iter (fun b -> Hashtbl.replace f.loop_depth b 0) (Ordered_table.keys f.blocks);
  let deepen l b = Hashtbl.replace f.loop_depth b (max (Hashtbl.find f.loop_depth b) (depth l)) in
  List.iter (fun l -> Probe_set.iter (deepen l) l.blocks) loops;
  loops

let insert_preheader (f : function_) (l : loop) (d : Dom.t) : block_id =
  let h = block f l.header in
  let outside = List.filter (fun p -> not (Probe_set.mem l.blocks p)) (Dom.preds d l.header) in
  let pre = new_block f in
  pre.term <- Jump { target = h.id };
  List.iter
    (fun p ->
      match (block f p).term with
      | Jump r -> r.target <- pre.id
      | Branch r ->
        if r.then_ = h.id then r.then_ <- pre.id;
        if r.else_ = h.id then r.else_ <- pre.id
      | Ret _ -> ())
    outside;
  List.iter
    (fun phi ->
      let args =
        List.map
          (fun p ->
            let v = phi_get phi p in
            phi_remove phi p;
            (p, v))
          outside
      in
      match List.sort_uniq compare (List.map snd args) with
      | [ v ] -> phi_set phi pre.id v
      | _ ->
        let t = new_temp f in
        let np = { dst = t; args = [] } in
        List.iter (fun (k, v) -> phi_set np k v) args;
        pre.phis <- pre.phis @ [ np ];
        phi_set phi pre.id (Temp t))
    h.phis;
  let rec up = function None -> () | Some p -> Probe_set.add p.blocks pre.id; up p.parent in
  up l.parent;
  l.preheader <- Some pre.id;
  pre.id

let loops_with_preheaders (f : function_) : loop list * Dom.t =
  let loops = find_loops f (Dom.dominators f) in
  (* each preheader changes the graph: the next one needs the dominators again *)
  List.iter (fun l -> ignore (insert_preheader f l (Dom.dominators f))) loops;
  let d = Dom.dominators f in
  List.iter
    (fun l ->
      let b = match l.preheader with Some p -> p | None -> l.header in
      Hashtbl.replace f.loop_depth b (depth l - 1))
    loops;
  (loops, d)
