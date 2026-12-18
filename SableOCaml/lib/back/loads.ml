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

(* What a location is relative to: a pointer temp (its anchor), a global, or
   a slot of a frame (with the frame's base, -1 for our own). *)
type obj = OTemp of temp | OAddr of string | OFrame of slot_id * temp

(* A location: bytes [offset, offset + width) of an object. *)
type loc = {
  obj : obj;
  offset : int64;  (** bytes from the start of the object *)
  width : int;  (** bytes: 1 or 8 *)
}

let inside x = Int64.compare (Int64.neg offset_max) x < 0 && Int64.compare x offset_max < 0

(* Whether the bytes [x, x + w) and [y, y + v) overlap. *)
let overlap x w y v =
  Int64.compare x (Int64.add y (Int64.of_int v)) < 0
  && Int64.compare y (Int64.add x (Int64.of_int w)) < 0

let may_alias a b =
  (* an offset as large as a whole address: anything *)
  if not (inside a.offset && inside b.offset) then true
  else if a.obj = b.obj then overlap a.offset a.width b.offset b.width
  else
    match (a.obj, b.obj) with
    | OTemp _, _ | _, OTemp _ -> true
    (* two slots: apart in one frame; two frames may be one *)
    | OFrame (_, ba), OFrame (_, bb) -> ba <> bb
    | _ -> false  (* two globals, or a global and a slot *)

(* Section: the table of known values. *)

(* The table: location -> the value there, indexed so that [forget w] visits
   only what it removes plus at most 15 offsets of w's own object (doc: the
   Python [_Table]).  Objects are grouped by what a store to another object
   does to them: every pointer anchor, the globals, the slots of the frames
   with one base. *)
type group = GTemp | GAddr | GFrame of temp

let group_of = function OTemp _ -> GTemp | OAddr _ -> GAddr | OFrame (_, b) -> GFrame b

(* What is known in memory at one point of a block: made empty at each block's start (or
   inherited from its only predecessor) and updated by each load and store. *)
type table = {
  vals : (loc, operand) Hashtbl.t;  (** the operand known to hold the location's bytes *)
  objs : (obj, (int64, (loc, unit) Hashtbl.t) Hashtbl.t) Hashtbl.t;
      (* object -> offset -> locations *)
  groups : (group, (obj, unit) Hashtbl.t) Hashtbl.t;
  wild : (loc, unit) Hashtbl.t;  (* offsets outside ±offset_max: alias anything *)
}

let empty () =
  { vals = Hashtbl.create 16; objs = Hashtbl.create 16; groups = Hashtbl.create 4;
    wild = Hashtbl.create 4 }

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

let put t (k : loc) v =
  if not (Hashtbl.mem t.vals k) then begin
    if not (inside k.offset) then Hashtbl.replace t.wild k ()
    else begin
      let offsets = find_or_add t.objs k.obj (fun () -> Hashtbl.create 8) in
      Hashtbl.replace (find_or_add offsets k.offset (fun () -> Hashtbl.create 2)) k ();
      Hashtbl.replace (find_or_add t.groups (group_of k.obj) (fun () -> Hashtbl.create 8)) k.obj ()
    end
  end;
  Hashtbl.replace t.vals k v

let drop_obj t o =
  Hashtbl.iter (fun _ ks -> Hashtbl.iter (fun k () -> Hashtbl.remove t.vals k) ks)
    (Hashtbl.find t.objs o);
  Hashtbl.remove t.objs o

(* Drop every object other than [w]'s in the groups a store to [w] may reach:
   a pointer anchor may be anything; a slot of another frame may be ours. *)
let forget_other_objects t (w : loc) =
  let reaches g =
    match (group_of w.obj, g) with
    | GTemp, _ | _, GTemp -> true
    | GFrame a, GFrame b -> a <> b
    | _ -> false
  in
  let reached =
    Hashtbl.fold (fun g os acc -> if reaches g then (g, os) :: acc else acc) t.groups []
  in
  List.iter
    (fun (g, os) ->
      let gone = Hashtbl.fold (fun o () acc -> if o <> w.obj then o :: acc else acc) os [] in
      List.iter
        (fun o ->
          drop_obj t o;
          Hashtbl.remove os o)
        gone;
      if Hashtbl.length os = 0 then Hashtbl.remove t.groups g)
    reached

(* Drop the locations of [w]'s own object whose bytes overlap [w]'s: they
   start at most 7 bytes before it (widths are 1 or 8). *)
let forget_overlapping t (w : loc) offs =
  for i = -7 to w.width - 1 do
    let x = Int64.add w.offset (Int64.of_int i) in
    match Hashtbl.find_opt offs x with
    | None -> ()
    | Some ks ->
      let gone = Hashtbl.fold (fun k () acc -> if may_alias k w then k :: acc else acc) ks [] in
      List.iter
        (fun k ->
          Hashtbl.remove ks k;
          Hashtbl.remove t.vals k)
        gone;
      if Hashtbl.length ks = 0 then Hashtbl.remove offs x
  done;
  if Hashtbl.length offs = 0 then begin
    Hashtbl.remove t.objs w.obj;
    let group = group_of w.obj in
    let os = Hashtbl.find t.groups group in
    Hashtbl.remove os w.obj;
    if Hashtbl.length os = 0 then Hashtbl.remove t.groups group
  end

(* Remove exactly the locations k with [may_alias k w]. *)
let forget t (w : loc) =
  Hashtbl.iter (fun k () -> Hashtbl.remove t.vals k) t.wild;
  Hashtbl.reset t.wild;
  if not (inside w.offset) then begin
    Hashtbl.reset t.vals;
    Hashtbl.reset t.objs;
    Hashtbl.reset t.groups
  end
  else begin
    forget_other_objects t w;
    match Hashtbl.find_opt t.objs w.obj with
    | None -> ()
    | Some offs -> forget_overlapping t w offs
  end

(* Section: value numbering in dominator-tree preorder. *)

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
  go [] [ d.entry ]

(* The instruction that defines each temp. *)
let defining_quads (f : function_) =
  let defs_of = Hashtbl.create 64 in
  List.iter
    (fun b -> List.iter (fun q -> List.iter (fun t -> Hashtbl.replace defs_of t q) (defs q)) b.body)
    (blocks f);
  defs_of

(* The location of an access [base + off]: the base followed back through
   copies and additions of a constant to its anchor, and the object it names. *)
let location defs_of base off width : loc =
  let rec anchor base off =
    match Hashtbl.find_opt defs_of base with
    | Some (Copy { src = Temp s; _ }) -> anchor s off
    | Some (Bin { op = (ADD | SUB) as op; a = Temp a; b = Imm c; _ }) ->
      let c = if op = ADD then c else Int64.neg c in
      if inside c && inside (Int64.add off c) then anchor a (Int64.add off c) else (base, off)
    | _ -> (base, off)
  in
  let base, offset = anchor base off in
  let obj =
    match Hashtbl.find_opt defs_of base with
    | Some (Addr { sym; _ }) -> OAddr sym
    | Some (FrameAddr { slot = Some s; base = b; _ }) -> OFrame (s, Option.value b ~default:(-1))
    | _ -> OTemp base
  in
  { obj; offset; width }

(* The locations each block's stores write; None if it calls. *)
let store_effects (f : function_) (d : Dom.t) defs_of =
  let effects = Hashtbl.create 16 in
  List.iter
    (fun b ->
      let rec go acc = function
        | [] -> Some (List.rev acc)
        | Call _ :: _ -> None
        | Store { base; off; width; _ } :: rest -> go (location defs_of base off width :: acc) rest
        | _ :: rest -> go acc rest
      in
      Hashtbl.replace effects b (go [] (block f b).body))
    d.rpo;
  effects

(* The table block [y] starts with: its immediate dominator's at its end,
   less what the stores of the region between them may overwrite; empty if
   the region is too large or calls. *)
let entry_table (d : Dom.t) effects exit_tables y =
  if y = d.entry then empty ()
  else
    let x = Hashtbl.find d.idom y in
    match region d x y with
    | None -> empty ()
    | Some r -> (
      let t = copy (Hashtbl.find exit_tables x) in
      try
        Hashtbl.iter
          (fun b () ->
            match Hashtbl.find effects b with
            | None -> raise Exit
            | Some eff -> List.iter (forget t) eff)
          r;
        t
      with Exit -> empty ())

(* Number the loads and stores of [blk] from [table]; whether a load became a
   copy, and the table at the end. *)
let number_block defs_of (blk : block) table =
  let table = ref table and changed = ref false in
  let visit q =
    match q with
    | Load { dst; base; off; width } -> (
      let k = location defs_of base off width in
      match Hashtbl.find_opt !table.vals k with
      | Some v ->
        (* the value is known: the load becomes a copy *)
        changed := true;
        Copy { dst; src = v }
      | None ->
        put !table k (Temp dst);
        q)
    | Store { base; off; src; width } ->
      let k = location defs_of base off width in
      forget !table k;
      (if width = 8 then put !table k src
       else match src with Imm v -> put !table k (Imm (Int64.logand v 255L)) | Temp _ -> ());
      q
    | Call _ ->
      (* a call may write any memory *)
      table := empty ();
      q
    | _ -> q
  in
  blk.body <- List.map visit blk.body;
  (!changed, !table)

let loadvn (f : function_) : bool =
  let d = Dom.dominators f in
  let defs_of = defining_quads f in
  let effects = store_effects f d defs_of in
  let exit_tables = Hashtbl.create 16 in
  List.fold_left
    (fun changed y ->
      let table = entry_table d effects exit_tables y in
      let block_changed, table = number_block defs_of (block f y) table in
      Hashtbl.replace exit_tables y table;
      changed || block_changed)
    false (preorder d)

(* The temps that hold the address of each slot of [f]'s own frame (None if
   [f] passes its frame pointer as a static link). *)
let own_slot_addresses (f : function_) =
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
  if !passes_frame then None else Some named

(* The slots whose address is used other than as the base of a store. *)
let read_slots (f : function_) named =
  let owner = Hashtbl.create 16 in
  Ordered_table.iter (fun s ts -> List.iter (fun t -> Hashtbl.replace owner t s) ts) named;
  let bad = Hashtbl.create 16 in
  let mark t =
    match Hashtbl.find_opt owner t with Some s -> Hashtbl.replace bad s () | None -> ()
  in
  let not_an_address = function Temp t -> not (Hashtbl.mem owner t) | Imm _ -> true in
  let visit q =
    match q with
    | FrameAddr { slot = Some _; base = None; _ } -> ()
    | Store { src; _ } when not_an_address src -> List.iter mark (defs q)
    | _ ->
      List.iter mark (uses q);
      List.iter mark (defs q)
  in
  List.iter
    (fun b ->
      List.iter
        (fun (phi : phi) ->
          mark phi.dst;
          List.iter (function _, Temp t -> mark t | _, Imm _ -> ()) phi.args)
        b.phis;
      List.iter visit b.body;
      List.iter mark (term_uses b.term))
    (blocks f);
  bad

(* Remove the stores (and the [FrameAddr]s) through the address temps [gone]. *)
let remove_stores_through (f : function_) gone =
  List.iter
    (fun b ->
      b.body <-
        List.filter
          (function
            | Store { base; _ } -> not (Hashtbl.mem gone base)
            | FrameAddr { dst; _ } -> not (Hashtbl.mem gone dst)
            | _ -> true)
          b.body)
    (blocks f)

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
  match own_slot_addresses f with
  | None -> false
  | Some named when Ordered_table.length named = 0 -> false
  | Some named ->
    let bad = read_slots f named in
    let is_dead s = (not (Hashtbl.mem bad s)) && Ordered_table.mem f.slots s in
    let dead = List.filter is_dead (Ordered_table.keys named) in
    if dead = [] then false
    else begin
      let gone = Hashtbl.create 16 in
      List.iter
        (fun s -> List.iter (fun t -> Hashtbl.replace gone t ()) (Ordered_table.find named s))
        dead;
      remove_stores_through f gone;
      true
    end
