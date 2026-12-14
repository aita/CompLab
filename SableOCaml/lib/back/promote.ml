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

type item = Q of quad | Save of { slot : int; mutable needed : bool } | Reload of int

type t = {
  funcs : (string, unit) Hashtbl.t;
  promotable : IS.t;
  foreign : (int, unit) Hashtbl.t;  (** slots named by a routine other than the owner *)
  size : (int, int) Hashtbl.t;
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
      Odict.iter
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
          if off <> 0 || Some width <> Hashtbl.find_opt size s then Hashtbl.replace bad s ();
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
  { funcs; promotable; foreign; size; may_r; may_w }

let touches p fn =
  ( (try Hashtbl.find p.may_r fn with Not_found -> IS.empty),
    try Hashtbl.find p.may_w fn with Not_found -> IS.empty )

let width_of size = if size = 1 then 1 else 8

(** Promote the promotable slots of [f]; returns how many. *)
let rewrite (p : t) (f : function_) : int =
  let cand = List.sort compare (List.filter (fun s -> IS.mem s p.promotable) (Odict.keys f.slots)) in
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
      (* Temps whose every definition leaves a value in 0..255. *)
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
                let in_r = match src with Temp t -> (try Hashtbl.find in_range t with Not_found -> false) | Imm _ -> false in
                (match src with
                 | Imm x when size s = 1 -> add (Q (Copy { dst = vt s; src = Imm (Int64.logand x 255L) }))
                 | _ when size s = 1 && not in_r -> add (Q (Bin { dst = vt s; op = AND; a = src; b = Imm 255L }))
                 | _ -> add (Q (Copy { dst = vt s; src })))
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
      (* Where memory already holds v, a save is not needed. *)
      let dirty b state decide =
        List.fold_left
          (fun st it ->
            match it with
            | Save sv ->
              if decide then sv.needed <- IS.mem sv.slot st;
              IS.remove sv.slot st
            | Reload _ -> st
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
      List.iter (fun b -> ignore (dirty b (Hashtbl.find in_d b) true)) order;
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
                  add (Store { base = a; off = 0; src = Temp (vt s); width = width_of (size s) });
                  Hashtbl.replace named s ()
                end
              | Reload s ->
                let a = new_temp f in
                add (FrameAddr { dst = a; slot = Some s; base = None });
                add (Load { dst = vt s; base = a; off = 0; width = width_of (size s) });
                Hashtbl.replace named s ()
              | Q q -> add q)
            (Hashtbl.find items blk.id);
          blk.body <- List.rev !body)
        (blocks f);
      Ssa_build.ensure_entry_has_no_preds f;
      let e = block f f.entry in
      e.body <- List.map (fun s -> Copy { dst = vt s; src = Imm 0L }) slots @ e.body;
      List.iter (fun s -> if not (Hashtbl.mem named s || Hashtbl.mem p.foreign s) then Odict.remove f.slots s) slots;
      List.length slots
    end
  end

(** The whole pass on a module: the number of slots promoted in each routine. *)
let promote (m : module_) : (string * int) list =
  let p = analyse m in
  List.map (fun (f : function_) -> (f.name, rewrite p f)) m.functions
