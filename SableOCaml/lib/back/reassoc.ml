(* Reassociation of sums and products of integers, by rank.

   Python counterpart: Sable/sable/opt/reassoc.py.
   Book: Sable/doc/26-gvn.md §1.
   Algorithm: Briggs and Cooper, "Effective Partial Redundancy Elimination"
   (PLDI 1994); Cooper and Torczon, Engineering a Compiler, §8.4.

   Integer + - and * wrap and never trap, so any order of a sum or a product
   gives the same bits. A tree (a + - or * whose inner nodes are used once,
   by the same family, in the same block) is flattened into its leaves and
   rebuilt as a chain: a temp added and subtracted cancelled; the other
   leaves sorted by rank, so the invariant ones come first; the constants
   folded into one, after the leaves of the lowest rank (last when all have
   one rank). *)

open Sable_ir
open Quad

type family = Sum | Product

let family = function ADD | SUB -> Some Sum | MUL -> Some Product | _ -> None

(* A + - or * and the block it is in. *)
type node = { blk : block_id; dst : temp; op : op; a : operand; b : operand }

(* One link of a chain: op, left operand (None: the previous link's result), right operand. *)
type link = op * operand option * operand

(* What a tree becomes: a chain, or one value when nothing is left to compute. *)
type plan = Chain of link list | Value of operand

(* The rank of each temp, how many times each is used, the nodes, and the
   node that uses each temp a node uses. *)
type trees = {
  rank : (temp, int) Hashtbl.t;
  uses : (temp, int) Hashtbl.t;
  defs : (temp, node) Hashtbl.t;
  users : (temp, node) Hashtbl.t;
}

let count tbl t = Option.value (Hashtbl.find_opt tbl t) ~default:0
let rank tr t = count tr.rank t
let node_of blk = function Bin { dst; op; a; b } -> Some { blk; dst; op; a; b } | _ -> None

(* The node defining o, if o is an inner node of a tree of this family in this block. *)
let inner tr o blk fam =
  match o with
  | Temp t when count tr.uses t = 1 -> (
    match Hashtbl.find_opt tr.defs t with
    | Some n when n.blk = blk && family n.op = Some fam -> Some n
    | _ -> None)
  | _ -> None

(* Whether n is an inner node of a tree, which the tree's root rebuilds. *)
let is_inner tr n =
  count tr.uses n.dst = 1
  &&
  match Hashtbl.find_opt tr.users n.dst with
  | Some u -> u.blk = n.blk && family u.op = family n.op
  | None -> false

let fam_of n = Option.get (family n.op)

(* The leaves of n's tree, each with its sign (always 1 for products). *)
let rec leaves tr n sign acc =
  let sb = if n.op = SUB then -sign else sign in
  List.fold_left
    (fun acc (o, s) ->
      match inner tr o n.blk (fam_of n) with Some d -> leaves tr d s acc | None -> (s, o) :: acc)
    acc
    [ (n.a, sign); (n.b, sb) ]

(* The inner nodes of n's tree, added to gone. *)
let rec nodes tr n gone =
  List.iter
    (fun o ->
      Option.iter
        (fun d ->
          Hashtbl.replace gone d.dst ();
          nodes tr d gone)
        (inner tr o n.blk (fam_of n)))
    [ n.a; n.b ]

(* The tree of n as it is, if it is a chain (every left operand the previous link). *)
let rec chain tr n =
  if inner tr n.b n.blk (fam_of n) <> None then None
  else
    match inner tr n.a n.blk (fam_of n) with
    | None -> Some [ (n.op, Some n.a, n.b) ]
    | Some d -> Option.map (fun rest -> rest @ [ (n.op, None, n.b) ]) (chain tr d)

(* A link applying op and o to the previous result: a negative constant is subtracted. *)
let link_of first (op, o) =
  match op, o with
  | ADD, Imm v when v < 0L && v <> Int64.min_int -> (SUB, first, Imm (Int64.neg v))
  | _ -> (op, first, o)

(* The chain that starts from the first term's operand and applies each other
   term's op and operand in turn; with nothing to apply, the value. *)
let chain_of = function
  | [] -> invalid_arg "Reassoc.chain_of"
  | [ (_, first) ] -> Value first
  | (_, first) :: t :: rest -> Chain (link_of (Some first) t :: List.map (link_of None) rest)

let by_rank tr ts = List.sort (fun x y -> compare (rank tr x, x) (rank tr y, y)) ts

let operand_rank tr = function Temp t -> rank tr t | Imm _ -> 0

(* The terms with the constant c (unless it is the unit) after those of the
   lowest rank; last when all have one rank. *)
let with_constant tr terms op c unit =
  if c = unit then terms
  else
    let low = match terms with (_, o) :: _ -> operand_rank tr o | [] -> 0 in
    let lows, highs = List.partition (fun (_, o) -> operand_rank tr o = low) terms in
    if highs = [] then terms @ [ (op, Imm c) ] else lows @ ((op, Imm c) :: highs)

let product tr leaves =
  let c = List.fold_left (fun c (_, o) -> match o with Imm v -> Int64.mul c v | _ -> c) 1L leaves in
  let temps = by_rank tr (List.filter_map (function _, Temp t -> Some t | _ -> None) leaves) in
  if c = 0L then Value (Imm 0L)
  else chain_of (with_constant tr (List.map (fun t -> (MUL, Temp t)) temps) MUL c 1L)

(* The terms of a sum: each temp as many times as its net count, by rank. *)
let sum_terms tr leaves =
  let net = Hashtbl.create 8 in
  List.iter (function s, Temp t -> Hashtbl.replace net t (count net t + s) | _ -> ()) leaves;
  let ts = by_rank tr (Hashtbl.fold (fun t _ acc -> t :: acc) net []) in
  List.concat_map
    (fun t ->
      let n = count net t in
      List.init (abs n) (fun _ -> ((if n > 0 then ADD else SUB), Temp t)))
    ts

(* The first term added, and the others in order. *)
let rec first_added before = function
  | [] -> None
  | ((ADD, _) as x) :: rest -> Some (x, List.rev_append before rest)
  | x :: rest -> first_added (x :: before) rest

(* The first term added (the constant counts) goes first; with none, start from 0. *)
let sum tr leaves =
  let add c (s, o) = match o with Imm v -> Int64.add c (Int64.mul (Int64.of_int s) v) | _ -> c in
  let c = List.fold_left add 0L leaves in
  let terms = with_constant tr (sum_terms tr leaves) ADD c 0L in
  match first_added [] terms with
  | None -> chain_of ((ADD, Imm 0L) :: terms)
  | Some (first, rest) -> chain_of (first :: rest)

(* What computes n's tree: its leaves in rank order, the constant after the lowest rank. *)
let plan tr n =
  let ls = leaves tr n 1 [] in
  if n.op = MUL then product tr ls else sum tr ls

(* The quads of a plan; the last one defines dst. *)
let emit f dst = function
  | Value o -> [ Copy { dst; src = o } ]
  | Chain links ->
    let n = List.length links in
    let rec go i prev = function
      | [] -> []
      | (op, a, b) :: rest ->
        let t = if i = n - 1 then dst else new_temp f in
        let a = match a, prev with Some x, _ | None, Some x -> x | None, None -> assert false in
        Bin { dst = t; op; a; b } :: go (i + 1) (Some (Temp t)) rest
    in
    go 0 None links

(* One quad's rank, and the node it is. *)
let survey_quad tr b num q =
  let r =
    match q with
    | Load _ | Call _ -> num
    | _ -> List.fold_left (fun r t -> max r (rank tr t)) 0 (uses q)
  in
  List.iter (fun t -> Hashtbl.replace tr.rank t r) (defs q);
  match node_of b q with
  | Some n when family n.op <> None ->
    Hashtbl.replace tr.defs n.dst n;
    List.iter (fun t -> Hashtbl.replace tr.users t n) (uses q)
  | _ -> ()

(* The ranks, the use counts and the nodes of f. *)
let survey (f : function_) rpo =
  let tr =
    { rank = Hashtbl.create 64; uses = Hashtbl.create 64; defs = Hashtbl.create 64;
      users = Hashtbl.create 64 }
  in
  List.iter (fun t -> Hashtbl.replace tr.rank t 1) (f.params @ Option.to_list f.link);
  List.iteri
    (fun i b ->
      let blk = block f b in
      List.iter (fun (p : phi) -> Hashtbl.replace tr.rank p.dst (i + 1)) blk.phis;
      List.iter (survey_quad tr b (i + 1)) blk.body)
    rpo;
  List.iter
    (fun blk ->
      let used t = Hashtbl.replace tr.uses t (count tr.uses t + 1) in
      List.iter (fun (p : phi) -> List.iter used (uses (Phi p))) blk.phis;
      List.iter (fun q -> List.iter used (uses q)) blk.body;
      List.iter used (term_uses blk.term))
    (blocks f);
  tr

(* One quad of block b: itself, or the chain its tree becomes (inner nodes go to gone). *)
let rewrite f tr gone changed b q =
  match node_of b q with
  | Some n when family n.op <> None && not (is_inner tr n) -> (
    match plan tr n, chain tr n with
    | Chain l, Some l' when l = l' -> [ q ]
    | p, _ ->
      nodes tr n gone;
      changed := true;
      emit f n.dst p)
  | _ -> [ q ]

let reassoc (f : function_) : bool =
  let rpo = (Dom.dominators f).rpo in
  let tr = survey f rpo in
  let changed = ref false in
  List.iter
    (fun b ->
      let blk = block f b in
      let gone = Hashtbl.create 8 in
      let body = List.concat_map (rewrite f tr gone changed b) blk.body in
      blk.body <- List.filter (fun q -> not (List.exists (Hashtbl.mem gone) (defs q))) body)
    rpo;
  !changed
