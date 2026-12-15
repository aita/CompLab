(* Redundant loads: value numbering of memory (port of Sable/sable/opt/loads.py,
   doc/21-backopt.md §10, H).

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

let forget (table : (loc, operand) Hashtbl.t) (w : loc) =
  let gone = Hashtbl.fold (fun k _ acc -> if may_alias k w then k :: acc else acc) table [] in
  List.iter (Hashtbl.remove table) gone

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
      let table : (loc, operand) Hashtbl.t =
        if y = d.Dom.entry then Hashtbl.create 16
        else
          let x = Hashtbl.find d.Dom.idom y in
          match region d x y with
          | None -> Hashtbl.create 16
          | Some r ->
            let t = Hashtbl.copy (Hashtbl.find exit_tables x) in
            (try
               Hashtbl.iter
                 (fun b () ->
                   match Hashtbl.find effects b with
                   | None -> Hashtbl.reset t; raise Exit
                   | Some eff -> List.iter (forget t) eff)
                 r
             with Exit -> ());
            t
      in
      let blk = block f y in
      blk.body <-
        List.map
          (fun q ->
            match q with
            | Load { dst; base; off; width } -> (
              let k = loc base off width in
              match Hashtbl.find_opt table k with
              | Some v -> changed := true; Copy { dst; src = v }
              | None -> Hashtbl.replace table k (Temp dst); q)
            | Store { base; off; src; width } ->
              let k = loc base off width in
              forget table k;
              (if width = 8 then Hashtbl.replace table k src
               else match src with Imm v -> Hashtbl.replace table k (Imm (Int64.logand v 255L)) | Temp _ -> ());
              q
            | Call _ -> Hashtbl.reset table; q
            | _ -> q)
          blk.body;
      Hashtbl.replace exit_tables y table)
    (preorder d);
  !changed
