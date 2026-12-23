open Cdfg

type key = Kvar of int | Kelem of int * int | Ktmp of int

(* A block under construction: phis and the reversed body kept apart. *)
type pblock = {
  mutable phis : (value * (int * value) list ref) list;
  mutable body : instr list;               (* reversed *)
  mutable pterm : term option;
  mutable ppreds : int list;               (* in order of arrival *)
  mutable ploop : loop_info option;
  mutable sealed : bool;
  mutable incomplete : (key * value) list;
}

type t = {
  mutable blocks : pblock array;
  mutable nblocks : int;
  mutable cur : int;
  mutable nvalues : int;
  mutable ntmp : int;
  defs : (key * int, value) Hashtbl.t;
  consts : (int * int * bool, value) Hashtbl.t;
  const_val : (int, int) Hashtbl.t;
  replaced : (int, value) Hashtbl.t;
}

let make_block _ = { phis = []; body = []; pterm = None; ppreds = []; ploop = None;
                      sealed = false; incomplete = [] }

let new_block b =
  if b.nblocks = Array.length b.blocks then
    b.blocks <- Array.init (2 * b.nblocks) (fun i ->
        if i < b.nblocks then b.blocks.(i) else make_block i);
  let id = b.nblocks in
  b.blocks.(id) <- make_block id;
  b.nblocks <- id + 1;
  id

let create () =
  let b = { blocks = Array.init 16 make_block; nblocks = 0; cur = 0; nvalues = 0; ntmp = 0;
            defs = Hashtbl.create 64; consts = Hashtbl.create 32; const_val = Hashtbl.create 32;
            replaced = Hashtbl.create 16 } in
  let e = new_block b in
  b.blocks.(e).sealed <- true;
  b

let current b = b.cur
let switch b id = b.cur <- id
let blk b id = b.blocks.(id)
let set_loop b id l = (blk b id).ploop <- Some l
let fresh_tmp b = b.ntmp <- b.ntmp + 1; Ktmp b.ntmp

let new_value b (width, signed) =
  b.nvalues <- b.nvalues + 1;
  { id = b.nvalues; width; signed }

let rec find b v = match Hashtbl.find_opt b.replaced v.id with Some w -> find b w | None -> v

let const b c (w, s) =
  let c = Hwops.norm w s c in
  match Hashtbl.find_opt b.consts (c, w, s) with
  | Some v -> v
  | None ->
      let v = new_value b (w, s) in
      let e = blk b 0 in
      e.body <- { dst = Some v; op = Const c } :: e.body;
      Hashtbl.replace b.consts (c, w, s) v;
      Hashtbl.replace b.const_val v.id c;
      v

let const_of b v = Hashtbl.find_opt b.const_val (find b v).id

let write b key v = Hashtbl.replace b.defs (key, b.cur) v

(* ---------- reading variables ---------- *)

let rec read_in b key ty id =
  match Hashtbl.find_opt b.defs (key, id) with
  | Some v -> find b v
  | None -> read_recursive b key ty id

and read_recursive b key ty id =
  let p = blk b id in
  let v =
    if not p.sealed then (
      let phi = new_value b ty in
      p.phis <- (phi, ref []) :: p.phis;
      p.incomplete <- (key, phi) :: p.incomplete;
      phi)
    else
      match p.ppreds with
      | [] -> const b 0 ty                  (* never written: the entry's default *)
      | [ q ] -> read_in b key ty q
      | _ ->
          let phi = new_value b ty in
          p.phis <- (phi, ref []) :: p.phis;
          Hashtbl.replace b.defs (key, id) phi;
          add_operands b key ty id phi
  in
  Hashtbl.replace b.defs (key, id) v;
  v

and add_operands b key ty id phi =
  let p = blk b id in
  let ops = List.assq phi p.phis in
  ops := List.map (fun q -> (q, read_in b key ty q)) p.ppreds;
  try_remove_trivial b id phi

and try_remove_trivial b id phi =
  let p = blk b id in
  let ops = !(List.assq phi p.phis) in
  let same = List.fold_left (fun (acc : [ `None | `One of value | `Many ]) (_, v) ->
      let v = find b v in
      match acc with
      | `Many -> `Many
      | _ when v.id = phi.id -> acc
      | `None -> `One v
      | `One s when s.id = v.id -> acc
      | `One _ -> `Many) `None ops in
  match same with
  | `Many -> phi
  | `None -> phi
  | `One s ->
      p.phis <- List.filter (fun (x, _) -> x.id <> phi.id) p.phis;
      Hashtbl.replace b.replaced phi.id s;
      s

let read b key ty = read_in b key ty b.cur

let seal b id =
  let p = blk b id in
  if not p.sealed then (
    p.sealed <- true;
    List.iter (fun (key, phi) ->
        ignore (add_operands b key (phi.width, phi.signed) id phi)) (List.rev p.incomplete);
    p.incomplete <- [])

let terminate b t =
  let p = blk b b.cur in
  assert (p.pterm = None);
  p.pterm <- Some t;
  let add s = let q = blk b s in q.ppreds <- q.ppreds @ [ b.cur ] in
  match t with
  | Jump s -> add s
  | Branch (_, s1, s2) -> add s1; if s2 <> s1 then add s2
  | Return _ -> ()

(* ---------- emitting ---------- *)

let fold b op (d : value) =
  let c v = const_of b v in
  match op with
  | Bin (o, x, y) -> (
      match (c x, c y) with Some a, Some e -> Some (Hwops.bin o d x a e) | _ -> None)
  | Not x -> Option.map (Hwops.not_ d) (c x)
  | Ext x -> Option.map (Hwops.ext d) (c x)
  | Mux (s, x, y) -> (
      match c s with Some s -> c (if s <> 0 then x else y) | None -> None)
  | _ -> None

let emit b op ty =
  let op = map_operands (find b) op in
  let d = { id = 0; width = fst ty; signed = snd ty } in
  match fold b op d with
  | Some k -> const b k ty
  | None ->
      let v = new_value b ty in
      let p = blk b b.cur in
      p.body <- { dst = Some v; op } :: p.body;
      v

let emit_effect b op =
  let p = blk b b.cur in
  p.body <- { dst = None; op = map_operands (find b) op } :: p.body

let finish b =
  Array.init b.nblocks (fun i ->
      let p = b.blocks.(i) in
      let phis = List.rev_map (fun (v, ops) -> { dst = Some v; op = Phi !ops }) p.phis in
      let instrs = List.map (fun ins ->
          { ins with op = map_operands (find b) ins.op }) (phis @ List.rev p.body) in
      let term = match p.pterm with
        | Some (Branch (c, x, y)) -> Branch (find b c, x, y)
        | Some (Return (Some v)) -> Return (Some (find b v))
        | Some t -> t
        | None -> Return None in
      { bid = i; instrs; term; preds = p.ppreds; loop = p.ploop })
