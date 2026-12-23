(* Partial redundancy elimination by lazy code motion.

   Python counterpart: Sable/sable/opt/pre.py.
   Book: Sable/doc/24-pre.md.
   Algorithm: Knoop, Rüthing and Steffen, "Lazy Code Motion" (1992) and "Optimal Code
   Motion" (1994), in the edge-based form of Cooper and Torczon, Engineering a Compiler,
   §10.3; Muchnick, ch. 13.3.

   Four data-flow problems over bit vectors (one bit per expression): availability,
   anticipability (its least solution, so that nothing goes before a loop that may never
   end), Earliest on the edges, and Later.  Insert(i, j) = Later(i, j) - LaterIn(j);
   Delete(k) = UE(k) - LaterIn(k).  Keys are lexical over SSA temps; a value with several
   definitions after the motion is joined by φs, pruned by liveness. *)

open Sable_ir
open Quad

(* Bit vectors over the expressions, one bool each. *)
module Bits = struct
  type t = bool array

  let make n v = Array.make n v
  let union = Array.map2 ( || )
  let inter = Array.map2 ( && )
  let diff = Array.map2 (fun x y -> x && not y)
  let is_empty = Array.for_all not

  let members a =
    List.rev (snd (Array.fold_left (fun (i, l) x -> (i + 1, if x then i :: l else l)) (0, []) a))
end

(* Expressions and their keys. *)

type kv = KT of temp | KI of int64

type key = KBin of op * kv * kv | KCheck of int * op * kv * kv

let kv = function Imm v -> KI v | Temp t -> KT t
let commutative = [ ADD; MUL; AND; OR; XOR; EQ; NE ]

(* What a quad computes, if lazy code motion may move it. *)
let key = function
  | Bin { op; a; b; _ } ->
    let x = kv a and y = kv b in
    let x, y = if List.mem op commutative && compare y x < 0 then (y, x) else (x, y) in
    Some (KBin (op, x, y))
  | Check { code; rel; a; b } -> Some (KCheck (code, rel, kv a, kv b))
  | _ -> None

(* The expressions of a routine, numbered in the order they first appear. *)
type exprs = {
  index : (key, int) Hashtbl.t;
  first : quad array;  (** each one's first computation: what an insertion copies *)
  checks : bool array;  (** which are checks *)
  users : (temp, int list) Hashtbl.t;  (** the expressions each temp is an operand of *)
}

let number index q =
  match key q with Some k -> Hashtbl.find_opt index k | None -> None

let expressions (f : function_) rpo =
  let index = Hashtbl.create 64 and users = Hashtbl.create 64 in
  let first = ref [] in
  let see q =
    match key q with
    | Some k when not (Hashtbl.mem index k) ->
      let n = Hashtbl.length index in
      Hashtbl.replace index k n;
      first := q :: !first;
      List.iter (fun t -> Tbl.push users t n) (uses q)
    | _ -> ()
  in
  List.iter (fun b -> List.iter see (block f b).body) rpo;
  let first = Array.of_list (List.rev !first) in
  let checks = Array.map (function Check _ -> true | _ -> false) first in
  { index; first; checks; users }

(* What one block does to each expression. *)
type local = {
  ue : Bits.t;  (** computed before anything kills it: upwards exposed *)
  de : Bits.t;  (** computed after the last thing that kills it: downwards exposed *)
  kill : Bits.t;  (** an operand defined, or (for a check) a call or another check *)
}

let local ex (blk : block) =
  let n = Array.length ex.first in
  let l = { ue = Bits.make n false; de = Bits.make n false; kill = Bits.make n false } in
  let kill i =
    l.kill.(i) <- true;
    l.de.(i) <- false
  in
  let kill_users t = List.iter kill (Tbl.list ex.users t) in
  List.iter (fun p -> kill_users p.dst) blk.phis;
  let quad q =
    let own = number ex.index q in
    Option.iter
      (fun i ->
        if not l.kill.(i) then l.ue.(i) <- true;
        l.de.(i) <- true)
      own;
    List.iter kill_users (defs q);
    let other_checks except = Array.iteri (fun i c -> if c && Some i <> except then kill i) in
    match q with
    | Call _ -> other_checks None ex.checks
    | Check _ -> other_checks own ex.checks
    | _ -> ()
  in
  List.iter quad blk.body;
  l

(* Lazy code motion: the four data-flow problems. *)

type graph = {
  rpo : block_id list;
  succs : (block_id, block_id list) Hashtbl.t;
  preds : (block_id, block_id list) Hashtbl.t;
  loc : (block_id, local) Hashtbl.t;
  n : int;  (** how many expressions *)
}

(* Solve [out.(b) = step b] over [order] until nothing changes. *)
let solve order (table : (block_id, Bits.t) Hashtbl.t) step =
  let changed = ref true in
  while !changed do
    changed := false;
    List.iter
      (fun b ->
        let v = step b in
        if v <> Hashtbl.find table b then begin
          Hashtbl.replace table b v;
          changed := true
        end)
      order
  done

let meet over init = List.fold_left (fun acc x -> Bits.inter acc (over x)) init

(* Availability at the end of each block: the greatest solution. *)
let availability g =
  let out = Hashtbl.create 64 in
  List.iter (fun b -> Hashtbl.replace out b (Bits.make g.n true)) g.rpo;
  let entry = List.hd g.rpo in
  Hashtbl.replace out entry (Hashtbl.find g.loc entry).de;
  solve (List.tl g.rpo) out (fun b ->
      let l = Hashtbl.find g.loc b in
      let into = meet (Hashtbl.find out) (Bits.make g.n true) (Hashtbl.find g.preds b) in
      Bits.union l.de (Bits.diff into l.kill));
  out

(* Anticipability at the start and at the end of each block: the least solution. *)
let anticipability g =
  let ant_in = Hashtbl.create 64 and ant_out = Hashtbl.create 64 in
  List.iter (fun b -> Hashtbl.replace ant_in b (Bits.make g.n false)) g.rpo;
  solve (List.rev g.rpo) ant_in (fun b ->
      let l = Hashtbl.find g.loc b in
      let succs = Hashtbl.find g.succs b in
      let out = meet (Hashtbl.find ant_in) (Bits.make g.n (succs <> [])) succs in
      Hashtbl.replace ant_out b out;
      Bits.union l.ue (Bits.diff out l.kill));
  (ant_in, ant_out)

(* What to insert on each edge (in the order of [rpo] and the successors) and to delete
   in each block. *)
type motion = {
  insert : ((block_id * block_id) * Bits.t) list;
  delete : (block_id, Bits.t) Hashtbl.t;
}

let lazy_code_motion g =
  let avail_out = availability g in
  let ant_in, ant_out = anticipability g in
  let loc = Hashtbl.find g.loc in
  let earliest i j =
    Bits.inter
      (Bits.diff (Hashtbl.find ant_in j) (Hashtbl.find avail_out i))
      (Bits.union (loc i).kill (Bits.diff (Bits.make g.n true) (Hashtbl.find ant_out i)))
  in
  (* the entry is entered on an edge from outside, where all it anticipates is earliest *)
  let later_in = Hashtbl.create 64 in
  List.iter (fun b -> Hashtbl.replace later_in b (Bits.make g.n true)) g.rpo;
  let entry = List.hd g.rpo in
  Hashtbl.replace later_in entry (Hashtbl.find ant_in entry);
  let later i j = Bits.union (earliest i j) (Bits.diff (Hashtbl.find later_in i) (loc i).ue) in
  solve (List.tl g.rpo) later_in (fun b ->
      meet (fun p -> later p b) (Bits.make g.n true) (Hashtbl.find g.preds b));
  let insert =
    List.concat_map
      (fun i ->
        List.filter_map
          (fun j ->
            let s = Bits.diff (later i j) (Hashtbl.find later_in j) in
            if Bits.is_empty s then None else Some ((i, j), s))
          (Hashtbl.find g.succs i))
      g.rpo
  in
  let delete = Hashtbl.create 16 in
  List.iter
    (fun b ->
      let s = Bits.diff (loc b).ue (Hashtbl.find later_in b) in
      if not (Bits.is_empty s) then Hashtbl.replace delete b s)
    g.rpo;
  { insert; delete }

(* Placing the insertions. *)

(* A new block on the edge i -> j; j's φs name it in i's place. *)
let split (f : function_) i j =
  let m = new_block f in
  m.term <- Jump { target = j };
  (match (block f i).term with
   | Branch r ->
     if r.then_ = j then r.then_ <- m.id;
     if r.else_ = j then r.else_ <- m.id
   | _ -> invalid_arg "Pre.split");
  List.iter
    (fun p ->
      let v = phi_get p i in
      phi_remove p i;
      phi_set p m.id v)
    (block f j).phis;
  m.id

(* What goes at the end of each block (in the order placed): what is inserted on every
   edge out of a block goes at its end, once, and the rest on a new block on its edge. *)
let place (f : function_) rpo n insert =
  let on i j = Option.value (List.assoc_opt (i, j) insert) ~default:(Bits.make n false) in
  let from i =
    let out = successors (block f i).term in
    let common = List.fold_left (fun acc j -> Bits.inter acc (on i j)) (Bits.make n true) out in
    let at_end = if out <> [] && not (Bits.is_empty common) then [ (i, common) ] else [] in
    let edge j =
      let rest = Bits.diff (on i j) common in
      if Bits.is_empty rest then None else Some (split f i j, rest)
    in
    at_end @ List.filter_map edge out
  in
  List.concat_map from rpo

(* Another computation of what q computes, into a new temp. *)
let copy (f : function_) = function
  | Bin { op; a; b; _ } -> Bin { dst = new_temp f; op; a; b }
  | Check { code; rel; a; b } -> Check { code; rel; a; b }
  | _ -> invalid_arg "Pre.copy"

(* The values: φs where the definitions meet (pruned SSA), and SSA renaming asked block
   by block. *)

(* Where each value is live on entry: a deleted computation reads it, and a block that
   defines it ends its life backwards. *)
let live_in (f : function_) (d : Dom.t) n defs delete =
  let live = Hashtbl.create 64 in
  List.iter (fun b -> Hashtbl.replace live b (Bits.make n false)) d.rpo;
  let get tbl b = Tbl.find_or tbl b ~default:(Bits.make n false) in
  solve (List.rev d.rpo) live (fun b ->
      let out =
        List.fold_left
          (fun acc s -> Bits.union acc (Hashtbl.find live s))
          (Bits.make n false) (successors (block f b).term)
      in
      Bits.union (get delete b) (Bits.diff out (get defs b)));
  live

(* The blocks in the iterated dominance frontier of [starts]. *)
let iterated_frontier (d : Dom.t) starts =
  let seen = Hashtbl.create 16 and wanted = Hashtbl.create 16 in
  let rec go = function
    | [] -> ()
    | b :: rest ->
      let next = ref rest in
      Probe_set.iter
        (fun y ->
          Hashtbl.replace wanted y ();
          if not (Hashtbl.mem seen y) then begin
            Hashtbl.replace seen y ();
            next := y :: !next
          end)
        (Hashtbl.find d.frontier b);
      go !next
  in
  List.iter (fun b -> Hashtbl.replace seen b ()) starts;
  go starts;
  wanted

(* A new temp for each φ a value needs, in the order of [rpo] and of the expressions. *)
let place_phis (f : function_) (d : Dom.t) n values defs delete =
  let live = live_in f d n defs delete in
  let defined e b = (Tbl.find_or defs b ~default:(Bits.make n false)).(e) in
  let wanted =
    List.map (fun e -> (e, iterated_frontier d (List.filter (defined e) d.rpo))) values
  in
  let phis = Hashtbl.create 16 in
  List.iter
    (fun b ->
      List.iter
        (fun (e, w) ->
          if Hashtbl.mem w b && (Hashtbl.find live b).(e) then
            Hashtbl.replace phis (b, e) (new_temp f))
        wanted)
    d.rpo;
  phis

type values = {
  idom : (block_id, block_id) Hashtbl.t;
  phis : (block_id * int, temp) Hashtbl.t;
  ends : (block_id * int, temp) Hashtbl.t;  (** what holds a value at the end of a block *)
}

(* The temp that holds expression e where block b starts: its φ there, or what the
   immediate dominator holds at its end. *)
let rec at_start v b e =
  match Hashtbl.find_opt v.phis (b, e) with
  | Some t -> t
  | None ->
    let up = Hashtbl.find v.idom b in
    if up = b then failwith "Pre: a value used where no definition reaches";
    at_end v up e

and at_end v b e =
  match Hashtbl.find_opt v.ends (b, e) with Some t -> t | None -> at_start v b e

(* The value each block leaves: what was inserted there, or its first computation that
   stays. *)
let value_ends (f : function_) (d : Dom.t) ex made is_value delete =
  let n = Array.length ex.first in
  let ends = Hashtbl.copy made in
  let block_ends b =
    let gone = Array.copy (Tbl.find_or delete b ~default:(Bits.make n false)) in
    let see q =
      match number ex.index q with
      | Some e ->
        if is_value.(e) && (not (Hashtbl.mem ends (b, e))) && not gone.(e) then
          Hashtbl.replace ends (b, e) (List.hd (defs q));
        gone.(e) <- false
      | None -> ()
    in
    List.iter see (block f b).body
  in
  List.iter block_ends d.rpo;
  ends

(* A block without its deleted computations: a value becomes a copy, a check goes. *)
let delete_in (f : function_) ex v b gone =
  let gone = Array.copy gone in
  let keep q =
    match number ex.index q with
    | Some e when gone.(e) -> (
      gone.(e) <- false;
      match q with
      | Check _ -> None
      | _ -> Some (Copy { dst = List.hd (defs q); src = Temp (at_start v b e) }))
    | _ -> Some q
  in
  (block f b).body <- List.filter_map keep (block f b).body

(* Insert, delete, and join with φs the values that a deleted computation reads. *)
let rewrite (f : function_) ex ends delete defined is_value =
  let made = Hashtbl.create 16 in
  List.iter
    (fun (b, s) ->
      let blk = block f b in
      List.iter
        (fun e ->
          let q = copy f ex.first.(e) in
          blk.body <- blk.body @ [ q ];
          if is_value.(e) then Hashtbl.replace made (b, e) (List.hd (defs q)))
        (Bits.members s))
    ends;
  let d = Dom.dominators f in
  let values = Bits.members is_value in
  let phis = place_phis f d (Array.length ex.first) values defined delete in
  let v = { idom = d.idom; phis; ends = value_ends f d ex made is_value delete } in
  List.iter
    (fun b ->
      List.iter
        (fun e ->
          match Hashtbl.find_opt phis (b, e) with
          | Some t ->
            let args = List.map (fun p -> (p, Temp (at_end v p e))) (Dom.preds d b) in
            (block f b).phis <- (block f b).phis @ [ { dst = t; args } ]
          | None -> ())
        values)
    d.rpo;
  Hashtbl.iter (delete_in f ex v) delete

(* The expressions a block computes. *)
let computed ex n (blk : block) =
  let s = Bits.make n false in
  List.iter (fun q -> Option.iter (fun e -> s.(e) <- true) (number ex.index q)) blk.body;
  s

(* The values a definition of each block gives: its computations that stay, and what is
   inserted at its end. *)
let definitions (f : function_) ex ends delete is_value =
  let n = Array.length ex.first in
  let at_end = Hashtbl.of_seq (List.to_seq ends) in
  let defs = Hashtbl.create 64 in
  List.iter
    (fun (blk : block) ->
      let gone = Tbl.find_or delete blk.id ~default:(Bits.make n false) in
      let inserted = Tbl.find_or at_end blk.id ~default:(Bits.make n false) in
      Hashtbl.replace defs blk.id
        (Bits.inter is_value (Bits.union (Bits.diff (computed ex n blk) gone) inserted)))
    (blocks f);
  defs

(* Lazy code motion over the reachable blocks; the motion, if anything moves. *)
let motion (f : function_) ex rpo preds =
  let succs = Hashtbl.create 64 and loc = Hashtbl.create 64 in
  List.iter
    (fun b ->
      Hashtbl.replace succs b (successors (block f b).term);
      Hashtbl.replace loc b (local ex (block f b)))
    rpo;
  let m = lazy_code_motion { rpo; succs; preds; loc; n = Array.length ex.first } in
  if m.insert = [] && Hashtbl.length m.delete = 0 then None else Some m

(* Partial redundancy elimination: whether anything moved.  A routine whose entry is a
   join, or with blocks no one reaches, is left as it is. *)
let pre (f : function_) : bool =
  let rpo = Cfg.reachable f in
  let preds = predecessors f in
  let ex = expressions f rpo in
  let n = Array.length ex.first in
  if Hashtbl.find preds f.entry <> [] || List.length rpo <> List.length (blocks f) || n = 0
  then false
  else
    match motion f ex rpo preds with
    | None -> false
    | Some m ->
      let ends = place f rpo n m.insert in
      let union = List.fold_left Bits.union (Bits.make n false) in
      let deleted = union (Hashtbl.fold (fun _ s acc -> s :: acc) m.delete []) in
      let is_value = Bits.diff (Bits.union deleted (union (List.map snd ends))) ex.checks in
      rewrite f ex ends m.delete (definitions f ex ends m.delete is_value) is_value;
      true
