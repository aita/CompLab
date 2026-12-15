(* Calls that -O removes before SSA: tail recursion becomes a loop, small
   routines are inlined (port of Sable/sable/opt/inline.py; doc/21-backopt.md §5). *)

open Sable_ir
open Quad

let small_limit = 32
let big_limit = 1000
let rounds = 4
let once_limit = 128  (* a nested routine called from one place only *)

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

let call_sites (m : module_) : (string, int) Hashtbl.t =
  let n = Hashtbl.create 16 in
  List.iter
    (fun f ->
      List.iter
        (fun b ->
          List.iter
            (function Call { fn; _ } -> Hashtbl.replace n fn (1 + try Hashtbl.find n fn with Not_found -> 0) | _ -> ())
            b.body)
        (blocks f))
    m.functions;
  n

let all_quads (f : function_) = List.concat_map (fun b -> b.body) (blocks f)

(* every quad's uses, and the terminators' *)
let uses_everywhere (f : function_) =
  List.concat_map (fun b -> List.concat_map Quad.uses b.body @ term_uses b.term) (blocks f)

let ndefs (g : function_) t = List.length (List.filter (fun q -> List.mem t (defs q)) (all_quads g))

(** Whether [g]'s static link is used only as the base of FrameAddrs of slots. *)
let link_only_as_base (g : function_) =
  match g.link with
  | None -> false
  | Some l ->
    List.for_all
      (fun b ->
        List.for_all
          (fun q ->
            (not (List.mem l (Quad.uses q)) || (match q with FrameAddr { slot = Some _; _ } -> true | _ -> false))
            && not (List.mem l (defs q)))
          b.body
        && not (List.mem l (term_uses b.term)))
      (blocks g)
    && not (List.mem l g.params)

let inlinable (m : module_) : (string, function_) Hashtbl.t =
  let out = Hashtbl.create 8 in
  let sites = call_sites m in
  List.iter
    (fun g ->
      let limit =
        if g.link <> None && (try Hashtbl.find sites g.name with Not_found -> 0) = 1 then once_limit else small_limit
      in
      let qs = all_quads g in
      if not (List.mem g.name m.exports || g.name = m.main || Ordered_table.length g.slots > 0 || size g > limit
              || List.exists (function Call _ | FrameAddr { base = None; _ } -> true | _ -> false) qs
              || (g.link <> None && not (link_only_as_base g))
              || (g.link = None && List.exists (function FrameAddr _ -> true | _ -> false) qs))
      then Hashtbl.replace out g.name g)
    m.functions;
  out

(** Whether the static link of the call [blk.body[k]] is [f]'s own frame pointer. *)
let own_frame (f : function_) (blk : block) k (link : operand option) =
  match link with
  | Some (Temp l) ->
    let before = List.rev (List.filteri (fun i _ -> i < k) blk.body) in
    (match List.find_opt (fun q -> List.mem l (defs q)) before with
     | Some (FrameAddr { slot = None; base = None; _ }) -> ndefs f l = 1
     | _ -> false)
  | _ -> false

(** The slot where [f]'s entry stores its static link, if nothing else stores
    to it and it is only ever loaded through with 8 bytes at offset 0. *)
let link_slot (m : module_) (f : function_) : int option =
  match f.link with
  | None -> None
  | Some l ->
    let entry = block f f.entry in
    let rec find = function
      | [] -> None
      | Store { base; src = Temp s; off = 0L; width = 8 } :: rest when s = l -> (
        match List.find_opt (function FrameAddr { dst; _ } -> dst = base | _ -> false) entry.body with
        | Some (FrameAddr { base = None; slot = Some sl; _ }) -> Some sl
        | _ -> find rest)
      | _ :: rest -> find rest
    in
    (match find entry.body with
     | None -> None
     | Some slot ->
       let stores = ref 0 in
       let ok =
         List.for_all
           (fun g ->
             let addrs = List.filter_map (function FrameAddr { dst; slot = Some s; _ } when s = slot -> Some dst | _ -> None) (all_quads g) in
             let check q =
               match q with
               | Store { base; src; off; width } when List.mem base addrs ->
                 incr stores;
                 src = Temp l && g == f && off = 0L && width = 8
               | Load { base; off; width; _ } when List.mem base addrs -> off = 0L && width = 8
               | q -> not (List.exists (fun t -> List.mem t addrs) (Quad.uses q))
             in
             List.for_all
               (fun b -> List.for_all check b.body && not (List.exists (fun t -> List.mem t addrs) (term_uses b.term)))
               (blocks g))
           m.functions
       in
       if ok && !stores = 1 then Some slot else None)

(** Replace the call [blk.body[k]] by a copy of [g]; returns the block after
    it. A nested [g] is called from its parent [f] with [f]'s own frame as its
    static link: a slot of that frame is then [f]'s own, and a load of [f]'s
    link slot [lslot] through it is [f]'s static link. *)
let inline_call ?lslot (f : function_) (blk : block) (k : int) (g : function_) : block =
  match List.nth blk.body k with
  | Call call ->
    let after = new_block f in
    after.body <- List.filteri (fun j _ -> j > k) blk.body;
    after.term <- blk.term;
    let temps = Hashtbl.create 16 in
    let parent =
      match g.link, lslot with
      | Some gl, Some ls ->
        List.filter_map
          (function FrameAddr { dst; base = Some b; slot = Some s } when b = gl && s = ls -> Some dst | _ -> None)
          (all_quads g)
      | _ -> []
    in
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
          match q with
          | FrameAddr { dst; slot; base = Some b } when g.link = Some b ->
            if List.mem dst parent then []
            else let d = temp_of dst in [ FrameAddr { dst = d; slot; base = None } ]
          | Load { dst; base; _ } when List.mem base parent ->
            let fl = Option.get f.link in
            if (not (Hashtbl.mem temps dst)) && ndefs g dst = 1 then begin
              Hashtbl.replace temps dst fl;
              []
            end
            else let d = temp_of dst in [ Copy { dst = d; src = Temp fl } ]
          | _ ->
            let c =
              match q with
              | Bin r -> Bin { r with dst = r.dst }
              | Copy r -> Copy { r with dst = r.dst }
              | Load r -> Load { r with dst = r.dst }
              | Store r -> Store { r with base = r.base }
              | Check r -> Check { r with code = r.code }
              | Addr r -> Addr { r with dst = r.dst }
              | FrameAddr r -> FrameAddr { r with dst = r.dst }
              | q -> q
            in
            map_operands temp c;
            (match c with
             | Bin r -> r.dst <- temp_of r.dst
             | Copy r -> r.dst <- temp_of r.dst
             | Load r -> r.dst <- temp_of r.dst
             | Addr r -> r.dst <- temp_of r.dst
             | FrameAddr r -> r.dst <- temp_of r.dst
             | _ -> ());
            [ c ]
        in
        nb.body <- List.concat_map copy gb.body;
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

(** Remove the slots of [f] that are only ever stored to, with those stores; how many. *)
let drop_written_only (m : module_) (f : function_) : int =
  let named = Hashtbl.create 16 in
  List.iter
    (fun g ->
      List.iter
        (function
          | FrameAddr { slot = Some s; _ } as q -> Hashtbl.replace named s (q :: (try Hashtbl.find named s with Not_found -> []))
          | _ -> ())
        (all_quads g))
    m.functions;
  let gone = ref 0 in
  let slots = List.sort compare (Ordered_table.keys f.slots) in
  List.iter
    (fun sl ->
      let here = all_quads f in
      let fas = try Hashtbl.find named sl with Not_found -> [] in
      let in_f x = List.exists (fun q -> q == x) here in
      if List.for_all (fun x -> in_f x && (match x with FrameAddr { base = None; _ } -> true | _ -> false)) fas then begin
        let mine = List.filter_map (function FrameAddr { dst; _ } -> Some dst | _ -> None) fas in
        let is_mine t = List.mem t mine in
        let ok_q q =
          (not (List.exists is_mine (Quad.uses q)))
          || (match q with Store { base; src; _ } -> is_mine base && not (match src with Temp t -> is_mine t | Imm _ -> false) | _ -> false)
        in
        let ok =
          List.for_all (fun b -> List.for_all ok_q b.body && not (List.exists is_mine (term_uses b.term))) (blocks f)
          && List.for_all (fun t -> ndefs f t = 1) mine
        in
        if ok then begin
          List.iter
            (fun b ->
              b.body <-
                List.filter
                  (function Store { base; _ } -> not (is_mine base) | FrameAddr { dst; _ } -> not (is_mine dst) | _ -> true)
                  b.body)
            (blocks f);
          Ordered_table.remove f.slots sl;
          incr gone
        end
      end)
    slots;
  !gone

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
                | Call { fn; link; _ }
                  when Hashtbl.mem small fn && fn <> f.name && size f < big_limit
                       && (link = None) = ((Hashtbl.find small fn).link = None)
                       && (link = None || own_frame f !blk !k link) ->
                  let lslot = link_slot m f in
                  blk := inline_call ?lslot f !blk !k (Hashtbl.find small fn);
                  Hashtbl.replace inlined f.name (Hashtbl.find inlined f.name + 1);
                  changed := true;
                  k := 0
                | _ -> incr k
              done)
            (Ordered_table.keys f.blocks);
          if Hashtbl.find inlined f.name > 0 then begin
            let used = uses_everywhere f in
            List.iter
              (fun b ->
                b.body <-
                  List.filter
                    (function FrameAddr { slot = None; base = None; dst } -> List.mem dst used | _ -> true)
                    b.body)
              (blocks f);
            Cfg.tidy f
          end
        end)
      m.functions;
    if not !changed then continue_ := false
    else begin
      let sites = call_sites m in
      let dead g = g.link <> None && (not (List.mem g.name m.exports)) && not (Hashtbl.mem sites g.name) in
      if List.exists dead m.functions then begin
        m.functions <- List.filter (fun g -> not (dead g)) m.functions;
        List.iter (fun f -> if drop_written_only m f > 0 then Cfg.tidy f) m.functions
      end
    end
  done;
  List.map (fun f -> (f.name, (List.assoc f.name tails, Hashtbl.find inlined f.name))) m.functions
