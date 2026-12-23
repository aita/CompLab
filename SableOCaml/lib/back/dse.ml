(* Dead-store elimination: stores whose value no one reads.

   Python counterpart: Sable/sable/opt/dse.py.
   Book: Sable/doc/05-scalar.md §9.
   Algorithm: a backward must problem over the bytes of memory the compiler
   sees all the readers of (Muchnick §18.10; Cooper and Torczon §10.2), with
   Loads' locations.

   Tracked are the routine's own frame slots whose address goes nowhere but to
   the base of a load or a store (in a routine that does not pass its frame
   on), and the globals at a constant offset.  At each point, the tracked
   bytes that are dead: written before they are read on every path, or (own
   slots) not read before the return.  A store adds its bytes; a load removes
   those it may read (every global's through a pointer, all if its offset is
   out of range); a call removes the globals'.  A store whose bytes are all
   dead just after it goes. *)

open Sable_ir
open Quad
open Loads

module IS = Set.Make (Int)

(* Section: the memory tracked. *)

(* Whether q uses t, the address of own slot o, only as an address: the base
   of a load or a store, or the start of a copy or a sum that [location]
   follows back to o. *)
let passes_on q t o slot_of =
  match q with
  | Load _ -> true
  | Store { src; _ } -> src <> Temp t
  | Copy { dst; _ } | Bin { dst; _ } -> slot_of dst = Some o
  | _ -> false

(* The frame slots of f (as Loads' objects) that no one but f's own loads and
   stores can reach: none if f passes its frame on. *)
let own_slots (f : function_) defs =
  let quads = List.concat_map (fun b -> b.body) (blocks f) in
  if List.exists (function FrameAddr { slot = None; _ } -> true | _ -> false) quads then []
  else begin
    let slot_of t =
      match (location defs t 0L 8).obj with OFrame (s, -1) -> Some (OFrame (s, -1)) | _ -> None
    in
    let slots =
      List.filter_map
        (function
          | FrameAddr { dst; slot = Some s; base = None } when Ordered_table.mem f.slots s ->
            slot_of dst
          | _ -> None)
        quads
    in
    let escaped = Hashtbl.create 8 in
    let check q us =
      List.iter
        (fun t ->
          match slot_of t with
          | Some o when not (match q with Some q -> passes_on q t o slot_of | None -> false) ->
            Hashtbl.replace escaped o ()
          | _ -> ())
        us
    in
    List.iter
      (fun b ->
        List.iter (fun p -> check (Some (Phi p)) (uses (Phi p))) b.phis;
        List.iter (fun q -> check (Some q) (uses q)) b.body;
        check None (term_uses b.term))
      (blocks f);
    List.sort_uniq compare (List.filter (fun o -> not (Hashtbl.mem escaped o)) slots)
  end

(* Whether w is a location whose readers we know: in an own slot or a global,
   at an offset in range. *)
let tracked own w =
  inside w.offset && (List.mem w.obj own || match w.obj with OAddr _ -> true | _ -> false)

(* The bytes the stores to tracked locations write, numbered; the sets of the
   globals' and the own slots' bytes. *)
type bytes_ = {
  index : (obj * int64, int) Hashtbl.t;
  globals : IS.t;
  slots : IS.t;
  all : IS.t;
}

let number_bytes stores own =
  let index = Hashtbl.create 16 in
  List.iter
    (fun w ->
      for k = 0 to w.width - 1 do
        let key = (w.obj, Int64.add w.offset (Int64.of_int k)) in
        if not (Hashtbl.mem index key) then Hashtbl.replace index key (Hashtbl.length index)
      done)
    stores;
  let pick own_slot =
    Hashtbl.fold
      (fun (o, _) i s -> if List.mem o own = own_slot then IS.add i s else s)
      index IS.empty
  in
  let globals = pick false and slots = pick true in
  { index; globals; slots; all = IS.union globals slots }

(* The numbered bytes of location w. *)
let bytes_of bs w =
  let out = ref IS.empty in
  for k = 0 to w.width - 1 do
    match Hashtbl.find_opt bs.index (w.obj, Int64.add w.offset (Int64.of_int k)) with
    | Some i -> out := IS.add i !out
    | None -> ()
  done;
  !out

(* Section: the data-flow problem. *)

(* The bytes dead just before q, given those dead just after it. *)
let transfer defs own bs q dead =
  match q with
  | Store { base; off; width; _ } ->
    let k = location defs base off width in
    if tracked own k then IS.union dead (bytes_of bs k) else dead
  | Load { base; off; width; _ } ->
    let k = location defs base off width in
    if not (inside k.offset) then IS.empty
    else (match k.obj with OTemp _ -> IS.diff dead bs.globals | _ -> IS.diff dead (bytes_of bs k))
  | Call _ -> IS.diff dead bs.globals
  | _ -> dead

(* The bytes dead at the end of b: those dead at the start of every successor. *)
let dead_out (f : function_) bs dead_in b =
  match (block f b).term with
  | Ret _ -> bs.slots
  | t -> List.fold_left (fun out s -> IS.inter out (Hashtbl.find dead_in s)) bs.all (successors t)

(* The bytes dead at the start of each block: the greatest fixpoint, the blocks
   visited in postorder until nothing changes. *)
let solve (f : function_) rpo defs own bs =
  let dead_in = Hashtbl.create 16 in
  List.iter (fun b -> Hashtbl.replace dead_in b bs.all) rpo;
  let visit changed b =
    let out = dead_out f bs dead_in b in
    let dead = List.fold_right (transfer defs own bs) (block f b).body out in
    if IS.equal dead (Hashtbl.find dead_in b) then changed
    else (Hashtbl.replace dead_in b dead; true)
  in
  let rec go () = if List.fold_left visit false (List.rev rpo) then go () in
  go ();
  dead_in

(* Remove the dead stores of one block, last first; whether any went. *)
let sweep_block (f : function_) defs own bs dead_in b =
  let blk = block f b in
  let changed = ref false in
  let keep q (dead, kept) =
    match q with
    | Store { base; off; width; _ }
      when (let w = location defs base off width in
            tracked own w && IS.subset (bytes_of bs w) dead) ->
      changed := true;
      (dead, kept)
    | _ -> (transfer defs own bs q dead, q :: kept)
  in
  let _, body = List.fold_right keep blk.body (dead_out f bs dead_in b, []) in
  blk.body <- body;
  !changed

let dse (f : function_) : bool =
  let defs = defining_quads f in
  let own = own_slots f defs in
  let stores =
    List.concat_map
      (fun b ->
        List.filter_map
          (function
            | Store { base; off; width; _ } ->
              let w = location defs base off width in
              if tracked own w then Some w else None
            | _ -> None)
          b.body)
      (blocks f)
  in
  let bs = number_bytes stores own in
  if Hashtbl.length bs.index = 0 then false
  else begin
    let rpo = Cfg.reachable f in
    let dead_in = solve f rpo defs own bs in
    List.fold_left (fun c b -> sweep_block f defs own bs dead_in b || c) false rpo
  end
