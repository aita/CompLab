(* -O: the block order with loops rotated (port of Sable/sable/cfg.py's
   natural_loops and rotated_layout, doc/21-backopt.md §1).  A module of its
   own because it needs Dom, which needs Cfg. *)

open Sable_ir
open Quad

(** Every natural loop as (header, blocks), innermost (smallest) first,
    without touching [f]. *)
let natural_loops (f : function_) : (block_id * (block_id, unit) Hashtbl.t) list =
  let d = Dom.dominators f in
  let body = Hashtbl.create 8 in
  let headers = ref [] in
  List.iter
    (fun b ->
      List.iter
        (fun s ->
          if Dom.dominates d s b then begin
            let set =
              match Hashtbl.find_opt body s with
              | Some set -> set
              | None ->
                let set = Hashtbl.create 16 in
                Hashtbl.replace set s ();
                Hashtbl.replace body s set;
                headers := s :: !headers;
                set
            in
            let work = ref [ b ] in
            while !work <> [] do
              let x = List.hd !work in
              work := List.tl !work;
              if not (Hashtbl.mem set x) then begin
                Hashtbl.replace set x ();
                (* Python pops from the end of the list it extends: the same set either way *)
                work := Dom.preds d x @ !work
              end
            done
          end)
        (successors (block f b).term))
    d.rpo;
  let loops = List.rev_map (fun h -> (h, Hashtbl.find body h)) !headers in
  List.stable_sort (fun (_, a) (_, b) -> compare (Hashtbl.length a) (Hashtbl.length b)) loops

(** The order of the blocks, and the branches that should branch to their else
    and jump to their then. *)
let rotated_layout (f : function_) : block_id list * (block_id, unit) Hashtbl.t =
  let loops = natural_loops f in
  let inner = Hashtbl.create 16 in
  List.iter (fun (h, body) -> Hashtbl.iter (fun b () -> if not (Hashtbl.mem inner b) then Hashtbl.replace inner b h) body) loops;
  let weight a b =
    let n = List.length (List.filter (fun (_, body) -> Hashtbl.mem body a && Hashtbl.mem body b) loops) in
    let rec pow k = if k = 0 then 1 else 10 * pow (k - 1) in
    pow (min 9 n)
  in
  let order = ref [] in
  let placed = Hashtbl.create 16 in
  List.iter
    (fun start ->
      let rec go b =
        if not (Hashtbl.mem placed b) then begin
          order := b :: !order;
          Hashtbl.replace placed b ();
          match (block f b).term with
          | Branch { then_; else_; _ } ->
            let first, second = if weight b else_ >= weight b then_ then (else_, then_) else (then_, else_) in
            go (if not (Hashtbl.mem placed first) then first else second)
          | Jump { target } -> go target
          | Ret _ -> ()
        end
      in
      go start)
    (Cfg.reachable f);
  let order = List.rev !order in
  let flip = Hashtbl.create 8 in
  if loops = [] then (order, flip)
  else begin
    let term b = (block f b).term in
    let cost order =
      let rec go total = function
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
          go total rest
      in
      go 0 order
    in
    let order = ref (Array.of_list order) in
    let sub a i j = Array.to_list (Array.sub a i (j - i)) in
    List.iter
      (fun (h, body) ->
        let a = !order in
        let n = Array.length a in
        let pos = ref 0 in
        while a.(!pos) <> h do incr pos done;
        let pos = !pos in
        if pos > 0 && not (Hashtbl.mem body a.(pos - 1)) then begin
          let end_ = ref pos in
          while !end_ < n && Hashtbl.mem body a.(!end_) do incr end_ done;
          let end_ = !end_ in
          let run = Array.sub a pos (end_ - pos) in
          let latch = ref None in
          Array.iteri
            (fun k b ->
              if !latch = None then match term b with Jump { target } when target = h -> latch := Some k | _ -> ())
            run;
          match !latch with
          | None -> ()
          | Some latch ->
            let top = Array.sub run 0 (latch + 1) and rest = sub run (latch + 1) (Array.length run) in
            let rec scan e =
              if e >= 0 then
                match term top.(e) with
                | Branch { then_; else_; _ } when Hashtbl.find inner top.(e) = h ->
                  let nxt = top.(e + 1) in
                  let other = if else_ = nxt then Some then_ else if then_ = nxt then Some else_ else None in
                  (match other with
                   | Some o when not (Hashtbl.mem body o) ->
                     let cand =
                       sub a 0 pos @ rest @ sub top (e + 1) (Array.length top) @ sub top 0 (e + 1) @ sub a end_ n
                     in
                     if cost cand < cost (Array.to_list a) then order := Array.of_list cand
                   | _ -> scan (e - 1))
                | _ -> scan (e - 1)
            in
            scan (Array.length top - 2)
        end)
      loops;
    let order = Array.to_list !order in
    let rec go = function
      | [] -> ()
      | b :: rest ->
        let nxt = match rest with n :: _ -> Some n | [] -> None in
        (match term b with
         | Branch { then_; else_; _ } when nxt <> Some then_ && nxt <> Some else_ && weight b else_ > weight b then_ ->
           Hashtbl.replace flip b ()
         | _ -> ());
        go rest
    in
    go order;
    (order, flip)
  end

module IS = Set.Make (Int)

(** The temps live at the start and at the end of each block (out of SSA). *)
let liveness (f : function_) : (block_id, IS.t) Hashtbl.t * (block_id, IS.t) Hashtbl.t =
  let use = Hashtbl.create 16 and kill = Hashtbl.create 16 in
  List.iter
    (fun (b : block) ->
      let u = ref IS.empty and d = ref IS.empty in
      List.iter
        (fun q ->
          List.iter (fun t -> if not (IS.mem t !d) then u := IS.add t !u) (uses q);
          List.iter (fun t -> d := IS.add t !d) (defs q))
        b.body;
      List.iter (fun t -> if not (IS.mem t !d) then u := IS.add t !u) (term_uses b.term);
      Hashtbl.replace use b.id !u;
      Hashtbl.replace kill b.id !d)
    (blocks f);
  let live_in = Hashtbl.create 16 and out = Hashtbl.create 16 in
  List.iter (fun (b : block) -> Hashtbl.replace live_in b.id IS.empty; Hashtbl.replace out b.id IS.empty) (blocks f);
  let order = List.rev (Cfg.reachable f) in
  let changed = ref true in
  while !changed do
    changed := false;
    List.iter
      (fun b ->
        let o = List.fold_left (fun acc s -> IS.union acc (Hashtbl.find live_in s)) IS.empty (successors (block f b).term) in
        let i = IS.union (Hashtbl.find use b) (IS.diff o (Hashtbl.find kill b)) in
        if not (IS.equal o (Hashtbl.find out b) && IS.equal i (Hashtbl.find live_in b)) then begin
          Hashtbl.replace out b o;
          Hashtbl.replace live_in b i;
          changed := true
        end)
      order
  done;
  (live_in, out)

let live_out f = snd (liveness f)

(** Where a constant used in a loop is built once (doc/21-backopt.md §2), and
    how many constants each such preheader may build ([None]: any number). *)
let hoist_homes (f : function_) (saved : int) : (block_id, block_id) Hashtbl.t * (block_id, int option) Hashtbl.t =
  let preds = predecessors f in
  let homes = Hashtbl.create 16 and room = Hashtbl.create 8 in
  let lo = ref None in
  List.iter
    (fun (h, body) ->
      let outside = List.filter (fun p -> not (Hashtbl.mem body p)) (Hashtbl.find preds h) in
      match outside with
      | [ pre ] when (match (block f pre).term with Jump { target } -> target = h | _ -> false) ->
        let across = ref (-1) in
        Hashtbl.iter
          (fun b () ->
            let blk = block f b in
            if List.exists (function Call _ -> true | _ -> false) blk.body then begin
              let lo =
                match !lo with
                | Some l -> l
                | None -> let l = live_out f in lo := Some l; l
              in
              let live = ref (IS.union (Hashtbl.find lo b) (IS.of_list (term_uses blk.term))) in
              List.iter
                (fun q ->
                  live := IS.diff !live (IS.of_list (defs q));
                  (match q with Call _ -> across := max !across (IS.cardinal !live) | _ -> ());
                  live := IS.union !live (IS.of_list (uses q)))
                (List.rev blk.body)
            end)
          body;
        Hashtbl.replace room pre (if !across < 0 then None else Some (max 0 (saved - !across)));
        Hashtbl.iter (fun b () -> if !across < 0 || not (Hashtbl.mem homes b) then Hashtbl.replace homes b pre) body
      | _ -> ())
    (natural_loops f);
  (homes, room)

(** The label where a shrink-wrapped routine sets up its frame. *)
let frame_label (f : function_) = ".L" ^ f.name ^ ".frame"

let frameless (b : block) = not (List.exists (function Call _ | FrameAddr _ -> true | _ -> false) b.body)

(** Give the entry of a routine whose recursion became a loop the test of the
    loop's head, for shrink_wrap (cfg.py's peel_entry, doc/21-backopt.md §12).
    Returns whether it did. *)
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
  let copy = function
    | Bin r -> Bin { r with dst = r.dst }
    | Copy r -> Copy { r with dst = r.dst }
    | Load r -> Load { r with dst = r.dst }
    | Store r -> Store { r with base = r.base }
    | Check r -> Check { r with code = r.code }
    | Addr r -> Addr { r with dst = r.dst }
    | FrameAddr r -> FrameAddr { r with dst = r.dst }
    | q -> q
  in
  if List.length f.params > 8 || Hashtbl.find preds f.entry <> [] then false
  else begin
    let body = ref entry.body in
    let cur = ref f.entry and t = ref entry.term in
    let continue_ () =
      match !t with
      | Jump { target } -> Hashtbl.find preds target = [ !cur ] && target <> f.entry
      | _ -> false
    in
    while continue_ () do
      (match !t with Jump { target } -> cur := target | _ -> ());
      let b = block f !cur in
      body := !body @ b.body;
      t := b.term
    done;
    match !t with
    | Jump { target } when target <> f.entry -> (
      let h = block f target in
      match h.term with
      | Branch ht
        when ht.then_ <> ht.else_ && frameless h
             && frameless { entry with body = !body }
             && not (List.for_all frameless (blocks f)) ->
        let rec try_ = function
          | [] -> false
          | x :: more -> (
            let xb = block f x in
            match returns xb with
            | Some value when Hashtbl.find preds x = [ h.id ] && frameless xb ->
              let xc = new_block f in
              xc.body <- List.map copy xb.body;
              xc.term <- Ret { value };
              entry.body <- !body @ List.map copy h.body;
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
              let ren = function Temp v -> Temp (try Hashtbl.find fresh v with Not_found -> v) | o -> o in
              let rd v = try Hashtbl.find fresh v with Not_found -> v in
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
