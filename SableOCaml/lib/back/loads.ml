(* Redundant loads: value numbering of memory (doc/21-backopt.md §10, H).

   Python counterpart: Sable/sable/opt/loads.py.
   Book: Sable/doc/21-backopt.md §10.
   Algorithm: value numbering of memory.

   A load reads what an earlier load of the same location read, or what an
   earlier store wrote there, if nothing between them may have changed it.
   Locations follow a base back through copies and additions of a constant to
   its anchor; an anchor made by [addr] or [frameaddr slot] names an object.
   Two accesses may overlap unless they have the same anchor (or object) and
   disjoint bytes, or name two different objects.  A call forgets everything.
   Blocks are visited in dominator-tree preorder; a block starts with its
   immediate dominator's table at its end, less what the stores of the region
   between them (the blocks that reach it without passing the dominator) may
   overwrite.  Every choice here is a set operation, so Python's dict orders
   do not show in the result. *)

open Sable_ir
open Quad

let region_max = 256
let offset_max = Int64.shift_left 1L 31

type obj = OTemp of temp | OAddr of string | OFrame of slot_id * temp  (* the frame's base, -1 for our own *)
type loc = obj * int64 * int  (* object or anchor, offset, width *)

let inside x = Int64.compare (Int64.neg offset_max) x < 0 && Int64.compare x offset_max < 0

let may_alias ((oa, xa, wa) : loc) ((ob, xb, wb) : loc) =
  if not (inside xa && inside xb) then true  (* an offset as large as a whole address: anything *)
  else if oa = ob then
    Int64.compare xa (Int64.add xb (Int64.of_int wb)) < 0 && Int64.compare xb (Int64.add xa (Int64.of_int wa)) < 0
  else
    match (oa, ob) with
    | OTemp _, _ | _, OTemp _ -> true
    | OFrame (_, ba), OFrame (_, bb) -> ba <> bb  (* two slots: apart in one frame; two frames may be one *)
    | _ -> false  (* two globals, or a global and a slot *)

(* The table: location -> the value there, indexed so that [forget w] visits
   only what it removes plus at most 15 offsets of w's own object (doc: the
   Python [_Table]).  Objects are grouped by what a store to another object
   does to them: every pointer anchor, the globals, the slots of the frames
   with one base. *)
type group = GTemp | GAddr | GFrame of temp

let group_of = function OTemp _ -> GTemp | OAddr _ -> GAddr | OFrame (_, b) -> GFrame b

type table = {
  vals : (loc, operand) Hashtbl.t;
  objs : (obj, (int64, (loc, unit) Hashtbl.t) Hashtbl.t) Hashtbl.t;  (* object -> offset -> locations *)
  groups : (group, (obj, unit) Hashtbl.t) Hashtbl.t;
  wild : (loc, unit) Hashtbl.t;  (* offsets outside ±offset_max: alias anything *)
}

let empty () =
  { vals = Hashtbl.create 16; objs = Hashtbl.create 16; groups = Hashtbl.create 4; wild = Hashtbl.create 4 }

let copy t =
  let objs = Hashtbl.create (Hashtbl.length t.objs) in
  Hashtbl.iter
    (fun o offs ->
      let offs' = Hashtbl.create (Hashtbl.length offs) in
      Hashtbl.iter (fun x ks -> Hashtbl.replace offs' x (Hashtbl.copy ks)) offs;
      Hashtbl.replace objs o offs')
    t.objs;
  let groups = Hashtbl.create (Hashtbl.length t.groups) in
  Hashtbl.iter (fun g os -> Hashtbl.replace groups g (Hashtbl.copy os)) t.groups;
  { vals = Hashtbl.copy t.vals; objs; groups; wild = Hashtbl.copy t.wild }

let find_or_add tbl k mk =
  match Hashtbl.find_opt tbl k with
  | Some v -> v
  | None ->
    let v = mk () in
    Hashtbl.replace tbl k v;
    v

let put t ((o, x, _) as k : loc) v =
  if not (Hashtbl.mem t.vals k) then begin
    if not (inside x) then Hashtbl.replace t.wild k ()
    else begin
      Hashtbl.replace (find_or_add (find_or_add t.objs o (fun () -> Hashtbl.create 8)) x (fun () -> Hashtbl.create 2)) k ();
      Hashtbl.replace (find_or_add t.groups (group_of o) (fun () -> Hashtbl.create 8)) o ()
    end
  end;
  Hashtbl.replace t.vals k v

let drop_obj t o =
  Hashtbl.iter (fun _ ks -> Hashtbl.iter (fun k () -> Hashtbl.remove t.vals k) ks) (Hashtbl.find t.objs o);
  Hashtbl.remove t.objs o

(* Remove exactly the locations k with [may_alias k w]. *)
let forget t ((ow, xw, ww) : loc) =
  Hashtbl.iter (fun k () -> Hashtbl.remove t.vals k) t.wild;
  Hashtbl.reset t.wild;
  if not (inside xw) then begin
    Hashtbl.reset t.vals; Hashtbl.reset t.objs; Hashtbl.reset t.groups
  end
  else begin
    let gw = group_of ow in
    let drop_group g =
      (* a pointer anchor may be anything; a slot of another frame may be ours *)
      match gw, g with
      | GTemp, _ | _, GTemp -> true
      | GFrame a, GFrame b -> a <> b
      | _ -> false
    in
    let gs = Hashtbl.fold (fun g os acc -> if drop_group g then (g, os) :: acc else acc) t.groups [] in
    List.iter
      (fun (g, os) ->
        let gone = Hashtbl.fold (fun o () acc -> if o <> ow then o :: acc else acc) os [] in
        List.iter (fun o -> drop_obj t o; Hashtbl.remove os o) gone;
        if Hashtbl.length os = 0 then Hashtbl.remove t.groups g)
      gs;
    match Hashtbl.find_opt t.objs ow with
    | None -> ()
    | Some offs ->
      (* the same object: bytes [x, x + width) and [xw, xw + ww) overlap; widths are 1 or 8 *)
      for i = -7 to ww - 1 do
        let x = Int64.add xw (Int64.of_int i) in
        match Hashtbl.find_opt offs x with
        | None -> ()
        | Some ks ->
          let gone = Hashtbl.fold (fun k () acc -> if may_alias k (ow, xw, ww) then k :: acc else acc) ks [] in
          List.iter (fun k -> Hashtbl.remove ks k; Hashtbl.remove t.vals k) gone;
          if Hashtbl.length ks = 0 then Hashtbl.remove offs x
      done;
      if Hashtbl.length offs = 0 then begin
        Hashtbl.remove t.objs ow;
        let os = Hashtbl.find t.groups gw in
        Hashtbl.remove os ow;
        if Hashtbl.length os = 0 then Hashtbl.remove t.groups gw
      end
  end

(* The blocks that reach y without passing x (y itself only through a cycle),
   or None if there are more than region_max of them. *)
let region (d : Dom.t) x y =
  let seen = Hashtbl.create 16 in
  let rec go = function
    | [] -> Some seen
    | b :: rest when Hashtbl.mem seen b -> go rest
    | b :: rest ->
      Hashtbl.replace seen b ();
      if Hashtbl.length seen > region_max then None
      else go (List.filter (fun p -> p <> x && not (Hashtbl.mem seen p)) (Dom.preds d b) @ rest)
  in
  go (List.filter (fun p -> p <> x) (Dom.preds d y))

let preorder (d : Dom.t) =
  let rec go acc = function
    | [] -> List.rev acc
    | b :: rest -> go (b :: acc) (Dom.children d b @ rest)
  in
  go [] [ d.Dom.entry ]

let loadvn (f : function_) : bool =
  let d = Dom.dominators f in
  let defs_of = Hashtbl.create 64 in
  List.iter (fun b -> List.iter (fun q -> List.iter (fun t -> Hashtbl.replace defs_of t q) (defs q)) b.body) (blocks f);
  let loc base off width : loc =
    let rec anchor base off =
      match Hashtbl.find_opt defs_of base with
      | Some (Copy { src = Temp s; _ }) -> anchor s off
      | Some (Bin { op = (ADD | SUB) as op; a = Temp a; b = Imm c; _ }) ->
        let c = if op = ADD then c else Int64.neg c in
        if inside c && inside (Int64.add off c) then anchor a (Int64.add off c) else (base, off)
      | _ -> (base, off)
    in
    let base, off = anchor base off in
    let obj =
      match Hashtbl.find_opt defs_of base with
      | Some (Addr { sym; _ }) -> OAddr sym
      | Some (FrameAddr { slot = Some s; base = b; _ }) -> OFrame (s, Option.value b ~default:(-1))
      | _ -> OTemp base
    in
    (obj, off, width)
  in
  (* the locations each block's stores write; None if it calls *)
  let effects = Hashtbl.create 16 in
  List.iter
    (fun b ->
      let rec go acc = function
        | [] -> Some (List.rev acc)
        | Call _ :: _ -> None
        | Store { base; off; width; _ } :: rest -> go (loc base off width :: acc) rest
        | _ :: rest -> go acc rest
      in
      Hashtbl.replace effects b (go [] (block f b).body))
    d.Dom.rpo;
  let exit_tables = Hashtbl.create 16 in
  let changed = ref false in
  List.iter
    (fun y ->
      let table =
        if y = d.Dom.entry then empty ()
        else
          let x = Hashtbl.find d.Dom.idom y in
          match region d x y with
          | None -> empty ()
          | Some r ->
            let t = copy (Hashtbl.find exit_tables x) in
            (try
               Hashtbl.iter
                 (fun b () ->
                   match Hashtbl.find effects b with
                   | None -> raise Exit
                   | Some eff -> List.iter (forget t) eff)
                 r;
               t
             with Exit -> empty ())
      in
      let table = ref table in
      let blk = block f y in
      blk.body <-
        List.map
          (fun q ->
            match q with
            | Load { dst; base; off; width } -> (
              let k = loc base off width in
              match Hashtbl.find_opt !table.vals k with
              | Some v ->
                (* the value is known: the load becomes a copy *)
                changed := true;
                Copy { dst; src = v }
              | None ->
                put !table k (Temp dst);
                q)
            | Store { base; off; src; width } ->
              let k = loc base off width in
              forget !table k;
              (if width = 8 then put !table k src
               else match src with Imm v -> put !table k (Imm (Int64.logand v 255L)) | Temp _ -> ());
              q
            | Call _ ->
              (* a call may write any memory *)
              table := empty ();
              q
            | _ -> q)
          blk.body;
      Hashtbl.replace exit_tables y !table)
    (preorder d);
  !changed

(* Remove the stores to the frame slots of f that are written but never read
   (loads.py deadslots). Once loadvn has turned the loads of a local record
   into copies of the values stored, the stores are all that is left of it. A
   slot's stores go when every FrameAddr of it in f has no base and its temp
   is used only as the base of a Store. No other routine can reach the slot
   unless f passes its frame pointer as a static link (a FrameAddr of no
   slot), so a routine that does so keeps all its stores. The slot itself
   stays in the frame: a routine nested in f still names it, though never
   with f's frame. *)
let deadslots (f : function_) : bool =
  let named = Ordered_table.create () in
  let passes_frame = ref false in
  List.iter
    (fun b ->
      List.iter
        (function
          | FrameAddr { slot = None; _ } -> passes_frame := true
          | FrameAddr { dst; slot = Some s; base = None } ->
            let ts = Option.value (Ordered_table.find_opt named s) ~default:[] in
            Ordered_table.replace named s (dst :: ts)
          | _ -> ())
        b.body)
    (blocks f);
  if !passes_frame || Ordered_table.length named = 0 then false
  else begin
    let owner = Hashtbl.create 16 in
    Ordered_table.iter (fun s ts -> List.iter (fun t -> Hashtbl.replace owner t s) ts) named;
    let bad = Hashtbl.create 16 in
    let mark t = match Hashtbl.find_opt owner t with Some s -> Hashtbl.replace bad s () | None -> () in
    List.iter
      (fun b ->
        List.iter
          (fun (p : phi) ->
            mark p.pdst;
            List.iter (function _, Temp t -> mark t | _, Imm _ -> ()) p.pargs)
          b.phis;
        List.iter
          (fun q ->
            match q with
            | FrameAddr { slot = Some _; base = None; _ } -> ()
            | Store { src; _ } when (match src with Temp t -> not (Hashtbl.mem owner t) | Imm _ -> true) ->
              List.iter mark (defs q)
            | _ ->
              List.iter mark (uses q);
              List.iter mark (defs q))
          b.body;
        List.iter mark (term_uses b.term))
      (blocks f);
    let dead = List.filter (fun s -> not (Hashtbl.mem bad s) && Ordered_table.mem f.slots s) (Ordered_table.keys named) in
    if dead = [] then false
    else begin
      let gone = Hashtbl.create 16 in
      List.iter (fun s -> List.iter (fun t -> Hashtbl.replace gone t ()) (Ordered_table.find named s)) dead;
      List.iter
        (fun b ->
          b.body <-
            List.filter
              (function
                | Store { base; _ } -> not (Hashtbl.mem gone base)
                | FrameAddr { dst; _ } -> not (Hashtbl.mem gone dst)
                | _ -> true)
              b.body)
        (blocks f);
      true
    end
  end
