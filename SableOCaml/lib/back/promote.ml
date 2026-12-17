(* Register promotion of escaped scalars (Sable/doc/19-promote.md).

   Python counterpart: Sable/sable/opt/promote.py.
   Book: Sable/doc/19-promote.md.

   A variable that a nested routine uses lives in a frame slot of its owner.
   At -O, before SSA, the owner gets a temp v for each promotable slot: its
   loads and stores of the slot become copies, and memory is brought up to
   date only around the calls that may touch the slot.  The conditions and
   the rewriting are documented in the Python module; this is the same
   algorithm, step for step, so that the output is the same. *)

open Sable_ir
open Quad
module IS = Set.Make (Int)

type item =
  | Q of quad
  | Save of { slot : int; mutable needed : bool }
  | Reload of int
  | Fill of { slot : int; mutable needed : bool }  (** [v := load [s]] where v may not hold the value *)
  | Kill of int  (** after a call that may write [s] (in a nested routine) *)

type t = {
  promotable : IS.t;
  foreign : (int, unit) Hashtbl.t;  (** slots named by a routine other than the owner *)
  size : (int, int) Hashtbl.t;
  owner : (int, string) Hashtbl.t;
  stable : IS.t;  (** slots no routine stores to through a base, whose address goes nowhere *)
  may_r : (string, IS.t) Hashtbl.t;
  may_w : (string, IS.t) Hashtbl.t;
}

let params_of (f : function_) = f.params @ (match f.link with Some l -> [ l ] | None -> [])

(* Run [round] again while it reports a change. *)
let rec until_stable round = if round () then until_stable round

(* How many times each temp is defined: by the parameters, φs and instructions. *)
let def_counts (f : function_) params =
  let ndefs = Hashtbl.create 64 in
  List.iter (Tbl.incr ndefs) params;
  List.iter
    (fun b -> List.iter (fun p -> Tbl.incr ndefs p.pdst) b.phis; List.iter (fun q -> List.iter (Tbl.incr ndefs) (defs q)) b.body)
    (blocks f);
  ndefs

(* The loop of every back edge b -> h ([h] not after [b] in [order]): its
   header and its blocks, those that reach [b] without passing [h]; in the
   order of [order], then of the successors. *)
let back_edge_loops (f : function_) order preds =
  let num = Hashtbl.create 16 in
  List.iteri (fun i b -> Hashtbl.replace num b i) order;
  let rec grow set = function
    | [] -> set
    | x :: rest ->
      let fresh = List.filter (fun q -> not (IS.mem q set)) (preds x) in
      (* each new predecessor is pushed as it is found: the last one is walked first *)
      grow (List.fold_left (fun set q -> IS.add q set) set fresh) (List.rev_append fresh rest)
  in
  List.concat_map
    (fun b ->
      List.filter_map
        (fun h ->
          if Hashtbl.find num h <= Hashtbl.find num b then
            Some (h, grow (IS.of_list [ h; b ]) (if b <> h then [ b ] else []))
          else None)
        (successors (block f b).term))
    order

(* A forward dataflow over [order]: [transfer b st decide] is a block's effect,
   which marks the items when [decide]; [meet] combines the predecessors'
   out-states, starting from [start b].  Iterates to the fixpoint from
   [init] everywhere, then runs [transfer] once more on every block with its
   in-state, deciding; the out-states. *)
let forward order preds ~init ~start ~meet transfer =
  let out_s = Hashtbl.create 16 and in_s = Hashtbl.create 16 in
  List.iter (fun b -> Hashtbl.replace out_s b init) order;
  until_stable (fun () ->
      List.fold_left
        (fun changed b ->
          let st = List.fold_left (fun st q -> meet st (Hashtbl.find out_s q)) (start b) (preds b) in
          Hashtbl.replace in_s b st;
          let nw = transfer b st false in
          if IS.equal nw (Hashtbl.find out_s b) then changed else (Hashtbl.replace out_s b nw; true))
        false order);
  List.iter (fun b -> ignore (transfer b (Hashtbl.find in_s b) true)) order;
  (in_s, out_s)

(** The module-wide facts, computed once before any routine changes. *)
let analyse (m : module_) : t =
  let funcs = Hashtbl.create 16 in
  List.iter (fun (f : function_) -> Hashtbl.replace funcs f.name ()) m.functions;
  let owner = Hashtbl.create 16 and size = Hashtbl.create 16 in
  List.iter
    (fun (f : function_) ->
      Ordered_table.iter
        (fun s (sl : slot) ->
          Hashtbl.replace owner s f.name;
          Hashtbl.replace size s sl.size)
        f.slots)
    m.functions;
  let all_slots = List.concat_map (fun (f : function_) -> Ordered_table.keys f.slots) m.functions in
  let bad = Hashtbl.create 16 in
  List.iter (fun s -> if Hashtbl.find size s <> 1 && Hashtbl.find size s <> 8 then Hashtbl.replace bad s ()) all_slots;
  let foreign = Hashtbl.create 16 in
  let direct_r = Hashtbl.create 16 and direct_w = Hashtbl.create 16 in
  List.iter
    (fun (f : function_) ->
      let ndefs = def_counts f (params_of f) in
      let addr = Hashtbl.create 16 in
      List.iter
        (fun b ->
          List.iter
            (function
              | FrameAddr { dst; slot = Some s; base } ->
                let mine = (match Hashtbl.find_opt owner s with Some o -> o = f.name | None -> false) in
                if (not (Hashtbl.mem owner s)) || (base = None) <> mine || Hashtbl.find ndefs dst <> 1 then
                  Hashtbl.replace bad s ();
                Hashtbl.replace addr dst (s, base <> None);
                if base <> None then Hashtbl.replace foreign s ()
              | _ -> ())
            b.body)
        (blocks f);
      (* a load or store of a slot through its address: the slot if through a base *)
      let access t off width into =
        match Hashtbl.find_opt addr t with
        | Some (s, based) ->
          if off <> 0L || Some width <> Hashtbl.find_opt size s then Hashtbl.replace bad s ();
          if based then IS.add s into else into
        | None -> into
      in
      (* any other use of an address makes its slot unpromotable *)
      let other t = match Hashtbl.find_opt addr t with Some (s, _) -> Hashtbl.replace bad s () | None -> () in
      let rd, wr =
        List.fold_left
          (fun (rd, wr) b ->
            let acc =
              List.fold_left
                (fun (rd, wr) q ->
                  match q with
                  | Load { base; off; width; _ } -> (access base off width rd, wr)
                  | Store { base; off; width; src } ->
                    let wr = access base off width wr in
                    (match src with Temp t -> other t | Imm _ -> ());
                    (rd, wr)
                  | q -> List.iter other (uses q); (rd, wr))
                (rd, wr) (List.map (fun p -> Phi p) b.phis @ b.body)
            in
            List.iter other (term_uses b.term);
            acc)
          (IS.empty, IS.empty) (blocks f)
      in
      Hashtbl.replace direct_r f.name rd;
      Hashtbl.replace direct_w f.name wr)
    m.functions;
  let promotable = List.fold_left (fun acc s -> if Hashtbl.mem bad s then acc else IS.add s acc) IS.empty all_slots in
  let written = Hashtbl.fold (fun _ w acc -> IS.union w acc) direct_w IS.empty in
  let stable = IS.diff promotable written in
  let may_r = Hashtbl.create 16 and may_w = Hashtbl.create 16 in
  List.iter
    (fun (f : function_) ->
      Hashtbl.replace may_r f.name (IS.inter (Hashtbl.find direct_r f.name) promotable);
      Hashtbl.replace may_w f.name (IS.inter (Hashtbl.find direct_w f.name) promotable))
    m.functions;
  (* what a routine may read and write, with the routines it calls *)
  until_stable (fun () ->
      List.fold_left
        (fun changed (f : function_) ->
          let call (r, w, changed) = function
            | Call { fn; _ } when Hashtbl.mem funcs fn ->
              let nr = IS.union r (Hashtbl.find may_r fn) and nw = IS.union w (Hashtbl.find may_w fn) in
              if IS.equal nr r && IS.equal nw w then (r, w, changed) else (nr, nw, true)
            | _ -> (r, w, changed)
          in
          let r, w, changed =
            List.fold_left
              (fun acc b -> List.fold_left call acc b.body)
              (Hashtbl.find may_r f.name, Hashtbl.find may_w f.name, changed)
              (blocks f)
          in
          Hashtbl.replace may_r f.name r;
          Hashtbl.replace may_w f.name w;
          changed)
        false m.functions);
  { promotable; foreign; size; owner; stable; may_r; may_w }

let touches p fn = (Tbl.find_or p.may_r fn ~default:IS.empty, Tbl.find_or p.may_w fn ~default:IS.empty)

let width_of size = if size = 1 then 1 else 8

(** Temps whose every definition leaves a value in 0..255. *)
let in_range_of (f : function_) =
  let byte = function
    | Load { width = 1; _ } -> true
    | Bin { op; _ } when is_rel op -> true
    | Bin { op = AND; a; b; _ } ->
      List.exists (function Imm x -> 0L <= x && x <= 255L | Temp _ -> false) [ a; b ]
    | Copy { src = Imm x; _ } -> 0L <= x && x <= 255L
    | _ -> false
  in
  let in_range = Hashtbl.create 64 in
  List.iter (fun t -> Hashtbl.replace in_range t false) (params_of f);
  List.iter
    (fun b ->
      List.iter
        (fun q ->
          List.iter
            (fun t -> Hashtbl.replace in_range t (Tbl.find_or in_range t ~default:true && byte q))
            (defs q))
        b.body)
    (blocks f);
  in_range

(** [v := src] for [store [s] := src]: a one-byte slot truncates. *)
let assign_to p in_range v s src =
  let size = Hashtbl.find p.size s in
  let in_r = match src with Temp t -> Tbl.find_or in_range t ~default:false | Imm _ -> false in
  match src with
  | Imm x when size = 1 -> Copy { dst = v; src = Imm (Int64.logand x 255L) }
  | _ when size = 1 && not in_r -> Bin { dst = v; op = AND; a = src; b = Imm 255L }
  | _ -> Copy { dst = v; src }

(** Where memory already holds v, a save is not needed (a may analysis of "v changed"). *)
let decide_saves items order preds vslot =
  let dirty b state decide =
    List.fold_left
      (fun st it ->
        match it with
        | Save sv ->
          if decide then sv.needed <- IS.mem sv.slot st;
          IS.remove sv.slot st
        | Reload _ | Fill _ | Kill _ -> st
        | Q q ->
          List.fold_left
            (fun st t -> match Hashtbl.find_opt vslot t with Some s -> IS.add s st | None -> st)
            st (defs q))
      state (Hashtbl.find items b)
  in
  ignore (forward order preds ~init:IS.empty ~start:(fun _ -> IS.empty) ~meet:IS.union dirty)

(** Promote the promotable slots of [f]'s own frame; returns how many. *)
let rewrite_own (p : t) (f : function_) : int =
  let cand = List.sort compare (List.filter (fun s -> IS.mem s p.promotable) (Ordered_table.keys f.slots)) in
  if cand = [] then 0
  else begin
    ignore (Cfg.remove_unreachable f);
    let order = Cfg.reachable f in
    let predtbl = predecessors f in
    let preds = Tbl.list predtbl in
    let own = Hashtbl.create 16 in
    List.iter
      (fun b ->
        List.iter
          (function
            | FrameAddr { dst; slot = Some s; base = None } when List.mem s cand -> Hashtbl.replace own dst s
            | _ -> ())
          b.body)
      (blocks f);
    (* 4. Assigned before read, on every path (a must analysis). *)
    let full = IS.of_list cand in
    (* the slots read where they may not be assigned yet: deciding, they are dropped *)
    let dropped = ref IS.empty in
    let assign b state decide =
      List.fold_left
        (fun st q ->
          match q with
          | Store { base; _ } when Hashtbl.mem own base -> IS.add (Hashtbl.find own base) st
          | Load { base; _ } when decide && Hashtbl.mem own base ->
            let s = Hashtbl.find own base in
            if not (IS.mem s st) then dropped := IS.add s !dropped;
            st
          | Call { fn; _ } when decide ->
            dropped := IS.union !dropped (IS.diff (IS.inter (fst (touches p fn)) full) st);
            st
          | _ -> st)
        state (block f b).body
    in
    let _, out_a =
      forward order preds ~init:full ~start:(fun b -> if b = f.entry then IS.empty else full) ~meet:IS.inter assign
    in
    let slots = List.filter (fun s -> not (IS.mem s !dropped)) cand in
    if slots = [] then 0
    else begin
      let v = Hashtbl.create 8 and vslot = Hashtbl.create 8 in
      List.iter
        (fun s ->
          let t = new_temp f in
          Hashtbl.replace v s t;
          Hashtbl.replace vslot t s)
        slots;
      let vt s = Hashtbl.find v s in
      let addr = Hashtbl.create 16 in
      Hashtbl.iter (fun t s -> if List.mem s slots then Hashtbl.replace addr t s) own;
      let size s = Hashtbl.find p.size s in
      let in_range = in_range_of f in
      let items = Hashtbl.create 16 and writes = Hashtbl.create 16 in
      List.iter
        (fun blk ->
          let item q =
            match q with
            | FrameAddr { dst; _ } when Hashtbl.mem addr dst -> []
            | Load { dst; base; _ } when Hashtbl.mem addr base -> [ Q (Copy { dst; src = Temp (vt (Hashtbl.find addr base)) }) ]
            | Store { base; src; _ } when Hashtbl.mem addr base ->
              let s = Hashtbl.find addr base in
              [ Q (assign_to p in_range (vt s) s src) ]
            | Call { fn; _ } ->
              let r, w = touches p fn in
              List.filter_map (fun s -> if IS.mem s r || IS.mem s w then Some (Save { slot = s; needed = true }) else None) slots
              @ (Q q :: List.filter_map (fun s -> if IS.mem s w then Some (Reload s) else None) slots)
            | q -> [ Q q ]
          in
          let written = function Store { base; _ } -> Hashtbl.find_opt addr base | _ -> None in
          Hashtbl.replace items blk.id (List.concat_map item blk.body);
          Hashtbl.replace writes blk.id (IS.of_list (List.filter_map written blk.body)))
        (blocks f);
      (* Stores on entry to the loops that call but do not assign. *)
      let entry_saves = Ordered_table.create () in
      List.iter
        (fun (h, loop) ->
          let body = IS.elements loop in
          List.iter
            (fun s ->
              let saves =
                List.exists (fun x -> List.exists (function Save { slot; _ } -> slot = s | _ -> false) (Hashtbl.find items x)) body
              and assigns = List.exists (fun x -> IS.mem s (Hashtbl.find writes x)) body in
              if saves && not assigns then
                List.iter
                  (fun q ->
                    if (not (IS.mem q loop)) && IS.mem s (Hashtbl.find out_a q) then
                      Ordered_table.replace entry_saves q
                        (IS.add s (Option.value (Ordered_table.find_opt entry_saves q) ~default:IS.empty)))
                  (preds h))
            slots)
        (back_edge_loops f order preds);
      Ordered_table.iter
        (fun q saves ->
          Hashtbl.replace items q
            (Hashtbl.find items q @ List.map (fun s -> Save { slot = s; needed = true }) (IS.elements saves)))
        entry_saves;
      decide_saves items order preds vslot;
      (* the slots still named: those saved or reloaded somewhere *)
      let named = Hashtbl.create 8 in
      List.iter
        (fun blk ->
          let code = function
            | Save { slot = s; needed = true } ->
              let a = new_temp f in
              Hashtbl.replace named s ();
              [ FrameAddr { dst = a; slot = Some s; base = None };
                Store { base = a; off = 0L; src = Temp (vt s); width = width_of (size s) } ]
            | Reload s ->
              let a = new_temp f in
              Hashtbl.replace named s ();
              [ FrameAddr { dst = a; slot = Some s; base = None };
                Load { dst = vt s; base = a; off = 0L; width = width_of (size s) } ]
            | Q q -> [ q ]
            | Save _ | Fill _ | Kill _ -> []
          in
          blk.body <- List.concat_map code (Hashtbl.find items blk.id))
        (blocks f);
      Ssa_build.ensure_entry_has_no_preds f;
      let e = block f f.entry in
      e.body <- List.map (fun s -> Copy { dst = vt s; src = Imm 0L }) slots @ e.body;
      List.iter (fun s -> if not (Hashtbl.mem named s || Hashtbl.mem p.foreign s) then Ordered_table.remove f.slots s) slots;
      List.length slots
    end
  end

(** Promote, in a nested routine [f], the promotable slots of the routines
    around it that [f] names through its static link, and compute the
    static-link chains once, at the entry; returns how many slots. *)
let rewrite_outer (p : t) (f : function_) : int =
  match f.link with
  | None -> 0
  | Some link ->
    let ndef = Tbl.count (def_counts f (f.params @ [ link ])) in
    if ndef link <> 1 then 0
    else begin
      (* The frame each base temp holds, as the link slots followed from f's static link. *)
      let fa = Hashtbl.create 16 and bases = Hashtbl.create 16 in
      List.iter
        (fun b ->
          List.iter
            (function
              | FrameAddr { dst; slot; base = Some bt } ->
                Hashtbl.replace bases bt ();
                if ndef dst = 1 then Hashtbl.replace fa dst (slot, bt)
              | Call { link = Some (Temp t); _ } -> Hashtbl.replace bases t ()
              | _ -> ())
            b.body)
        (blocks f);
      let key = Hashtbl.create 16 in
      Hashtbl.replace key link [];
      until_stable (fun () ->
          let follow changed = function
            | Load { dst; base; off = 0L; width = 8 }
              when Hashtbl.mem bases dst && (not (Hashtbl.mem key dst)) && ndef dst = 1 && Hashtbl.mem fa base -> (
              match Hashtbl.find fa base with
              | Some ls, bt when IS.mem ls p.stable && Hashtbl.mem key bt ->
                Hashtbl.replace key dst (Hashtbl.find key bt @ [ ls ]);
                true
              | _ -> changed)
            | _ -> changed
          in
          List.fold_left (fun changed b -> List.fold_left follow changed b.body) false (blocks f));
      let chains = Hashtbl.create 16 in
      Hashtbl.iter (fun t k -> if k <> [] then Hashtbl.replace chains t k) key;
      let steps = Hashtbl.fold (fun _ k acc -> List.fold_left (fun acc s -> IS.add s acc) acc k) chains IS.empty in
      let where = Hashtbl.create 16 and mixed = Hashtbl.create 16 in
      List.iter
        (fun b ->
          List.iter
            (function
              | FrameAddr { slot = Some s; base = Some bt; _ }
                when IS.mem s p.promotable && Hashtbl.find p.owner s <> f.name -> (
                match Hashtbl.find_opt key bt with
                | None -> Hashtbl.replace mixed s ()
                | Some k -> (
                  match Hashtbl.find_opt where s with
                  | None -> Hashtbl.replace where s k
                  | Some k' -> if k' <> k then Hashtbl.replace mixed s ()))
              | _ -> ())
            b.body)
        (blocks f);
      let slots =
        List.sort compare
          (Hashtbl.fold
             (fun s _ acc -> if Hashtbl.mem mixed s || IS.mem s steps then acc else s :: acc)
             where [])
      in
      if slots = [] && Hashtbl.length chains = 0 then 0
      else begin
        ignore (Cfg.remove_unreachable f);
        Ssa_build.ensure_entry_has_no_preds f;
        let order = Cfg.reachable f in
        let predtbl = predecessors f in
        let preds = Tbl.list predtbl in
        let v = Hashtbl.create 8 and vslot = Hashtbl.create 8 in
        List.iter
        (fun s ->
          let t = new_temp f in
          Hashtbl.replace v s t;
          Hashtbl.replace vslot t s)
        slots;
        let vt s = Hashtbl.find v s in
        (* The chains, once, at the entry. *)
        let need = Hashtbl.create 8 in
        let add_prefixes k =
          let rec go acc = function
            | [] -> ()
            | x :: rest ->
              let pre = acc @ [ x ] in
              Hashtbl.replace need pre ();
              go pre rest
          in
          go [] k
        in
        Hashtbl.iter (fun _ k -> add_prefixes k) chains;
        List.iter (fun s -> add_prefixes (Hashtbl.find where s)) slots;
        let keys =
          List.sort
            (fun a b -> compare (List.length a, a) (List.length b, b))
            (Hashtbl.fold (fun k () acc -> k :: acc) need [])
        in
        let frame = Hashtbl.create 8 in
        Hashtbl.replace frame [] link;
        let hoist =
          List.concat_map
            (fun k ->
              let a = new_temp f in
              let h = new_temp f in
              let rec split = function [ x ] -> ([], x) | x :: r -> let pre, l = split r in (x :: pre, l) | [] -> assert false in
              let pre, last = split k in
              Hashtbl.replace frame k h;
              [ FrameAddr { dst = a; slot = Some last; base = Some (Hashtbl.find frame pre) };
                Load { dst = h; base = a; off = 0L; width = 8 } ])
            keys
        in
        let base s = Hashtbl.find frame (Hashtbl.find where s) in
        let addr = Hashtbl.create 16 in
        List.iter
          (fun b ->
            List.iter
              (function
                | FrameAddr { dst; slot = Some s; base = Some _ } when Hashtbl.mem v s -> Hashtbl.replace addr dst s
                | _ -> ())
              b.body)
          (blocks f);
        let in_range = in_range_of f in
        let size s = Hashtbl.find p.size s in
        let items = Hashtbl.create 16 in
        let item q =
          match q with
          | FrameAddr { dst; _ } when Hashtbl.mem addr dst -> []
          | Load { dst; base; _ } when Hashtbl.mem addr base ->
            let s = Hashtbl.find addr base in
            [ Fill { slot = s; needed = true }; Q (Copy { dst; src = Temp (vt s) }) ]
          | Store { base; src; _ } when Hashtbl.mem addr base ->
            let s = Hashtbl.find addr base in
            [ Q (assign_to p in_range (vt s) s src) ]
          | Load { dst; _ } when Hashtbl.mem chains dst ->
            [ Q (Copy { dst; src = Temp (Hashtbl.find frame (Hashtbl.find chains dst)) }) ]
          | Call { fn; _ } ->
            let r, w = touches p fn in
            List.filter_map (fun s -> if IS.mem s r || IS.mem s w then Some (Save { slot = s; needed = true }) else None) slots
            @ (Q q :: List.filter_map (fun s -> if IS.mem s w then Some (Kill s) else None) slots)
          | q -> [ Q q ]
        in
        List.iter (fun blk -> Hashtbl.replace items blk.id (List.concat_map item blk.body)) (blocks f);
        let written =
          List.fold_left
            (fun acc blk ->
              List.fold_left
                (fun acc q -> match q with Store { base; _ } when Hashtbl.mem addr base -> IS.add (Hashtbl.find addr base) acc | _ -> acc)
                acc blk.body)
            IS.empty (blocks f)
        in
        List.iter
          (fun blk ->
            match blk.term with
            | Ret _ ->
              Hashtbl.replace items blk.id
                (Hashtbl.find items blk.id
                @ List.filter_map (fun s -> if IS.mem s written then Some (Save { slot = s; needed = true }) else None) slots)
            | _ -> ())
          (blocks f);
        (* Loads on entry to the loops that use or assign a slot and call nothing that may write it. *)
        let entry_fills = Ordered_table.create () in
        List.iter
          (fun (h, loop) ->
            let body = IS.elements loop in
            let any p = List.exists (fun x -> List.exists p (Hashtbl.find items x)) body in
            List.iter
              (fun s ->
                let uses = any (function Fill { slot; _ } -> slot = s | Q q -> List.mem (vt s) (defs q) | _ -> false)
                and kills = any (function Kill k -> k = s | _ -> false) in
                if uses && not kills then
                  List.iter
                    (fun q ->
                      if not (IS.mem q loop) then
                        Ordered_table.replace entry_fills q
                          (IS.add s (Option.value (Ordered_table.find_opt entry_fills q) ~default:IS.empty)))
                    (preds h))
              slots)
          (back_edge_loops f order preds);
        Ordered_table.iter
          (fun q fills ->
            Hashtbl.replace items q
              (Hashtbl.find items q @ List.map (fun s -> Fill { slot = s; needed = true }) (IS.elements fills)))
          entry_fills;
        (* Where v holds the variable's value (a must analysis): a load is needed only where it does not. *)
        let full = IS.of_list slots in
        let valid b state decide =
          List.fold_left
            (fun st it ->
              match it with
              | Fill fl ->
                if decide then fl.needed <- not (IS.mem fl.slot st);
                IS.add fl.slot st
              | Kill s -> IS.remove s st
              | Save _ | Reload _ -> st
              | Q q ->
                List.fold_left
                  (fun st t -> match Hashtbl.find_opt vslot t with Some s -> IS.add s st | None -> st)
                  st (defs q))
            state (Hashtbl.find items b)
        in
        let in_v, out_v =
          forward order preds ~init:full ~start:(fun b -> if b = f.entry then IS.empty else full) ~meet:IS.inter valid
        in
        (* Where v stops holding the value along an edge, memory must hold it. *)
        List.iter
          (fun b ->
            let lost =
              List.fold_left
                (fun acc h -> IS.union acc (IS.diff (Hashtbl.find out_v b) (Hashtbl.find in_v h)))
                IS.empty
                (successors (block f b).term)
            in
            Hashtbl.replace items b
              (Hashtbl.find items b @ List.map (fun s -> Save { slot = s; needed = true }) (IS.elements lost)))
          order;
        decide_saves items order preds vslot;
        let code = function
          | Save { slot = s; needed = true } ->
            let a = new_temp f in
            [ FrameAddr { dst = a; slot = Some s; base = Some (base s) };
              Store { base = a; off = 0L; src = Temp (vt s); width = width_of (size s) } ]
          | Fill { slot = s; needed = true } ->
            let a = new_temp f in
            [ FrameAddr { dst = a; slot = Some s; base = Some (base s) };
              Load { dst = vt s; base = a; off = 0L; width = width_of (size s) } ]
          | Q q -> [ q ]
          | Save _ | Fill _ | Kill _ | Reload _ -> []
        in
        List.iter (fun blk -> blk.body <- List.concat_map code (Hashtbl.find items blk.id)) (blocks f);
        let e = block f f.entry in
        e.body <- hoist @ e.body;
        List.length slots
      end
    end

(** Promote the promotable slots of [f], its own and its parents'; returns how many. *)
let rewrite (p : t) (f : function_) : int =
  let a = rewrite_own p f in
  let b = rewrite_outer p f in
  a + b

(** The whole pass on a module: the number of slots promoted in each routine. *)
let promote (m : module_) : (string * int) list =
  let p = analyse m in
  List.map (fun (f : function_) -> (f.name, rewrite p f)) m.functions
