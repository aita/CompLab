(* Register promotion of escaped scalars (port of Sable/sable/opt/promote.py;
   Sable/doc/19-promote.md).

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
  funcs : (string, unit) Hashtbl.t;
  promotable : IS.t;
  foreign : (int, unit) Hashtbl.t;  (** slots named by a routine other than the owner *)
  size : (int, int) Hashtbl.t;
  owner : (int, string) Hashtbl.t;
  stable : IS.t;  (** slots no routine stores to through a base, whose address goes nowhere *)
  may_r : (string, IS.t) Hashtbl.t;
  may_w : (string, IS.t) Hashtbl.t;
}

let params_of (f : function_) = f.params @ (match f.link with Some l -> [ l ] | None -> [])

(** The module-wide facts, computed once before any routine changes. *)
let analyse (m : module_) : t =
  let funcs = Hashtbl.create 16 in
  List.iter (fun (f : function_) -> Hashtbl.replace funcs f.name ()) m.functions;
  let owner = Hashtbl.create 16 and size = Hashtbl.create 16 in
  let all_slots = ref [] in
  List.iter
    (fun (f : function_) ->
      Ordered_table.iter
        (fun s (sl : slot) ->
          Hashtbl.replace owner s f.name;
          Hashtbl.replace size s sl.size;
          all_slots := s :: !all_slots)
        f.slots)
    m.functions;
  let bad = Hashtbl.create 16 in
  List.iter (fun s -> if Hashtbl.find size s <> 1 && Hashtbl.find size s <> 8 then Hashtbl.replace bad s ()) !all_slots;
  let foreign = Hashtbl.create 16 in
  let direct_r = Hashtbl.create 16 and direct_w = Hashtbl.create 16 in
  List.iter
    (fun (f : function_) ->
      let ndefs = Hashtbl.create 64 in
      let count t = Hashtbl.replace ndefs t (1 + try Hashtbl.find ndefs t with Not_found -> 0) in
      List.iter count (params_of f);
      List.iter
        (fun b -> List.iter (fun p -> count p.pdst) b.phis; List.iter (fun q -> List.iter count (defs q)) b.body)
        (blocks f);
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
      let rd = ref IS.empty and wr = ref IS.empty in
      let access t off width into =
        match Hashtbl.find_opt addr t with
        | Some (s, based) ->
          if off <> 0L || Some width <> Hashtbl.find_opt size s then Hashtbl.replace bad s ();
          if based then into := IS.add s !into
        | None -> ()
      in
      let other t = match Hashtbl.find_opt addr t with Some (s, _) -> Hashtbl.replace bad s () | None -> () in
      List.iter
        (fun b ->
          List.iter
            (fun q ->
              match q with
              | Load { base; off; width; _ } -> access base off width rd
              | Store { base; off; width; src } ->
                access base off width wr;
                (match src with Temp t -> other t | Imm _ -> ())
              | q -> List.iter other (uses q))
            (List.map (fun p -> Phi p) b.phis @ b.body);
          List.iter other (term_uses b.term))
        (blocks f);
      Hashtbl.replace direct_r f.name !rd;
      Hashtbl.replace direct_w f.name !wr)
    m.functions;
  let promotable = List.fold_left (fun acc s -> if Hashtbl.mem bad s then acc else IS.add s acc) IS.empty !all_slots in
  let written = Hashtbl.fold (fun _ w acc -> IS.union w acc) direct_w IS.empty in
  let stable = IS.diff promotable written in
  let may_r = Hashtbl.create 16 and may_w = Hashtbl.create 16 in
  List.iter
    (fun (f : function_) ->
      Hashtbl.replace may_r f.name (IS.inter (Hashtbl.find direct_r f.name) promotable);
      Hashtbl.replace may_w f.name (IS.inter (Hashtbl.find direct_w f.name) promotable))
    m.functions;
  let changed = ref true in
  while !changed do
    changed := false;
    List.iter
      (fun (f : function_) ->
        let r = ref (Hashtbl.find may_r f.name) and w = ref (Hashtbl.find may_w f.name) in
        List.iter
          (fun b ->
            List.iter
              (function
                | Call { fn; _ } when Hashtbl.mem funcs fn ->
                  let nr = IS.union !r (Hashtbl.find may_r fn) and nw = IS.union !w (Hashtbl.find may_w fn) in
                  if not (IS.equal nr !r && IS.equal nw !w) then begin
                    r := nr;
                    w := nw;
                    changed := true
                  end
                | _ -> ())
              b.body)
          (blocks f);
        Hashtbl.replace may_r f.name !r;
        Hashtbl.replace may_w f.name !w)
      m.functions
  done;
  { funcs; promotable; foreign; size; owner; stable; may_r; may_w }

let touches p fn =
  ( (try Hashtbl.find p.may_r fn with Not_found -> IS.empty),
    try Hashtbl.find p.may_w fn with Not_found -> IS.empty )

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
            (fun t -> Hashtbl.replace in_range t ((try Hashtbl.find in_range t with Not_found -> true) && byte q))
            (defs q))
        b.body)
    (blocks f);
  in_range

(** [v := src] for [store [s] := src]: a one-byte slot truncates. *)
let assign_to p in_range v s src =
  let size = Hashtbl.find p.size s in
  let in_r = match src with Temp t -> (try Hashtbl.find in_range t with Not_found -> false) | Imm _ -> false in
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
  let out_d = Hashtbl.create 16 and in_d = Hashtbl.create 16 in
  List.iter (fun b -> Hashtbl.replace out_d b IS.empty) order;
  let changed = ref true in
  while !changed do
    changed := false;
    List.iter
      (fun b ->
        let st = List.fold_left (fun st q -> IS.union st (Hashtbl.find out_d q)) IS.empty (preds b) in
        Hashtbl.replace in_d b st;
        let nw = dirty b st false in
        if not (IS.equal nw (Hashtbl.find out_d b)) then begin
          Hashtbl.replace out_d b nw;
          changed := true
        end)
      order
  done;
  List.iter (fun b -> ignore (dirty b (Hashtbl.find in_d b) true)) order

(** Promote the promotable slots of [f]'s own frame; returns how many. *)
let rewrite_own (p : t) (f : function_) : int =
  let cand = List.sort compare (List.filter (fun s -> IS.mem s p.promotable) (Ordered_table.keys f.slots)) in
  if cand = [] then 0
  else begin
    ignore (Cfg.remove_unreachable f);
    let order = Cfg.reachable f in
    let predtbl = predecessors f in
    let preds b = try Hashtbl.find predtbl b with Not_found -> [] in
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
    let assign b state (drop : IS.t ref option) =
      List.fold_left
        (fun st q ->
          match q with
          | Store { base; _ } when Hashtbl.mem own base -> IS.add (Hashtbl.find own base) st
          | Load { base; _ } when drop <> None && Hashtbl.mem own base ->
            let s = Hashtbl.find own base in
            (match drop with Some d when not (IS.mem s st) -> d := IS.add s !d | _ -> ());
            st
          | Call { fn; _ } when drop <> None ->
            (match drop with Some d -> d := IS.union !d (IS.diff (IS.inter (fst (touches p fn)) full) st) | None -> ());
            st
          | _ -> st)
        state (block f b).body
    in
    let out_a = Hashtbl.create 16 and in_a = Hashtbl.create 16 in
    List.iter (fun b -> Hashtbl.replace out_a b full) order;
    let changed = ref true in
    while !changed do
      changed := false;
      List.iter
        (fun b ->
          let st = List.fold_left (fun st q -> IS.inter st (Hashtbl.find out_a q)) (if b = f.entry then IS.empty else full) (preds b) in
          Hashtbl.replace in_a b st;
          let nw = assign b st None in
          if not (IS.equal nw (Hashtbl.find out_a b)) then begin
            Hashtbl.replace out_a b nw;
            changed := true
          end)
        order
    done;
    let dropped = ref IS.empty in
    List.iter (fun b -> ignore (assign b (Hashtbl.find in_a b) (Some dropped))) order;
    let slots = List.filter (fun s -> not (IS.mem s !dropped)) cand in
    if slots = [] then 0
    else begin
      let v = Hashtbl.create 8 and vslot = Hashtbl.create 8 in
      List.iter (fun s -> let t = new_temp f in Hashtbl.replace v s t; Hashtbl.replace vslot t s) slots;
      let vt s = Hashtbl.find v s in
      let addr = Hashtbl.create 16 in
      Hashtbl.iter (fun t s -> if List.mem s slots then Hashtbl.replace addr t s) own;
      let size s = Hashtbl.find p.size s in
      let in_range = in_range_of f in
      let items = Hashtbl.create 16 and writes = Hashtbl.create 16 in
      List.iter
        (fun blk ->
          let its = ref [] and wr = ref IS.empty in
          let add x = its := x :: !its in
          List.iter
            (fun q ->
              match q with
              | FrameAddr { dst; _ } when Hashtbl.mem addr dst -> ()
              | Load { dst; base; _ } when Hashtbl.mem addr base -> add (Q (Copy { dst; src = Temp (vt (Hashtbl.find addr base)) }))
              | Store { base; src; _ } when Hashtbl.mem addr base ->
                let s = Hashtbl.find addr base in
                wr := IS.add s !wr;
                add (Q (assign_to p in_range (vt s) s src))
              | Call { fn; _ } ->
                let r, w = touches p fn in
                List.iter (fun s -> if IS.mem s r || IS.mem s w then add (Save { slot = s; needed = true })) slots;
                add (Q q);
                List.iter (fun s -> if IS.mem s w then add (Reload s)) slots
              | q -> add (Q q))
            blk.body;
          Hashtbl.replace items blk.id (List.rev !its);
          Hashtbl.replace writes blk.id !wr)
        (blocks f);
      (* Stores on entry to the loops that call but do not assign. *)
      let num = Hashtbl.create 16 in
      List.iteri (fun i b -> Hashtbl.replace num b i) order;
      let entry_saves = Hashtbl.create 8 in
      let entry_order = ref [] in
      List.iter
        (fun b ->
          List.iter
            (fun h ->
              if Hashtbl.find num h <= Hashtbl.find num b then begin
                let loop = Hashtbl.create 16 in
                Hashtbl.replace loop h ();
                Hashtbl.replace loop b ();
                let stack = ref (if b <> h then [ b ] else []) in
                while !stack <> [] do
                  let x = List.hd !stack in
                  stack := List.tl !stack;
                  List.iter
                    (fun q -> if not (Hashtbl.mem loop q) then (Hashtbl.replace loop q (); stack := q :: !stack))
                    (preds x)
                done;
                let body = Hashtbl.fold (fun x () acc -> x :: acc) loop [] in
                List.iter
                  (fun s ->
                    let saves =
                      List.exists
                        (fun x -> List.exists (function Save { slot; _ } -> slot = s | _ -> false) (Hashtbl.find items x))
                        body
                    and assigns = List.exists (fun x -> IS.mem s (Hashtbl.find writes x)) body in
                    if saves && not assigns then
                      List.iter
                        (fun q ->
                          if (not (Hashtbl.mem loop q)) && IS.mem s (Hashtbl.find out_a q) then begin
                            if not (Hashtbl.mem entry_saves q) then entry_order := q :: !entry_order;
                            Hashtbl.replace entry_saves q
                              (IS.add s (try Hashtbl.find entry_saves q with Not_found -> IS.empty))
                          end)
                        (preds h))
                  slots
              end)
            (successors (block f b).term))
        order;
      List.iter
        (fun q ->
          Hashtbl.replace items q
            (Hashtbl.find items q @ List.map (fun s -> Save { slot = s; needed = true }) (IS.elements (Hashtbl.find entry_saves q))))
        !entry_order;
      decide_saves items order preds vslot;
      let named = Hashtbl.create 8 in
      List.iter
        (fun blk ->
          let body = ref [] in
          let add q = body := q :: !body in
          List.iter
            (function
              | Save { slot = s; needed } ->
                if needed then begin
                  let a = new_temp f in
                  add (FrameAddr { dst = a; slot = Some s; base = None });
                  add (Store { base = a; off = 0L; src = Temp (vt s); width = width_of (size s) });
                  Hashtbl.replace named s ()
                end
              | Reload s ->
                let a = new_temp f in
                add (FrameAddr { dst = a; slot = Some s; base = None });
                add (Load { dst = vt s; base = a; off = 0L; width = width_of (size s) });
                Hashtbl.replace named s ()
              | Q q -> add q
              | Fill _ | Kill _ -> ())
            (Hashtbl.find items blk.id);
          blk.body <- List.rev !body)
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
    let ndefs = Hashtbl.create 64 in
    let count t = Hashtbl.replace ndefs t (1 + try Hashtbl.find ndefs t with Not_found -> 0) in
    List.iter count (f.params @ [ link ]);
    List.iter
      (fun b -> List.iter (fun p -> count p.pdst) b.phis; List.iter (fun q -> List.iter count (defs q)) b.body)
      (blocks f);
    let ndef t = try Hashtbl.find ndefs t with Not_found -> 0 in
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
      let changed = ref true in
      while !changed do
        changed := false;
        List.iter
          (fun b ->
            List.iter
              (function
                | Load { dst; base; off = 0L; width = 8 }
                  when Hashtbl.mem bases dst && (not (Hashtbl.mem key dst)) && ndef dst = 1 && Hashtbl.mem fa base -> (
                  match Hashtbl.find fa base with
                  | Some ls, bt when IS.mem ls p.stable && Hashtbl.mem key bt ->
                    Hashtbl.replace key dst (Hashtbl.find key bt @ [ ls ]);
                    changed := true
                  | _ -> ())
                | _ -> ())
              b.body)
          (blocks f)
      done;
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
        let preds b = try Hashtbl.find predtbl b with Not_found -> [] in
        let v = Hashtbl.create 8 and vslot = Hashtbl.create 8 in
        List.iter (fun s -> let t = new_temp f in Hashtbl.replace v s t; Hashtbl.replace vslot t s) slots;
        let vt s = Hashtbl.find v s in
        (* The chains, once, at the entry. *)
        let need = Hashtbl.create 8 in
        let add_prefixes k =
          let rec go acc = function
            | [] -> ()
            | x :: rest -> let pre = acc @ [ x ] in Hashtbl.replace need pre (); go pre rest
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
        let written = ref IS.empty in
        List.iter
          (fun blk ->
            let its = ref [] in
            let add x = its := x :: !its in
            List.iter
              (fun q ->
                match q with
                | FrameAddr { dst; _ } when Hashtbl.mem addr dst -> ()
                | Load { dst; base; _ } when Hashtbl.mem addr base ->
                  let s = Hashtbl.find addr base in
                  add (Fill { slot = s; needed = true });
                  add (Q (Copy { dst; src = Temp (vt s) }))
                | Store { base; src; _ } when Hashtbl.mem addr base ->
                  let s = Hashtbl.find addr base in
                  written := IS.add s !written;
                  add (Q (assign_to p in_range (vt s) s src))
                | Load { dst; _ } when Hashtbl.mem chains dst ->
                  add (Q (Copy { dst; src = Temp (Hashtbl.find frame (Hashtbl.find chains dst)) }))
                | Call { fn; _ } ->
                  let r, w = touches p fn in
                  List.iter (fun s -> if IS.mem s r || IS.mem s w then add (Save { slot = s; needed = true })) slots;
                  add (Q q);
                  List.iter (fun s -> if IS.mem s w then add (Kill s)) slots
                | q -> add (Q q))
              blk.body;
            Hashtbl.replace items blk.id (List.rev !its))
          (blocks f);
        List.iter
          (fun blk ->
            match blk.term with
            | Ret _ ->
              Hashtbl.replace items blk.id
                (Hashtbl.find items blk.id
                @ List.filter_map (fun s -> if IS.mem s !written then Some (Save { slot = s; needed = true }) else None) slots)
            | _ -> ())
          (blocks f);
        (* Loads on entry to the loops that use or assign a slot and call nothing that may write it. *)
        let num = Hashtbl.create 16 in
        List.iteri (fun i b -> Hashtbl.replace num b i) order;
        let entry_fills = Hashtbl.create 8 in
        let entry_order = ref [] in
        List.iter
          (fun b ->
            List.iter
              (fun h ->
                if Hashtbl.find num h <= Hashtbl.find num b then begin
                  let loop = Hashtbl.create 16 in
                  Hashtbl.replace loop h ();
                  Hashtbl.replace loop b ();
                  let stack = ref (if b <> h then [ b ] else []) in
                  while !stack <> [] do
                    let x = List.hd !stack in
                    stack := List.tl !stack;
                    List.iter
                      (fun q -> if not (Hashtbl.mem loop q) then (Hashtbl.replace loop q (); stack := q :: !stack))
                      (preds x)
                  done;
                  let body = Hashtbl.fold (fun x () acc -> x :: acc) loop [] in
                  List.iter
                    (fun s ->
                      let uses =
                        List.exists
                          (fun x ->
                            List.exists
                              (function
                                | Fill { slot; _ } -> slot = s
                                | Q q -> List.mem (vt s) (defs q)
                                | _ -> false)
                              (Hashtbl.find items x))
                          body
                      and kills =
                        List.exists
                          (fun x -> List.exists (function Kill k -> k = s | _ -> false) (Hashtbl.find items x))
                          body
                      in
                      if uses && not kills then
                        List.iter
                          (fun q ->
                            if not (Hashtbl.mem loop q) then begin
                              if not (Hashtbl.mem entry_fills q) then entry_order := q :: !entry_order;
                              Hashtbl.replace entry_fills q
                                (IS.add s (try Hashtbl.find entry_fills q with Not_found -> IS.empty))
                            end)
                          (preds h))
                    slots
                end)
              (successors (block f b).term))
          order;
        List.iter
          (fun q ->
            Hashtbl.replace items q
              (Hashtbl.find items q
              @ List.map (fun s -> Fill { slot = s; needed = true }) (IS.elements (Hashtbl.find entry_fills q))))
          !entry_order;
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
        let out_v = Hashtbl.create 16 and in_v = Hashtbl.create 16 in
        List.iter (fun b -> Hashtbl.replace out_v b full) order;
        let changed = ref true in
        while !changed do
          changed := false;
          List.iter
            (fun b ->
              let st =
                List.fold_left (fun st q -> IS.inter st (Hashtbl.find out_v q))
                  (if b = f.entry then IS.empty else full) (preds b)
              in
              Hashtbl.replace in_v b st;
              let nw = valid b st false in
              if not (IS.equal nw (Hashtbl.find out_v b)) then begin
                Hashtbl.replace out_v b nw;
                changed := true
              end)
            order
        done;
        List.iter (fun b -> ignore (valid b (Hashtbl.find in_v b) true)) order;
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
        List.iter
          (fun blk ->
            let body = ref [] in
            let add q = body := q :: !body in
            List.iter
              (function
                | Save { slot = s; needed } ->
                  if needed then begin
                    let a = new_temp f in
                    add (FrameAddr { dst = a; slot = Some s; base = Some (base s) });
                    add (Store { base = a; off = 0L; src = Temp (vt s); width = width_of (size s) })
                  end
                | Fill { slot = s; needed } ->
                  if needed then begin
                    let a = new_temp f in
                    add (FrameAddr { dst = a; slot = Some s; base = Some (base s) });
                    add (Load { dst = vt s; base = a; off = 0L; width = width_of (size s) })
                  end
                | Kill _ | Reload _ -> ()
                | Q q -> add q)
              (Hashtbl.find items blk.id);
            blk.body <- List.rev !body)
          (blocks f);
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
