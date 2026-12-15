(* Shaping the control-flow graph: unreachable blocks, critical edges, order
   (port of Sable/sable/cfg.py). *)

open Sable_ir
open Quad

(** Blocks reachable from the entry, in reverse postorder. *)
let reachable (f : function_) : block_id list =
  let seen = Hashtbl.create 16 in
  let post = ref [] in
  let stack = ref [ (f.entry, 0) ] in
  Hashtbl.replace seen f.entry ();
  while !stack <> [] do
    match !stack with
    | [] -> ()
    | (b, k) :: rest ->
      stack := rest;
      let succ = successors (block f b).term in
      if k < List.length succ then begin
        stack := (b, k + 1) :: !stack;
        let s = List.nth succ k in
        if not (Hashtbl.mem seen s) then begin
          Hashtbl.replace seen s ();
          stack := (s, 0) :: !stack
        end
      end else post := b :: !post
  done;
  !post

let remove_unreachable (f : function_) : block_id list =
  let keep = Hashtbl.create 16 in
  List.iter (fun b -> Hashtbl.replace keep b ()) (reachable f);
  let gone = List.filter (fun b -> not (Hashtbl.mem keep b)) (Ordered_table.keys f.blocks) in
  List.iter (Ordered_table.remove f.blocks) gone;
  List.iter
    (fun b -> List.iter (fun p -> p.pargs <- List.filter (fun (k, _) -> Hashtbl.mem keep k) p.pargs) b.phis)
    (blocks f);
  gone

(** A block that is only [jump B] is bypassed (not the entry, and only without φs). *)
let thread_jumps (f : function_) =
  let final b =
    let seen = Hashtbl.create 8 in
    let rec go b =
      let blk = block f b in
      match blk.term with
      | Jump { target } when b <> f.entry && blk.body = [] && blk.phis = [] && not (Hashtbl.mem seen b) ->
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
  let made = ref [] in
  List.iter
    (fun b ->
      match b.term with
      | Branch r ->
        let edge get set =
          let s = get () in
          if List.length (Hashtbl.find preds s) > 1 then begin
            let m = new_block f in
            m.term <- Jump { target = s };
            set m.id;
            List.iter
              (fun p ->
                if List.mem_assoc b.id p.pargs then begin
                  let v = List.assoc b.id p.pargs in
                  phi_remove p b.id;
                  phi_set p m.id v
                end)
              (block f s).phis;
            Hashtbl.replace preds s (List.map (fun x -> if x = b.id then m.id else x) (Hashtbl.find preds s));
            made := (b.id, s, m.id) :: !made
          end
        in
        edge (fun () -> r.then_) (fun v -> r.then_ <- v);
        edge (fun () -> r.else_) (fun v -> r.else_ <- v)
      | _ -> ())
    (blocks f);
  List.rev !made

let tidy f =
  thread_jumps f;
  ignore (remove_unreachable f)

(** An order for the blocks in which as many jumps as possible fall through. *)
let layout (f : function_) : block_id list =
  let order = ref [] in
  let placed = Hashtbl.create 16 in
  List.iter
    (fun start ->
      let rec go b =
        if not (Hashtbl.mem placed b) then begin
          order := b :: !order;
          Hashtbl.replace placed b ();
          match (block f b).term with
          | Branch { else_; _ } -> go else_
          | Jump { target } -> go target
          | Ret _ -> ()
        end
      in
      go start)
    (reachable f);
  List.rev !order
