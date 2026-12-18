(* Sparse conditional constant propagation.

   Python counterpart: Sable/sable/opt/sccp.py.  Book: Sable/doc/05-scalar.md §1.
   Algorithm: Wegman and Zadeck, "Constant propagation with conditional
   branches" (TOPLAS 1991); Appel, Modern Compiler Implementation, §19.3.

   Each temp has a lattice value: Top (no definition seen yet), a constant,
   or Bot (varies).  Each CFG edge is executable or not.  Two worklists drive
   it: a newly executable edge makes its target's φs and (the first time the
   block is reached) its whole body be evaluated; a temp whose value went
   down the lattice makes its uses be evaluated again.  Afterwards temps with
   constant values become immediates, branches with a constant condition
   become jumps, blocks never reached are deleted, and checks that always
   pass are removed.  Entry point: [sccp]. *)

open Sable_ir
open Quad

type lat = Top | Bot | Const of int64

let meet a b =
  match a, b with
  | Top, x | x, Top -> x
  | Const x, Const y when x = y -> a
  | _ -> Bot

(* A use of a temp: a φ, a body instruction, or the terminator of a block. *)
type item = IPhi of phi | IQuad of quad | ITerm

(* The state of one run of the analysis: made by [create], mutated until the worklists are empty. *)
type t = {
  f : function_;
  value : (temp, lat) Hashtbl.t;  (** the lattice value of every temp (absent: Top) *)
  exec_edges : (block_id * block_id, unit) Hashtbl.t;  (** the edges found executable *)
  reached : (block_id, unit) Hashtbl.t;  (** the blocks found reachable *)
  users : (temp, (block_id * item) list) Hashtbl.t;  (* temp -> its uses, in code order *)
  mutable edge_work : (block_id * block_id) list;  (** the CFG worklist *)
  mutable ssa_work : temp list;  (** the SSA worklist: temps whose value changed *)
}

let create (f : function_) =
  let users = Hashtbl.create 64 in
  let add_user t x = Tbl.push users t x in
  List.iter
    (fun b ->
      List.iter (fun p -> List.iter (fun t -> add_user t (b.id, IPhi p)) (uses (Phi p))) b.phis;
      List.iter (fun q -> List.iter (fun t -> add_user t (b.id, IQuad q)) (uses q)) b.body;
      List.iter (fun t -> add_user t (b.id, ITerm)) (term_uses b.term))
    (blocks f);
  Hashtbl.filter_map_inplace (fun _ l -> Some (List.rev l)) users;
  let value = Hashtbl.create 64 in
  (* the parameters and the static link vary *)
  List.iter (fun t -> Hashtbl.replace value t Bot) f.params;
  Option.iter (fun t -> Hashtbl.replace value t Bot) f.link;
  { f; value; exec_edges = Hashtbl.create 64; reached = Hashtbl.create 16; users;
    edge_work = [ (-1, f.entry) ]; ssa_work = [] }

let get s = function Imm v -> Const v | Temp t -> Tbl.find_or s.value t ~default:Top

(* Lower t's value to (its meet with) v; if it changed, its uses go on the SSA worklist. *)
let set s t v =
  let old = get s (Temp t) in
  let nw = if old <> Top then meet old v else v in
  if nw <> old then begin
    Hashtbl.replace s.value t nw;
    s.ssa_work <- t :: s.ssa_work
  end

let push s e = s.edge_work <- e :: s.edge_work

(* Evaluate one item of block b. *)
let visit s b item =
  match item with
  | IPhi p ->
    let v =
      List.fold_left
        (fun v (pr, a) -> if Hashtbl.mem s.exec_edges (pr, b) then meet v (get s a) else v)
        Top p.args
    in
    set s p.dst v
  | IQuad q -> (
    match q with
    | Bin { dst; op; a; b = y } -> (
      match get s a, get s y with
      | Const x, Const y -> set s dst (Const (evaluate op x y))
      | vx, vy when vx = Bot || vy = Bot ->
        if (op = MUL || op = AND) && (vx = Const 0L || vy = Const 0L) then set s dst (Const 0L)
        else set s dst Bot
      | _ -> ())
    | Copy { dst; src } -> set s dst (get s src)
    | Load { dst; _ } | FrameAddr { dst; _ } | Addr { dst; _ } -> set s dst Bot
    | Call { dst = Some d; _ } -> set s d Bot
    | _ -> ())
  | ITerm -> (
    match (block s.f b).term with
    | Branch { rel; a; b = y; then_; else_ } -> (
      match get s a, get s y with
      | Const x, Const y -> push s (b, if evaluate rel x y <> 0L then then_ else else_)
      | vx, vy when vx = Bot || vy = Bot ->
        push s (b, then_);
        push s (b, else_)
      | _ -> ())
    | Jump { target } -> push s (b, target)
    | Ret _ -> ())

let visit_edge s ((_, b) as e) =
  if not (Hashtbl.mem s.exec_edges e) then begin
    Hashtbl.replace s.exec_edges e ();
    let blk = block s.f b in
    List.iter (fun p -> visit s b (IPhi p)) blk.phis;
    if not (Hashtbl.mem s.reached b) then begin
      Hashtbl.replace s.reached b ();
      List.iter (fun q -> visit s b (IQuad q)) blk.body;
      visit s b ITerm
    end
  end

let visit_users s t =
  List.iter (fun (b, item) -> if Hashtbl.mem s.reached b then visit s b item) (Tbl.list s.users t)

(* The propagation: as Python, all the flow edges, then all the SSA edges,
   until neither has work. *)
let rec run s =
  if s.edge_work <> [] || s.ssa_work <> [] then begin
    let rec drain_edges () =
      match s.edge_work with
      | [] -> ()
      | e :: rest -> s.edge_work <- rest; visit_edge s e; drain_edges ()
    in
    let rec drain_ssa () =
      match s.ssa_work with
      | [] -> ()
      | t :: rest -> s.ssa_work <- rest; visit_users s t; drain_ssa ()
    in
    drain_edges ();
    drain_ssa ();
    run s
  end

(* A temp with a constant value becomes an immediate. *)
let sub s o = match o, get s o with Temp _, Const v -> Imm v | _ -> o

(* The body of a reached block rewritten: a pure definition of a constant
   becomes a copy of it, a check that always passes goes. *)
let rewrite_body s (b : block) changed =
  List.filter_map
    (fun q ->
      let const_def =
        match defs q with
        | d :: _ -> (match get s (Temp d) with Const v -> Some (d, v) | _ -> None)
        | [] -> None
      in
      match const_def with
      | Some (d, v) when is_pure q && (match q with Copy _ -> false | _ -> true) ->
        changed := true;
        Some (Copy { dst = d; src = Imm v })
      | _ -> (
        map_operands (sub s) q;
        match q with
        | Check { rel; a = Imm x; b = Imm y; _ } when evaluate rel x y <> 0L ->
          changed := true;
          None
        | _ -> Some q))
    b.body

(* Rewrite with what the propagation found; whether anything changed. *)
let rewrite s =
  let f = s.f in
  let changed = ref false in
  List.iter
    (fun b ->
      if Hashtbl.mem s.reached b.id then begin
        List.iter
          (fun p ->
            p.args <-
              List.filter_map
                (fun (k, a) ->
                  if Hashtbl.mem s.exec_edges (k, b.id) then Some (k, sub s a) else None)
                p.args)
          b.phis;
        b.body <- rewrite_body s b changed;
        map_term_operands (sub s) b.term;
        (* a branch with one executable edge becomes a jump *)
        match b.term with
        | Branch { then_; else_; _ } -> (
          match List.filter (fun t -> Hashtbl.mem s.exec_edges (b.id, t)) [ then_; else_ ] with
          | [ l ] ->
            b.term <- Jump { target = l };
            changed := true;
            let dead = if l = then_ then else_ else then_ in
            if dead <> l then List.iter (fun p -> phi_remove p b.id) (block f dead).phis
          | _ -> ())
        | _ -> ()
      end)
    (blocks f);
  if Cfg.remove_unreachable f <> [] then changed := true;
  !changed

let sccp (f : function_) : bool =
  let s = create f in
  run s;
  rewrite s
