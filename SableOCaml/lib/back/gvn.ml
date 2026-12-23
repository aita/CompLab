(* Optimistic global value numbering.

   Python counterpart: Sable/sable/opt/gvn.py.
   Book: Sable/doc/26-gvn.md §2.
   Algorithm: Simpson's RPO algorithm (Simpson 1996; Briggs, Cooper and
   Simpson, "Value Numbering", SPE 1997, §4), which finds the congruences
   of Alpern, Wegman and Zadeck (POPL 1988).

   Numbering: every temp's value number is a leader temp or a constant; a
   temp not numbered yet is ⊤. In reverse postorder, each definition's key
   (its op and its operands' numbers) is looked up in a table emptied at
   each pass; a φ whose numbered arguments agree takes their number. Repeat
   until nothing changes. Elimination: along the dominator tree, a
   definition whose number a dominating definition holds becomes a copy of
   it, as in Simple.dvnt. *)

open Sable_ir
open Quad

(* A value number as part of a key: temps before constants, as Python's (0, t) and (1, v). *)
type kv = KT of temp | KI of int64

type key =
  | KPhi of block_id * (block_id * kv option) list
  | KBin of op * kv * kv
  | KAddr of string
  | KFrame of slot_id option * kv option
  | KCheck of int * op * kv * kv

let kv = function Temp t -> KT t | Imm v -> KI v
let commutative = [ ADD; MUL; AND; OR; XOR; EQ; NE ]

(* The numbers: temp -> leader or constant (absent: ⊤). *)
type numbers = (temp, operand) Hashtbl.t

(* The number of an operand (a temp no definition numbers is its own). *)
let num_of (vn : numbers) = function
  | Temp t -> Option.value (Hashtbl.find_opt vn t) ~default:(Temp t)
  | o -> o

let find_or_add table key t =
  match Hashtbl.find_opt table key with
  | Some v -> v
  | None ->
    Hashtbl.replace table key (Temp t);
    Temp t

(* A φ's number: its numbered arguments' one number, or its key's; None while all are ⊤. *)
let phi_value vn table reached b (p : phi) =
  let arg (k, a) =
    match a with
    | Temp t -> (k, Hashtbl.find_opt vn t)
    | Imm _ -> (k, Some a)
  in
  let live = List.filter (fun (k, _) -> Hashtbl.mem reached k) p.args in
  let args = List.sort compare (List.map arg live) in
  match List.sort_uniq compare (List.filter_map snd args) with
  | [] -> None
  | [ v ] -> Some v
  | _ ->
    let key = KPhi (b, List.map (fun (k, v) -> (k, Option.map kv v)) args) in
    Some (find_or_add table key p.dst)

(* The number of what q defines. *)
let value vn table q t =
  match q with
  | Copy { src; _ } -> num_of vn src
  | Bin { op; a; b; _ } -> (
    match num_of vn a, num_of vn b with
    | Imm x, Imm y -> Imm (evaluate op x y)
    | x, y ->
      let x, y = (kv x, kv y) in
      let x, y = if List.mem op commutative && compare y x < 0 then (y, x) else (x, y) in
      find_or_add table (KBin (op, x, y)) t)
  | Addr { sym; _ } -> find_or_add table (KAddr sym) t
  | FrameAddr { slot; base; _ } ->
    find_or_add table (KFrame (slot, Option.map (fun b -> kv (num_of vn (Temp b))) base)) t
  | _ -> Temp t

(* Give t the number v; whether its number changed. *)
let set vn t = function
  | Some v when Hashtbl.find_opt vn t <> Some v ->
    Hashtbl.replace vn t v;
    true
  | _ -> false

(* One pass over the blocks in reverse postorder; whether any number changed. *)
let pass (f : function_) vn reached rpo =
  let table = Hashtbl.create 64 in
  List.fold_left
    (fun changed b ->
      let blk = block f b in
      let changed =
        List.fold_left (fun c p -> set vn p.dst (phi_value vn table reached b p) || c) changed
          blk.phis
      in
      let define q c t = set vn t (Some (value vn table q t)) || c in
      List.fold_left (fun c q -> List.fold_left (define q) c (defs q)) changed blk.body)
    false rpo

(** The value number of every temp defined in a reachable block. *)
let number (f : function_) rpo : numbers =
  let vn = Hashtbl.create 64 in
  List.iter (fun t -> Hashtbl.replace vn t (Temp t)) (f.params @ Option.to_list f.link);
  let reached = Hashtbl.create 64 in
  List.iter (fun b -> Hashtbl.replace reached b ()) rpo;
  while pass f vn reached rpo do
    ()
  done;
  vn

(* The scoped tables of elimination: leader -> the temp that holds its value
   here, and the checks made on the way here. *)
type scope = { avail : (temp, temp) Hashtbl.t; checks : (key, unit) Hashtbl.t }

(* What t can be a copy of: a constant, or a dominating temp with its value;
   None makes t the holder of its value (noted in added). *)
let holder vn sc added t =
  match num_of vn (Temp t) with
  | Imm _ as c -> Some c
  | Temp v -> (
    match Hashtbl.find_opt sc.avail v with
    | Some h -> Some (Temp h)
    | None ->
      Hashtbl.replace sc.avail v t;
      added := `Avail v :: !added;
      None)

(* One quad of the body: itself, a copy, or nothing (a check made before). *)
let eliminate_quad vn sc added changed q =
  match q with
  | Check { code; rel; a; b } ->
    let key = KCheck (code, rel, kv (num_of vn a), kv (num_of vn b)) in
    if Hashtbl.mem sc.checks key then begin
      changed := true;
      None
    end
    else begin
      Hashtbl.replace sc.checks key ();
      added := `Check key :: !added;
      Some q
    end
  | _ when is_pure q -> (
    let dst = List.hd (defs q) in
    match holder vn sc added dst, q with
    | None, _ -> Some q
    | Some h, Copy { src; _ } when src = h -> Some q
    | Some h, _ ->
      changed := true;
      Some (Copy { dst; src = h }))
  | _ ->
    (* a load or a call: the leader of its own value *)
    List.iter (fun t -> ignore (holder vn sc added t)) (defs q);
    Some q

(* Elimination in one block; what it made available, to be forgotten after its subtree. *)
let eliminate_block vn sc changed (blk : block) =
  let added = ref [] in
  let kept, copies =
    List.fold_left
      (fun (kept, copies) (p : phi) ->
        match holder vn sc added p.dst with
        | None -> (p :: kept, copies)
        | Some h ->
          changed := true;
          (kept, Copy { dst = p.dst; src = h } :: copies))
      ([], []) blk.phis
  in
  let body = List.filter_map (eliminate_quad vn sc added changed) blk.body in
  blk.phis <- List.rev kept;
  blk.body <- List.rev copies @ body;
  !added

let gvn (f : function_) : bool =
  let d = Dom.dominators f in
  let vn = number f d.rpo in
  let sc = { avail = Hashtbl.create 64; checks = Hashtbl.create 16 } in
  let changed = ref false in
  let rec walk b =
    let added = eliminate_block vn sc changed (block f b) in
    List.iter walk (Dom.children d b);
    List.iter
      (function `Avail v -> Hashtbl.remove sc.avail v | `Check k -> Hashtbl.remove sc.checks k)
      added
  in
  walk f.entry;
  !changed
