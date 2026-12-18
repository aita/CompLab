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
        match Hashtbl.find_opt body s with
        | Some set -> (set, headers)
        | None -> (IS.singleton s, s :: headers)
      in
      Hashtbl.replace body s (grow set [ b ]);
      headers
  in
  let headers =
    List.fold_left
      (fun headers b ->
        List.fold_left (fun hs s -> back_edge hs b s) headers (successors (block f b).term))
      [] d.rpo
  in
  let loops = List.rev_map (fun h -> (h, Hashtbl.find body h)) headers in
  List.stable_sort (fun (_, a) (_, b) -> compare (IS.cardinal a) (IS.cardinal b)) loops

let rec index_of x = function
  | [] -> raise Not_found
  | y :: r -> if y = x then 0 else 1 + index_of x r

(* [a.(i) .. a.(j - 1)] *)
let sub a i j = Array.to_list (Array.sub a i (j - i))

let term_of (f : function_) b = (block f b).term

(* The header of the innermost loop of each block. *)
let innermost_headers loops =
  let inner = Hashtbl.create 16 in
  List.iter
    (fun (h, body) ->
      IS.iter (fun b -> if not (Hashtbl.mem inner b) then Hashtbl.replace inner b h) body)
    loops;
  inner

(* 10 to the number of loops the edge [a -> b] is in (at most 10^9). *)
let edge_weight loops a b =
  let n = List.length (List.filter (fun (_, body) -> IS.mem a body && IS.mem b body) loops) in
  let rec pow k = if k = 0 then 1 else 10 * pow (k - 1) in
  pow (min 9 n)

(* The blocks in chains: from each block not yet placed, the heavier
   successor next while it is not placed. *)
let chain_order (f : function_) weight =
  let placed = Hashtbl.create 16 in
  let rec chain order b =
    if Hashtbl.mem placed b then order
    else begin
      Hashtbl.replace placed b ();
      match term_of f b with
      | Branch { then_; else_; _ } ->
        let first, second =
          if weight b else_ >= weight b then_ then (else_, then_) else (then_, else_)
        in
        chain (b :: order) (if not (Hashtbl.mem placed first) then first else second)
      | Jump { target } -> chain (b :: order) target
      | Ret _ -> b :: order
    end
  in
  List.rev (List.fold_left chain [] (Cfg.reachable f))

(* The weight of the jumps an order needs: a jump to a block that does not
   follow, the lighter edge of a branch to two blocks that do not follow. *)
let layout_cost (f : function_) weight order =
  let rec cost total = function
    | [] -> total
    | b :: rest ->
      let next = match rest with n :: _ -> Some n | [] -> None in
      let total =
        match term_of f b with
        | Jump { target } when Some target <> next -> total + weight b target
        | Branch { then_; else_; _ } when next <> Some then_ && next <> Some else_ ->
          total + min (weight b then_) (weight b else_)
        | _ -> total
      in
      cost total rest
  in
  cost 0 order

(* The index in [run] of the first block that jumps back to the header [h]. *)
let first_latch (f : function_) h run =
  let is_latch b = match term_of f b with Jump { target } -> target = h | _ -> false in
  List.find_opt (fun k -> is_latch run.(k)) (List.init (Array.length run) Fun.id)

(* The last exit test of loop [h] in [top] (not its last block): the index of
   a branch of [h]'s own whose other target, beside the next block, leaves
   the loop. *)
let last_exit_test (f : function_) ~inner h body top =
  let rec scan e =
    if e < 0 then None
    else
      match term_of f top.(e) with
      | Branch { then_; else_; _ } when Hashtbl.find inner top.(e) = h -> (
        let next = top.(e + 1) in
        let other =
          if else_ = next then Some then_ else if then_ = next then Some else_ else None
        in
        match other with Some o when not (IS.mem o body) -> Some e | _ -> scan (e - 1))
      | _ -> scan (e - 1)
  in
  scan (Array.length top - 2)

(* Rotate the loop when its header follows a block outside it: the run of
   its blocks from the header up to the first latch moves after the rest of
   the run, from the last exit test, if that costs less. *)
let rotate_loop (f : function_) ~weight ~inner a (h, body) =
  let n = Array.length a in
  let pos = index_of h (Array.to_list a) in
  if pos = 0 || IS.mem a.(pos - 1) body then a
  else
    let rec run_end e = if e < n && IS.mem a.(e) body then run_end (e + 1) else e in
    let end_ = run_end pos in
    let run = Array.sub a pos (end_ - pos) in
    match first_latch f h run with
    | None -> a
    | Some latch -> (
      let top = Array.sub run 0 (latch + 1) and rest = sub run (latch + 1) (Array.length run) in
      match last_exit_test f ~inner h body top with
      | None -> a
      | Some e ->
        let rotated =
          sub a 0 pos @ rest @ sub top (e + 1) (Array.length top) @ sub top 0 (e + 1) @ sub a end_ n
        in
        let cost = layout_cost f weight in
        if cost rotated < cost (Array.to_list a) then Array.of_list rotated else a)

(* The branches whose two targets do not follow and whose else edge is the
   heavier: they branch to their else and jump to their then. *)
let branch_flips (f : function_) weight order =
  let rec flips acc = function
    | [] -> acc
    | b :: rest ->
      let next = match rest with n :: _ -> Some n | [] -> None in
      let acc =
        match term_of f b with
        | Branch { then_; else_; _ }
          when next <> Some then_ && next <> Some else_ && weight b else_ > weight b then_ ->
          IS.add b acc
        | _ -> acc
      in
      flips acc rest
  in
  flips IS.empty order

(** The order of the blocks, and the branches that should branch to their else
    and jump to their then. *)
let rotated_layout (f : function_) : block_id list * IS.t =
  let loops = natural_loops f in
  let inner = innermost_headers loops in
  let weight = edge_weight loops in
  let order = chain_order f weight in
  if loops = [] then (order, IS.empty)
  else begin
    let rotated = List.fold_left (rotate_loop f ~weight ~inner) (Array.of_list order) loops in
    let order = Array.to_list rotated in
    (order, branch_flips f weight order)
  end

(* The temps a block reads before it defines them, and those it defines. *)
let upward_exposed (b : block) =
  let exposed (used, defined) uses =
    List.fold_left (fun used t -> if IS.mem t defined then used else IS.add t used) used uses
  in
  let visit (used, defined) q =
    (exposed (used, defined) (uses q), IS.union defined (IS.of_list (defs q)))
  in
  let used, defined = List.fold_left visit (IS.empty, IS.empty) b.body in
  (exposed (used, defined) (term_uses b.term), defined)

(** The temps live at the start and at the end of each block (out of SSA). *)
let liveness (f : function_) : (block_id, IS.t) Hashtbl.t * (block_id, IS.t) Hashtbl.t =
  let use = Hashtbl.create 16 and kill = Hashtbl.create 16 in
  List.iter
    (fun (b : block) ->
      let used, defined = upward_exposed b in
      Hashtbl.replace use b.id used;
      Hashtbl.replace kill b.id defined)
    (blocks f);
  let live_in = Hashtbl.create 16 and live_out = Hashtbl.create 16 in
  List.iter
    (fun (b : block) ->
      Hashtbl.replace live_in b.id IS.empty;
      Hashtbl.replace live_out b.id IS.empty)
    (blocks f);
  let visit changed b =
    let out =
      List.fold_left
        (fun acc s -> IS.union acc (Hashtbl.find live_in s))
        IS.empty (successors (term_of f b))
    in
    let in_ = IS.union (Hashtbl.find use b) (IS.diff out (Hashtbl.find kill b)) in
    if IS.equal out (Hashtbl.find live_out b) && IS.equal in_ (Hashtbl.find live_in b) then changed
    else begin
      Hashtbl.replace live_out b out;
      Hashtbl.replace live_in b in_;
      true
    end
  in
  let order = List.rev (Cfg.reachable f) in
  let rec fixpoint () = if List.fold_left visit false order then fixpoint () in
  fixpoint ();
  (live_in, live_out)

(* The most temps live across a call in [b], or -1 if it calls nothing. *)
let live_across_calls (f : function_) live_out b =
  let blk = block f b in
  if not (List.exists (function Call _ -> true | _ -> false) blk.body) then -1
  else
    let live = IS.union (Hashtbl.find (Lazy.force live_out) b) (IS.of_list (term_uses blk.term)) in
    let visit (live, most) q =
      let live = IS.diff live (IS.of_list (defs q)) in
      let most = match q with Call _ -> max most (IS.cardinal live) | _ -> most in
      (IS.union live (IS.of_list (uses q)), most)
    in
    snd (List.fold_left visit (live, -1) (List.rev blk.body))

(** Where a constant used in a loop is built once (doc/21-backopt.md §2), and
    how many constants each such preheader may build ([None]: any number). *)
let hoist_homes (f : function_) (saved : int)
    : (block_id, block_id) Hashtbl.t * (block_id, int option) Hashtbl.t =
  let preds = predecessors f in
  let homes = Hashtbl.create 16 and room = Hashtbl.create 8 in
  let live_out = lazy (snd (liveness f)) in
  let jumps_to h pre = match term_of f pre with Jump { target } -> target = h | _ -> false in
  List.iter
    (fun (h, body) ->
      match List.filter (fun p -> not (IS.mem p body)) (Hashtbl.find preds h) with
      | [ pre ] when jumps_to h pre ->
        let across = IS.fold (fun b most -> max most (live_across_calls f live_out b)) body (-1) in
        Hashtbl.replace room pre (if across < 0 then None else Some (max 0 (saved - across)));
        IS.iter
          (fun b -> if across < 0 || not (Hashtbl.mem homes b) then Hashtbl.replace homes b pre)
          body
      | _ -> ())
    (natural_loops f);
  (homes, room)

(** The label where a shrink-wrapped routine sets up its frame. *)
let frame_label (f : function_) = ".L" ^ f.name ^ ".frame"

let frameless_body = List.for_all (function Call _ | FrameAddr _ -> false | _ -> true)
let frameless (b : block) = frameless_body b.body

(** The most quads the head of the loop may have for [peel_entry] to copy it. *)
let peel_max = 8

(* What a block returns, if it is a [ret] or jumps to an empty block that is one. *)
let returned_value (f : function_) (b : block) =
  match b.term with
  | Jump { target } -> (
    let r = block f target in
    match r.term with Ret { value } when r.body = [] -> Some value | _ -> None)
  | Ret { value } -> Some value
  | Branch _ -> None

(* The straight line of blocks from the entry, each the only successor of the
   one before: their quads, and the terminator of the last. *)
let straight_from_entry (f : function_) preds =
  let rec straight cur body t =
    match t with
    | Jump { target } when Hashtbl.find preds target = [ cur ] && target <> f.entry ->
      let b = block f target in
      straight target (body @ b.body) b.term
    | _ -> (body, t)
  in
  let entry = block f f.entry in
  straight f.entry entry.body entry.term

(* The entry takes [body], a copy of the head [h] and its test, which goes to
   a new [ret] block in place of [x]: whether some [x] of [targets] could be. *)
let rec peel_head (f : function_) preds body (h : block) rel a b then_ else_ = function
  | [] -> false
  | x :: more -> (
    let xb = block f x in
    match returned_value f xb with
    | Some value when Hashtbl.find preds x = [ h.id ] && xb.body = [] ->
      let ret_block = new_block f in
      ret_block.term <- Ret { value };
      let entry = block f f.entry in
      entry.body <- body @ List.map copy_quad h.body;
      let retarget t = if t = x then ret_block.id else t in
      entry.term <- Branch { rel; a; b; then_ = retarget then_; else_ = retarget else_ };
      ignore (Cfg.remove_unreachable f);
      true
    | _ -> peel_head f preds body h rel a b then_ else_ more)

(** Give the entry of a routine whose recursion became a loop the test of the
    loop's head, for shrink_wrap (cfg.py's peel_entry, doc/21-backopt.md §9),
    if that head has at most [peel_max] quads. Returns whether it did; the
    caller (Back.compile) undoes it with [restore] when shrink-wrapping does
    not follow. *)
let peel_entry (f : function_) : bool =
  let preds = predecessors f in
  if List.length f.params > 8 || Hashtbl.find preds f.entry <> [] then false
  else
    match straight_from_entry f preds with
    | body, Jump { target } when target <> f.entry -> (
      let h = block f target in
      match h.term with
      | Branch { rel; a; b; then_; else_ }
        when then_ <> else_ && List.length h.body <= peel_max && frameless h
             && frameless_body body
             && not (List.for_all frameless (blocks f)) ->
        peel_head f preds body h rel a b then_ else_ [ then_; else_ ]
      | _ -> false)
    | _ -> false

(* A routine's blocks, as [snapshot] copied them: restored if shrink-wrapping does not pay. *)
type snapshot = {
  blocks : (block_id * block) list;  (** copies, in the order of [f.blocks] *)
  entry : block_id;
  next_temp : int;
  next_block : int;
}

let snapshot (f : function_) : snapshot =
  let copy (b : block) =
    { id = b.id; phis = List.map (fun phi -> { phi with dst = phi.dst }) b.phis;
      body = List.map copy_quad b.body; term = copy_term b.term }
  in
  { blocks = List.map (fun (i, b) -> (i, copy b)) (Ordered_table.bindings f.blocks);
    entry = f.entry; next_temp = f.next_temp; next_block = f.next_block }

let restore (f : function_) (s : snapshot) =
  Ordered_table.clear f.blocks;
  List.iter (fun (i, b) -> Ordered_table.replace f.blocks i b) s.blocks;
  f.entry <- s.entry;
  f.next_temp <- s.next_temp;
  f.next_block <- s.next_block

(* The [ret] a block can end with in place of its terminator: its own, or
   that of the empty block it jumps to. *)
let return_term (f : function_) (b : block) =
  match b.term with
  | Jump { target } -> (
    let r = block f target in
    match r.term with Ret { value } when r.body = [] -> Some (Ret { value }) | _ -> None)
  | Ret _ as r -> Some r
  | Branch _ -> None

(* In the blocks [rest], each temp of [renamed] becomes its new name. *)
let rename_temps (f : function_) renamed rest =
  let rd v = Tbl.find_or renamed v ~default:v in
  let ren = function Temp v -> Temp (rd v) | o -> o in
  let rename_def = function
    | Bin r -> r.dst <- rd r.dst
    | Copy r -> r.dst <- rd r.dst
    | Load r -> r.dst <- rd r.dst
    | FrameAddr r -> r.dst <- rd r.dst
    | Addr r -> r.dst <- rd r.dst
    | Call ({ dst = Some d; _ } as r) -> r.dst <- Some (rd d)
    | _ -> ()
  in
  List.iter
    (fun b ->
      let blk = block f b in
      List.iter
        (fun q ->
          map_operands ren q;
          rename_def q)
        blk.body;
      map_term_operands ren blk.term)
    rest

(* The entry's branch to [y] goes to a new block that sets up the frame: it
   copies the temps live into [y] to new temps, which the rest of the
   routine uses; the new block. *)
let frame_block (f : function_) set_target y rest =
  let live = IS.elements (Hashtbl.find (fst (liveness f)) y) in
  let fresh = Hashtbl.create 16 in
  List.iter (fun v -> Hashtbl.replace fresh v (new_temp f)) live;
  let fb = new_block f in
  fb.body <- List.map (fun v -> Copy { dst = Hashtbl.find fresh v; src = Temp v }) live;
  fb.term <- Jump { target = y };
  set_target fb.id;
  rename_temps f fresh rest;
  fb.id

(** Prepare a routine for shrink-wrapping (cfg.py's shrink_wrap,
    doc/21-backopt.md §3): returns the block that sets up the frame. *)
let shrink_wrap (f : function_) : block_id option =
  if (match term_of f f.entry with Jump _ -> not (peel_entry f) | _ -> false) then None
  else
    let preds = predecessors f in
    let entry = block f f.entry in
    (* the entry's branch: [x] returns at once, [y] needs the frame *)
    let rec try_ set_target = function
      | [] -> None
      | (x, y) :: more -> (
        let xb = block f x in
        if Hashtbl.find preds x <> [ f.entry ] || not (frameless xb) then try_ set_target more
        else
          match return_term f xb with
          | None -> try_ set_target more
          | Some ret ->
            let rest () = List.filter (fun b -> b <> f.entry && b <> x) (Cfg.reachable f) in
            if List.for_all (fun b -> frameless (block f b)) (rest ()) then None
            else begin
              xb.term <- ret;
              ignore (Cfg.remove_unreachable f);
              Some (frame_block f (set_target y) y (rest ()))
            end)
    in
    match entry.term with
    | Branch t
      when List.length f.params <= 8 && Hashtbl.find preds f.entry = [] && t.then_ <> t.else_
           && frameless entry ->
      let set_target y id = if t.then_ = y then t.then_ <- id else t.else_ <- id in
      try_ set_target [ (t.then_, t.else_); (t.else_, t.then_) ]
    | _ -> None
