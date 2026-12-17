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

let loop_depth ?(recursion = false) (code : instr array) : int array =
  let succ = Liveness.successors code in
  let n = Array.length code in
  let me = if recursion && n > 0 then (match code.(0) with Label { label; _ } -> Some label | _ -> None) else None in
  let pred = Array.make n [] in
  Array.iteri (fun k ss -> List.iter (fun m -> pred.(m) <- k :: pred.(m)) ss) succ;
  let pred = Array.map List.rev pred in
  (* everything reachable from instruction 0 without passing [h] *)
  let reachable_without h =
    let seen = Hashtbl.create 64 in
    let rec walk = function
      | [] -> ()
      | x :: rest when Hashtbl.mem seen x || x = h -> walk rest
      | x :: rest ->
        Hashtbl.replace seen x ();
        walk (List.rev_append succ.(x) rest)
    in
    walk (if n > 0 && h <> 0 then [ 0 ] else []);
    seen
  in
  (* the edges back to an instruction on the stack of a depth-first walk:
     every back edge is one, whatever the order of the code *)
  let retreating = Hashtbl.create 16 in
  if n > 0 then begin
    (* 0: not seen, 1: on the stack, 2: done *)
    let state = Array.make n 0 in
    let succ_a = Array.map Array.of_list succ in
    let rec dfs = function
      | [] -> ()
      | (x, k) :: rest when k < Array.length succ_a.(x) ->
        let m = succ_a.(x).(k) in
        let rest = (x, k + 1) :: rest in
        if state.(m) = 0 then (state.(m) <- 1; dfs ((m, 0) :: rest))
        else begin
          if state.(m) = 1 then Hashtbl.replace retreating (x, m) ();
          dfs rest
        end
      | (x, _) :: rest ->
        state.(x) <- 2;
        dfs rest
    in
    state.(0) <- 1;
    dfs [ (0, 0) ]
  end;
  let depth = Array.make n 0 in
  let avoid = Hashtbl.create 16 in
  (* the instructions that reach [k] without passing [h], and [h] *)
  let rec body set = function
    | [] -> set
    | x :: rest when IS.mem x set -> body set rest
    | x :: rest -> body (IS.add x set) (List.rev_append pred.(x) rest)
  in
  Array.iteri
    (fun k ss ->
      List.iter
        (fun h ->
          if Hashtbl.mem retreating (k, h) && (match code.(h) with Label _ -> true | _ -> false) then begin
            let av =
              match Hashtbl.find_opt avoid h with
              | Some a -> a
              | None ->
                let a = reachable_without h in
                Hashtbl.replace avoid h a;
                a
            in
            if not (Hashtbl.mem av k) then begin
              let b = body (IS.singleton h) [ k ] in
              (* whether [k] is reached from [h] inside the loop without passing [avoid] *)
              let reaches avoid =
                let seen = Hashtbl.create 16 in
                let rec go = function
                  | [] -> false
                  | x :: rest when Hashtbl.mem seen x || x = avoid || not (IS.mem x b) -> go rest
                  | x :: _ when x = k -> true
                  | x :: rest -> Hashtbl.replace seen x (); go (List.rev_append succ.(x) rest)
                in
                go [ h ]
              in
              (* a loop whose every iteration calls the routine itself: about once per invocation *)
              if not (IS.exists (fun c -> calls_itself code.(c) me && not (reaches c)) b) then
                IS.iter (fun x -> depth.(x) <- depth.(x) + 1) b
            end
          end)
        ss)
    succ;
  depth

type irc = {
  code : instr array;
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
  tuned : bool;  (* -O: loops that recurse on every iteration add no depth *)
  saves : (int * int) list;  (* callee-saved register -> the temp that keeps it, in the code's order *)
  order : int list;  (* the colours in the order AssignColors tries them *)
  remat : (int, int) Hashtbl.t;
      (* -O: temps that can be computed again at each use -> how many instructions that
         takes (doc/08-regalloc.md §12) *)
  mutable cheap : IS.t;  (* those for which that costs no more than a slot *)
  member : IS.t option;
      (* several register classes (doc/23-real.md §5): this graph has only these temps
         (None: all of them) *)
  phys : int;  (* the temps below it are registers *)
}

let create ?(tuned = false) ?(saves = []) ?(opened = []) ?(remat = Hashtbl.create 1) ?member ?(phys = 32) code colours
    no_spill =
  (* callee-saved registers saved by an earlier round cost no more: the first of them *)
  let saved r = List.mem_assoc r saves in
  let order =
    List.filter (fun c -> (not (saved c)) && not (List.mem c opened)) colours
    @ List.filter (fun c -> List.mem c opened) colours
    @ List.filter (fun c -> saved c && not (List.mem c opened)) colours
  in
  { tuned; saves; order; remat; cheap = IS.empty; member; phys;
    code; k = List.length colours; no_spill; mergeable = colours; precolored = Hashtbl.create 32;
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
    if n < g.phys then begin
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

let build ?depth g (live_out : IS.t array) =
  let depth = match depth with Some d -> d | None -> loop_depth ~recursion:g.tuned g.code in
  let mem n = match g.member with None -> true | Some m -> IS.mem n m in
  let used = Hashtbl.create 16 and count = Hashtbl.create 256 and made = Hashtbl.create 16 in
  Array.iteri
    (fun k i ->
      let w = 10.0 ** Float.of_int (min depth.(k) 300) in
      List.iter
        (fun n ->
          if mem n then begin
            node g n;
            if n >= g.phys then Hashtbl.replace g.cost n (Hashtbl.find g.cost n +. w)
          end)
        (defs i @ uses i);
      List.iter
        (fun n ->
          Hashtbl.replace count n (1 + Option.value ~default:0 (Hashtbl.find_opt count n));
          if Hashtbl.mem g.remat n then
            Hashtbl.replace used n (Option.value ~default:0.0 (Hashtbl.find_opt used n) +. w))
        (uses i);
      List.iter (fun n -> if Hashtbl.mem g.remat n then Hashtbl.replace made n (i, w)) (defs i))
    g.code;
  (* what goes with n's definition: the instruction, and for a move from a temp
     used nowhere else, what goes with that temp's (dead_defs).  Along a chain of
     moves w1 +. (w2 +. (... +. w *. size)), summed from the far end (a loop, as in
     regalloc.py: a long chain needs no stack) *)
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
  (* spilled, a temp in remat costs its instruction before each use, no store, and
     its definition goes: when that is no more than a store and the loads, that is
     its cost (regalloc.py IRC.build) *)
  Hashtbl.iter
    (fun n size ->
      if mem n then
      let x = (Option.value ~default:0.0 (Hashtbl.find_opt used n) *. Float.of_int size) -. saved n in
      let again = if 0.0 > x then 0.0 else x in
      if again <= Hashtbl.find g.cost n then begin
        Hashtbl.replace g.cost n again;
        g.cheap <- IS.add n g.cheap
      end)
    g.remat;
  (* the moves are numbered in the order of the code *)
  let moves =
    Array.fold_left
      (fun (k, nmoves, moves) i ->
        let d = List.filter mem (defs i) in
        let live_k = match g.member with None -> live_out.(k) | Some m -> IS.inter live_out.(k) m in
        match i with
        | Move { dst; _ } when not (mem dst) -> (k + 1, nmoves, moves)
        | _ ->
        let nmoves, moves, live =
          match i with
          | Move { dst; src; _ } ->
            let ok = List.for_all (fun t -> t >= g.phys || List.mem t g.mergeable) [ src; dst ] in
            let m = nmoves in
            if ok && src <> dst then begin
              Hashtbl.replace g.move_list src (IS.add m (move_list g src));
              Hashtbl.replace g.move_list dst (IS.add m (move_list g dst));
              g.worklist_moves <- IS.add m g.worklist_moves
            end;
            (m + 1, (dst, src) :: moves, IS.remove src live_k)
          | _ -> (nmoves, moves, live_k)
        in
        List.iter (fun x -> IS.iter (fun y -> add_edge g x y) live; List.iter (fun y -> add_edge g x y) d) d;
        (k + 1, nmoves, moves))
      (0, 0, []) g.code
  in
  let _, _, moves = moves in
  g.moves <- Array.of_list (List.rev moves)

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
  IS.iter
    (fun t ->
      add_edge g t u;
      decrement_degree g t)
    (adjacent g v);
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

(* -O: a colour that makes one of n's moves (those not coalesced) go: the colour
   of the other end, when that is coloured; else one of the colours of the other
   ends of that end's moves (regalloc.py IRC.biased).  Never a callee-saved
   register that would have to be saved; without any, the first colour. *)
let biased g n ok c0 =
  let usable c = List.mem c ok && not (List.mem_assoc c g.saves) in
  let coloured a = IS.mem a g.colored || is_pre g a in
  let ends m = let d, s = g.moves.(m) in [ d; s ] in
  let exception Found of int in
  try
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

let rec paint g bias =
  match g.stack with
  | n :: rest ->
    g.stack <- rest;
    g.on_stack <- IS.remove n g.on_stack;
    let taken w ok =
      let a = get_alias g w in
      if IS.mem a g.colored || is_pre g a then
        let c = Hashtbl.find g.color a in
        List.filter (fun x -> x <> c) ok
      else ok
    in
    (match IS.fold taken (adj_list g n) g.order with
     | [] -> g.spilled <- n :: g.spilled
     | c0 :: _ as ok ->
       (* a temp that keeps a callee-saved register takes that register when it is free *)
       let c = match List.find_opt (fun (_, t) -> t = n) g.saves with
         | Some (r, _) when List.mem r ok -> r
         | _ -> if bias then biased g n ok c0 else c0
       in
       g.colored <- IS.add n g.colored;
       Hashtbl.replace g.color n c);
    paint g bias
  | [] -> ()

(* -O: biased colouring (§12) can leave a temp without a colour that the first free
   colour would have coloured: keep it only when its spills cost no more
   (regalloc.py IRC.assign_colors). *)
let rec assign_colors g =
  if g.tuned then begin
    let stack, on_stack, colored, color = g.stack, g.on_stack, g.colored, Hashtbl.copy g.color in
    paint g true;
    if g.spilled <> [] then begin
      let cost l = List.fold_left (fun acc n -> acc +. Hashtbl.find g.cost n) 0.0 (List.rev l) in
      let lost = cost g.spilled in
      let b_colored, b_color, b_spilled = g.colored, Hashtbl.copy g.color, g.spilled in
      g.stack <- stack;
      g.on_stack <- on_stack;
      g.colored <- colored;
      Hashtbl.reset g.color;
      Hashtbl.iter (Hashtbl.replace g.color) color;
      g.spilled <- [];
      paint g false;
      if not (cost g.spilled < lost) then begin
        g.colored <- b_colored;
        Hashtbl.reset g.color;
        Hashtbl.iter (Hashtbl.replace g.color) b_color;
        g.spilled <- b_spilled
      end
    end
  end
  else paint g false;
  IS.iter
      (fun n -> Option.iter (Hashtbl.replace g.color n) (Hashtbl.find_opt g.color (get_alias g n)))
      g.coalesced;
    weigh_callee_saved g

(* Spill the temps of a callee-saved colour instead of saving the register when
   that costs no more (regalloc.py IRC.weigh_callee_saved, doc/08-regalloc.md §6). *)
and weigh_callee_saved g =
  List.iter
    (fun (r, keep) ->
      if List.mem keep g.spilled && not (Hashtbl.mem g.no_spill keep) then begin
        let users =
          IS.elements (IS.filter (fun n -> Hashtbl.find g.color n = r && not (IS.mem n g.coalesced)) g.colored)
        in
        if users <> [] && not (List.exists (fun n -> Hashtbl.mem g.no_spill n) users) then begin
          let total = List.fold_left (fun acc n -> acc +. Hashtbl.find g.cost n) 0.0 users in
          if total <= Hashtbl.find g.cost keep then begin
            (* Python's order: the spills but keep, then the users *)
            g.spilled <- List.rev (List.filter (fun n -> n <> keep) (List.rev g.spilled) @ users);
            List.iter (fun n -> g.colored <- IS.remove n g.colored) users
          end
        end
      end)
    g.saves

let run ?live ?depth g =
  build ?depth g (match live with Some l -> l | None -> Liveness.liveness g.code);
  make_worklist g;
  let rec loop () =
    if not (IS.is_empty g.simplify_wl) then (simplify g; loop ())
    else if not (IS.is_empty g.worklist_moves) then (coalesce g; loop ())
    else if not (IS.is_empty g.freeze_wl) then (freeze g; loop ())
    else if not (IS.is_empty g.spill_wl) then (select_spill g; loop ())
  in
  loop ();
  assign_colors g

(* The virtual temps whose value an instruction can compute again anywhere
   (regalloc.py remat_values): one definition that is [target.remat], or a move
   from such a temp.  Each maps to that instruction. *)
let remat_values ?(phys = 32) (tg : Target.t) (code : instr list) =
  let count = Hashtbl.create 256 and where = Hashtbl.create 256 in
  List.iter
    (fun i ->
      List.iter
        (fun t ->
          Hashtbl.replace count t (1 + Option.value ~default:0 (Hashtbl.find_opt count t));
          Hashtbl.replace where t i)
        (defs i))
    code;
  let v = Hashtbl.create 16 in
  Hashtbl.iter (fun t i -> if Hashtbl.find count t = 1 && tg.remat phys i then Hashtbl.replace v t i) where;
  let rec fix () =
    let changed = ref false in
    List.iter
      (function
        | Move { dst; src; _ }
          when dst >= phys && Hashtbl.find count dst = 1 && (not (Hashtbl.mem v dst)) && Hashtbl.mem v src ->
          Hashtbl.replace v dst (Hashtbl.find v src);
          changed := true
        | _ -> ())
      code;
    if !changed then fix ()
  in
  fix ();
  v

(* The positions of the definitions that a rematerialised spill removes
   (regalloc.py dead_defs). *)
let dead_defs (code : instr array) spilled remat =
  let uses_n = Hashtbl.create 256 and where = Hashtbl.create 256 in
  Array.iteri
    (fun k i ->
      List.iter (fun t -> Hashtbl.replace uses_n t (1 + Option.value ~default:0 (Hashtbl.find_opt uses_n t))) (uses i);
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

(* Load each spilled source into a new temp before the instruction, store
   each spilled destination from a new temp after it.  A spilled temp in
   [remat] (-O) has no slot: its definition goes, and its instruction is done
   again before each use. *)
let rewrite ?(remat = Hashtbl.create 1) ?(cheap = IS.empty) (tg : Target.t) (f : Quad.function_) (code : instr list) (spilled : int list)
    (fresh : (int, unit) Hashtbl.t) =
  let again = Hashtbl.create 16 in
  let cheap_spilled = List.filter (fun t -> IS.mem t cheap && Hashtbl.mem remat t) spilled in
  List.iter (fun t -> Hashtbl.replace again t (Hashtbl.find remat t)) cheap_spilled;
  let gone = if cheap_spilled <> [] then dead_defs (Array.of_list code) cheap_spilled remat else Hashtbl.create 1 in
  let slot = Hashtbl.create 16 in
  List.iter
    (fun t -> if not (Hashtbl.mem slot t || Hashtbl.mem again t) then Hashtbl.replace slot t (Naive.new_spill_slot f))
    spilled;
  let rewrite_instr k i =
    match i with
    | Label _ -> [ i ]
    | _ when Hashtbl.mem gone k -> []
    | Oper _ | Move _ ->
      let ren = Hashtbl.create 4 in
      let nw t =
        match Hashtbl.find_opt ren t with
        | Some r -> r
        | None ->
          let r = Quad.new_temp f in
          Hashtbl.replace ren t r;
          Hashtbl.replace fresh r ();
          if Hashtbl.mem f.freal t then Hashtbl.replace f.freal r ();
          r
      in
      let src = List.map (fun t -> if Hashtbl.mem slot t || Hashtbl.mem again t then nw t else t) (uses i) in
      let loads =
        List.filter_map
          (fun t ->
            match Hashtbl.find_opt slot t, Hashtbl.find_opt again t with
            | Some s, _ -> Some (tg.spill_load (Hashtbl.find ren t) s (Hashtbl.mem f.freal t))
            | None, Some (Oper o) -> Some (Oper { o with dst = [ Hashtbl.find ren t ]; jumps = None })
            | _ -> None)
          (uses i)
      in
      let dst = List.map (fun t -> if Hashtbl.mem slot t then nw t else t) (defs i) in
      let i' =
        match i with
        | Move m -> Move { m with dst = List.hd dst; src = List.hd src }
        | Oper o -> Oper { o with dst; src }
        | Label _ -> i
      in
      let store t =
        Option.map (fun s -> tg.spill_store (Hashtbl.find ren t) s (Hashtbl.mem f.freal t)) (Hashtbl.find_opt slot t) in
      let stores = List.filter_map store (defs i) in
      loads @ (i' :: stores)
  in
  List.concat (List.mapi rewrite_instr code)

type result = {
  code : instr list;
  colour : (int, int) Hashtbl.t;  (** virtual temp -> machine register *)
  rounds : int;
  spilled : int list;
  coalesced : int;
}

(** -O, on a machine with no callee-saved floating-point register (x86-64,
    doc/08-regalloc.md §13): a real temp live across calls whose spill code
    (a load at every use, a store at every definition) would cost more than a
    store and a load around each group of calls is split there instead, by a
    move to a new temp before the calls and back after them
    (regalloc.py split_around_calls).  The new temp lives only across calls,
    where every floating-point register is clobbered, so it is the one that
    spills. *)
let split_around_calls (f : Quad.function_) (code : instr list) (tg : Target.t) : instr list =
  if tg.fcallee <> [] || Hashtbl.length f.freal = 0 then code
  else
    let clobbered = Target.fcaller tg in
    let arr = Array.of_list code in
    let is_call = function
      | Oper { jumps = None; dst; _ } -> List.for_all (fun r -> List.mem r dst) clobbered
      | _ -> false
    in
    let calls = List.filter (fun k -> is_call arr.(k)) (List.init (Array.length arr) Fun.id) in
    if calls = [] then code
    else begin
      let phys = Quad.phys f in
      let real t = t >= phys && Hashtbl.mem f.freal t in
      let live = Liveness.liveness arr in
      let depth = loop_depth ~recursion:true arr in
      let remat = remat_values ~phys tg code in
      let weight k = 10.0 ** Float.of_int (min depth.(k) 300) in
      let cost = Hashtbl.create 64 in
      Array.iteri
        (fun k i ->
          List.iter
            (fun n ->
              if real n then
                Hashtbl.replace cost n (Option.value ~default:0.0 (Hashtbl.find_opt cost n) +. weight k))
            (defs i @ uses i))
        arr;
      (* real temp -> the calls it is live across, in order *)
      let across = Hashtbl.create 16 in
      List.iter
        (fun k ->
          IS.iter
            (fun t ->
              if real t && (not (Hashtbl.mem remat t)) && not (List.mem t (defs arr.(k))) then
                Hashtbl.replace across t (k :: Option.value ~default:[] (Hashtbl.find_opt across t)))
            live.(k))
        calls;
      (* whether the code after [a] up to [b] is straight-line and leaves [t] alone *)
      let straight a b t =
        let ok = ref true in
        for j = a + 1 to b do
          match arr.(j) with
          | Label _ | Oper { jumps = Some _; _ } -> ok := false
          | i -> if List.mem t (defs i) || List.mem t (uses i) then ok := false
        done;
        !ok
      in
      let before = Hashtbl.create 16 and after = Hashtbl.create 16 in
      let push tbl k i = Hashtbl.replace tbl k (Option.value ~default:[] (Hashtbl.find_opt tbl k) @ [ i ]) in
      let temps = List.sort compare (Hashtbl.fold (fun t _ acc -> t :: acc) across []) in
      List.iter
        (fun t ->
          let groups =
            List.fold_left
              (fun groups k ->
                match groups with
                | (last :: _ as g) :: rest when straight last k t -> (k :: g) :: rest
                | _ -> [ k ] :: groups)
              [] (List.rev (Hashtbl.find across t))
            |> List.rev_map List.rev
          in
          let split = List.fold_left (fun c g -> c +. (2.0 *. weight (List.hd g))) 0.0 groups in
          if split < Hashtbl.find cost t then begin
            let s = Quad.new_temp f in
            Hashtbl.replace f.freal s ();
            List.iter
              (fun g ->
                push before (List.hd g) (Move { asm = tg.fmove_asm; dst = s; src = t });
                push after (List.nth g (List.length g - 1)) (Move { asm = tg.fmove_asm; dst = t; src = s }))
              groups
          end)
        temps;
      if Hashtbl.length before = 0 then code
      else
        List.concat
          (List.mapi
             (fun k i ->
               let get tbl = Option.value ~default:[] (Hashtbl.find_opt tbl k) in
               get before @ [ i ] @ get after)
             code)
    end

(** Colour [code] with [k] registers of [target] (RISC-V by default). *)
let allocate ?(target = Riscv64.target) ?(tuned = false) (f : Quad.function_) (code : instr list) (k : int) : result =
  let colours = Target.colours target k in
  let phys = Quad.phys f in
  let all_temps code = List.concat_map (fun i -> defs i @ uses i) code in
  let real =
    f.fregs && (Hashtbl.length f.freal > 0 || List.exists (fun t -> 32 <= t && t < 64) (all_temps code))
  in
  let fcolours = if real then Target.fcolours target k else [] in
  let callee = target.Target.callee @ if real then target.fcallee else [] in
  let code = if tuned && real then split_around_calls f code target else code in
  let fresh = Hashtbl.create 16 in
  let rec go code rounds spilled_all =
    let callee_move = function
      | Move { src; dst; _ } when tuned && List.mem src callee -> Some (src, dst)
      | _ -> None
    in
    (* the temps that keep the callee-saved registers, and the registers saved by an earlier round *)
    let saves =
      List.fold_left
        (fun acc i ->
          match callee_move i with
          | Some (r, t) when t >= phys && not (Hashtbl.mem fresh t) ->
            if List.mem_assoc r acc then List.map (fun (r', t') -> if r' = r then (r, t) else (r', t')) acc
            else acc @ [ (r, t) ]
          | _ -> acc)
        [] code
    in
    let opened =
      List.filter_map (fun i -> match callee_move i with Some (r, t) when Hashtbl.mem fresh t -> Some r | _ -> None) code
    in
    let remat = if tuned then remat_values ~phys target code else Hashtbl.create 1 in
    let sizes = Hashtbl.create 16 in
    Hashtbl.iter (fun t i -> Hashtbl.replace sizes t (target.Target.remat_size i)) remat;
    let arr = Array.of_list code in
    let gs =
      if not real then begin
        let g = create ~tuned ~saves ~opened ~remat:sizes ~phys arr colours (Hashtbl.copy fresh) in
        run g;
        [ g ]
      end
      else begin
        (* one graph per register class, each coloured on its own (doc/23-real.md §5) *)
        let temps = IS.of_list (all_temps code) in
        let freg = IS.filter (fun t -> (32 <= t && t < 64) || Hashtbl.mem f.freal t) temps in
        let live = Liveness.liveness arr in
        let depth = loop_depth ~recursion:tuned arr in
        List.map
          (fun (cs, member) ->
            let g = create ~tuned ~saves ~opened ~remat:sizes ~member ~phys arr cs (Hashtbl.copy fresh) in
            run ~live ~depth g;
            g)
          [ (colours, IS.diff temps freg); (fcolours, freg) ]
      end
    in
    let spilled = List.concat_map (fun (g : irc) -> List.rev g.spilled) gs in
    if spilled = [] then begin
      let colour = Hashtbl.create 256 in
      List.iter (fun (g : irc) -> Hashtbl.iter (fun t c -> if t >= phys then Hashtbl.replace colour t c) g.color) gs;
      { code; colour; rounds; spilled = spilled_all;
        coalesced = List.fold_left (fun n (g : irc) -> n + IS.cardinal g.coalesced_moves) 0 gs }
    end else begin
      if rounds > 20 then failwith (f.Quad.name ^ ": register allocation does not converge");
      let cheap = List.fold_left (fun c (g : irc) -> IS.union c g.cheap) IS.empty gs in
      go (rewrite ~remat ~cheap target f code spilled fresh) (rounds + 1) (spilled_all @ spilled)
    end
  in
  go code 1 []
