(* -O: the block order with loops rotated (doc/21-backopt.md §1).  A module
   of its own because it needs Dom, which needs Cfg.

   Python counterpart: Sable/sable/cfg.py (natural_loops, rotated_layout, hoist_homes, shrink_wrap).
   Book: Sable/doc/21-backopt.md §1-§3, §9. *)

open Sable_ir
open Quad

module IS = Set.Make (Int)

(** Every natural loop as (header, blocks), innermost (smallest) first,
    without touching [f]. *)
let natural_loops (f : function_) : (block_id * IS.t) list =
  let d = Dom.dominators f in
  let body = Hashtbl.create 8 in
  (* the blocks that reach [x] without passing through the header, already in [set] *)
  let rec grow set = function
    | [] -> set
    | x :: rest when IS.mem x set -> grow set rest
    (* Python pops from the end of the list it extends: the same set either way *)
    | x :: rest -> grow (IS.add x set) (Dom.preds d x @ rest)
  in
  let back_edge headers b s =
    if not (Dom.dominates d s b) then headers
    else
      let set, headers =
        match Hashtbl.find_opt body s with Some set -> (set, headers) | None -> (IS.singleton s, s :: headers)
      in
      Hashtbl.replace body s (grow set [ b ]);
      headers
  in
  let headers =
    List.fold_left (fun headers b -> List.fold_left (fun hs s -> back_edge hs b s) headers (successors (block f b).term))
      [] d.rpo
  in
  let loops = List.rev_map (fun h -> (h, Hashtbl.find body h)) headers in
  List.stable_sort (fun (_, a) (_, b) -> compare (IS.cardinal a) (IS.cardinal b)) loops

let rec index_of x = function [] -> raise Not_found | y :: r -> if y = x then 0 else 1 + index_of x r

(* [a.(i) .. a.(j - 1)] *)
let sub a i j = Array.to_list (Array.sub a i (j - i))

(** The order of the blocks, and the branches that should branch to their else
    and jump to their then. *)
let rotated_layout (f : function_) : block_id list * IS.t =
  let loops = natural_loops f in
  (* the innermost loop of each block *)
  let inner = Hashtbl.create 16 in
  List.iter (fun (h, body) -> IS.iter (fun b -> if not (Hashtbl.mem inner b) then Hashtbl.replace inner b h) body) loops;
  (* 10 to the number of loops the edge is in *)
  let weight a b =
    let n = List.length (List.filter (fun (_, body) -> IS.mem a body && IS.mem b body) loops) in
    let rec pow k = if k = 0 then 1 else 10 * pow (k - 1) in
    pow (min 9 n)
  in
  let term b = (block f b).term in
  let placed = Hashtbl.create 16 in
  (* from [b], the heavier successor next while it is not placed *)
  let rec chain order b =
    if Hashtbl.mem placed b then order
    else begin
      Hashtbl.replace placed b ();
      match term b with
      | Branch { then_; else_; _ } ->
        let first, second = if weight b else_ >= weight b then_ then (else_, then_) else (then_, else_) in
        chain (b :: order) (if not (Hashtbl.mem placed first) then first else second)
      | Jump { target } -> chain (b :: order) target
      | Ret _ -> b :: order
    end
  in
  let order = List.rev (List.fold_left chain [] (Cfg.reachable f)) in
  if loops = [] then (order, IS.empty)
  else begin
    let rec cost total = function
      | [] -> total
      | b :: rest ->
        let nxt = match rest with n :: _ -> Some n | [] -> None in
        let total =
          match term b with
          | Jump { target } when Some target <> nxt -> total + weight b target
          | Branch { then_; else_; _ } when nxt <> Some then_ && nxt <> Some else_ ->
            total + min (weight b then_) (weight b else_)
          | _ -> total
        in
        cost total rest
    in
    (* rotate the loop when its header follows a block outside it: the run
       of its blocks from the header up to the first latch moves after the
       rest of the run, from the last exit test, if that costs less *)
    let rotate a (h, body) =
      let n = Array.length a in
      let pos = index_of h (Array.to_list a) in
      if pos = 0 || IS.mem a.(pos - 1) body then a
      else
        let rec run_end e = if e < n && IS.mem a.(e) body then run_end (e + 1) else e in
        let end_ = run_end pos in
        let run = Array.sub a pos (end_ - pos) in
        let is_latch b = match term b with Jump { target } -> target = h | _ -> false in
        match List.find_opt (fun k -> is_latch run.(k)) (List.init (Array.length run) Fun.id) with
        | None -> a
        | Some latch ->
          let top = Array.sub run 0 (latch + 1) and rest = sub run (latch + 1) (Array.length run) in
          let rec scan e =
            if e < 0 then a
            else
              match term top.(e) with
              | Branch { then_; else_; _ } when Hashtbl.find inner top.(e) = h -> (
                let nxt = top.(e + 1) in
                let other = if else_ = nxt then Some then_ else if then_ = nxt then Some else_ else None in
                match other with
                | Some o when not (IS.mem o body) ->
                  let cand = sub a 0 pos @ rest @ sub top (e + 1) (Array.length top) @ sub top 0 (e + 1) @ sub a end_ n in
                  if cost 0 cand < cost 0 (Array.to_list a) then Array.of_list cand else a
                | _ -> scan (e - 1))
              | _ -> scan (e - 1)
          in
          scan (Array.length top - 2)
    in
    let order = Array.to_list (List.fold_left rotate (Array.of_list order) loops) in
    let rec flips acc = function
      | [] -> acc
      | b :: rest ->
        let nxt = match rest with n :: _ -> Some n | [] -> None in
        let acc =
          match term b with
          | Branch { then_; else_; _ } when nxt <> Some then_ && nxt <> Some else_ && weight b else_ > weight b then_ ->
            IS.add b acc
          | _ -> acc
        in
        flips acc rest
    in
    (order, flips IS.empty order)
  end

(** The temps live at the start and at the end of each block (out of SSA). *)
let liveness (f : function_) : (block_id, IS.t) Hashtbl.t * (block_id, IS.t) Hashtbl.t =
  let use = Hashtbl.create 16 and kill = Hashtbl.create 16 in
  List.iter
    (fun (b : block) ->
      let exposed (u, d) uses = List.fold_left (fun u t -> if IS.mem t d then u else IS.add t u) u uses in
      let u, d =
        List.fold_left (fun (u, d) q -> (exposed (u, d) (uses q), IS.union d (IS.of_list (defs q)))) (IS.empty, IS.empty) b.body
      in
      Hashtbl.replace use b.id (exposed (u, d) (term_uses b.term));
      Hashtbl.replace kill b.id d)
    (blocks f);
  let live_in = Hashtbl.create 16 and out = Hashtbl.create 16 in
  List.iter (fun (b : block) -> Hashtbl.replace live_in b.id IS.empty; Hashtbl.replace out b.id IS.empty) (blocks f);
  let order = List.rev (Cfg.reachable f) in
  let rec fixpoint () =
    let changed =
      List.fold_left
        (fun changed b ->
          let o = List.fold_left (fun acc s -> IS.union acc (Hashtbl.find live_in s)) IS.empty (successors (block f b).term) in
          let i = IS.union (Hashtbl.find use b) (IS.diff o (Hashtbl.find kill b)) in
          if IS.equal o (Hashtbl.find out b) && IS.equal i (Hashtbl.find live_in b) then changed
          else (Hashtbl.replace out b o; Hashtbl.replace live_in b i; true))
        false order
    in
    if changed then fixpoint ()
  in
  fixpoint ();
  (live_in, out)

(** Where a constant used in a loop is built once (doc/21-backopt.md §2), and
    how many constants each such preheader may build ([None]: any number). *)
let hoist_homes (f : function_) (saved : int) : (block_id, block_id) Hashtbl.t * (block_id, int option) Hashtbl.t =
  let preds = predecessors f in
  let homes = Hashtbl.create 16 and room = Hashtbl.create 8 in
  let live_out = lazy (snd (liveness f)) in
  (* the most temps live across a call in [b], or -1 *)
  let across_calls b =
    let blk = block f b in
    if not (List.exists (function Call _ -> true | _ -> false) blk.body) then -1
    else
      let live = IS.union (Hashtbl.find (Lazy.force live_out) b) (IS.of_list (term_uses blk.term)) in
      let _, most =
        List.fold_left
          (fun (live, most) q ->
            let live = IS.diff live (IS.of_list (defs q)) in
            let most = match q with Call _ -> max most (IS.cardinal live) | _ -> most in
            (IS.union live (IS.of_list (uses q)), most))
          (live, -1) (List.rev blk.body)
      in
      most
  in
  List.iter
    (fun (h, body) ->
      match List.filter (fun p -> not (IS.mem p body)) (Hashtbl.find preds h) with
      | [ pre ] when (match (block f pre).term with Jump { target } -> target = h | _ -> false) ->
        let across = IS.fold (fun b most -> max most (across_calls b)) body (-1) in
        Hashtbl.replace room pre (if across < 0 then None else Some (max 0 (saved - across)));
        IS.iter (fun b -> if across < 0 || not (Hashtbl.mem homes b) then Hashtbl.replace homes b pre) body
      | _ -> ())
    (natural_loops f);
  (homes, room)

(** The label where a shrink-wrapped routine sets up its frame. *)
let frame_label (f : function_) = ".L" ^ f.name ^ ".frame"

let frameless_body = List.for_all (function Call _ | FrameAddr _ -> false | _ -> true)
let frameless (b : block) = frameless_body b.body

(** The most quads the head of the loop may have for [peel_entry] to copy it. *)
let peel_max = 8

(** Give the entry of a routine whose recursion became a loop the test of the
    loop's head, for shrink_wrap (cfg.py's peel_entry, doc/21-backopt.md §9),
    if that head has at most [peel_max] quads. Returns whether it did; the
    caller (Back.compile) undoes it with [restore] when shrink-wrapping does
    not follow. *)
let peel_entry (f : function_) : bool =
  let preds = predecessors f in
  let entry = block f f.entry in
  let returns (b : block) =
    match b.term with
    | Jump { target } ->
      let r = block f target in
      (match r.term with Ret { value } when r.body = [] -> Some value | _ -> None)
    | Ret { value } -> Some value
    | Branch _ -> None
  in
  if List.length f.params > 8 || Hashtbl.find preds f.entry <> [] then false
  else begin
    (* the straight line of blocks from the entry, each the only successor of the one before *)
    let rec straight cur body t =
      match t with
      | Jump { target } when Hashtbl.find preds target = [ cur ] && target <> f.entry ->
        let b = block f target in
        straight target (body @ b.body) b.term
      | _ -> (body, t)
    in
    let body, t = straight f.entry entry.body entry.term in
    match t with
    | Jump { target } when target <> f.entry -> (
      let h = block f target in
      match h.term with
      | Branch ht
        when ht.then_ <> ht.else_ && List.length h.body <= peel_max && frameless h
             && frameless_body body
             && not (List.for_all frameless (blocks f)) ->
        let rec try_ = function
          | [] -> false
          | x :: more -> (
            let xb = block f x in
            match returns xb with
            | Some value when Hashtbl.find preds x = [ h.id ] && xb.body = [] ->
              let xc = new_block f in
              xc.term <- Ret { value };
              entry.body <- body @ List.map copy_quad h.body;
              entry.term <-
                Branch { rel = ht.rel; a = ht.a; b = ht.b;
                         then_ = (if ht.then_ = x then xc.id else ht.then_);
                         else_ = (if ht.else_ = x then xc.id else ht.else_) };
              ignore (Cfg.remove_unreachable f);
              true
            | _ -> try_ more)
        in
        try_ [ ht.then_; ht.else_ ]
      | _ -> false)
    | _ -> false
  end

type snapshot = (block_id * block) list * block_id * int * int

let snapshot (f : function_) : snapshot =
  let copy (b : block) =
    { id = b.id; phis = List.map (fun p -> { p with pdst = p.pdst }) b.phis; body = List.map copy_quad b.body;
      term = copy_term b.term }
  in
  (List.map (fun (i, b) -> (i, copy b)) (Ordered_table.bindings f.blocks), f.entry, f.next_temp, f.next_block)

let restore (f : function_) ((blocks, entry, next_temp, next_block) : snapshot) =
  Ordered_table.clear f.blocks;
  List.iter (fun (i, b) -> Ordered_table.replace f.blocks i b) blocks;
  f.entry <- entry;
  f.next_temp <- next_temp;
  f.next_block <- next_block

(** Prepare a routine for shrink-wrapping (cfg.py's shrink_wrap,
    doc/21-backopt.md §3): returns the block that sets up the frame. *)
let shrink_wrap (f : function_) : block_id option =
  if (match (block f f.entry).term with Jump _ -> not (peel_entry f) | _ -> false) then None else
  let preds = predecessors f in
  let entry = block f f.entry in
  match entry.term with
  | Branch t
    when List.length f.params <= 8 && Hashtbl.find preds f.entry = [] && t.then_ <> t.else_ && frameless entry ->
    let rec try_ = function
      | [] -> None
      | (x, y) :: more -> (
        let xb = block f x in
        if Hashtbl.find preds x <> [ f.entry ] || not (frameless xb) then try_ more
        else
          let ret =
            match xb.term with
            | Jump { target } ->
              let r = block f target in
              (match r.term with Ret { value } when r.body = [] -> Some (Ret { value }) | _ -> None)
            | Ret _ as r -> Some r
            | Branch _ -> None
          in
          match ret with
          | None -> try_ more
          | Some ret ->
            let rest () = List.filter (fun b -> b <> f.entry && b <> x) (Cfg.reachable f) in
            if List.for_all (fun b -> frameless (block f b)) (rest ()) then None
            else begin
              xb.term <- ret;
              ignore (Cfg.remove_unreachable f);
              let rest = rest () in
              let live = IS.elements (Hashtbl.find (fst (liveness f)) y) in
              let fresh = Hashtbl.create 16 in
              List.iter (fun v -> Hashtbl.replace fresh v (new_temp f)) live;
              let fb = new_block f in
              fb.body <- List.map (fun v -> Copy { dst = Hashtbl.find fresh v; src = Temp v }) live;
              fb.term <- Jump { target = y };
              if t.then_ = y then t.then_ <- fb.id else t.else_ <- fb.id;
              let rd v = Tbl.find_or fresh v ~default:v in
              let ren = function Temp v -> Temp (rd v) | o -> o in
              List.iter
                (fun b ->
                  let blk = block f b in
                  List.iter
                    (fun q ->
                      map_operands ren q;
                      match q with
                      | Bin r -> r.dst <- rd r.dst
                      | Copy r -> r.dst <- rd r.dst
                      | Load r -> r.dst <- rd r.dst
                      | FrameAddr r -> r.dst <- rd r.dst
                      | Addr r -> r.dst <- rd r.dst
                      | Call ({ dst = Some d; _ } as r) -> r.dst <- Some (rd d)
                      | _ -> ())
                    blk.body;
                  map_term_operands ren blk.term)
                rest;
              Some fb.id
            end)
    in
    try_ [ (t.then_, t.else_); (t.else_, t.then_) ]
  | _ -> None
