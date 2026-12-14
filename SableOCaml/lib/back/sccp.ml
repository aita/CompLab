(* Sparse conditional constant propagation (Wegman and Zadeck), a port of
   Sable/sable/opt/sccp.py. *)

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

let sccp (f : function_) : bool =
  let value : (temp, lat) Hashtbl.t = Hashtbl.create 64 in
  let exec_edges = Hashtbl.create 64 in
  let reached = Hashtbl.create 16 in
  let users : (temp, (block_id * item) list) Hashtbl.t = Hashtbl.create 64 in
  let add_user t x = Hashtbl.replace users t (x :: (try Hashtbl.find users t with Not_found -> [])) in
  List.iter
    (fun b ->
      List.iter (fun p -> List.iter (fun t -> add_user t (b.id, IPhi p)) (uses (Phi p))) b.phis;
      List.iter (fun q -> List.iter (fun t -> add_user t (b.id, IQuad q)) (uses q)) b.body;
      List.iter (fun t -> add_user t (b.id, ITerm)) (term_uses b.term))
    (blocks f);
  Hashtbl.filter_map_inplace (fun _ l -> Some (List.rev l)) users;
  List.iter (fun t -> Hashtbl.replace value t Bot) f.params;
  Option.iter (fun t -> Hashtbl.replace value t Bot) f.link;
  let edge_work = ref [ (-1, f.entry) ] in
  let ssa_work = ref [] in
  let get = function Imm v -> Const v | Temp t -> (try Hashtbl.find value t with Not_found -> Top) in
  let set t v =
    let old = get (Temp t) in
    let nw = if old <> Top then meet old v else v in
    if nw <> old then begin
      Hashtbl.replace value t nw;
      ssa_work := t :: !ssa_work
    end
  in
  let push e = edge_work := e :: !edge_work in
  let visit b item =
    match item with
    | IPhi p ->
      let v =
        List.fold_left
          (fun v (pr, a) -> if Hashtbl.mem exec_edges (pr, b) then meet v (get a) else v)
          Top p.pargs
      in
      set p.pdst v
    | IQuad q -> (
      match q with
      | Bin { dst; op; a; b = y } -> (
        match get a, get y with
        | Const x, Const y -> set dst (Const (evaluate op x y))
        | vx, vy when vx = Bot || vy = Bot ->
          if (op = MUL || op = AND) && (vx = Const 0L || vy = Const 0L) then set dst (Const 0L)
          else set dst Bot
        | _ -> ())
      | Copy { dst; src } -> set dst (get src)
      | Load { dst; _ } | FrameAddr { dst; _ } | Addr { dst; _ } -> set dst Bot
      | Call { dst = Some d; _ } -> set d Bot
      | _ -> ())
    | ITerm -> (
      match (block f b).term with
      | Branch { rel; a; b = y; then_; else_ } -> (
        match get a, get y with
        | Const x, Const y -> push (b, if evaluate rel x y <> 0L then then_ else else_)
        | vx, vy when vx = Bot || vy = Bot -> push (b, then_); push (b, else_)
        | _ -> ())
      | Jump { target } -> push (b, target)
      | Ret _ -> ())
  in
  while !edge_work <> [] || !ssa_work <> [] do
    while !edge_work <> [] do
      match !edge_work with
      | [] -> ()
      | e :: rest ->
        edge_work := rest;
        if not (Hashtbl.mem exec_edges e) then begin
          Hashtbl.replace exec_edges e ();
          let b = snd e in
          let blk = block f b in
          List.iter (fun p -> visit b (IPhi p)) blk.phis;
          if not (Hashtbl.mem reached b) then begin
            Hashtbl.replace reached b ();
            List.iter (fun q -> visit b (IQuad q)) blk.body;
            visit b ITerm
          end
        end
    done;
    while !ssa_work <> [] do
      match !ssa_work with
      | [] -> ()
      | t :: rest ->
        ssa_work := rest;
        List.iter
          (fun (b, item) -> if Hashtbl.mem reached b then visit b item)
          (try Hashtbl.find users t with Not_found -> [])
    done
  done;
  (* rewrite *)
  let changed = ref false in
  let sub o = match o, get o with Temp _, Const v -> Imm v | _ -> o in
  List.iter
    (fun b ->
      if Hashtbl.mem reached b.id then begin
        List.iter
          (fun p ->
            p.pargs <-
              List.filter_map
                (fun (k, a) -> if Hashtbl.mem exec_edges (k, b.id) then Some (k, sub a) else None)
                p.pargs)
          b.phis;
        let body =
          List.filter_map
            (fun q ->
              let const_def =
                match defs q with
                | d :: _ -> (match get (Temp d) with Const v -> Some (d, v) | _ -> None)
                | [] -> None
              in
              match const_def with
              | Some (d, v) when is_pure q && (match q with Copy _ -> false | _ -> true) ->
                changed := true;
                Some (Copy { dst = d; src = Imm v })
              | _ -> (
                map_operands sub q;
                match q with
                | Check { rel; a = Imm x; b = Imm y; _ } when evaluate rel x y <> 0L ->
                  changed := true;
                  None
                | _ -> Some q))
            b.body
        in
        b.body <- body;
        map_term_operands sub b.term;
        match b.term with
        | Branch { then_; else_; _ } -> (
          let live = List.filter (fun s -> Hashtbl.mem exec_edges (b.id, s)) [ then_; else_ ] in
          match live with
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
