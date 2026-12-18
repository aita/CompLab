(* SSA construction: pruned φ placement and renaming.

   Python counterpart: Sable/sable/ssa/build.py.  Book: Sable/doc/04-ssa.md §4-§6.
   Algorithm: Cytron, Ferrante, Rosen, Wegman and Zadeck, "Efficiently
   computing static single assignment form and the control dependence graph"
   (TOPLAS 1991); Appel, Modern Compiler Implementation, §19.1.

   1. Liveness on blocks tells, for every temp, where it is live on entry.
   2. φ placement ([place_phis]): a φ for v goes in each block of the
      iterated dominance frontier of v's definitions where v is live on
      entry (pruned SSA).
   3. Renaming ([rename]) walks the dominator tree with a stack of current
      names per temp.

   A temp read where nothing defined it is live on entry to the function and
   gets v := 0 there, so that the result is strict.  Entry points: [build],
   [check_ssa].

   The sets Python iterates over (definition sites, frontiers, parameters)
   are [Probe_set]s so that the φs come out in the same order. *)

open Sable_ir
open Quad

module IS = Set.Make (Int)

(** live-in of each block (φs define at the block entry and use on the edge). *)
let block_liveness (f : function_) : (block_id, IS.t) Hashtbl.t =
  let use = Hashtbl.create 16 and dfn = Hashtbl.create 16 in
  List.iter
    (fun b ->
      (* upward-exposed uses and definitions, instruction by instruction *)
      let step (u, d) (uses, defs) =
        ( List.fold_left (fun u t -> if IS.mem t d then u else IS.add t u) u uses,
          IS.union d (IS.of_list defs) )
      in
      let u, d =
        List.fold_left step
          (IS.empty, IS.of_list (List.map (fun p -> p.pdst) b.phis))
          (List.map (fun q -> (uses q, defs q)) b.body @ [ (term_uses b.term, []) ])
      in
      Hashtbl.replace use b.id u;
      Hashtbl.replace dfn b.id d)
    (blocks f);
  let live_in = Hashtbl.create 16 in
  List.iter (fun b -> Hashtbl.replace live_in b IS.empty) (Ordered_table.keys f.blocks);
  let order = List.rev (Ordered_table.keys f.blocks) in
  let rec fixpoint () =
    let changed =
      List.fold_left
        (fun changed b ->
          let blk = block f b in
          let out =
            List.fold_left
              (fun out s ->
                let sb = block f s in
                let phidst = IS.of_list (List.map (fun p -> p.pdst) sb.phis) in
                let out = IS.union out (IS.diff (Hashtbl.find live_in s) phidst) in
                List.fold_left
                  (fun out p ->
                    match List.assoc_opt b p.pargs with Some (Temp a) -> IS.add a out | _ -> out)
                  out sb.phis)
              IS.empty (successors blk.term)
          in
          let nw = IS.union (Hashtbl.find use b) (IS.diff out (Hashtbl.find dfn b)) in
          if IS.equal nw (Hashtbl.find live_in b) then changed
          else (Hashtbl.replace live_in b nw; true))
        false order
    in
    if changed then fixpoint ()
  in
  fixpoint ();
  live_in

let ensure_entry_has_no_preds (f : function_) =
  if List.exists (fun b -> List.mem f.entry (successors b.term)) (blocks f) then begin
    let e = new_block f in
    e.term <- Jump { target = f.entry };
    f.entry <- e.id
  end

(* φ placement on the iterated dominance frontier of each temp's definition
   sites, where the temp is live on entry (pruned SSA). *)
let place_phis (f : function_) (d : Dom.t) live params =
  let defsites : (temp, Probe_set.t) Ordered_table.t = Ordered_table.create () in
  let site t b =
    match Ordered_table.find_opt defsites t with
    | Some s -> Probe_set.add s b
    | None -> Ordered_table.replace defsites t (Probe_set.of_list [ b ])
  in
  List.iter (fun b -> List.iter (fun q -> List.iter (fun t -> site t b.id) (defs q)) b.body)
    (blocks f);
  Probe_set.iter (fun t -> site t f.entry) params;
  let placed = Hashtbl.create 64 in  (* block -> its new φs, newest first *)
  Ordered_table.iter
    (fun v sites ->
      let has_phi = Hashtbl.create 8 in
      (* a worklist: the sites, then the blocks given a φ that were not sites *)
      let rec place = function
        | [] -> ()
        | x :: rest ->
          let more =
            Probe_set.fold
              (fun y more ->
                if (not (Hashtbl.mem has_phi y)) && IS.mem v (Hashtbl.find live y) then begin
                  Hashtbl.replace has_phi y ();
                  Tbl.push placed y { pdst = v; pargs = [] };
                  if Probe_set.mem sites y then more else y :: more
                end else more)
              (Hashtbl.find d.frontier x) rest
          in
          place more
      in
      place (List.rev (Probe_set.elements sites)))
    defsites;
  Hashtbl.iter
    (fun y phis ->
      let yb = block f y in
      yb.phis <- yb.phis @ List.rev phis)
    placed

(* Renaming along the dominator tree: every definition gets a fresh name and
   pushes it; every use reads the top; at the end of a block the φs of its
   successors get their argument for this edge; leaving the block pops what
   it pushed. *)
let rename (f : function_) (d : Dom.t) params =
  (* the variable of each φ (Python keys this by id(φ)): beside its block's
     φs, in their order, taken before the renaming changes their pdst *)
  let phi_vars = Hashtbl.create 64 in
  List.iter (fun b -> Hashtbl.replace phi_vars b.id (List.map (fun p -> p.pdst) b.phis)) (blocks f);
  let with_vars b fn = List.iter2 fn (block f b).phis (Hashtbl.find phi_vars b) in
  let stacks : (temp, temp list) Hashtbl.t = Hashtbl.create 64 in
  Probe_set.iter (fun t -> Hashtbl.replace stacks t [ t ]) params;
  let top t =
    match Hashtbl.find_opt stacks t with
    | Some (x :: _) -> x
    | _ -> failwith (Printf.sprintf "%%%d used before any definition in %s" t f.name)
  in
  let rename_use = function Temp t -> Temp (top t) | o -> o in
  let fresh t pushed =
    let n = new_temp f in
    Tbl.push stacks t n;
    pushed := t :: !pushed;
    n
  in
  let rec walk = function
    | [] -> ()
    | `Leave pushed :: rest ->
      List.iter (fun t -> Hashtbl.replace stacks t (List.tl (Hashtbl.find stacks t)))
        (List.rev pushed);
      walk rest
    | `Enter b :: rest ->
      let pushed = ref [] in
      let blk = block f b in
      with_vars b (fun p v -> p.pdst <- fresh v pushed);
      List.iter
        (fun q ->
          map_operands rename_use q;
          match q with
          | Bin r -> r.dst <- fresh r.dst pushed
          | Copy r -> r.dst <- fresh r.dst pushed
          | Load r -> r.dst <- fresh r.dst pushed
          | FrameAddr r -> r.dst <- fresh r.dst pushed
          | Addr r -> r.dst <- fresh r.dst pushed
          | Call ({ dst = Some d; _ } as r) -> r.dst <- Some (fresh d pushed)
          | _ -> ())
        blk.body;
      map_term_operands rename_use blk.term;
      List.iter
        (fun s -> with_vars s (fun p v -> phi_set p b (Temp (top v))))
        (successors blk.term);
      walk (List.map (fun c -> `Enter c) (Dom.children d b) @ (`Leave !pushed :: rest))
  in
  walk [ `Enter f.entry ]

(** Put [f] into strict SSA form, in place; its dominator information. *)
let build (f : function_) : Dom.t =
  ignore (Cfg.remove_unreachable f);
  ensure_entry_has_no_preds f;
  let d = Dom.dominators f in
  let live = block_liveness f in
  let params =
    Probe_set.union (Probe_set.of_list f.params) (Probe_set.of_list (Option.to_list f.link))
  in

  (* Strictness: what is live on entry and is not a parameter starts at 0. *)
  let undefined =
    IS.elements (IS.filter (fun t -> not (Probe_set.mem params t)) (Hashtbl.find live f.entry))
  in
  let eb = block f f.entry in
  eb.body <- List.map (fun t -> Copy { dst = t; src = Imm 0L }) undefined @ eb.body;

  place_phis f d live params;
  rename f d params;
  d

(** Strict SSA: every temp defined once, every use dominated by its
    definition, φ arguments exactly the predecessors.  Raises Failure. *)
let check_ssa (f : function_) =
  let d = Dom.dominators f in
  let where = Hashtbl.create 64 in
  let params = f.params @ Option.to_list f.link in
  List.iter (fun t -> Hashtbl.replace where t (f.entry, -2)) params;
  let fail fmt = Printf.ksprintf failwith fmt in
  List.iter
    (fun b ->
      let blk = block f b in
      List.iter
        (fun p ->
          if Hashtbl.mem where p.pdst then fail "%%%d defined twice" p.pdst;
          Hashtbl.replace where p.pdst (b, -1);
          if List.sort compare (List.map fst p.pargs) <> List.sort_uniq compare (Dom.preds d b) then
            fail "φ %%%d in B%d: args do not match preds" p.pdst b)
        blk.phis;
      List.iteri
        (fun k q ->
          List.iter
            (fun t ->
              if Hashtbl.mem where t then fail "%%%d defined twice" t;
              Hashtbl.replace where t (b, k))
            (defs q))
        blk.body)
    d.rpo;
  let avail t b k =
    match Hashtbl.find_opt where t with
    | None -> false
    | Some (db, dk) -> Dom.strictly_dominates d db b || (db = b && dk < k)
  in
  List.iter
    (fun b ->
      let blk = block f b in
      List.iter
        (fun p ->
          List.iter
            (fun (pred, a) ->
              match a with
              | Temp a -> if not (avail a pred (1 lsl 30)) then fail "φ arg %%%d from B%d" a pred
              | Imm _ -> ())
            p.pargs)
        blk.phis;
      let items = List.map uses blk.body @ [ term_uses blk.term ] in
      List.iteri
        (fun k us ->
          let check t = if not (avail t b k) then fail "%%%d used in B%d not dominated" t b in
          List.iter check us)
        items)
    d.rpo
