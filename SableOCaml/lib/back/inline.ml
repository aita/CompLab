(* Calls that -O removes before SSA: tail recursion becomes a loop, small
   routines are inlined (port of Sable/sable/opt/inline.py; doc/21-backopt.md §5). *)

open Sable_ir
open Quad

let small_limit = 32
let big_limit = 1000
let rounds = 4

let size (f : function_) = List.fold_left (fun n b -> n + List.length b.body + 1) 0 (blocks f)

(** The index of a tail call of [f] to itself in [blk], if there is one. *)
let tail_target (f : function_) (blk : block) : int option =
  let ret =
    match blk.term with
    | Jump { target } ->
      let e = block f target in
      if e.body <> [] || e.phis <> [] then None else Some e.term
    | t -> Some t
  in
  match ret with
  | Some (Ret { value }) -> (
    let k = List.length blk.body - 1 in
    let step =
      if k >= 0 then
        match List.nth blk.body k with
        | Copy { dst; src } -> (
          match value with Some (Temp v) when v = dst -> Some (Some src, k - 1) | _ -> None)
        | _ -> Some (value, k)
      else Some (value, k)
    in
    match step with
    | Some (v, k) when k >= 0 -> (
      match List.nth blk.body k with
      | Call { dst; fn; link; _ } when fn = f.name ->
        let same_link =
          match link, f.link with None, None -> true | Some (Temp a), Some b -> a = b | _ -> false
        in
        let same_value =
          match dst, v with None, None -> true | Some d, Some (Temp x) -> d = x | _ -> false
        in
        if same_link && same_value then Some k else None
      | _ -> None)
    | _ -> None)
  | _ -> None

(** Turn tail calls of [f] to itself into jumps; returns how many. *)
let tailrec (f : function_) : int =
  let framed =
    Ordered_table.length f.slots > 0
    || List.exists
         (fun b -> List.exists (function FrameAddr { base = None; _ } -> true | _ -> false) b.body)
         (blocks f)
  in
  if framed then 0
  else
    let sites = List.filter_map (fun b -> Option.map (fun k -> (b.id, k)) (tail_target f b)) (blocks f) in
    if sites = [] then 0
    else begin
      let entry = block f f.entry in
      let start = new_block f in
      start.body <- entry.body;
      start.term <- entry.term;
      entry.body <- [];
      entry.term <- Jump { target = start.id };
      List.iter
        (fun (b, k) ->
          let blk = block f (if b = f.entry then start.id else b) in
          match List.nth blk.body k with
          | Call { args; _ } ->
            let fresh = List.map (fun _ -> new_temp f) args in
            blk.body <-
              List.filteri (fun j _ -> j < k) blk.body
              @ List.map2 (fun t a -> Copy { dst = t; src = a }) fresh args
              @ List.map2 (fun p t -> Copy { dst = p; src = Temp t }) f.params fresh;
            blk.term <- Jump { target = start.id }
          | _ -> assert false)
        sites;
      Cfg.tidy f;
      List.length sites
    end

let inlinable (m : module_) : (string, function_) Hashtbl.t =
  let out = Hashtbl.create 8 in
  List.iter
    (fun g ->
      if not (List.mem g.name m.exports || g.name = m.main || g.link <> None || Ordered_table.length g.slots > 0
              || size g > small_limit
              || List.exists
                   (fun b -> List.exists (function Call _ | FrameAddr _ -> true | _ -> false) b.body)
                   (blocks g))
      then Hashtbl.replace out g.name g)
    m.functions;
  out

(** Replace the call [blk.body[k]] by a copy of [g]; returns the block after it. *)
let inline_call (f : function_) (blk : block) (k : int) (g : function_) : block =
  match List.nth blk.body k with
  | Call call ->
    let after = new_block f in
    after.body <- List.filteri (fun j _ -> j > k) blk.body;
    after.term <- blk.term;
    let temps = Hashtbl.create 16 in
    let temp_of t =
      match Hashtbl.find_opt temps t with
      | Some r -> r
      | None -> let r = new_temp f in Hashtbl.replace temps t r; r
    in
    let temp = function Imm _ as o -> o | Temp t -> Temp (temp_of t) in
    let ids = List.map (fun gb -> (gb.id, (new_block f).id)) (blocks g) in
    let bid b = List.assoc b ids in
    List.iter
      (fun gb ->
        let nb = block f (bid gb.id) in
        let copy q =
          let c =
            match q with
            | Bin r -> Bin { r with dst = r.dst }
            | Copy r -> Copy { r with dst = r.dst }
            | Load r -> Load { r with dst = r.dst }
            | Store r -> Store { r with base = r.base }
            | Check r -> Check { r with code = r.code }
            | Addr r -> Addr { r with dst = r.dst }
            | q -> q
          in
          map_operands temp c;
          (match c with
           | Bin r -> r.dst <- temp_of r.dst
           | Copy r -> r.dst <- temp_of r.dst
           | Load r -> r.dst <- temp_of r.dst
           | Addr r -> r.dst <- temp_of r.dst
           | _ -> ());
          c
        in
        nb.body <- List.map copy gb.body;
        nb.term <-
          (match gb.term with
           | Ret { value } ->
             (match call.dst, value with
              | Some d, Some v -> nb.body <- nb.body @ [ Copy { dst = d; src = temp v } ]
              | _ -> ());
             Jump { target = after.id }
           | Jump { target } -> Jump { target = bid target }
           | Branch r ->
             let a = temp r.a in
             let b = temp r.b in
             Branch { rel = r.rel; a; b; then_ = bid r.then_; else_ = bid r.else_ }))
      (blocks g);
    let params = List.map (fun p -> temp_of p) g.params in
    blk.body <- List.filteri (fun j _ -> j < k) blk.body @ List.map2 (fun p a -> Copy { dst = p; src = a }) params call.args;
    blk.term <- Jump { target = bid g.entry };
    after
  | _ -> assert false

(** Tail recursion, then inlining, in every routine of [m] (at -O, before
    promotion); (tail calls, calls inlined) for each routine. *)
let inline_module (m : module_) : (string * (int * int)) list =
  let tails = List.map (fun f -> (f.name, tailrec f)) m.functions in
  let inlined = Hashtbl.create 8 in
  List.iter (fun f -> Hashtbl.replace inlined f.name 0) m.functions;
  let continue_ = ref true and round = ref 0 in
  while !continue_ && !round < rounds do
    incr round;
    let small = inlinable m in
    let changed = ref false in
    List.iter
      (fun f ->
        if size f < big_limit then begin
          List.iter
            (fun b ->
              let blk = ref (block f b) in
              let k = ref 0 in
              while !k < List.length !blk.body do
                match List.nth !blk.body !k with
                | Call { fn; link = None; _ } when Hashtbl.mem small fn && fn <> f.name && size f < big_limit ->
                  blk := inline_call f !blk !k (Hashtbl.find small fn);
                  Hashtbl.replace inlined f.name (Hashtbl.find inlined f.name + 1);
                  changed := true;
                  k := 0
                | _ -> incr k
              done)
            (Ordered_table.keys f.blocks);
          if Hashtbl.find inlined f.name > 0 then Cfg.tidy f
        end)
      m.functions;
    if not !changed then continue_ := false
  done;
  List.map (fun f -> (f.name, (List.assoc f.name tails, Hashtbl.find inlined f.name))) m.functions
