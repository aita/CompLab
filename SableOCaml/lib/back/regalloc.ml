(* Iterated register coalescing: the graph-colouring register allocator.

   Python counterpart: Sable/sable/regalloc/ (irc.py).  Book: Sable/doc/08-regalloc.md.
   Algorithm: George and Appel, "Iterated Register Coalescing" (TOPLAS 1996);
   Appel, Modern Compiler Implementation, ch. 11.

     Build -> MakeWorklist -> repeat { Simplify | Coalesce | Freeze | SelectSpill }
           -> AssignColors -> (actual spills?) RewriteProgram and start again

   Entry point: [allocate].  The sections below follow the algorithm:
   loop depth (for spill costs), the graph, Build, the four steps of the main
   loop, AssignColors, the spill code, and the driver.

   Determinism: Python's choices do not depend on how it orders its sets:
   Simplify takes the smallest node, Coalesce the smallest move, Freeze the
   smallest node, and SelectSpill the least (priority, node) from a heap of
   lower bounds.  Here the worklists are [Set.Make (Int)]s and the spill heap
   is a [Set] of (priority, node): popping a heap gives the least entry
   whatever the heap's shape, so the same node is chosen.

   Advanced, -O only ([tuned]; doc/08-regalloc.md §6, §9, §12, §13):
   loops that recurse on every iteration add no depth, rematerialisation of
   constants and addresses, biased colouring, the save of a callee-saved
   register weighed against spilling its users, and reals split around calls
   on x86-64 ([split_around_calls]). *)

open Sable_ir
open Assem
module IS = Set.Make (Int)

(* The spill heap: (priority, node).  A priority is (made by an earlier spill,
   cost / degree), compared lexicographically. *)
module PQ = Set.Make (struct
  type t = (bool * float) * int
  let compare = compare
end)

(* The degree of a machine register: larger than any K, so it is never simplified. *)
let infinite_degree = 1 lsl 60

(* Loop depths above this would make 10 ** depth overflow a float. *)
let max_weighted_depth = 300

(** The weight of a use or a definition at loop depth [d]: 10 to the depth (Chaitin). *)
let depth_weight d = 10.0 ** Float.of_int (min d max_weighted_depth)

let count_in tbl k = Option.value ~default:0 (Hashtbl.find_opt tbl k)
let incr_in tbl k = Hashtbl.replace tbl k (1 + count_in tbl k)
let add_in tbl k w = Hashtbl.replace tbl k (Option.value ~default:0.0 (Hashtbl.find_opt tbl k) +. w)

(* Loop depth *)

(* Python's str.split(): the words between runs of white space *)
let words s =
  String.split_on_char ' ' (String.map (function '\n' | '\t' | '\r' -> ' ' | c -> c) s)
  |> List.filter (fun w -> w <> "")

(** Whether [i] is a call of the routine [me] (jal, call or bl, as the selectors write it). *)
let calls_itself (i : instr) (me : string option) =
  match (i, me) with
  | Oper { asm; jumps = None; _ }, Some me -> (
    match words asm with [ c; f ] -> (c = "jal" || c = "call" || c = "bl") && f = me | _ -> false)
  | _ -> false

(** The edges of a depth-first walk from instruction 0 that go back to an
    instruction still on the walk's stack. *)
let retreating_edges (succ : int list array) : (int * int, unit) Hashtbl.t =
  let retreating = Hashtbl.create 16 in
  let n = Array.length succ in
  if n > 0 then begin
    let unseen = 0 and on_stack = 1 and done_ = 2 in
    let state = Array.make n unseen in
    let succ = Array.map Array.of_list succ in
    (* the stack holds (node, index of the next successor to visit) *)
    let rec dfs = function
      | [] -> ()
      | (x, k) :: rest when k < Array.length succ.(x) ->
        let m = succ.(x).(k) in
        let rest = (x, k + 1) :: rest in
        if state.(m) = unseen then begin
          state.(m) <- on_stack;
          dfs ((m, 0) :: rest)
        end else begin
          if state.(m) = on_stack then Hashtbl.replace retreating (x, m) ();
          dfs rest
        end
      | (x, _) :: rest ->
        state.(x) <- done_;
        dfs rest
    in
    state.(0) <- on_stack;
    dfs [ (0, 0) ]
  end;
  retreating

(** The instructions reached from the entry on paths that avoid [h]. *)
let reachable_without (succ : int list array) h : (int, unit) Hashtbl.t =
  let seen = Hashtbl.create 64 in
  let rec walk = function
    | [] -> ()
    | x :: rest when Hashtbl.mem seen x || x = h -> walk rest
    | x :: rest ->
      Hashtbl.replace seen x ();
      walk (List.rev_append succ.(x) rest)
  in
  walk (if Array.length succ > 0 && h <> 0 then [ 0 ] else []);
  seen

(** The natural loop of the back edge [k] -> [h]: [h] and everything that
    reaches [k] without passing [h]. *)
let loop_body (pred : int list array) h k : IS.t =
  let rec go body = function
    | [] -> body
    | x :: rest when IS.mem x body -> go body rest
    | x :: rest -> go (IS.add x body) (List.rev_append pred.(x) rest)
  in
  go (IS.singleton h) [ k ]

(** Whether [k] is reached from [h] inside [body] without passing [avoid]. *)
let reaches (succ : int list array) h k (body : IS.t) avoid =
  let seen = Hashtbl.create 16 in
  let rec go = function
    | [] -> false
    | x :: rest when Hashtbl.mem seen x || x = avoid || not (IS.mem x body) -> go rest
    | x :: _ when x = k -> true
    | x :: rest ->
      Hashtbl.replace seen x ();
      go (List.rev_append succ.(x) rest)
  in
  go [ h ]

(** The loop nesting depth of every instruction, from the natural loops of
    the instruction graph (Appel §18.1).

    An edge from [k] to a label [h] is a loop's back edge only if [h]
    dominates [k].  The candidates are the retreating edges of a depth-first
    walk: every back edge is one, whatever the order of the code (a rotated
    loop, doc/21-backopt.md §1, goes back by falling through into its header).

    With [recursion] (-O), a loop whose every iteration calls the routine
    itself adds no depth: it goes round about once per invocation
    (doc/08-regalloc.md §9). *)
let loop_depth ?(recursion = false) (code : instr array) : int array =
  let succ = Liveness.successors code in
  let n = Array.length code in
  let pred = Array.make n [] in
  Array.iteri (fun k ss -> List.iter (fun m -> pred.(m) <- k :: pred.(m)) ss) succ;
  let pred = Array.map List.rev pred in
  let retreating = retreating_edges succ in
  let me =
    if recursion && n > 0 then
      (match code.(0) with Label { label; _ } -> Some label | _ -> None)
    else None
  in

  let depth = Array.make n 0 in
  let outside = Hashtbl.create 16 (* header -> what the entry reaches without it *) in
  let outside_of h =
    match Hashtbl.find_opt outside h with
    | Some a -> a
    | None ->
      let a = reachable_without succ h in
      Hashtbl.replace outside h a;
      a
  in
  let is_label h = match code.(h) with Label _ -> true | _ -> false in
  let back_edge k h =
    if Hashtbl.mem retreating (k, h) && is_label h && not (Hashtbl.mem (outside_of h) k) then begin
      let body = loop_body pred h k in
      let once_per_invocation =
        IS.exists (fun c -> calls_itself code.(c) me && not (reaches succ h k body c)) body
      in
      if not once_per_invocation then IS.iter (fun x -> depth.(x) <- depth.(x) + 1) body
    end
  in
  Array.iteri (fun k ss -> List.iter (back_edge k) ss) succ;
  depth

(* The interference graph and the worklists of one round, for one register class *)

(* The worklists of Simplify, Freeze and SelectSpill (Appel's simplifyWorklist...). *)
type worklists = {
  mutable simplify : IS.t;  (** low-degree nodes not move-related *)
  mutable freeze : IS.t;  (** low-degree nodes that are move-related *)
  mutable spill : IS.t;  (** high-degree nodes *)
  mutable heap : PQ.t;  (** the same nodes, by spill priority (the least is chosen) *)
}

(* Where every node is in the algorithm (Appel's initial, coalescedNodes...). *)
type node_sets = {
  mutable initial : IS.t;  (** the virtual temps, before MakeWorklist *)
  mutable coalesced : IS.t;  (** merged into another node: see [alias] *)
  mutable colored : IS.t;
  mutable stack : int list;  (** the nodes simplify removed, the last one first *)
  mutable on_stack : IS.t;  (** the same, as a set *)
  mutable spilled : int list;  (** the nodes AssignColors found no colour for, reversed *)
}

(* The moves (indices into [all]) by their state, and the moves of every node. *)
type move_sets = {
  mutable all : (int * int) array;  (** (dst, src) of each move of the code *)
  of_node : (int, IS.t) Hashtbl.t;  (** node -> the moves it takes part in *)
  mutable coalesced : IS.t;
  mutable constrained : IS.t;
  mutable frozen : IS.t;
  mutable worklist : IS.t;  (** the moves that may still be coalesced *)
  mutable active : IS.t;  (** the moves not yet ready to be coalesced *)
}

(* The state of one graph: built by [create] for the code of one round and one
   register class, then filled in and mutated by [build] and the steps of [run]. *)
type irc = {
  code : instr array;
  k : int;  (** the number of colours *)
  no_spill : (int, unit) Hashtbl.t;  (** temps made by an earlier round's spill code *)
  mergeable : int list;  (** the registers a move may be coalesced with *)
  precolored : (int, unit) Hashtbl.t;  (** the machine registers that occur in the code *)
  wl : worklists;
  nodes : node_sets;
  moves : move_sets;
  adj_set : (int * int, unit) Hashtbl.t;  (** the edges, both ways *)
  adj_list : (int, IS.t) Hashtbl.t;  (** node -> its neighbours *)
  degree : (int, int) Hashtbl.t;
  alias : (int, int) Hashtbl.t;  (** coalesced node -> the node it was merged into *)
  color : (int, int) Hashtbl.t;  (** node -> its register *)
  cost : (int, float) Hashtbl.t;  (** node -> the weighted number of its uses and definitions *)
  tuned : bool;  (** -O *)
  saves : (int * int) list;
      (* callee-saved register -> the temp that keeps it, in the code's order *)
  order : int list;  (** the colours in the order AssignColors tries them *)
  remat : (int, int) Hashtbl.t;
      (* -O: temps that can be computed again at each use -> how many instructions that
         takes (doc/08-regalloc.md §12) *)
  mutable cheap : IS.t;  (** those for which that costs no more than a slot *)
  member : IS.t option;
      (* several register classes (doc/23-real.md §5): this graph has only these temps
         (None: all of them) *)
  phys : int;  (** the temps below it are registers *)
}

(** A fresh graph.  [opened] are the callee-saved registers an earlier round's
    spill already saves: they cost no more, so they are tried before the
    registers still unsaved but after the ones that need no save. *)
let create ?(tuned = false) ?(saves = []) ?(opened = []) ?(remat = Hashtbl.create 1) ?member
    ?(phys = 32) code colours no_spill =
  let saved r = List.mem_assoc r saves in
  let order =
    List.filter (fun c -> (not (saved c)) && not (List.mem c opened)) colours
    @ List.filter (fun c -> List.mem c opened) colours
    @ List.filter (fun c -> saved c && not (List.mem c opened)) colours
  in
  { tuned; saves; order; remat; cheap = IS.empty; member; phys;
    code; k = List.length colours; no_spill; mergeable = colours; precolored = Hashtbl.create 32;
    wl = { simplify = IS.empty; freeze = IS.empty; spill = IS.empty; heap = PQ.empty };
    nodes =
      { initial = IS.empty; coalesced = IS.empty; colored = IS.empty; stack = [];
        on_stack = IS.empty; spilled = [] };
    moves =
      { all = [||]; of_node = Hashtbl.create 256; coalesced = IS.empty; constrained = IS.empty;
        frozen = IS.empty; worklist = IS.empty; active = IS.empty };
    adj_set = Hashtbl.create 1024; adj_list = Hashtbl.create 256; degree = Hashtbl.create 256;
    alias = Hashtbl.create 64; color = Hashtbl.create 256; cost = Hashtbl.create 256 }

let is_pre g n = Hashtbl.mem g.precolored n
let degree g n = Hashtbl.find g.degree n
let adj_list g n = Hashtbl.find g.adj_list n
let move_list g n = Hashtbl.find g.moves.of_node n
let in_class g n = match g.member with None -> true | Some m -> IS.mem n m

(* Build *)

let node g n =
  if not (Hashtbl.mem g.degree n) then begin
    Hashtbl.replace g.adj_list n IS.empty;
    Hashtbl.replace g.moves.of_node n IS.empty;
    if n < g.phys then begin
      Hashtbl.replace g.precolored n ();
      Hashtbl.replace g.degree n infinite_degree;
      Hashtbl.replace g.color n n
    end else begin
      g.nodes.initial <- IS.add n g.nodes.initial;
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

(** -O: a temp that is cheaper to compute again at each use than to spill
    gets that lower cost, and goes into [cheap] (§12).  [used]: weighted uses
    of each rematerialisable temp; [count]: uses of every temp; [made]: the
    definition of each rematerialisable temp, weighted. *)
let cost_rematerialisation g used count made =
  (* What goes with n's definition: the instruction, and for a move from a temp
     used nowhere else, what goes with that temp's (dead_defs).  Along a chain of
     moves w1 +. (w2 +. (... +. w *. size)), summed from the far end. *)
  let saved n =
    let rec chain n ws =
      match Hashtbl.find made n with
      | Move { src; _ }, w ->
        if Hashtbl.find count src = 1 then chain src (w :: ws) else (0.0, w :: ws)
      | _, w -> (w *. Float.of_int (Hashtbl.find g.remat n), ws)
    in
    let total, ws = chain n [] in
    List.fold_left (fun acc w -> w +. acc) total ws
  in
  (* Spilled, a temp in remat costs its instruction before each use, no store, and
     its definition goes: when that is no more than a store and the loads, that is
     its cost. *)
  Hashtbl.iter
    (fun n size ->
      if in_class g n then begin
        let uses = Option.value ~default:0.0 (Hashtbl.find_opt used n) in
        let x = (uses *. Float.of_int size) -. saved n in
        let again = if 0.0 > x then 0.0 else x (* Python's max(x, 0.0) *) in
        if again <= Hashtbl.find g.cost n then begin
          Hashtbl.replace g.cost n again;
          g.cheap <- IS.add n g.cheap
        end
      end)
    g.remat

(** Every temp of this class becomes a node; a virtual temp's spill cost is
    its uses and definitions, each weighted by 10 to its loop depth. *)
let add_nodes_and_costs g (depth : int array) =
  let used = Hashtbl.create 16 and count = Hashtbl.create 256 and made = Hashtbl.create 16 in
  Array.iteri
    (fun k i ->
      let w = depth_weight depth.(k) in
      List.iter
        (fun n ->
          if in_class g n then begin
            node g n;
            if n >= g.phys then add_in g.cost n w
          end)
        (defs i @ uses i);
      List.iter
        (fun n ->
          incr_in count n;
          if Hashtbl.mem g.remat n then add_in used n w)
        (uses i);
      List.iter (fun n -> if Hashtbl.mem g.remat n then Hashtbl.replace made n (i, w)) (defs i))
    g.code;
  cost_rematerialisation g used count made

(** The edges by Appel's rule (a definition interferes with everything live
    out of it, but a move's destination not with its source), and the moves
    that may be coalesced, numbered in the order of the code. *)
let add_interference g (live_out : IS.t array) =
  let moves = ref [] and nmoves = ref 0 in
  Array.iteri
    (fun k i ->
      match i with
      | Move { dst; _ } when not (in_class g dst) -> ()
      | _ ->
        let d = List.filter (in_class g) (defs i) in
        let live = match g.member with None -> live_out.(k) | Some m -> IS.inter live_out.(k) m in
        let live =
          match i with
          | Move { dst; src; _ } ->
            let mergeable =
              List.for_all (fun t -> t >= g.phys || List.mem t g.mergeable) [ src; dst ]
            in
            let m = !nmoves in
            if mergeable && src <> dst then begin
              Hashtbl.replace g.moves.of_node src (IS.add m (move_list g src));
              Hashtbl.replace g.moves.of_node dst (IS.add m (move_list g dst));
              g.moves.worklist <- IS.add m g.moves.worklist
            end;
            incr nmoves;
            moves := (dst, src) :: !moves;
            IS.remove src live
          | _ -> live
        in
        List.iter (fun x -> IS.iter (add_edge g x) live; List.iter (add_edge g x) d) d)
    g.code;
  g.moves.all <- Array.of_list (List.rev !moves)

(** Build: the nodes, their spill costs, the interference edges and the moves. *)
let build ?depth g (live_out : IS.t array) =
  let depth = match depth with Some d -> d | None -> loop_depth ~recursion:g.tuned g.code in
  add_nodes_and_costs g depth;
  add_interference g live_out

(* The worklists *)

(** n's neighbours that are still in the graph. *)
let adjacent g n = IS.diff (IS.diff (adj_list g n) g.nodes.on_stack) g.nodes.coalesced

let node_moves g n = IS.inter (move_list g n) (IS.union g.moves.active g.moves.worklist)
let move_related g n = not (IS.is_empty (node_moves g n))

(** Spill the cheapest per edge removed; a temp made by an earlier spill only
    last (compared first). *)
let priority g n =
  (Hashtbl.mem g.no_spill n, Hashtbl.find g.cost n /. Float.of_int (max (degree g n) 1))

let to_spill_wl g n =
  g.wl.spill <- IS.add n g.wl.spill;
  g.wl.heap <- PQ.add (priority g n, n) g.wl.heap

let make_worklist g =
  IS.iter
    (fun n ->
      if degree g n >= g.k then to_spill_wl g n
      else if move_related g n then g.wl.freeze <- IS.add n g.wl.freeze
      else g.wl.simplify <- IS.add n g.wl.simplify)
    g.nodes.initial;
  g.nodes.initial <- IS.empty

let enable_moves g nodes =
  IS.iter
    (fun n ->
      IS.iter
        (fun m ->
          if IS.mem m g.moves.active then begin
            g.moves.active <- IS.remove m g.moves.active;
            g.moves.worklist <- IS.add m g.moves.worklist
          end)
        (node_moves g n))
    nodes

let decrement_degree g m =
  if not (is_pre g m) then begin
    let d = degree g m in
    Hashtbl.replace g.degree m (d - 1);
    if d = g.k then begin
      enable_moves g (IS.add m (adjacent g m));
      g.wl.spill <- IS.remove m g.wl.spill;
      if move_related g m then g.wl.freeze <- IS.add m g.wl.freeze
      else g.wl.simplify <- IS.add m g.wl.simplify
    end
  end

(* Simplify *)

(** Remove the smallest node of insignificant degree and push it on the stack. *)
let simplify g =
  let n = IS.min_elt g.wl.simplify in
  g.wl.simplify <- IS.remove n g.wl.simplify;
  g.nodes.stack <- n :: g.nodes.stack;
  g.nodes.on_stack <- IS.add n g.nodes.on_stack;
  IS.iter (decrement_degree g) (adjacent g n)

(* Coalesce *)

let rec get_alias g n =
  if IS.mem n g.nodes.coalesced then get_alias g (Hashtbl.find g.alias n) else n

let add_worklist g u =
  if (not (is_pre g u)) && (not (move_related g u)) && degree g u < g.k then begin
    g.wl.freeze <- IS.remove u g.wl.freeze;
    g.wl.simplify <- IS.add u g.wl.simplify
  end

(** George's test for one neighbour [t] of the virtual end, [r] the register. *)
let ok g t r = degree g t < g.k || is_pre g t || Hashtbl.mem g.adj_set (t, r)

(** Briggs's test: fewer than K nodes of significant degree. *)
let conservative g nodes = IS.fold (fun n c -> if degree g n >= g.k then c + 1 else c) nodes 0 < g.k

(** George's test when [u] is a register, Briggs's when both are virtual. *)
let can_merge g u v =
  if is_pre g u then IS.for_all (fun t -> ok g t u) (adjacent g v)
  else conservative g (IS.union (adjacent g u) (adjacent g v))

(** Merge [v] into [u]: v's edges, moves and cost become u's. *)
let combine g u v =
  if IS.mem v g.wl.freeze then g.wl.freeze <- IS.remove v g.wl.freeze
  else g.wl.spill <- IS.remove v g.wl.spill;
  g.nodes.coalesced <- IS.add v g.nodes.coalesced;
  Hashtbl.replace g.alias v u;
  Hashtbl.replace g.moves.of_node u (IS.union (move_list g u) (move_list g v));
  enable_moves g (IS.singleton v);
  let c x = Option.value ~default:0.0 (Hashtbl.find_opt g.cost x) in
  Hashtbl.replace g.cost u (c u +. c v);
  if Hashtbl.mem g.no_spill v then Hashtbl.replace g.no_spill u ();
  IS.iter
    (fun t ->
      add_edge g t u;
      decrement_degree g t)
    (adjacent g v);
  (* u's degree may have grown *)
  if IS.mem u g.wl.spill then g.wl.heap <- PQ.add (priority g u, u) g.wl.heap;
  if (not (is_pre g u)) && degree g u >= g.k && IS.mem u g.wl.freeze then begin
    g.wl.freeze <- IS.remove u g.wl.freeze;
    to_spill_wl g u
  end

(** Try the smallest move of the worklist: merge its ends, give it up as
    constrained, or set it aside until a degree falls. *)
let coalesce g =
  let m = IS.min_elt g.moves.worklist in
  g.moves.worklist <- IS.remove m g.moves.worklist;
  let dst, src = g.moves.all.(m) in
  let x = get_alias g dst and y = get_alias g src in
  let u, v = if is_pre g y then (y, x) else (x, y) (* a register end is u *) in
  if u = v then begin
    g.moves.coalesced <- IS.add m g.moves.coalesced;
    add_worklist g u
  end else if is_pre g v || Hashtbl.mem g.adj_set (u, v) then begin
    g.moves.constrained <- IS.add m g.moves.constrained;
    add_worklist g u;
    add_worklist g v
  end else if can_merge g u v then begin
    g.moves.coalesced <- IS.add m g.moves.coalesced;
    combine g u v;
    add_worklist g u
  end else g.moves.active <- IS.add m g.moves.active

(* Freeze *)

let freeze_moves g u =
  IS.iter
    (fun m ->
      let x, y = g.moves.all.(m) in
      let v = if get_alias g y = get_alias g u then get_alias g x else get_alias g y in
      g.moves.active <- IS.remove m g.moves.active;
      g.moves.frozen <- IS.add m g.moves.frozen;
      if (not (is_pre g v)) && IS.is_empty (node_moves g v) && degree g v < g.k then begin
        g.wl.freeze <- IS.remove v g.wl.freeze;
        g.wl.simplify <- IS.add v g.wl.simplify
      end)
    (node_moves g u)

(** Give up the moves of the smallest low-degree move-related node. *)
let freeze g =
  let u = IS.min_elt g.wl.freeze in
  g.wl.freeze <- IS.remove u g.wl.freeze;
  g.wl.simplify <- IS.add u g.wl.simplify;
  freeze_moves g u

(* SelectSpill *)

(** Pick the potential spill of least priority.  The heap holds lower bounds
    (a degree only falls), so an entry whose priority has changed is pushed
    back with its current one. *)
let select_spill g =
  let rec pick () =
    let ((p, m) as e) = PQ.min_elt g.wl.heap in
    g.wl.heap <- PQ.remove e g.wl.heap;
    if not (IS.mem m g.wl.spill) then pick ()
    else
      let q = priority g m in
      if q = p then m
      else begin
        g.wl.heap <- PQ.add (q, m) g.wl.heap;
        pick ()
      end
  in
  let m = pick () in
  g.wl.spill <- IS.remove m g.wl.spill;
  g.wl.simplify <- IS.add m g.wl.simplify;
  freeze_moves g m

(* AssignColors *)

(** (advanced: -O only; doc/08-regalloc.md §12) A colour that makes one of n's
    moves (those not coalesced) go: the colour of the other end, when that is
    coloured; else one of the colours of the other ends of that end's moves.
    Never a callee-saved register that would have to be saved; without any,
    the first colour [c0]. *)
let biased g n ok c0 =
  let usable c = List.mem c ok && not (List.mem_assoc c g.saves) in
  let coloured a = IS.mem a g.nodes.colored || is_pre g a in
  let ends m = let d, s = g.moves.all.(m) in [ d; s ] in
  let exception Found of int in
  try
    (* the uncoloured other ends, in the order first met *)
    let later =
      IS.fold
        (fun m later ->
          List.fold_left
            (fun later x ->
              let a = get_alias g x in
              if a = n then later
              else if coloured a then begin
                let c = Hashtbl.find g.color a in
                if usable c then raise (Found c);
                later
              end
              else if List.mem a later then later
              else later @ [ a ])
            later (ends m))
        (move_list g n) []
    in
    List.iter
      (fun a ->
        IS.iter
          (fun m ->
            List.iter
              (fun x ->
                let b = get_alias g x in
                if b <> a && b <> n && coloured b then begin
                  let c = Hashtbl.find g.color b in
                  if usable c then raise (Found c)
                end)
              (ends m))
          (move_list g a))
      later;
    c0
  with Found c -> c

(** Pop the stack and colour (Select, the first half of AssignColors). *)
let rec paint g bias =
  match g.nodes.stack with
  | [] -> ()
  | n :: rest ->
    g.nodes.stack <- rest;
    g.nodes.on_stack <- IS.remove n g.nodes.on_stack;
    let taken w ok =
      let a = get_alias g w in
      if IS.mem a g.nodes.colored || is_pre g a then
        let c = Hashtbl.find g.color a in
        List.filter (fun x -> x <> c) ok
      else ok
    in
    (match IS.fold taken (adj_list g n) g.order with
     | [] -> g.nodes.spilled <- n :: g.nodes.spilled
     | c0 :: _ as ok ->
       (* a temp that keeps a callee-saved register takes that register when it is free *)
       let c = match List.find_opt (fun (_, t) -> t = n) g.saves with
         | Some (r, _) when List.mem r ok -> r
         | _ -> if bias then biased g n ok c0 else c0
       in
       g.nodes.colored <- IS.add n g.nodes.colored;
       Hashtbl.replace g.color n c);
    paint g bias

let replace_table dst src =
  Hashtbl.reset dst;
  Hashtbl.iter (Hashtbl.replace dst) src

(** (advanced: -O only; §12) Biased colouring can leave a temp without a
    colour that the first free colour would have coloured: keep it only when
    its spills cost no more. *)
let paint_biased_if_no_worse g =
  let ns = g.nodes in
  let stack, on_stack, colored, color = (ns.stack, ns.on_stack, ns.colored, Hashtbl.copy g.color) in
  paint g true;
  if ns.spilled <> [] then begin
    let cost l = List.fold_left (fun acc n -> acc +. Hashtbl.find g.cost n) 0.0 (List.rev l) in
    let lost = cost ns.spilled in
    let b_colored, b_color, b_spilled = (ns.colored, Hashtbl.copy g.color, ns.spilled) in

    (* colour again, from the same stack, with the first free colour every time *)
    ns.stack <- stack;
    ns.on_stack <- on_stack;
    ns.colored <- colored;
    replace_table g.color color;
    ns.spilled <- [];
    paint g false;

    if not (cost ns.spilled < lost) then begin
      ns.colored <- b_colored;
      replace_table g.color b_color;
      ns.spilled <- b_spilled
    end
  end

(** (advanced: -O only; doc/08-regalloc.md §6) Spill the temps of a
    callee-saved colour instead of saving the register when that costs no
    more: the save and restore are the spill of the temp that keeps the
    register's value ([saves]). *)
let weigh_callee_saved g =
  let ns = g.nodes in
  List.iter
    (fun (r, keep) ->
      if List.mem keep ns.spilled && not (Hashtbl.mem g.no_spill keep) then begin
        let users =
          let users_of_r n = Hashtbl.find g.color n = r && not (IS.mem n ns.coalesced) in
          IS.elements (IS.filter users_of_r ns.colored)
        in
        if users <> [] && not (List.exists (fun n -> Hashtbl.mem g.no_spill n) users) then begin
          let total = List.fold_left (fun acc n -> acc +. Hashtbl.find g.cost n) 0.0 users in
          if total <= Hashtbl.find g.cost keep then begin
            (* Python's order: the spills but keep, then the users *)
            let others = List.filter (fun n -> n <> keep) (List.rev ns.spilled) in
            ns.spilled <- List.rev (others @ users);
            List.iter (fun n -> ns.colored <- IS.remove n ns.colored) users
          end
        end
      end)
    g.saves

(** AssignColors: colour the stack, give coalesced temps their alias's
    colour, and weigh the callee-saved registers. *)
let assign_colors g =
  if g.tuned then paint_biased_if_no_worse g else paint g false;
  IS.iter
    (fun n -> Option.iter (Hashtbl.replace g.color n) (Hashtbl.find_opt g.color (get_alias g n)))
    g.nodes.coalesced;
  weigh_callee_saved g

(** One round: Build, MakeWorklist, the loop of the four steps, AssignColors. *)
let run ?live ?depth g =
  build ?depth g (match live with Some l -> l | None -> Liveness.liveness g.code);
  make_worklist g;
  let rec loop () =
    if not (IS.is_empty g.wl.simplify) then (simplify g; loop ())
    else if not (IS.is_empty g.moves.worklist) then (coalesce g; loop ())
    else if not (IS.is_empty g.wl.freeze) then (freeze g; loop ())
    else if not (IS.is_empty g.wl.spill) then (select_spill g; loop ())
  in
  loop ();
  assign_colors g

(* RewriteProgram: the spill code *)

(** (advanced: -O only; §12) The virtual temps whose value an instruction can
    compute again anywhere: one definition that is [target.remat] (a
    constant, a symbol's address, a frame address), or a move from such a
    temp.  Each maps to that instruction. *)
let remat_values ?(phys = 32) (tg : Target.t) (code : instr list) =
  let count = Hashtbl.create 256 and where = Hashtbl.create 256 in
  List.iter
    (fun i ->
      List.iter
        (fun t ->
          incr_in count t;
          Hashtbl.replace where t i)
        (defs i))
    code;
  let values = Hashtbl.create 16 in
  Hashtbl.iter
    (fun t i -> if Hashtbl.find count t = 1 && tg.remat phys i then Hashtbl.replace values t i)
    where;
  let rec fix () =
    let changed = ref false in
    List.iter
      (function
        | Move { dst; src; _ }
          when dst >= phys && Hashtbl.find count dst = 1 && (not (Hashtbl.mem values dst))
               && Hashtbl.mem values src ->
          Hashtbl.replace values dst (Hashtbl.find values src);
          changed := true
        | _ -> ())
      code;
    if !changed then fix ()
  in
  fix ();
  values

(** The positions of the definitions that a rematerialised spill removes: the
    one definition of each spilled temp in [remat], and then, for a move, the
    definition of its source if nothing else uses that. *)
let dead_defs (code : instr array) spilled remat =
  let uses_n = Hashtbl.create 256 and where = Hashtbl.create 256 in
  Array.iteri
    (fun k i ->
      List.iter (incr_in uses_n) (uses i);
      List.iter (fun t -> Hashtbl.replace where t k) (defs i))
    code;
  let gone = Hashtbl.create 16 in
  let rec go = function
    | [] -> ()
    | t :: todo ->
      let k = Hashtbl.find where t in
      if Hashtbl.mem gone k then go todo
      else begin
        Hashtbl.replace gone k ();
        match code.(k) with
        | Move { src; _ } when Hashtbl.mem remat src ->
          let u = Hashtbl.find uses_n src - 1 in
          Hashtbl.replace uses_n src u;
          go (if u = 0 then src :: todo else todo)
        | _ -> go todo
      end
  in
  go (List.rev (List.filter (fun t -> Hashtbl.mem remat t) spilled));
  gone

(* What [rewrite] knows of the spilled temps; built by [spill_plan] for one round. *)
type spill_plan = {
  rebuild : (int, instr) Hashtbl.t;  (** spilled temp -> the instruction that computes it again *)
  gone : (int, unit) Hashtbl.t;  (** the positions of the definitions that go *)
  slot : (int, int) Hashtbl.t;  (** spilled temp -> its frame slot *)
}

let spill_plan remat cheap (f : Quad.function_) code spilled =
  let rebuild = Hashtbl.create 16 in
  let rebuilt_spills = List.filter (fun t -> IS.mem t cheap && Hashtbl.mem remat t) spilled in
  List.iter (fun t -> Hashtbl.replace rebuild t (Hashtbl.find remat t)) rebuilt_spills;
  let gone =
    if rebuilt_spills <> [] then dead_defs (Array.of_list code) rebuilt_spills remat
    else Hashtbl.create 1
  in
  let slot = Hashtbl.create 16 in
  let give_slot t =
    if not (Hashtbl.mem slot t || Hashtbl.mem rebuild t) then
      Hashtbl.replace slot t (Naive.new_spill_slot f)
  in
  List.iter give_slot spilled;
  { rebuild; gone; slot }

(* Instruction [i] with its spilled temps in fresh temps, live only around
   it: the loads (or the instructions computed again) before it and the
   stores after it. *)
let spill_code (tg : Target.t) (f : Quad.function_) plan fresh i =
  let renamed = Hashtbl.create 4 in
  let fresh_for t =
    match Hashtbl.find_opt renamed t with
    | Some r -> r
    | None ->
      let r = Quad.new_temp f in
      Hashtbl.replace renamed t r;
      Hashtbl.replace fresh r ();
      if Hashtbl.mem f.freal t then Hashtbl.replace f.freal r ();
      r
  in
  let real t = Hashtbl.mem f.freal t in
  let spilled_use t = Hashtbl.mem plan.slot t || Hashtbl.mem plan.rebuild t in
  let src = List.map (fun t -> if spilled_use t then fresh_for t else t) (uses i) in
  let load t =
    match (Hashtbl.find_opt plan.slot t, Hashtbl.find_opt plan.rebuild t) with
    | Some s, _ -> Some (tg.spill_load (Hashtbl.find renamed t) s (real t))
    | None, Some (Oper o) -> Some (Oper { o with dst = [ Hashtbl.find renamed t ]; jumps = None })
    | _ -> None
  in
  let loads = List.filter_map load (uses i) in
  let dst = List.map (fun t -> if Hashtbl.mem plan.slot t then fresh_for t else t) (defs i) in
  let i' =
    match i with
    | Move m -> Move { m with dst = List.hd dst; src = List.hd src }
    | Oper o -> Oper { o with dst; src }
    | Label _ -> i
  in
  let store t =
    Option.map (fun s -> tg.spill_store (Hashtbl.find renamed t) s (real t))
      (Hashtbl.find_opt plan.slot t)
  in
  let stores = List.filter_map store (defs i) in
  loads @ (i' :: stores)

(** Spill code: a load before each use and a store after each definition, in
    fresh temps.  A spilled temp in [cheap] (-O; [remat] gives its
    instruction) has no slot: its definition goes, and the instruction that
    computes it is done again before each use. *)
let rewrite ?(remat = Hashtbl.create 1) ?(cheap = IS.empty) (tg : Target.t) (f : Quad.function_)
    (code : instr list) (spilled : int list) (fresh : (int, unit) Hashtbl.t) =
  let plan = spill_plan remat cheap f code spilled in
  let rewrite_instr k i =
    match i with
    | Label _ -> [ i ]
    | _ when Hashtbl.mem plan.gone k -> []
    | Oper _ | Move _ -> spill_code tg f plan fresh i
  in
  List.concat (List.mapi rewrite_instr code)

(* Splitting reals around calls (advanced: -O only, x86-64; doc/08-regalloc.md §13) *)

(** Whether the code from after [a] to [b] is straight-line and leaves [t] alone. *)
let straight (code : instr array) a b t =
  let ok = ref true in
  for j = a + 1 to b do
    match code.(j) with
    | Label _ | Oper { jumps = Some _; _ } -> ok := false
    | i -> if List.mem t (defs i) || List.mem t (uses i) then ok := false
  done;
  !ok

(** Calls that follow each other in straight-line code with no use or
    definition of [t] between them: they share one save and one restore. *)
let call_groups code t (calls : int list) : int list list =
  List.fold_left
    (fun groups k ->
      match groups with
      | (last :: _ as g) :: rest when straight code last k t -> (k :: g) :: rest
      | _ -> [ k ] :: groups)
    [] calls
  |> List.rev_map List.rev

(* The spill cost of each real temp: the weights of its definitions and uses. *)
let real_spill_costs (code : instr array) ~real ~weight =
  let cost = Hashtbl.create 64 in
  Array.iteri
    (fun k i -> List.iter (fun n -> if real n then add_in cost n (weight k)) (defs i @ uses i))
    code;
  cost

(* The calls each real temp (not rematerialisable) is live across, latest first. *)
let live_across_calls (code : instr array) calls ~real ~remat =
  let live = Liveness.liveness code in
  let across = Hashtbl.create 16 in
  let note k t =
    if real t && (not (Hashtbl.mem remat t)) && not (List.mem t (defs code.(k))) then
      Hashtbl.replace across t (k :: Option.value ~default:[] (Hashtbl.find_opt across t))
  in
  List.iter (fun k -> IS.iter (note k) live.(k)) calls;
  across

(* The moves to put before and after each call of [code], by position, for
   the temps whose split costs less than their spill code. *)
let plan_splits (f : Quad.function_) (tg : Target.t) (code : instr array) calls =
  let phys = Quad.phys f in
  let real t = t >= phys && Hashtbl.mem f.freal t in
  let depth = loop_depth ~recursion:true code in
  let remat = remat_values ~phys tg (Array.to_list code) in
  let weight k = depth_weight depth.(k) in
  let cost = real_spill_costs code ~real ~weight in
  let across = live_across_calls code calls ~real ~remat in
  let before = Hashtbl.create 16 and after = Hashtbl.create 16 in
  let push tbl k i =
    Hashtbl.replace tbl k (Option.value ~default:[] (Hashtbl.find_opt tbl k) @ [ i ])
  in
  let split t =
    let groups = call_groups code t (List.rev (Hashtbl.find across t)) in
    let split_cost = List.fold_left (fun c g -> c +. (2.0 *. weight (List.hd g))) 0.0 groups in
    if split_cost < Hashtbl.find cost t then begin
      let s = Quad.new_temp f in
      Hashtbl.replace f.freal s ();
      List.iter
        (fun g ->
          push before (List.hd g) (Move { asm = tg.float.move_asm; dst = s; src = t });
          let last = List.nth g (List.length g - 1) in
          push after last (Move { asm = tg.float.move_asm; dst = t; src = s }))
        groups
    end
  in
  List.iter split (List.sort compare (Hashtbl.fold (fun t _ acc -> t :: acc) across []));
  (before, after)

(** (advanced: -O only) On a machine with no callee-saved floating-point
    register (x86-64): a real temp live across calls whose spill code (a load
    at every use, a store at every definition) would cost more than a store
    and a load around each group of calls is split there instead, by a move
    to a new temp before the calls and back after them.  The new temp lives
    only across calls, where every floating-point register is clobbered, so
    it is the one that spills. *)
let split_around_calls (f : Quad.function_) (code : instr list) (tg : Target.t) : instr list =
  let arr = Array.of_list code in
  let clobbered = Target.fcaller tg in
  let is_call = function
    | Oper { jumps = None; dst; _ } -> List.for_all (fun r -> List.mem r dst) clobbered
    | _ -> false
  in
  let calls = List.filter (fun k -> is_call arr.(k)) (List.init (Array.length arr) Fun.id) in
  if tg.float.callee <> [] || Hashtbl.length f.freal = 0 || calls = [] then code
  else begin
    let before, after = plan_splits f tg arr calls in
    if Hashtbl.length before = 0 then code
    else
      let get tbl k = Option.value ~default:[] (Hashtbl.find_opt tbl k) in
      List.concat (List.mapi (fun k i -> get before k @ [ i ] @ get after k) code)
  end

(* The driver *)

type result = {
  code : instr list;
  colour : (int, int) Hashtbl.t;  (** virtual temp -> machine register *)
  rounds : int;
  spilled : int list;
  coalesced : int;
}

(** (advanced: -O only; §6) The temps that keep the callee-saved registers
    (register -> temp, in the code's order), and the registers that an
    earlier round's spill already saves. *)
let callee_saves ~tuned ~phys callee fresh code =
  let callee_move = function
    | Move { src; dst; _ } when tuned && List.mem src callee -> Some (src, dst)
    | _ -> None
  in
  let saves =
    List.fold_left
      (fun acc i ->
        match callee_move i with
        | Some (r, t) when t >= phys && not (Hashtbl.mem fresh t) ->
          if List.mem_assoc r acc then
            List.map (fun (r', t') -> if r' = r then (r, t) else (r', t')) acc
          else acc @ [ (r, t) ]
        | _ -> acc)
      [] code
  in
  let opened =
    List.filter_map
      (fun i ->
        match callee_move i with Some (r, t) when Hashtbl.mem fresh t -> Some r | _ -> None)
      code
  in
  (saves, opened)

let all_temps code = List.concat_map (fun i -> defs i @ uses i) code

(* What every round of [allocate] colours with: made once per routine, read-only except
   [fresh], which the spill code of each round adds to. *)
type classes = {
  target : Target.t;
  tuned : bool;  (** -O *)
  phys : int;  (** the temps below this are registers *)
  real : bool;  (** the routine has reals: one graph per register class *)
  colours : int list;  (** the integer registers allowed, in the order they are tried *)
  fcolours : int list;  (** the same for reals (empty without them) *)
  callee : int list;  (** the callee-saved registers among them, both classes *)
  fresh : (int, unit) Hashtbl.t;  (** temps made by spill code *)
}

(* Colour [code], one graph per register class; the graphs, and the temps
   that can be computed again. *)
let colour_classes (f : Quad.function_) c code =
  let saves, opened = callee_saves ~tuned:c.tuned ~phys:c.phys c.callee c.fresh code in
  let remat = if c.tuned then remat_values ~phys:c.phys c.target code else Hashtbl.create 1 in
  let sizes = Hashtbl.create 16 in
  Hashtbl.iter (fun t i -> Hashtbl.replace sizes t (c.target.remat_size i)) remat;
  let arr = Array.of_list code in
  let graph ?member cs =
    create ~tuned:c.tuned ~saves ~opened ~remat:sizes ?member ~phys:c.phys arr cs
      (Hashtbl.copy c.fresh)
  in
  let graphs =
    if not c.real then begin
      let g = graph c.colours in
      run g;
      [ g ]
    end
    else begin
      let temps = IS.of_list (all_temps code) in
      let freg = IS.filter (fun t -> (32 <= t && t < 64) || Hashtbl.mem f.freal t) temps in
      let live = Liveness.liveness arr in
      let depth = loop_depth ~recursion:c.tuned arr in
      List.map
        (fun (cs, member) ->
          let g = graph ~member cs in
          run ~live ~depth g;
          g)
        [ (c.colours, IS.diff temps freg); (c.fcolours, freg) ]
    end
  in
  (graphs, remat)

(* The result once nothing spills: the colours of the virtual temps. *)
let finished ~phys code graphs rounds spilled_all =
  let colour = Hashtbl.create 256 in
  List.iter
    (fun (g : irc) ->
      Hashtbl.iter (fun t c -> if t >= phys then Hashtbl.replace colour t c) g.color)
    graphs;
  let coalesced = List.fold_left (fun n (g : irc) -> n + IS.cardinal g.moves.coalesced) 0 graphs in
  { code; colour; rounds; spilled = spilled_all; coalesced }

(** Colour [code] with [k] registers of [target] (RISC-V by default),
    spilling and starting again until nothing spills.  With reals, one graph
    per register class, each coloured on its own (doc/23-real.md §5). *)
let allocate ?(target = Riscv64.target) ?(tuned = false) (f : Quad.function_) (code : instr list)
    (k : int) : result =
  let phys = Quad.phys f in
  let real =
    f.fregs
    && (Hashtbl.length f.freal > 0 || List.exists (fun t -> 32 <= t && t < 64) (all_temps code))
  in
  let c =
    { target; tuned; phys; real; colours = Target.colours target k;
      fcolours = (if real then Target.fcolours target k else []);
      callee = (target.int.callee @ if real then target.float.callee else []);
      fresh = Hashtbl.create 16 }
  in
  let code = if tuned && real then split_around_calls f code target else code in
  let rec round code rounds spilled_all =
    let graphs, remat = colour_classes f c code in
    let spilled = List.concat_map (fun (g : irc) -> List.rev g.nodes.spilled) graphs in
    if spilled = [] then finished ~phys code graphs rounds spilled_all
    else begin
      if rounds > 20 then failwith (f.name ^ ": register allocation does not converge");
      let cheap = List.fold_left (fun c (g : irc) -> IS.union c g.cheap) IS.empty graphs in
      let code = rewrite ~remat ~cheap target f code spilled c.fresh in
      round code (rounds + 1) (spilled_all @ spilled)
    end
  in
  round code 1 []
