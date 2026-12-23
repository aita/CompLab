(* Aggressive dead-code elimination: branches are dead too, unless something
   live depends on them.

   Python counterpart: Sable/sable/opt/adce.py.
   Book: Sable/doc/05-scalar.md §8.
   Algorithm: Cytron, Ferrante, Rosen, Wegman and Zadeck (TOPLAS 1991) §7.1;
   Cooper and Torczon, Engineering a Compiler §10.2; Muchnick §18.10.

   Nothing is live but the quads with an effect and the returns.  A live quad
   makes live the definitions of what it uses, and its block useful; a useful
   block makes live the branches it is control dependent on (its reverse
   dominance frontier); a live φ makes useful the blocks its values come from.
   A branch that is not live becomes a jump to its nearest useful
   post-dominator.  Every cycle keeps a live terminator (the block whose edge
   closes it) unless it is a back edge of a counted loop, which surely ends;
   so does every block from which no return can be reached. *)

open Sable_ir
open Quad

module IS = Set.Make (Int)

(* The virtual exit of the reversed CFG. *)
let exit_ = -1

type postdom = {
  ipdom : (block_id, block_id) Hashtbl.t;  (** EXIT maps to itself *)
  rdf : (block_id, IS.t) Hashtbl.t;  (** the branches each block depends on *)
  stuck : IS.t;  (** the blocks from which no ret can be reached *)
}

(* Section: post-dominators and control dependence. *)

(* The nodes reachable from [entry], in reverse postorder of a depth-first search. *)
let reverse_postorder entry succs =
  let seen = Hashtbl.create 16 in
  Hashtbl.replace seen entry ();
  let rec dfs post = function
    | [] -> post
    | (b, k) :: rest -> (
      match List.nth_opt (Tbl.list succs b) k with
      | None -> dfs (b :: post) rest
      | Some s when Hashtbl.mem seen s -> dfs post ((b, k + 1) :: rest)
      | Some s ->
        Hashtbl.replace seen s ();
        dfs post ((s, 0) :: (b, k + 1) :: rest))
  in
  dfs [] [ (entry, 0) ]

(* The blocks that reach one of [rets]. *)
let reaching preds rets =
  let reach = Hashtbl.create 16 in
  let rec go = function
    | [] -> ()
    | b :: rest when Hashtbl.mem reach b -> go rest
    | b :: rest ->
      Hashtbl.replace reach b ();
      go (Tbl.list preds b @ rest)
  in
  go rets;
  reach

(* The dominance frontiers of a graph whose entry has no predecessors: for
   each join, every node from a predecessor up to the join's idom. *)
let frontiers rpo preds idom =
  let fr = Hashtbl.create 16 in
  List.iter (fun b -> Hashtbl.replace fr b IS.empty) rpo;
  let add r b = Hashtbl.replace fr r (IS.add b (Hashtbl.find fr r)) in
  let join b =
    let stop = Hashtbl.find idom b in
    let rec up r = if r <> stop then (add r b; up (Hashtbl.find idom r)) in
    List.iter up (Tbl.list preds b)
  in
  List.iter (fun b -> if List.length (Tbl.list preds b) >= 2 then join b) rpo;
  fr

(* The post-dominators of the reachable blocks [rpo]: the dominators of the
   reversed CFG, entered from EXIT, which has an edge to every block ending
   in ret and to every block that cannot reach one. *)
let postdominators (f : function_) rpo =
  let succs = Hashtbl.create 16 and preds = Hashtbl.create 16 in
  List.iter (fun b -> Hashtbl.replace preds b []) rpo;
  List.iter
    (fun b ->
      let ss = successors (block f b).term in
      Hashtbl.replace succs b ss;
      List.iter (fun s -> Tbl.push preds s b) ss)
    rpo;
  let is_ret b = match (block f b).term with Ret _ -> true | _ -> false in
  let rets = List.filter is_ret rpo in
  let reach = reaching preds rets in
  let stuck = List.filter (fun b -> not (Hashtbl.mem reach b)) rpo in
  (* the reversed CFG: successors and predecessors exchanged, and EXIT *)
  let rsuccs = Hashtbl.copy preds and rpreds = Hashtbl.copy succs in
  Hashtbl.replace rsuccs exit_ (rets @ stuck);
  Hashtbl.replace rpreds exit_ [];
  List.iter (fun b -> Tbl.push rpreds b exit_) (rets @ stuck);
  let rrpo = reverse_postorder exit_ rsuccs in
  let ipdom = Dom.immediate_dominators rrpo rpreds exit_ in
  { ipdom; rdf = frontiers rrpo rpreds ipdom; stuck = IS.of_list stuck }

(* Section: loops that surely end. *)

(* The block and the quad (or φ) that define each temp. *)
let definitions (f : function_) rpo =
  let tbl = Hashtbl.create 64 in
  List.iter
    (fun b ->
      let blk = block f b in
      List.iter (fun p -> Hashtbl.replace tbl p.dst (b, Phi p)) blk.phis;
      List.iter (fun q -> List.iter (fun t -> Hashtbl.replace tbl t (b, q)) (defs q)) blk.body)
    rpo;
  tbl

(* The natural loop of header [h]: the blocks that reach a latch without passing h. *)
let loop_body (d : Dom.t) h latches =
  let rec grow body = function
    | [] -> body
    | x :: rest when IS.mem x body -> grow body rest
    | x :: rest -> grow (IS.add x body) (Dom.preds d x @ rest)
  in
  grow (IS.singleton h) latches

(* Whether q is [i + c] (or [c + i], [i - c]) for an odd constant c. *)
let steps q i =
  let odd c = Int64.logand c 1L = 1L in
  match q with
  | Bin { op = ADD; a = Temp a; b = Imm c; _ }
  | Bin { op = ADD; a = Imm c; b = Temp a; _ }
  | Bin { op = SUB; a = Temp a; b = Imm c; _ } -> a = i && odd c
  | _ -> false

(* Whether [x rel n] holds of some x: always, or (strict relations) unless n is
   the one value of which it holds for none. *)
let holds_for_some rel n =
  match (rel, n) with
  | (EQ | NE | LE | GE | LEU | GEU), _ -> true
  | LT, Imm v -> v <> Int64.min_int
  | GT, Imm v -> v <> Int64.max_int
  | LTU, Imm v -> v <> 0L
  | GTU, Imm v -> v <> -1L
  | _ -> false

(* Whether branch [t] leaves the loop [body] when an induction variable in
   [ivs] and an invariant satisfy a relation that holds for some value of it. *)
let leaves t ivs body invariant =
  match t with
  | Branch { rel; a; b; then_; else_ } when IS.mem then_ body <> IS.mem else_ body ->
    let rel = if not (IS.mem then_ body) then rel else negate rel in
    let iv = function Temp x -> List.mem x ivs | Imm _ -> false in
    let a, b, rel = if iv b && not (iv a) then (b, a, swap rel) else (a, b, rel) in
    iv a && invariant b && holds_for_some rel b
  | _ -> false

(* Whether the loop of header [h] surely ends: a φ of h, i, is i + c on every
   back edge, for an odd c, and a block on every way round leaves the loop
   when i (or i + c) and a value the loop does not change satisfy a relation
   that holds for some value of i. *)
let counted (f : function_) (d : Dom.t) h latches defs =
  let body = loop_body d h latches in
  let is_branch e = match (block f e).term with Branch _ -> true | _ -> false in
  let tests =
    List.filter
      (fun e -> is_branch e && List.for_all (Dom.dominates d e) latches)
      (IS.elements body)
  in
  let invariant = function
    | Imm _ -> true
    | Temp t -> (
      match Hashtbl.find_opt defs t with None -> true | Some (b, _) -> not (IS.mem b body))
  in
  let iv_test (p : phi) =
    match List.sort_uniq compare (List.map (fun t -> List.assoc_opt t p.args) latches) with
    | [ Some (Temp i2) ] -> (
      match Hashtbl.find_opt defs i2 with
      | Some (_, q) when steps q p.dst ->
        List.exists (fun e -> leaves (block f e).term [ p.dst; i2 ] body invariant) tests
      | _ -> false)
    | _ -> false
  in
  List.exists iv_test (block f h).phis

(* The blocks whose terminator is live because it closes a cycle that may not
   end: an edge to a block not later in reverse postorder, unless it is a
   back edge of a counted loop. *)
let cycle_anchors (f : function_) (d : Dom.t) defs =
  let num = Hashtbl.create 16 in
  List.iteri (fun i b -> Hashtbl.replace num b i) d.rpo;
  let latches = Hashtbl.create 8 in
  let succs b = successors (block f b).term in
  List.iter
    (fun b -> List.iter (fun s -> if Dom.dominates d s b then Tbl.push latches s b) (succs b))
    (List.rev d.rpo);
  let finite = Hashtbl.create 8 in
  Hashtbl.iter (fun h ts -> if counted f d h ts defs then Hashtbl.replace finite h ()) latches;
  let closes b s =
    Hashtbl.find num s <= Hashtbl.find num b
    && not (Hashtbl.mem finite s && Dom.dominates d s b)
  in
  List.fold_left
    (fun acc b -> if List.exists (closes b) (succs b) then IS.add b acc else acc)
    IS.empty d.rpo

(* Section: mark and sweep. *)

type marks = {
  useful : (block_id, unit) Hashtbl.t;
  live : (temp, unit) Hashtbl.t;
  live_terms : (block_id, unit) Hashtbl.t;  (** the blocks whose terminator is live *)
  mutable temps : temp list;  (** live temps whose definitions are still to be marked *)
  mutable blocks : block_id list;  (** useful blocks whose dependences are still to be marked *)
}

let use m ts =
  List.iter
    (fun t ->
      if not (Hashtbl.mem m.live t) then begin
        Hashtbl.replace m.live t ();
        m.temps <- t :: m.temps
      end)
    ts

let make_useful m b =
  if not (Hashtbl.mem m.useful b) then begin
    Hashtbl.replace m.useful b ();
    m.blocks <- b :: m.blocks
  end

let live_term (f : function_) m b =
  if not (Hashtbl.mem m.live_terms b) then begin
    Hashtbl.replace m.live_terms b ();
    use m (term_uses (block f b).term);
    make_useful m b
  end

(* Mark until both work lists are empty: a live temp's definition, a useful
   block's control dependences. *)
let rec propagate (f : function_) pd defs reached m =
  match (m.temps, m.blocks) with
  | t :: rest, _ ->
    m.temps <- rest;
    (match Hashtbl.find_opt defs t with
     | None -> ()  (* a parameter or the static link *)
     | Some (b, q) ->
       use m (uses q);
       make_useful m b;
       (match q with
        | Phi p -> List.iter (fun (k, _) -> if IS.mem k reached then make_useful m k) p.args
        | _ -> ()));
    propagate f pd defs reached m
  | [], b :: rest ->
    m.blocks <- rest;
    IS.iter (live_term f m) (Hashtbl.find pd.rdf b);
    propagate f pd defs reached m
  | [], [] -> ()

(* The quads with an effect, the returns, the blocks that never reach a
   return and those that close a cycle that may not end; then propagate. *)
let mark (f : function_) (d : Dom.t) pd defs =
  let m =
    { useful = Hashtbl.create 16; live = Hashtbl.create 64; live_terms = Hashtbl.create 16;
      temps = []; blocks = [] }
  in
  let endless = cycle_anchors f d defs in
  List.iter
    (fun b ->
      let blk = block f b in
      List.iter
        (fun q -> if not (Simple.removable q) then (use m (uses q); make_useful m b))
        blk.body;
      match blk.term with
      | Ret _ -> live_term f m b
      | _ -> if IS.mem b pd.stuck || IS.mem b endless then live_term f m b)
    d.rpo;
  propagate f pd defs (IS.of_list d.rpo) m;
  m

(* The nearest post-dominator of [b] that is useful. *)
let nearest_useful pd m b =
  let rec up p =
    if Hashtbl.mem m.useful p then p
    else if p = exit_ then failwith (Printf.sprintf "adce: no useful post-dominator of B%d" b)
    else up (Hashtbl.find pd.ipdom p)
  in
  up (Hashtbl.find pd.ipdom b)

(* Remove what is not live from one block; a branch that is not live becomes
   a jump.  Whether anything changed. *)
let sweep_block (f : function_) pd m b =
  let blk = block f b in
  let live t = Hashtbl.mem m.live t in
  let n = List.length blk.phis + List.length blk.body in
  blk.phis <- List.filter (fun p -> live p.dst) blk.phis;
  blk.body <-
    List.filter (fun q -> (not (Simple.removable q)) || List.exists live (defs q)) blk.body;
  List.iter
    (function Call ({ dst = Some d; _ } as r) when not (live d) -> r.dst <- None | _ -> ())
    blk.body;
  let changed = n <> List.length blk.phis + List.length blk.body in
  match blk.term with
  | Branch _ when not (Hashtbl.mem m.live_terms b) ->
    blk.term <- Jump { target = nearest_useful pd m b };
    true
  | _ -> changed

let adce (f : function_) : bool =
  let d = Dom.dominators f in
  let pd = postdominators f d.rpo in
  let defs = definitions f d.rpo in
  let m = mark f d pd defs in
  let changed = List.fold_left (fun c b -> sweep_block f pd m b || c) false d.rpo in
  if changed then ignore (Cfg.remove_unreachable f);
  changed
