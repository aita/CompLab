(* Calls that -O removes before SSA: tail recursion becomes a loop, small
   routines are inlined, also ones that call others, but none on a cycle of
   calls (doc/21-backopt.md §5).

   Python counterpart: Sable/sable/opt/inline.py.
   Book: Sable/doc/21-backopt.md §5, §8. *)

open Sable_ir
open Quad
module IS = Set.Make (Int)

let small_limit = 32
let big_limit = 1000
let rounds = 4
let once_limit = 128  (* a nested routine called from one place only *)

let size (f : function_) = List.fold_left (fun n b -> n + List.length b.body + 1) 0 (blocks f)

(* Python's zip: pairs up to the end of the shorter list (a Quad JSON call
   may pass more or fewer arguments than the routine has parameters) *)
let rec zip a b = match a, b with x :: a, y :: b -> (x, y) :: zip a b | _ -> []

(* [body] split at index [k]: the quads before it, the quad there, those after *)
let split_at k body =
  let rec go i before = function
    | q :: after when i = k -> (List.rev before, q, after)
    | q :: rest -> go (i + 1) (q :: before) rest
    | [] -> invalid_arg "split_at"
  in
  go 0 [] body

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
    let last = List.length blk.body - 1 in
    (* the call, its index, and the value returned: the call's result, or
       what a copy after the call copies to the result *)
    let call =
      match List.rev blk.body, value with
      | Copy { dst; src } :: q :: _, Some (Temp v) when v = dst -> Some (q, last - 1, Some src)
      | Copy _ :: _, _ -> None
      | q :: _, _ -> Some (q, last, value)
      | [], _ -> None
    in
    match call with
    | Some (q, k, v) -> (
      match q with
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
    let sites =
      List.filter_map (fun b -> Option.map (fun k -> (b.id, k)) (tail_target f b)) (blocks f)
    in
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
          match split_at k blk.body with
          | before, Call { args; _ }, _ ->
            let fresh = List.map (fun _ -> new_temp f) args in
            blk.body <-
              before
              @ List.map (fun (t, a) -> Copy { dst = t; src = a }) (zip fresh args)
              @ List.map (fun (p, t) -> Copy { dst = p; src = Temp t }) (zip f.params fresh);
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
            (function Call { fn; _ } -> Tbl.incr n fn | _ -> ())
            b.body)
        (blocks f))
    m.functions;
  n

let all_quads (f : function_) = List.concat_map (fun b -> b.body) (blocks f)

(* every quad's uses, and the terminators' *)
let uses_everywhere (f : function_) =
  List.fold_left
    (fun s b ->
      let s = IS.add_seq (List.to_seq (term_uses b.term)) s in
      List.fold_left (fun s q -> IS.add_seq (List.to_seq (Quad.uses q)) s) s b.body)
    IS.empty (blocks f)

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
            (not (List.mem l (Quad.uses q))
             || (match q with FrameAddr { slot = Some _; _ } -> true | _ -> false))
            && not (List.mem l (defs q)))
          b.body
        && not (List.mem l (term_uses b.term)))
      (blocks g)
    && not (List.mem l g.params)

(** The routines that [g] calls. *)
let callees (g : function_) =
  List.sort_uniq compare
    (List.filter_map (function Call { fn; _ } -> Some fn | _ -> None) (all_quads g))

(** The routines of [m] that can call themselves, directly or through others
    of [m]: those on a cycle of the call graph. *)
let recursive (m : module_) : (string, unit) Hashtbl.t =
  let calls = Hashtbl.create 16 in
  List.iter (fun g -> Hashtbl.replace calls g.name (callees g)) m.functions;
  let out = Hashtbl.create 8 in
  List.iter
    (fun g ->
      let seen = Hashtbl.create 16 in
      let rec reaches = function
        | [] -> false
        | h :: _ when h = g.name -> true
        | h :: rest when Hashtbl.mem seen h || not (Hashtbl.mem calls h) -> reaches rest
        | h :: rest ->
          Hashtbl.replace seen h ();
          reaches (Hashtbl.find calls h @ rest)
      in
      if reaches (Hashtbl.find calls g.name) then Hashtbl.replace out g.name ())
    m.functions;
  out

(** The most instructions [g] may have to be inlined: [once_limit] for a nested
    routine called from one place, else [small_limit]. *)
let bound (g : function_) sites =
  if g.link <> None && Tbl.count sites g.name = 1 then once_limit else small_limit

(** The routines that may be inlined, by name, each with its [bound]. *)
let inlinable (m : module_) : (string, function_ * int) Hashtbl.t =
  let out = Hashtbl.create 8 in
  let sites = call_sites m in
  let cycles = recursive m in
  List.iter
    (fun g ->
      let limit = bound g sites in
      let qs = all_quads g in
      if not (List.mem g.name m.exports || g.name = m.main || Ordered_table.length g.slots > 0
              || size g > limit
              || Hashtbl.mem cycles g.name
              || List.exists (function FrameAddr { base = None; _ } -> true | _ -> false) qs
              || (g.link <> None && not (link_only_as_base g))
              || (g.link = None && List.exists (function FrameAddr _ -> true | _ -> false) qs))
      then Hashtbl.replace out g.name (g, limit))
    m.functions;
  out

(** Whether the static link of the call [blk.body[k]] is [f]'s own frame pointer. *)
let own_frame (f : function_) (blk : block) k (link : operand option) =
  match link with
  | Some (Temp l) ->
    let before, _, _ = split_at k blk.body in
    (match List.find_opt (fun q -> List.mem l (defs q)) (List.rev before) with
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
        match
          List.find_opt (function FrameAddr { dst; _ } -> dst = base | _ -> false) entry.body
        with
        | Some (FrameAddr { base = None; slot = Some sl; _ }) -> Some sl
        | _ -> find rest)
      | _ :: rest -> find rest
    in
    (match find entry.body with
     | None -> None
     | Some slot ->
       let addrs g =
         List.filter_map
           (function FrameAddr { dst; slot = Some s; _ } when s = slot -> Some dst | _ -> None)
           (all_quads g)
       in
       let ok g =
         let addrs = addrs g in
         let check = function
           | Store { base; src; off; width } when List.mem base addrs ->
             src = Temp l && g == f && off = 0L && width = 8
           | Load { base; off; width; _ } when List.mem base addrs -> off = 0L && width = 8
           | q -> not (List.exists (fun t -> List.mem t addrs) (Quad.uses q))
         in
         List.for_all
           (fun b ->
             List.for_all check b.body
             && not (List.exists (fun t -> List.mem t addrs) (term_uses b.term)))
           (blocks g)
       in
       let stores g =
         let addrs = addrs g in
         let is_store = function Store { base; _ } -> List.mem base addrs | _ -> false in
         List.length (List.filter is_store (all_quads g))
       in
       if List.for_all ok m.functions && List.fold_left (fun n g -> n + stores g) 0 m.functions = 1
       then Some slot
       else None)

(* Section: inlining one call. *)

(* The temps of an inlined routine, renamed to new temps of the caller as
   they are met. *)
type renaming = {
  caller : function_;  (** the routine the call is inlined into *)
  renamed : (temp, temp) Hashtbl.t;  (** the callee's temp -> its copy in the caller *)
}

let rename_temp r t =
  match Hashtbl.find_opt r.renamed t with
  | Some x -> x
  | None ->
    let x = new_temp r.caller in
    Hashtbl.replace r.renamed t x;
    x

let rename_operand r = function Imm _ as o -> o | Temp t -> Temp (rename_temp r t)

(* The temps of [g] that address the caller's link slot [lslot] through [g]'s
   static link. *)
let parent_link_addresses (g : function_) lslot =
  match (g.link, lslot) with
  | Some gl, Some ls ->
    List.filter_map
      (function
        | FrameAddr { dst; base = Some b; slot = Some s } when b = gl && s = ls -> Some dst
        | _ -> None)
      (all_quads g)
  | _ -> []

(* A quad of [g] as quads of the caller [f]: a slot of the parent's frame is
   [f]'s own, and a load of [f]'s link slot through it is [f]'s static link. *)
let copy_inlined_quad (f : function_) (g : function_) r parent q =
  match q with
  | FrameAddr { dst; slot; base = Some b } when g.link = Some b ->
    if List.mem dst parent then []
    else
      let d = rename_temp r dst in
      [ FrameAddr { dst = d; slot; base = None } ]
  | Load { dst; base; _ } when List.mem base parent ->
    let link = Option.get f.link in
    if (not (Hashtbl.mem r.renamed dst)) && ndefs g dst = 1 then begin
      Hashtbl.replace r.renamed dst link;
      []
    end
    else
      let d = rename_temp r dst in
      [ Copy { dst = d; src = Temp link } ]
  | _ ->
    let c = copy_quad q in
    map_operands (rename_operand r) c;
    (match c with
     | Bin r' -> r'.dst <- rename_temp r r'.dst
     | Copy r' -> r'.dst <- rename_temp r r'.dst
     | Load r' -> r'.dst <- rename_temp r r'.dst
     | Addr r' -> r'.dst <- rename_temp r r'.dst
     | FrameAddr r' -> r'.dst <- rename_temp r r'.dst
     | Call ({ dst = Some d; _ } as r') -> r'.dst <- Some (rename_temp r d)
     | _ -> ());
    [ c ]

(* [g]'s terminator in its copy [nb]: a return jumps to [after], with the
   value copied into the call's [result]. *)
let copy_inlined_term r ~new_id ~after ~result (nb : block) = function
  | Ret { value } ->
    (match (result, value) with
     | Some d, Some v -> nb.body <- nb.body @ [ Copy { dst = d; src = rename_operand r v } ]
     | _ -> ());
    Jump { target = after }
  | Jump { target } -> Jump { target = new_id target }
  | Branch br ->
    let a = rename_operand r br.a in
    let b = rename_operand r br.b in
    Branch { rel = br.rel; a; b; then_ = new_id br.then_; else_ = new_id br.else_ }

(** Replace the call [blk.body[k]] by a copy of [g]; returns the block after
    it. A nested [g] is called from its parent [f] with [f]'s own frame as its
    static link: a slot of that frame is then [f]'s own, and a load of [f]'s
    link slot [lslot] through it is [f]'s static link. *)
let inline_call ?lslot (f : function_) (blk : block) (k : int) (g : function_) : block =
  match split_at k blk.body with
  | before, Call { dst = result; args; _ }, rest ->
    let after = new_block f in
    after.body <- rest;
    after.term <- blk.term;
    let r = { caller = f; renamed = Hashtbl.create 16 } in
    let parent = parent_link_addresses g lslot in
    let ids = Hashtbl.create 16 in
    List.iter (fun gb -> Hashtbl.replace ids gb.id (new_block f).id) (blocks g);
    let new_id b = Hashtbl.find ids b in
    List.iter
      (fun gb ->
        let nb = block f (new_id gb.id) in
        nb.body <- List.concat_map (copy_inlined_quad f g r parent) gb.body;
        nb.term <- copy_inlined_term r ~new_id ~after:after.id ~result nb gb.term)
      (blocks g);
    let params = List.map (rename_temp r) g.params in
    blk.body <- before @ List.map (fun (p, a) -> Copy { dst = p; src = a }) (zip params args);
    blk.term <- Jump { target = new_id g.entry };
    after
  | _ -> assert false

(* Section: slots only ever stored to. *)

(* Whether slot [sl] of [f], named by the FrameAddrs [fas] of the module, is
   only stored to: every FrameAddr is [f]'s own, and its temps are only the
   bases of stores. *)
let written_only (f : function_) fas =
  let here = all_quads f in
  let in_f x = List.exists (fun q -> q == x) here in
  let own = function FrameAddr { base = None; _ } -> true | _ -> false in
  List.for_all (fun x -> in_f x && own x) fas
  &&
  let mine = List.filter_map (function FrameAddr { dst; _ } -> Some dst | _ -> None) fas in
  let is_mine t = List.mem t mine in
  let stores_to_mine = function
    | Store { base; src; _ } ->
      is_mine base && not (match src with Temp t -> is_mine t | Imm _ -> false)
    | _ -> false
  in
  let ok_q q = (not (List.exists is_mine (Quad.uses q))) || stores_to_mine q in
  let ok_block b = List.for_all ok_q b.body && not (List.exists is_mine (term_uses b.term)) in
  List.for_all ok_block (blocks f) && List.for_all (fun t -> ndefs f t = 1) mine

(** Remove the slots of [f] that are only ever stored to, with those stores; how many. *)
let drop_written_only (m : module_) (f : function_) : int =
  let named = Hashtbl.create 16 in
  List.iter
    (fun g ->
      List.iter
        (function FrameAddr { slot = Some s; _ } as q -> Tbl.push named s q | _ -> ())
        (all_quads g))
    m.functions;
  let drop sl =
    let fas = Tbl.list named sl in
    written_only f fas
    && begin
      let mine = List.filter_map (function FrameAddr { dst; _ } -> Some dst | _ -> None) fas in
      let is_mine t = List.mem t mine in
      let kept = function
        | Store { base; _ } -> not (is_mine base)
        | FrameAddr { dst; _ } -> not (is_mine dst)
        | _ -> true
      in
      List.iter (fun b -> b.body <- List.filter kept b.body) (blocks f);
      Ordered_table.remove f.slots sl;
      true
    end
  in
  List.length (List.filter drop (List.sort compare (Ordered_table.keys f.slots)))

(* Section: the passes over a module. *)

(** Tail recursion, then inlining, in every routine of [m] (at -O, before
    promotion); (tail calls, calls inlined) for each routine. *)
let tailrec_module (m : module_) : (string * int) list =
  List.map (fun f -> (f.name, tailrec f)) m.functions

(* Whether the call [q], [blk.body[k]] of [f], may be inlined. *)
let inlinable_call small (f : function_) blk k = function
  | Call { fn; link; _ } -> (
    match Hashtbl.find_opt small fn with
    | Some (g, limit) ->
      fn <> f.name && size f < big_limit && size g <= limit
      && (link = None) = (g.link = None)
      && (link = None || own_frame f blk k link)
    | None -> false)
  | _ -> false

(* Drop the FrameAddrs of [f]'s own frame pointer that nothing uses. *)
let drop_unused_frame_pointers (f : function_) =
  let used = uses_everywhere f in
  let kept = function FrameAddr { slot = None; base = None; dst } -> IS.mem dst used | _ -> true in
  List.iter (fun b -> b.body <- List.filter kept b.body) (blocks f)

(* Inline into [f] every call it may (counted in [inlined]); whether it did. *)
let inline_into m small inlined (f : function_) =
  (* after inlining a call, the rest of the block is a new block: scan it from its start *)
  let rec scan blk k = function
    | [] -> ()
    | (Call { fn; _ } as q) :: _ when inlinable_call small f blk k q ->
      let lslot = link_slot m f in
      let after = inline_call ?lslot f blk k (fst (Hashtbl.find small fn)) in
      Tbl.incr inlined f.name;
      scan after 0 after.body
    | _ :: rest -> scan blk (k + 1) rest
  in
  let before = Hashtbl.find inlined f.name in
  List.iter
    (fun b ->
      let blk = block f b in
      scan blk 0 blk.body)
    (Ordered_table.keys f.blocks);
  if Hashtbl.find inlined f.name > 0 then begin
    drop_unused_frame_pointers f;
    Cfg.tidy f
  end;
  Hashtbl.find inlined f.name > before

(* An uncalled nested routine goes with the routines nested in it: P.A.B runs
   only in a frame of P.A and addresses P.A's slots. *)
let drop_uncalled_nested (m : module_) =
  let sites = call_sites m in
  let uncalled g =
    g.link <> None && (not (List.mem g.name m.exports)) && not (Hashtbl.mem sites g.name)
  in
  let roots =
    List.filter_map (fun g -> if uncalled g then Some (g.name ^ ".") else None) m.functions
  in
  let dead g =
    List.exists (fun r -> g.name ^ "." = r || String.starts_with ~prefix:r g.name) roots
  in
  if roots <> [] then begin
    m.functions <- List.filter (fun g -> not (dead g)) m.functions;
    List.iter (fun f -> if drop_written_only m f > 0 then Cfg.tidy f) m.functions
  end

(* One round: inline into every routine; whether anything was inlined. *)
let inline_round (m : module_) inlined =
  let small = inlinable m in
  let changed =
    List.fold_left
      (fun changed f ->
        if size f < big_limit then inline_into m small inlined f || changed else changed)
      false m.functions
  in
  if changed then drop_uncalled_nested m;
  changed

let inline_module ?tails (m : module_) : (string * (int * int)) list =
  let tails = match tails with Some t -> t | None -> tailrec_module m in
  let inlined = Hashtbl.create 8 in
  List.iter (fun f -> Hashtbl.replace inlined f.name 0) m.functions;
  let rec go n = if n < rounds && inline_round m inlined then go (n + 1) in
  go 0;
  List.map (fun f -> (f.name, (List.assoc f.name tails, Hashtbl.find inlined f.name))) m.functions
