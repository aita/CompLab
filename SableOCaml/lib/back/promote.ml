(* Register promotion of escaped scalars.

   Python counterpart: Sable/sable/opt/promote.py.
   Book: Sable/doc/19-promote.md.

   A variable that a nested routine uses lives in a frame slot of its owner.
   At -O, before SSA, the owner gets a temp v for each promotable slot: its
   loads and stores of the slot become copies, and memory is brought up to
   date only around the calls that may touch the slot.  The conditions and
   the rewriting are documented in the Python module; this is the same
   algorithm, step for step, with the same helper names, so that the output
   is the same.

   The file follows the chapter: the module-wide facts (conditions 1-3),
   promotion in the owner (condition 4, saves and reloads around calls),
   promotion in a nested routine (static-link chains hoisted to the entry,
   fills and saves), and the two dataflow analyses that decide which saves
   and fills are needed. *)

open Sable_ir
open Quad
module IS = Set.Make (Int)

(* A block being rewritten: its quads, and markers that become loads and
   stores of a slot (or nothing) once the analyses have decided. *)
type item =
  | Plain of quad
  | Save of { slot : int; mutable needed : bool }  (** [store [s] := v], if needed *)
  | Reload of int  (** [v := load [s]] after a call that may write [s] *)
  | Fill of { slot : int; mutable needed : bool }
      (** [v := load [s]] where v may not hold the value *)
  | Kill of int  (** after a call that may write [s] (in a nested routine) *)

(* The items of every block, by block id. *)
type items = (block_id, item list) Hashtbl.t

let items_of (items : items) b = Hashtbl.find items b
let append_items (items : items) b more = Hashtbl.replace items b (items_of items b @ more)

(* The module-wide facts, computed once by [analyse] before any routine changes; read-only. *)
type t = {
  promotable : IS.t;  (** the slots that may live in temps *)
  foreign : (int, unit) Hashtbl.t;  (** slots named by a routine other than the owner *)
  slot_size : (int, int) Hashtbl.t;  (** slot -> bytes *)
  owner : (int, string) Hashtbl.t;  (** slot -> the routine that declares it *)
  stable : IS.t;  (** slots no routine stores to through a base, whose address goes nowhere *)
  may_read : (string, IS.t) Hashtbl.t;  (** routine -> the promotable slots a call may read *)
  may_write : (string, IS.t) Hashtbl.t;  (** the same for writes *)
}

let size_of p s = Hashtbl.find p.slot_size s

(* The promotable slots a call of [fn] may read, and those it may write. *)
let touches p fn =
  (Tbl.find_or p.may_read fn ~default:IS.empty, Tbl.find_or p.may_write fn ~default:IS.empty)

(* The width of an access to a slot of this size. *)
let width_of size = if size = 1 then 1 else 8

(* Section: small helpers. *)

let params_of (f : function_) = f.params @ (match f.link with Some l -> [ l ] | None -> [])

(* Run [round] again while it reports a change. *)
let rec until_stable round = if round () then until_stable round

(* How many times each temp is defined: by the parameters, φs and instructions. *)
let def_counts (f : function_) params =
  let ndefs = Hashtbl.create 64 in
  List.iter (Tbl.incr ndefs) params;
  List.iter
    (fun b ->
      List.iter (fun phi -> Tbl.incr ndefs phi.dst) b.phis;
      List.iter (fun q -> List.iter (Tbl.incr ndefs) (defs q)) b.body)
    (blocks f);
  ndefs

(* The blocks of the loop that the back edge [latch] -> [header] closes: those
   that reach [latch] without passing [header]. *)
let loop_blocks preds header latch =
  let rec grow loop = function
    | [] -> loop
    | x :: rest ->
      let fresh = List.filter (fun q -> not (IS.mem q loop)) (preds x) in
      (* each new predecessor is pushed as it is found: the last one is walked first *)
      grow (List.fold_left (fun loop q -> IS.add q loop) loop fresh) (List.rev_append fresh rest)
  in
  grow (IS.of_list [ header; latch ]) (if latch <> header then [ latch ] else [])

(* The loop of every back edge b -> h ([h] not after [b] in [order]): its
   header and its blocks; in the order of [order], then of the successors. *)
let back_edge_loops (f : function_) order preds =
  let position = Hashtbl.create 16 in
  List.iteri (fun i b -> Hashtbl.replace position b i) order;
  let is_back_edge b h = Hashtbl.find position h <= Hashtbl.find position b in
  List.concat_map
    (fun b ->
      successors (block f b).term
      |> List.filter (is_back_edge b)
      |> List.map (fun h -> (h, loop_blocks preds h b)))
    order

(* A forward dataflow over [order]: [transfer b st decide] is a block's effect,
   which marks the items when [decide]; [meet] combines the predecessors'
   out-states, starting from [start b].  Iterates to the fixpoint from
   [init] everywhere, then runs [transfer] once more on every block with its
   in-state, deciding; the in-states and out-states. *)
let forward order preds ~init ~start ~meet transfer =
  let out_state = Hashtbl.create 16 and in_state = Hashtbl.create 16 in
  List.iter (fun b -> Hashtbl.replace out_state b init) order;
  let visit changed b =
    let st = List.fold_left (fun st q -> meet st (Hashtbl.find out_state q)) (start b) (preds b) in
    Hashtbl.replace in_state b st;
    let next = transfer b st false in
    if IS.equal next (Hashtbl.find out_state b) then changed
    else begin
      Hashtbl.replace out_state b next;
      true
    end
  in
  until_stable (fun () -> List.fold_left visit false order);
  List.iter (fun b -> ignore (transfer b (Hashtbl.find in_state b) true)) order;
  (in_state, out_state)

(* A must analysis: nothing holds at the entry, everything elsewhere at first. *)
let must_fixpoint order preds ~entry ~full transfer =
  forward order preds ~init:full ~start:(fun b -> if b = entry then IS.empty else full)
    ~meet:IS.inter transfer

(* A may analysis: nothing holds at first. *)
let may_fixpoint order preds transfer =
  forward order preds ~init:IS.empty ~start:(fun _ -> IS.empty) ~meet:IS.union transfer

(* The predecessors of each block, as a function. *)
let preds_in (f : function_) = Tbl.list (predecessors f)

(* Temps whose every definition leaves a value in 0..255. *)
let in_range_of (f : function_) =
  let is_byte_value = function Imm x -> 0L <= x && x <= 255L | Temp _ -> false in
  let byte = function
    | Load { width = 1; _ } -> true
    | Bin { op; _ } when is_rel op -> true
    | Bin { op = AND; a; b; _ } -> is_byte_value a || is_byte_value b
    | Copy { src; _ } -> is_byte_value src
    | _ -> false
  in
  let in_range = Hashtbl.create 64 in
  List.iter (fun t -> Hashtbl.replace in_range t false) (params_of f);
  let define q t = Hashtbl.replace in_range t (Tbl.find_or in_range t ~default:true && byte q) in
  List.iter (fun b -> List.iter (fun q -> List.iter (define q) (defs q)) b.body) (blocks f);
  in_range

(* The temp v that stands for each promoted slot, and back. *)
type promoted = { temp_of_slot : (int, temp) Hashtbl.t; slot_of_temp : (temp, int) Hashtbl.t }

let new_promoted (f : function_) slots =
  let pr = { temp_of_slot = Hashtbl.create 8; slot_of_temp = Hashtbl.create 8 } in
  List.iter
    (fun s ->
      let t = new_temp f in
      Hashtbl.replace pr.temp_of_slot s t;
      Hashtbl.replace pr.slot_of_temp t s)
    slots;
  pr

let temp_of pr s = Hashtbl.find pr.temp_of_slot s

(* [v := src] for [store [s] := src]: a one-byte slot truncates. *)
let assign_to p in_range v s src =
  let one_byte = size_of p s = 1 in
  let in_range = match src with Temp t -> Tbl.find_or in_range t ~default:false | Imm _ -> false in
  match src with
  | Imm x when one_byte -> Copy { dst = v; src = Imm (Int64.logand x 255L) }
  | _ when one_byte && not in_range -> Bin { dst = v; op = AND; a = src; b = Imm 255L }
  | _ -> Copy { dst = v; src }

(* The saves before a call of [fn] (of the slots it may touch), then the call,
   then [after s] for each slot it may write. *)
let around_call p slots q fn ~after =
  let reads, writes = touches p fn in
  let save s =
    if IS.mem s reads || IS.mem s writes then Some (Save { slot = s; needed = true }) else None
  in
  List.filter_map save slots
  @ (Plain q :: List.filter_map (fun s -> if IS.mem s writes then Some (after s) else None) slots)

(* Section: the module-wide facts, computed once before any routine changes. *)

(* Where a temp defined by a [FrameAddr] points: the slot, and whether through a base.
   Built by [frame_addresses], read-only after. *)
type frame_address = { slot : int; through_base : bool }

(* The routine that owns each slot, and the slot's size. *)
let slot_owners (m : module_) =
  let owner = Hashtbl.create 16 and slot_size = Hashtbl.create 16 in
  List.iter
    (fun (f : function_) ->
      Ordered_table.iter
        (fun s (sl : slot) ->
          Hashtbl.replace owner s f.name;
          Hashtbl.replace slot_size s sl.size)
        f.slots)
    m.functions;
  (owner, slot_size)

(* Each temp of [f] that a [FrameAddr] of a slot defines.  Conditions 2 (one
   definition) and 3 (the owner names it without a base, others with) are
   checked here; a slot named with a base is foreign. *)
let frame_addresses owner (f : function_) ~bad ~foreign =
  let ndefs = def_counts f (params_of f) in
  let addr = Hashtbl.create 16 in
  let visit = function
    | FrameAddr { dst; slot = Some s; base } ->
      let mine = Hashtbl.find_opt owner s = Some f.name in
      if (not (Hashtbl.mem owner s)) || (base = None) <> mine || Hashtbl.find ndefs dst <> 1 then
        Hashtbl.replace bad s ();
      Hashtbl.replace addr dst { slot = s; through_base = base <> None };
      if base <> None then Hashtbl.replace foreign s ()
    | _ -> ()
  in
  List.iter (fun b -> List.iter visit b.body) (blocks f);
  addr

(* Condition 2: a slot's address is only the base of a whole load or store.
   The slots [f] loads, and those it stores, through a base. *)
let check_accesses slot_size addr (f : function_) ~bad =
  let access t off width into =
    match Hashtbl.find_opt addr t with
    | Some ({ slot = s; through_base } : frame_address) ->
      if off <> 0L || Some width <> Hashtbl.find_opt slot_size s then Hashtbl.replace bad s ();
      if through_base then IS.add s into else into
    | None -> into
  in
  let escapes t =
    match Hashtbl.find_opt addr t with
    | Some ({ slot; _ } : frame_address) -> Hashtbl.replace bad slot ()
    | None -> ()
  in
  let visit (reads, writes) = function
    | Load { base; off; width; _ } -> (access base off width reads, writes)
    | Store { base; off; width; src } ->
      let writes = access base off width writes in
      (match src with Temp t -> escapes t | Imm _ -> ());
      (reads, writes)
    | q ->
      List.iter escapes (uses q);
      (reads, writes)
  in
  let visit_block acc b =
    let acc = List.fold_left visit acc (List.map (fun phi -> Phi phi) b.phis @ b.body) in
    List.iter escapes (term_uses b.term);
    acc
  in
  List.fold_left visit_block (IS.empty, IS.empty) (blocks f)

(* What a routine may read and write takes in what every routine it calls
   may, to a fixpoint (recursion included). *)
let close_over_calls (m : module_) ~may_read ~may_write =
  let routines = Hashtbl.create 16 in
  List.iter (fun (f : function_) -> Hashtbl.replace routines f.name ()) m.functions;
  let call (r, w, changed) = function
    | Call { fn; _ } when Hashtbl.mem routines fn ->
      let r' = IS.union r (Hashtbl.find may_read fn) in
      let w' = IS.union w (Hashtbl.find may_write fn) in
      if IS.equal r' r && IS.equal w' w then (r, w, changed) else (r', w', true)
    | _ -> (r, w, changed)
  in
  let visit changed (f : function_) =
    let start = (Hashtbl.find may_read f.name, Hashtbl.find may_write f.name, changed) in
    let r, w, changed =
      List.fold_left (fun acc b -> List.fold_left call acc b.body) start (blocks f)
    in
    Hashtbl.replace may_read f.name r;
    Hashtbl.replace may_write f.name w;
    changed
  in
  until_stable (fun () -> List.fold_left visit false m.functions)

(** The module-wide facts, computed once before any routine changes. *)
let analyse (m : module_) : t =
  let owner, slot_size = slot_owners m in
  let all_slots = List.concat_map (fun (f : function_) -> Ordered_table.keys f.slots) m.functions in
  (* Conditions 1-3; a slot that breaks one goes into bad. *)
  let bad = Hashtbl.create 16 and foreign = Hashtbl.create 16 in
  List.iter
    (fun s -> if not (List.mem (Hashtbl.find slot_size s) [ 1; 8 ]) then Hashtbl.replace bad s ())
    all_slots;
  let direct_reads = Hashtbl.create 16 and direct_writes = Hashtbl.create 16 in
  List.iter
    (fun (f : function_) ->
      let addr = frame_addresses owner f ~bad ~foreign in
      let reads, writes = check_accesses slot_size addr f ~bad in
      Hashtbl.replace direct_reads f.name reads;
      Hashtbl.replace direct_writes f.name writes)
    m.functions;
  let promotable = IS.of_list (List.filter (fun s -> not (Hashtbl.mem bad s)) all_slots) in
  let written = Hashtbl.fold (fun _ w acc -> IS.union w acc) direct_writes IS.empty in
  let may_read = Hashtbl.create 16 and may_write = Hashtbl.create 16 in
  List.iter
    (fun (f : function_) ->
      Hashtbl.replace may_read f.name (IS.inter (Hashtbl.find direct_reads f.name) promotable);
      Hashtbl.replace may_write f.name (IS.inter (Hashtbl.find direct_writes f.name) promotable))
    m.functions;
  close_over_calls m ~may_read ~may_write;
  let stable = IS.diff promotable written in
  { promotable; foreign; slot_size; owner; stable; may_read; may_write }

(* Section: deciding which saves and fills are needed. *)

(* The slots whose v a quad defines. *)
let defined_slots pr q =
  List.filter_map (fun t -> Hashtbl.find_opt pr.slot_of_temp t) (defs q)

(* Where memory already holds v, a save is not needed (a may analysis of "v changed"). *)
let decide_saves (items : items) order preds pr =
  let dirty b state decide =
    List.fold_left
      (fun st item ->
        match item with
        | Save save ->
          if decide then save.needed <- IS.mem save.slot st;
          IS.remove save.slot st
        | Reload _ | Fill _ | Kill _ -> st
        | Plain q -> List.fold_left (fun st s -> IS.add s st) st (defined_slots pr q))
      state (items_of items b)
  in
  ignore (may_fixpoint order preds dirty)

(* Where v holds the variable's value (a must analysis): a fill is needed only
   where it does not.  The facts at the start and end of each block. *)
let decide_fills (items : items) order preds pr ~entry ~full =
  let valid b state decide =
    List.fold_left
      (fun st item ->
        match item with
        | Fill fill ->
          if decide then fill.needed <- not (IS.mem fill.slot st);
          IS.add fill.slot st
        | Kill s -> IS.remove s st
        | Save _ | Reload _ -> st
        | Plain q -> List.fold_left (fun st s -> IS.add s st) st (defined_slots pr q))
      state (items_of items b)
  in
  must_fixpoint order preds ~entry ~full valid

(* [b]'s slots in an insertion-ordered table of slot sets. *)
let add_to_set table b s =
  Ordered_table.replace table b
    (IS.add s (Option.value (Ordered_table.find_opt table b) ~default:IS.empty))

(* Add [make s] at the end of each block of [table], for its slots in order. *)
let append_markers (items : items) table make =
  Ordered_table.iter (fun b slots -> append_items items b (List.map make (IS.elements slots))) table

(* The address of slot [s] (through [base], if any) and a load or store of it. *)
let slot_access p (f : function_) s ~base ~load v =
  let a = new_temp f in
  let width = width_of (size_of p s) in
  [ FrameAddr { dst = a; slot = Some s; base };
    (if load then Load { dst = v; base = a; off = 0L; width }
     else Store { base = a; off = 0L; src = Temp v; width }) ]

(* Section: promotion in the owner. *)

(* Each temp that holds the address of one of [candidates] in [f]'s own frame. *)
let own_addresses (f : function_) candidates =
  let own = Hashtbl.create 16 in
  List.iter
    (fun b ->
      List.iter
        (function
          | FrameAddr { dst; slot = Some s; base = None } when List.mem s candidates ->
            Hashtbl.replace own dst s
          | _ -> ())
        b.body)
    (blocks f);
  own

(* Condition 4: which candidates are assigned before they are read on every
   path (a must analysis).  The slots that are not, which stay in memory, and
   the slots surely assigned at the end of each block. *)
let assigned_before_read p (f : function_) candidates own order preds =
  let full = IS.of_list candidates in
  let dropped = ref IS.empty in
  let assign b state decide =
    let visit st = function
      | Store { base; _ } when Hashtbl.mem own base -> IS.add (Hashtbl.find own base) st
      | Load { base; _ } when decide && Hashtbl.mem own base ->
        let s = Hashtbl.find own base in
        if not (IS.mem s st) then dropped := IS.add s !dropped;
        st
      | Call { fn; _ } when decide ->
        dropped := IS.union !dropped (IS.diff (IS.inter (fst (touches p fn)) full) st);
        st
      | _ -> st
    in
    List.fold_left visit state (block f b).body
  in
  let _, assigned_out = must_fixpoint order preds ~entry:f.entry ~full assign in
  (!dropped, assigned_out)

(* Each block as items: loads and stores of the slots become copies, and a
   call is surrounded by the saves and reloads it may need.  Also, the slots
   each block assigns. *)
let own_items p (f : function_) slots pr addr in_range =
  let items = Hashtbl.create 16 and writes = Hashtbl.create 16 in
  let item q =
    match q with
    | FrameAddr { dst; _ } when Hashtbl.mem addr dst -> []
    | Load { dst; base; _ } when Hashtbl.mem addr base ->
      [ Plain (Copy { dst; src = Temp (temp_of pr (Hashtbl.find addr base)) }) ]
    | Store { base; src; _ } when Hashtbl.mem addr base ->
      let s = Hashtbl.find addr base in
      [ Plain (assign_to p in_range (temp_of pr s) s src) ]
    | Call { fn; _ } -> around_call p slots q fn ~after:(fun s -> Reload s)
    | q -> [ Plain q ]
  in
  let written = function Store { base; _ } -> Hashtbl.find_opt addr base | _ -> None in
  List.iter
    (fun blk ->
      Hashtbl.replace items blk.id (List.concat_map item blk.body);
      Hashtbl.replace writes blk.id (IS.of_list (List.filter_map written blk.body)))
    (blocks f);
  (items, writes)

(* Stores on entry to the loops that call something that may touch a slot but
   do not assign it, at the end of each outside block that jumps in and where
   the slot is surely assigned: the stores before the calls then go. *)
let save_on_loop_entry (f : function_) (items : items) writes slots order preds assigned_out =
  let entry_saves = Ordered_table.create () in
  let saves_in body s =
    List.exists
      (fun x -> List.exists (function Save { slot; _ } -> slot = s | _ -> false) (items_of items x))
      body
  in
  List.iter
    (fun (header, loop) ->
      let body = IS.elements loop in
      let assigns s = List.exists (fun x -> IS.mem s (Hashtbl.find writes x)) body in
      List.iter
        (fun s ->
          if saves_in body s && not (assigns s) then
            List.iter
              (fun q ->
                if (not (IS.mem q loop)) && IS.mem s (Hashtbl.find assigned_out q) then
                  add_to_set entry_saves q s)
              (preds header))
        slots)
    (back_edge_loops f order preds);
  append_markers items entry_saves (fun s -> Save { slot = s; needed = true })

(* The items become quads again: the saves that are needed and the reloads,
   as memory accesses.  The slots still named. *)
let own_items_to_quads p (f : function_) (items : items) pr =
  let named = Hashtbl.create 8 in
  let code = function
    | Save { slot = s; needed = true } ->
      Hashtbl.replace named s ();
      slot_access p f s ~base:None ~load:false (temp_of pr s)
    | Reload s ->
      Hashtbl.replace named s ();
      slot_access p f s ~base:None ~load:true (temp_of pr s)
    | Plain q -> [ q ]
    | Save _ | Fill _ | Kill _ -> []
  in
  List.iter (fun blk -> blk.body <- List.concat_map code (items_of items blk.id)) (blocks f);
  named

(* Promote the promotable slots of [f]'s own frame; returns how many. *)
let rewrite_own (p : t) (f : function_) : int =
  let candidates =
    List.sort compare (List.filter (fun s -> IS.mem s p.promotable) (Ordered_table.keys f.slots))
  in
  if candidates = [] then 0
  else begin
    ignore (Cfg.remove_unreachable f);
    let order = Cfg.reachable f in
    let preds = preds_in f in
    let own = own_addresses f candidates in
    let dropped, assigned_out = assigned_before_read p f candidates own order preds in
    let slots = List.filter (fun s -> not (IS.mem s dropped)) candidates in
    if slots = [] then 0
    else begin
      let pr = new_promoted f slots in
      let addr = Hashtbl.create 16 in
      Hashtbl.iter (fun t s -> if List.mem s slots then Hashtbl.replace addr t s) own;
      let items, writes = own_items p f slots pr addr (in_range_of f) in
      save_on_loop_entry f items writes slots order preds assigned_out;
      decide_saves items order preds pr;
      let named = own_items_to_quads p f items pr in
      Ssa_build.ensure_entry_has_no_preds f;
      let entry = block f f.entry in
      entry.body <-
        List.map (fun s -> Copy { dst = temp_of pr s; src = Imm 0L }) slots @ entry.body;
      let unused s = not (Hashtbl.mem named s || Hashtbl.mem p.foreign s) in
      List.iter (fun s -> if unused s then Ordered_table.remove f.slots s) slots;
      List.length slots
    end
  end

(* Section: promotion in a nested routine, of its parents' slots. *)

(* A [FrameAddr] through a base, as found in a nested routine: the slot (None: the frame
   pointer itself) of the frame the base temp holds.  Built by [frame_keys], read-only. *)
type based_address = { slot : int option; base : temp }

(* The frame each base temp of [f] holds, as the link slots followed from
   [f]'s static link to reach it (the link itself: []). *)
let frame_keys p (f : function_) link ndef =
  let based = Hashtbl.create 16 and bases = Hashtbl.create 16 in
  let note_base = function
    | FrameAddr { dst; slot; base = Some bt } ->
      Hashtbl.replace bases bt ();
      if ndef dst = 1 then Hashtbl.replace based dst { slot; base = bt }
    | Call { link = Some (Temp t); _ } -> Hashtbl.replace bases t ()
    | _ -> ()
  in
  List.iter (fun b -> List.iter note_base b.body) (blocks f);
  let key = Hashtbl.create 16 in
  Hashtbl.replace key link [];
  let follow changed = function
    | Load { dst; base; off = 0L; width = 8 }
      when Hashtbl.mem bases dst && (not (Hashtbl.mem key dst)) && ndef dst = 1
           && Hashtbl.mem based base -> (
      match Hashtbl.find based base with
      | ({ slot = Some ls; base = bt } : based_address)
        when IS.mem ls p.stable && Hashtbl.mem key bt ->
        Hashtbl.replace key dst (Hashtbl.find key bt @ [ ls ]);
        true
      | _ -> changed)
    | _ -> changed
  in
  until_stable (fun () ->
      List.fold_left (fun changed b -> List.fold_left follow changed b.body) false (blocks f));
  key

(* The promotable slots of other routines that [f] can promote, each with the
   key of the frame it is in: every [FrameAddr] of it in [f] has a base with
   one same key, and it is not itself a step of a chain. *)
let outer_slot_keys p (f : function_) key steps =
  let where = Hashtbl.create 16 and mixed = Hashtbl.create 16 in
  let visit = function
    | FrameAddr { slot = Some s; base = Some bt; _ }
      when IS.mem s p.promotable && Hashtbl.find p.owner s <> f.name -> (
      match Hashtbl.find_opt key bt with
      | None -> Hashtbl.replace mixed s ()
      | Some k -> (
        match Hashtbl.find_opt where s with
        | None -> Hashtbl.replace where s k
        | Some k' -> if k' <> k then Hashtbl.replace mixed s ()))
    | _ -> ()
  in
  List.iter (fun b -> List.iter visit b.body) (blocks f);
  let keep s = not (Hashtbl.mem mixed s || IS.mem s steps) in
  Hashtbl.filter_map_inplace (fun s k -> if keep s then Some k else None) where;
  where

(* The frame pointer of every prefix of the given keys, loaded once along the
   static links: a temp for each key, and the quads that go at the entry. *)
let hoist_chains (f : function_) link keys =
  let need = Hashtbl.create 8 in
  let rec add_prefixes prefix = function
    | [] -> ()
    | x :: rest ->
      let prefix = prefix @ [ x ] in
      Hashtbl.replace need prefix ();
      add_prefixes prefix rest
  in
  List.iter (add_prefixes []) keys;
  let by_length a b = compare (List.length a, a) (List.length b, b) in
  let sorted = List.sort by_length (Hashtbl.fold (fun k () acc -> k :: acc) need []) in
  let frame = Hashtbl.create 8 in
  Hashtbl.replace frame [] link;
  let rec split_last = function
    | [ x ] -> ([], x)
    | x :: rest ->
      let prefix, last = split_last rest in
      (x :: prefix, last)
    | [] -> assert false
  in
  let load k =
    let a = new_temp f in
    let h = new_temp f in
    let prefix, last = split_last k in
    Hashtbl.replace frame k h;
    [ FrameAddr { dst = a; slot = Some last; base = Some (Hashtbl.find frame prefix) };
      Load { dst = h; base = a; off = 0L; width = 8 } ]
  in
  let hoist = List.concat_map load sorted in
  (frame, hoist)

(* Each temp that holds the address of a promoted slot through a base. *)
let outer_addresses (f : function_) pr =
  let addr = Hashtbl.create 16 in
  List.iter
    (fun b ->
      List.iter
        (function
          | FrameAddr { dst; slot = Some s; base = Some _ } when Hashtbl.mem pr.temp_of_slot s ->
            Hashtbl.replace addr dst s
          | _ -> ())
        b.body)
    (blocks f);
  addr

(* Each block as items: accesses become copies, with fills before reads, and
   saves and kills around the calls; a chain load becomes a copy of the frame
   hoisted to the entry; a save before each [ret]. *)
let outer_items p (f : function_) slots pr addr chains frame in_range =
  let items = Hashtbl.create 16 in
  let item q =
    match q with
    | FrameAddr { dst; _ } when Hashtbl.mem addr dst -> []
    | Load { dst; base; _ } when Hashtbl.mem addr base ->
      let s = Hashtbl.find addr base in
      [ Fill { slot = s; needed = true }; Plain (Copy { dst; src = Temp (temp_of pr s) }) ]
    | Store { base; src; _ } when Hashtbl.mem addr base ->
      let s = Hashtbl.find addr base in
      [ Plain (assign_to p in_range (temp_of pr s) s src) ]
    | Load { dst; _ } when Hashtbl.mem chains dst ->
      [ Plain (Copy { dst; src = Temp (Hashtbl.find frame (Hashtbl.find chains dst)) }) ]
    | Call { fn; _ } -> around_call p slots q fn ~after:(fun s -> Kill s)
    | q -> [ Plain q ]
  in
  List.iter (fun blk -> Hashtbl.replace items blk.id (List.concat_map item blk.body)) (blocks f);
  let written_in acc blk =
    List.fold_left
      (fun acc q ->
        match q with
        | Store { base; _ } when Hashtbl.mem addr base -> IS.add (Hashtbl.find addr base) acc
        | _ -> acc)
      acc blk.body
  in
  let written = List.fold_left written_in IS.empty (blocks f) in
  let save_written s = if IS.mem s written then Some (Save { slot = s; needed = true }) else None in
  List.iter
    (fun blk ->
      match blk.term with
      | Ret _ -> append_items items blk.id (List.filter_map save_written slots)
      | _ -> ())
    (blocks f);
  items

(* Loads on entry to the loops that use or assign a slot and call nothing
   that may write it, at the end of each outside block that jumps in. *)
let fill_on_loop_entry (f : function_) (items : items) slots pr order preds =
  let entry_fills = Ordered_table.create () in
  List.iter
    (fun (header, loop) ->
      let body = IS.elements loop in
      let any pred = List.exists (fun x -> List.exists pred (items_of items x)) body in
      let uses s = function
        | Fill { slot; _ } -> slot = s
        | Plain q -> List.mem (temp_of pr s) (defs q)
        | _ -> false
      in
      let kills s = function Kill k -> k = s | _ -> false in
      List.iter
        (fun s ->
          if any (uses s) && not (any (kills s)) then
            List.iter
              (fun q -> if not (IS.mem q loop) then add_to_set entry_fills q s)
              (preds header))
        slots)
    (back_edge_loops f order preds);
  append_markers items entry_fills (fun s -> Fill { slot = s; needed = true })

(* Where v stops holding the value along an edge, memory must hold it. *)
let save_where_lost (f : function_) (items : items) order ~in_valid ~out_valid =
  List.iter
    (fun b ->
      let lost_to acc h =
        IS.union acc (IS.diff (Hashtbl.find out_valid b) (Hashtbl.find in_valid h))
      in
      let lost = List.fold_left lost_to IS.empty (successors (block f b).term) in
      let saves = List.map (fun s -> Save { slot = s; needed = true }) (IS.elements lost) in
      append_items items b saves)
    order

(* The items become quads again: the saves and fills that are needed, as
   memory accesses through the hoisted frame pointers. *)
let outer_items_to_quads p (f : function_) (items : items) pr ~base =
  let code = function
    | Save { slot = s; needed = true } ->
      slot_access p f s ~base:(Some (base s)) ~load:false (temp_of pr s)
    | Fill { slot = s; needed = true } ->
      slot_access p f s ~base:(Some (base s)) ~load:true (temp_of pr s)
    | Plain q -> [ q ]
    | Save _ | Fill _ | Kill _ | Reload _ -> []
  in
  List.iter (fun blk -> blk.body <- List.concat_map code (items_of items blk.id)) (blocks f)

(* Rewrite [f] once the slots to promote ([where]) and the chains are known. *)
let promote_outer p (f : function_) link ~chains ~where slots =
  ignore (Cfg.remove_unreachable f);
  Ssa_build.ensure_entry_has_no_preds f;
  let order = Cfg.reachable f in
  let preds = preds_in f in
  let pr = new_promoted f slots in
  let chain_keys = Hashtbl.fold (fun _ k acc -> k :: acc) chains [] in
  let frame, hoist = hoist_chains f link (chain_keys @ List.map (Hashtbl.find where) slots) in
  let base s = Hashtbl.find frame (Hashtbl.find where s) in
  let addr = outer_addresses f pr in
  let items = outer_items p f slots pr addr chains frame (in_range_of f) in
  fill_on_loop_entry f items slots pr order preds;
  let in_valid, out_valid =
    decide_fills items order preds pr ~entry:f.entry ~full:(IS.of_list slots)
  in
  save_where_lost f items order ~in_valid ~out_valid;
  decide_saves items order preds pr;
  outer_items_to_quads p f items pr ~base;
  let entry = block f f.entry in
  entry.body <- hoist @ entry.body;
  List.length slots

(* Promote, in a nested routine [f], the promotable slots of the routines
   around it that [f] names through its static link, and compute the
   static-link chains once, at the entry; returns how many slots. *)
let rewrite_outer (p : t) (f : function_) : int =
  match f.link with
  | None -> 0
  | Some link ->
    let ndef = Tbl.count (def_counts f (f.params @ [ link ])) in
    if ndef link <> 1 then 0
    else begin
      let key = frame_keys p f link ndef in
      let chains = Hashtbl.copy key in
      Hashtbl.filter_map_inplace (fun _ k -> if k <> [] then Some k else None) chains;
      let steps = Hashtbl.fold (fun _ k acc -> IS.union (IS.of_list k) acc) chains IS.empty in
      let where = outer_slot_keys p f key steps in
      let slots = List.sort compare (Hashtbl.fold (fun s _ acc -> s :: acc) where []) in
      if slots = [] && Hashtbl.length chains = 0 then 0
      else promote_outer p f link ~chains ~where slots
    end

(** Promote the promotable slots of [f], its own and its parents'; returns how many. *)
let rewrite (p : t) (f : function_) : int =
  let own = rewrite_own p f in
  let outer = rewrite_outer p f in
  own + outer

(** The whole pass on a module: the number of slots promoted in each routine. *)
let promote (m : module_) : (string * int) list =
  let p = analyse m in
  List.map (fun (f : function_) -> (f.name, rewrite p f)) m.functions
