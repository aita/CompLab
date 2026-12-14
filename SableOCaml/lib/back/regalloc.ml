(* Iterated register coalescing (George and Appel), a port of
   Sable/sable/regalloc.py.

   Python's choices do not depend on how it orders its sets: Simplify takes
   the smallest node (MinSet), Coalesce the smallest move, Freeze the
   smallest node, and SelectSpill the least (priority, node) from a heap of
   lower bounds.  Here the worklists are [Set.Make (Int)]s and the spill
   heap is a [Set] of (priority, node): popping a heap gives the least entry
   whatever the heap's shape, so the same node is chosen.  A priority is the
   pair (made by an earlier spill, cost / degree), compared
   lexicographically, with floats computed as in Python. *)

open Sable_ir
open Assem
module IS = Set.Make (Int)

module PQ = Set.Make (struct
  type t = (bool * float) * int
  let compare = compare
end)

let inf = 1 lsl 60

(** The loop nesting depth of every instruction, from the natural loops of
    the instruction graph: an edge from [k] to a label [h] that goes back to
    the stack of a depth-first walk is a loop only if [h] dominates [k] (a
    rotated loop, doc/21-backopt.md §1, goes back by falling through into its
    header); its body is every instruction that reaches [k] without passing
    [h], plus [h]. *)
let loop_depth (code : instr array) : int array =
  let succ = Liveness.successors code in
  let n = Array.length code in
  let pred = Array.make n [] in
  Array.iteri (fun k ss -> List.iter (fun m -> pred.(m) <- k :: pred.(m)) ss) succ;
  let pred = Array.map List.rev pred in
  let reachable_without h =
    let seen = Hashtbl.create 64 in
    let todo = ref (if n > 0 && h <> 0 then [ 0 ] else []) in
    while !todo <> [] do
      let x = List.hd !todo in
      todo := List.tl !todo;
      if not (Hashtbl.mem seen x || x = h) then begin
        Hashtbl.replace seen x ();
        todo := List.rev_append succ.(x) !todo
      end
    done;
    seen
  in
  (* the edges back to an instruction on the stack of a depth-first walk:
     every back edge is one, whatever the order of the code *)
  let retreating = Hashtbl.create 16 in
  if n > 0 then begin
    let state = Array.make n 0 in
    let succ_a = Array.map Array.of_list succ in
    let stack = ref [ (0, 0) ] in
    state.(0) <- 1;
    while !stack <> [] do
      let x, k = List.hd !stack in
      stack := List.tl !stack;
      if k < Array.length succ_a.(x) then begin
        stack := (x, k + 1) :: !stack;
        let m = succ_a.(x).(k) in
        if state.(m) = 0 then begin state.(m) <- 1; stack := (m, 0) :: !stack end
        else if state.(m) = 1 then Hashtbl.replace retreating (x, m) ()
      end
      else state.(x) <- 2
    done
  end;
  let depth = Array.make n 0 in
  let avoid = Hashtbl.create 16 in
  Array.iteri
    (fun k ss ->
        List.iter
          (fun h ->
            if Hashtbl.mem retreating (k, h) && (match code.(h) with Label _ -> true | _ -> false) then begin
              let av =
                match Hashtbl.find_opt avoid h with
                | Some a -> a
                | None -> let a = reachable_without h in Hashtbl.replace avoid h a; a
              in
              if not (Hashtbl.mem av k) then begin
                let body = Hashtbl.create 64 in
                Hashtbl.replace body h ();
                let todo = ref [ k ] in
                while !todo <> [] do
                  let x = List.hd !todo in
                  todo := List.tl !todo;
                  if not (Hashtbl.mem body x) then begin
                    Hashtbl.replace body x ();
                    todo := List.rev_append pred.(x) !todo
                  end
                done;
                Hashtbl.iter (fun x () -> depth.(x) <- depth.(x) + 1) body
              end
            end)
          ss)
    succ;
  depth

type irc = {
  code : instr array;
  colours : int list;
  k : int;
  no_spill : (int, unit) Hashtbl.t;
  mergeable : int list;
  precolored : (int, unit) Hashtbl.t;
  mutable initial : IS.t;
  mutable simplify_wl : IS.t;
  mutable freeze_wl : IS.t;
  mutable spill_wl : IS.t;
  mutable spill_heap : PQ.t;
  mutable spilled : int list;  (* reversed *)
  mutable coalesced : IS.t;
  mutable colored : IS.t;
  mutable stack : int list;
  mutable on_stack : IS.t;
  mutable coalesced_moves : IS.t;
  mutable constrained_moves : IS.t;
  mutable frozen_moves : IS.t;
  mutable worklist_moves : IS.t;
  mutable active_moves : IS.t;
  adj_set : (int * int, unit) Hashtbl.t;
  adj_list : (int, IS.t) Hashtbl.t;
  degree : (int, int) Hashtbl.t;
  move_list : (int, IS.t) Hashtbl.t;
  mutable moves : (int * int) array;  (* (dst, src) of each move *)
  alias : (int, int) Hashtbl.t;
  color : (int, int) Hashtbl.t;
  cost : (int, float) Hashtbl.t;
}

let create code colours no_spill =
  { code; colours; k = List.length colours; no_spill; mergeable = colours; precolored = Hashtbl.create 32;
    initial = IS.empty; simplify_wl = IS.empty; freeze_wl = IS.empty; spill_wl = IS.empty; spill_heap = PQ.empty;
    spilled = []; coalesced = IS.empty; colored = IS.empty; stack = []; on_stack = IS.empty;
    coalesced_moves = IS.empty; constrained_moves = IS.empty; frozen_moves = IS.empty; worklist_moves = IS.empty;
    active_moves = IS.empty; adj_set = Hashtbl.create 1024; adj_list = Hashtbl.create 256;
    degree = Hashtbl.create 256; move_list = Hashtbl.create 256; moves = [||]; alias = Hashtbl.create 64;
    color = Hashtbl.create 256; cost = Hashtbl.create 256 }

let is_pre g n = Hashtbl.mem g.precolored n
let degree g n = Hashtbl.find g.degree n
let adj_list g n = Hashtbl.find g.adj_list n
let move_list g n = Hashtbl.find g.move_list n

let node g n =
  if not (Hashtbl.mem g.degree n) then begin
    Hashtbl.replace g.adj_list n IS.empty;
    Hashtbl.replace g.move_list n IS.empty;
    if n < 32 then begin
      Hashtbl.replace g.precolored n ();
      Hashtbl.replace g.degree n inf;
      Hashtbl.replace g.color n n
    end else begin
      g.initial <- IS.add n g.initial;
      Hashtbl.replace g.degree n 0;
      Hashtbl.replace g.cost n 0.0
    end
  end

let add_edge g u v =
  if u <> v && not (Hashtbl.mem g.adj_set (u, v)) then begin
    Hashtbl.replace g.adj_set (u, v) ();
    Hashtbl.replace g.adj_set (v, u) ();
    if not (is_pre g u) then begin
      Hashtbl.replace g.adj_list u (IS.add v (adj_list g u));
      Hashtbl.replace g.degree u (degree g u + 1)
    end;
    if not (is_pre g v) then begin
      Hashtbl.replace g.adj_list v (IS.add u (adj_list g v));
      Hashtbl.replace g.degree v (degree g v + 1)
    end
  end

let build g (live_out : IS.t array) =
  let depth = loop_depth g.code in
  Array.iteri
    (fun k i ->
      List.iter
        (fun n ->
          node g n;
          if n >= 32 then Hashtbl.replace g.cost n (Hashtbl.find g.cost n +. (10.0 ** Float.of_int (min depth.(k) 300))))
        (defs i @ uses i))
    g.code;
  let moves = ref [] and nmoves = ref 0 in
  Array.iteri
    (fun k i ->
      let d = defs i in
      let live =
        match i with
        | Move { dst; src; _ } ->
          let ok = List.for_all (fun t -> t >= 32 || List.mem t g.mergeable) [ src; dst ] in
          let m = !nmoves in
          moves := (dst, src) :: !moves;
          incr nmoves;
          if ok && src <> dst then begin
            Hashtbl.replace g.move_list src (IS.add m (move_list g src));
            Hashtbl.replace g.move_list dst (IS.add m (move_list g dst));
            g.worklist_moves <- IS.add m g.worklist_moves
          end;
          IS.remove src live_out.(k)
        | _ -> live_out.(k)
      in
      List.iter (fun x -> IS.iter (fun y -> add_edge g x y) live; List.iter (fun y -> add_edge g x y) d) d)
    g.code;
  g.moves <- Array.of_list (List.rev !moves)

let adjacent g n = IS.diff (IS.diff (adj_list g n) g.on_stack) g.coalesced
let node_moves g n = IS.inter (move_list g n) (IS.union g.active_moves g.worklist_moves)
let move_related g n = not (IS.is_empty (node_moves g n))

(* Spill the cheapest per edge removed; a temp made by an earlier spill only
   last (compared first). *)
let priority g n = (Hashtbl.mem g.no_spill n, Hashtbl.find g.cost n /. Float.of_int (max (degree g n) 1))

let to_spill_wl g n =
  g.spill_wl <- IS.add n g.spill_wl;
  g.spill_heap <- PQ.add (priority g n, n) g.spill_heap

let make_worklist g =
  IS.iter
    (fun n ->
      if degree g n >= g.k then to_spill_wl g n
      else if move_related g n then g.freeze_wl <- IS.add n g.freeze_wl
      else g.simplify_wl <- IS.add n g.simplify_wl)
    g.initial;
  g.initial <- IS.empty

let enable_moves g nodes =
  IS.iter
    (fun n ->
      IS.iter
        (fun m ->
          if IS.mem m g.active_moves then begin
            g.active_moves <- IS.remove m g.active_moves;
            g.worklist_moves <- IS.add m g.worklist_moves
          end)
        (node_moves g n))
    nodes

let decrement_degree g m =
  if not (is_pre g m) then begin
    let d = degree g m in
    Hashtbl.replace g.degree m (d - 1);
    if d = g.k then begin
      enable_moves g (IS.add m (adjacent g m));
      g.spill_wl <- IS.remove m g.spill_wl;
      if move_related g m then g.freeze_wl <- IS.add m g.freeze_wl
      else g.simplify_wl <- IS.add m g.simplify_wl
    end
  end

let simplify g =
  let n = IS.min_elt g.simplify_wl in
  g.simplify_wl <- IS.remove n g.simplify_wl;
  g.stack <- n :: g.stack;
  g.on_stack <- IS.add n g.on_stack;
  IS.iter (decrement_degree g) (adjacent g n)

let rec get_alias g n = if IS.mem n g.coalesced then get_alias g (Hashtbl.find g.alias n) else n

let add_worklist g u =
  if (not (is_pre g u)) && (not (move_related g u)) && degree g u < g.k then begin
    g.freeze_wl <- IS.remove u g.freeze_wl;
    g.simplify_wl <- IS.add u g.simplify_wl
  end

let ok g t r = degree g t < g.k || is_pre g t || Hashtbl.mem g.adj_set (t, r)
let conservative g nodes = IS.fold (fun n c -> if degree g n >= g.k then c + 1 else c) nodes 0 < g.k

let combine g u v =
  if IS.mem v g.freeze_wl then g.freeze_wl <- IS.remove v g.freeze_wl else g.spill_wl <- IS.remove v g.spill_wl;
  g.coalesced <- IS.add v g.coalesced;
  Hashtbl.replace g.alias v u;
  Hashtbl.replace g.move_list u (IS.union (move_list g u) (move_list g v));
  enable_moves g (IS.singleton v);
  let c x = Option.value ~default:0.0 (Hashtbl.find_opt g.cost x) in
  Hashtbl.replace g.cost u (c u +. c v);
  if Hashtbl.mem g.no_spill v then Hashtbl.replace g.no_spill u ();
  IS.iter (fun t -> add_edge g t u; decrement_degree g t) (adjacent g v);
  if IS.mem u g.spill_wl then g.spill_heap <- PQ.add (priority g u, u) g.spill_heap;
  if (not (is_pre g u)) && degree g u >= g.k && IS.mem u g.freeze_wl then begin
    g.freeze_wl <- IS.remove u g.freeze_wl;
    to_spill_wl g u
  end

let coalesce g =
  let m = IS.min_elt g.worklist_moves in
  g.worklist_moves <- IS.remove m g.worklist_moves;
  let dst, src = g.moves.(m) in
  let x = get_alias g dst and y = get_alias g src in
  let u, v = if is_pre g y then (y, x) else (x, y) in
  if u = v then begin
    g.coalesced_moves <- IS.add m g.coalesced_moves;
    add_worklist g u
  end else if is_pre g v || Hashtbl.mem g.adj_set (u, v) then begin
    g.constrained_moves <- IS.add m g.constrained_moves;
    add_worklist g u;
    add_worklist g v
  end else if (is_pre g u && IS.for_all (fun t -> ok g t u) (adjacent g v))
          || ((not (is_pre g u)) && conservative g (IS.union (adjacent g u) (adjacent g v))) then begin
    g.coalesced_moves <- IS.add m g.coalesced_moves;
    combine g u v;
    add_worklist g u
  end else g.active_moves <- IS.add m g.active_moves

let freeze_moves g u =
  IS.iter
    (fun m ->
      let x, y = g.moves.(m) in
      let v = if get_alias g y = get_alias g u then get_alias g x else get_alias g y in
      g.active_moves <- IS.remove m g.active_moves;
      g.frozen_moves <- IS.add m g.frozen_moves;
      if (not (is_pre g v)) && IS.is_empty (node_moves g v) && degree g v < g.k then begin
        g.freeze_wl <- IS.remove v g.freeze_wl;
        g.simplify_wl <- IS.add v g.simplify_wl
      end)
    (node_moves g u)

let freeze g =
  let u = IS.min_elt g.freeze_wl in
  g.freeze_wl <- IS.remove u g.freeze_wl;
  g.simplify_wl <- IS.add u g.simplify_wl;
  freeze_moves g u

let select_spill g =
  let rec pick () =
    let ((p, m) as e) = PQ.min_elt g.spill_heap in
    g.spill_heap <- PQ.remove e g.spill_heap;
    if not (IS.mem m g.spill_wl) then pick ()
    else
      let q = priority g m in
      if q = p then m
      else begin
        g.spill_heap <- PQ.add (q, m) g.spill_heap;
        pick ()
      end
  in
  let m = pick () in
  g.spill_wl <- IS.remove m g.spill_wl;
  g.simplify_wl <- IS.add m g.simplify_wl;
  freeze_moves g m

let assign_colors g =
  while g.stack <> [] do
    let n = List.hd g.stack in
    g.stack <- List.tl g.stack;
    g.on_stack <- IS.remove n g.on_stack;
    let ok = ref g.colours in
    IS.iter
      (fun w ->
        let a = get_alias g w in
        if IS.mem a g.colored || is_pre g a then begin
          let c = Hashtbl.find g.color a in
          ok := List.filter (fun x -> x <> c) !ok
        end)
      (adj_list g n);
    match !ok with
    | [] -> g.spilled <- n :: g.spilled
    | c :: _ ->
      g.colored <- IS.add n g.colored;
      Hashtbl.replace g.color n c
  done;
  IS.iter
    (fun n ->
      let a = get_alias g n in
      match Hashtbl.find_opt g.color a with Some c -> Hashtbl.replace g.color n c | None -> ())
    g.coalesced

let run g =
  build g (Liveness.liveness g.code);
  make_worklist g;
  while not (IS.is_empty g.simplify_wl && IS.is_empty g.worklist_moves && IS.is_empty g.freeze_wl
             && IS.is_empty g.spill_wl) do
    if not (IS.is_empty g.simplify_wl) then simplify g
    else if not (IS.is_empty g.worklist_moves) then coalesce g
    else if not (IS.is_empty g.freeze_wl) then freeze g
    else select_spill g
  done;
  assign_colors g

let rewrite (tg : Target.t) (f : Quad.function_) (code : instr list) (spilled : int list) (fresh : (int, unit) Hashtbl.t) =
  let slot = Hashtbl.create 16 in
  List.iter (fun t -> if not (Hashtbl.mem slot t) then Hashtbl.replace slot t (Naive.new_spill_slot f)) spilled;
  let out = ref [] in
  let push i = out := i :: !out in
  List.iter
    (fun i ->
      match i with
      | Label _ -> push i
      | _ ->
        let ren = Hashtbl.create 4 in
        let nw t =
          match Hashtbl.find_opt ren t with
          | Some r -> r
          | None ->
            let r = Quad.new_temp f in
            Hashtbl.replace ren t r;
            Hashtbl.replace fresh r ();
            r
        in
        let src = List.map (fun t -> if Hashtbl.mem slot t then nw t else t) (uses i) in
        List.iter
          (fun t ->
            if Hashtbl.mem slot t then
              push (tg.spill_load (Hashtbl.find ren t) (Hashtbl.find slot t)))
          (uses i);
        let dst = List.map (fun t -> if Hashtbl.mem slot t then nw t else t) (defs i) in
        (match i with
         | Move m -> push (Move { m with dst = List.hd dst; src = List.hd src })
         | Oper o -> push (Oper { o with dst; src })
         | Label _ -> ());
        List.iter
          (fun t ->
            if Hashtbl.mem slot t then
              push (tg.spill_store (Hashtbl.find ren t) (Hashtbl.find slot t)))
          (defs i))
    code;
  List.rev !out

type result = {
  code : instr list;
  colour : (int, int) Hashtbl.t;  (** virtual temp -> machine register *)
  rounds : int;
  spilled : int list;
  coalesced : int;
}

(** Colour [code] with [k] registers of [target] (RISC-V by default). *)
let allocate ?(target = Riscv64.target) (f : Quad.function_) (code : instr list) (k : int) : result =
  let colours = Target.colours target k in
  let fresh = Hashtbl.create 16 in
  let rec go code rounds spilled_all =
    let g = create (Array.of_list code) colours (Hashtbl.copy fresh) in
    run g;
    if g.spilled = [] then begin
      let colour = Hashtbl.create 256 in
      Hashtbl.iter (fun t c -> if t >= 32 then Hashtbl.replace colour t c) g.color;
      { code; colour; rounds; spilled = spilled_all; coalesced = IS.cardinal g.coalesced_moves }
    end else begin
      if rounds > 20 then failwith (f.Quad.name ^ ": register allocation does not converge");
      let sp = List.rev g.spilled in
      go (rewrite target f code sp fresh) (rounds + 1) (spilled_all @ sp)
    end
  in
  go code 1 []
