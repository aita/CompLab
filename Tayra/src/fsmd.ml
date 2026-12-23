open Cdfg

type node =
  | N_const of int * int
  | N_reg of int
  | N_fu of int * int
  | N_mem of int * int
  | N_stream of int
  | N_param of int
  | N_bin of binop * bool * int * node * node
  | N_not of int * node
  | N_ext of bool * int * int * node
  | N_mux of int * node * node * node

type fu_input = { fu : int; a : node; b : node; sel : int }
type mem_req = { mem : int; port : int; addr : node; write : (node * node option) option }
type next = Goto of int | If of node * int * int | Finish of node option

type state = {
  sid : int;
  label : string;
  sets : (int * node * node option) list;
  fu_in : fu_input list;
  mem_reqs : mem_req list;
  recv : (int * node option) option;
  send : (int * node * node option) option;
  next : next;
}

type t = {
  name : string;
  states : state array;
  entry : int;
  regs : Bind.reg array;
  fus : Bind.fu array;
  params : (int * node) list;
  func : func;
}

let fu_out_width (u : Bind.fu) _ = match u.kind with Cost.R_cmp -> 1 | _ -> u.width

let width m = function
  | N_const (w, _) | N_bin (_, _, w, _, _) | N_not (w, _) | N_ext (_, _, w, _) | N_mux (w, _, _, _) -> w
  | N_reg r -> m.regs.(r).rwidth
  | N_fu (u, o) -> fu_out_width m.fus.(u) o
  | N_mem (k, _) -> (List.find (fun (x : mem) -> x.mid = k) m.func.mems).mwidth
  | N_stream s -> (List.find (fun (x : stream) -> x.sid = s) m.func.streams).swidth
  | N_param p -> (List.nth m.func.params p).pwidth


(* ---------- the context of the construction ---------- *)

type ctx = {
  f : func;
  s : Sched.t;
  bd : Bind.t;
  defs : (int, Bind.def) Hashtbl.t;
  instr_of : (int, instr) Hashtbl.t;       (* value id -> defining instruction *)
  port_of : (int * int, int) Hashtbl.t;    (* (block, index) -> memory port *)
  sid_of : (int * int, int) Hashtbl.t;     (* (block, step) -> state *)
}

let ext signed from to_ n = if from = to_ then n else N_ext (signed, from, to_, n)

(* The node for value [v] in step [step] of block [blk]. *)
let rec src c blk step (v : value) =
  let i = Hashtbl.find c.instr_of v.id in
  match i.op with
  | Const k -> N_const (v.width, Hwops.norm v.width false k)
  | Phi _ | Param _ -> read_reg c v (Hashtbl.find c.bd.reg_of v.id)
  | _ ->
      let d = Hashtbl.find c.defs v.id in
      if d.dblock = blk && d.avail = step then comb c d v i
      else
        match Hashtbl.find_opt c.bd.reg_of v.id with
        | Some r -> read_reg c v r
        | None -> failwith (Printf.sprintf "Fsmd: %%%d has no register (used in B%d.%d)" v.id blk step)

(* A register read as the value it holds (registers may be wider). *)
and read_reg c (v : value) r = ext false c.bd.regs.(r).rwidth v.width (N_reg r)

and test c blk step v =
  let n = src c blk step v in
  if v.width = 1 then n else N_bin (Ne, false, 1, n, N_const (v.width, 0))

(* The value computed by its instruction, in the step it is available. *)
and comb c (d : Bind.def) (v : value) (i : instr) =
  let issue = (c.s.blocks.(d.dblock)).slots.(d.dindex).step in
  let at = src c d.dblock issue in
  match (Hashtbl.find_opt c.bd.fu_of (d.dblock, d.dindex), i.op) with
  | Some u, Bin (op, _, _) ->
      let o = match op with Mod -> 1 | _ -> 0 in
      let w = fu_out_width c.bd.fus.(u) o in
      ext false w v.width (N_fu (u, o))
  | _, Load (m, _) -> N_mem (m, Hashtbl.find c.port_of (d.dblock, d.dindex))
  | _, Recv (s, _) -> N_stream s
  | _, Bin (op, a, b) -> N_bin (op, a.signed, v.width, at a, at b)
  | _, Not a -> N_not (v.width, at a)
  | _, Ext a -> ext a.signed a.width v.width (at a)
  | _, Mux (k, a, b) -> N_mux (v.width, test c d.dblock issue k, at a, at b)
  | _ -> failwith "Fsmd.comb"

(* A value's node widened to its register. *)
let to_reg c r (v : value) n = ext false v.width c.bd.regs.(r).rwidth n

(* ---------- states ---------- *)

let sel_of = function
  | Add -> 0 | Sub -> 1 | Eq -> 0 | Ne -> 1 | Lt -> 2 | Le -> 3 | _ -> 0

let fu_inputs c (b : block) step =
  List.concat (List.mapi (fun j (i : instr) ->
      match (Hashtbl.find_opt c.bd.fu_of (b.bid, j), i.op) with
      | Some u, Bin (op, x, y) when c.s.blocks.(b.bid).slots.(j).step = step ->
          let w = c.bd.fus.(u).width in
          let inp (v : value) = ext v.signed v.width w (src c b.bid step v) in
          [ { fu = u; a = inp x; b = inp y; sel = sel_of op } ]
      | _ -> []) b.instrs)

let at_step c (b : block) step f =
  List.concat (List.mapi (fun j (i : instr) ->
      if (not (Sched.unscheduled i)) && c.s.blocks.(b.bid).slots.(j).step = step then f j i
      else []) b.instrs)

let pred c b step = Option.map (test c b step)

let mem_reqs c (b : block) step =
  at_step c b step (fun j i ->
      let port = Hashtbl.find_opt c.port_of (b.bid, j) in
      match i.op with
      | Load (m, a) -> [ { mem = m; port = Option.get port; addr = src c b.bid step a; write = None } ]
      | Store (m, a, d, p) ->
          [ { mem = m; port = Option.get port; addr = src c b.bid step a;
              write = Some (src c b.bid step d, pred c b.bid step p) } ]
      | _ -> [])

let recv c b step =
  match at_step c b step (fun _ i -> match i.op with Recv (s, p) -> [ (s, p) ] | _ -> []) with
  | [ (s, p) ] -> Some (s, pred c b.bid step p)
  | _ -> None

let send c b step =
  match at_step c b step (fun _ i -> match i.op with Send (s, d, p) -> [ (s, d, p) ] | _ -> []) with
  | [ (s, d, p) ] -> Some (s, src c b.bid step d, pred c b.bid step p)
  | _ -> None

(* Register writes of the values that become available in this step. *)
let value_sets c (b : block) step =
  List.filter_map (fun (i : instr) -> match (i.dst, i.op) with
      | Some v, (Phi _ | Param _ | Const _) -> ignore v; None
      | Some v, _ -> (
          let d = Hashtbl.find c.defs v.id in
          match Hashtbl.find_opt c.bd.reg_of v.id with
          | Some r when d.dblock = b.bid && d.avail = step -> Some (r, to_reg c r v (comb c d v i), None)
          | _ -> None)
      | None, _ -> None) b.instrs

(* Phi copies on the edge to [t], guarded when the block branches. *)
let phi_copies c (b : block) step t guard =
  List.filter_map (fun (i : instr) -> match (i.op, i.dst) with
      | Phi l, Some p -> (
          match List.assoc_opt b.bid l with
          | Some v ->
              let r = Hashtbl.find c.bd.reg_of p.id in
              Some (r, to_reg c r v (src c b.bid step v), guard)
          | None -> None)
      | _ -> None) c.f.blocks.(t).instrs

let ending c (b : block) step =
  let entry t = Hashtbl.find c.sid_of (t, 0) in
  match b.term with
  | Jump t -> (phi_copies c b step t None, Goto (entry t))
  | Branch (k, t, e) ->
      let cond = test c b.bid step k in
      let neg = N_bin (Eq, false, 1, cond, N_const (1, 0)) in
      (phi_copies c b step t (Some cond) @ phi_copies c b step e (Some neg),
       If (cond, entry t, entry e))
  | Return r -> ([], Finish (Option.map (src c b.bid step) r))

let state c (b : block) step sid =
  let n = c.s.blocks.(b.bid).n_steps in
  let copies, next =
    if step = n - 1 then ending c b step else ([], Goto (Hashtbl.find c.sid_of (b.bid, step + 1))) in
  { sid; label = Printf.sprintf "B%d.%d" b.bid step; sets = value_sets c b step @ copies;
    fu_in = fu_inputs c b step; mem_reqs = mem_reqs c b step; recv = recv c b step;
    send = send c b step; next }

(* Memory ports: the k-th access to a memory in a step uses port k. *)
let assign_ports (f : func) (s : Sched.t) =
  let t = Hashtbl.create 32 in
  Array.iter (fun (b : block) ->
      let count = Hashtbl.create 8 in
      List.iteri (fun j (i : instr) -> match i.op with
          | Load (m, _) | Store (m, _, _, _) ->
              let step = s.blocks.(b.bid).slots.(j).step in
              let k = Option.value (Hashtbl.find_opt count (m, step)) ~default:0 in
              Hashtbl.replace count (m, step) (k + 1);
              Hashtbl.replace t (b.bid, j) k
          | _ -> ()) b.instrs) f.blocks;
  t

let build (f : func) (s : Sched.t) (bd : Bind.t) =
  let instr_of = Hashtbl.create 256 in
  Array.iter (fun (b : block) -> List.iter (fun (i : instr) ->
      Option.iter (fun (d : value) -> Hashtbl.replace instr_of d.id i) i.dst) b.instrs) f.blocks;
  let sid_of = Hashtbl.create 64 in
  let n = ref 0 in
  Array.iter (fun (b : block) ->
      for st = 0 to s.blocks.(b.bid).n_steps - 1 do Hashtbl.replace sid_of (b.bid, st) !n; incr n done)
    f.blocks;
  let c = { f; s; bd; defs = Bind.defs f s; instr_of; port_of = assign_ports f s; sid_of } in
  let states = Array.make !n None in
  Array.iter (fun (b : block) ->
      for st = 0 to s.blocks.(b.bid).n_steps - 1 do
        let sid = Hashtbl.find sid_of (b.bid, st) in
        states.(sid) <- Some (state c b st sid)
      done) f.blocks;
  let params = List.filter_map (fun (i : instr) -> match (i.op, i.dst) with
      | Param k, Some d -> (
          match Hashtbl.find_opt bd.reg_of d.id with
          | Some r -> Some (r, to_reg c r d (N_param k))
          | None -> None)
      | _ -> None) f.blocks.(f.entry).instrs in
  { name = f.name; states = Array.map Option.get states; entry = Hashtbl.find sid_of (f.entry, 0); regs = bd.regs; fus = bd.fus;
    params; func = f }

let ports m =
  List.sort_uniq compare (List.concat_map (fun st ->
      List.map (fun (r : mem_req) -> (r.mem, r.port)) st.mem_reqs) (Array.to_list m.states))

let rec node_string = function
  | N_const (w, v) -> Printf.sprintf "%d'd%d" w v
  | N_reg r -> Printf.sprintf "r%d" r
  | N_fu (u, o) -> Printf.sprintf "fu%d.%d" u o
  | N_mem (k, p) -> Printf.sprintf "m%d.q%d" k p
  | N_stream s -> Printf.sprintf "s%d" s
  | N_param p -> Printf.sprintf "p%d" p
  | N_bin (op, _, _, a, b) -> Printf.sprintf "(%s %s %s)" (node_string a) (binop_name op) (node_string b)
  | N_not (_, a) -> "~" ^ node_string a
  | N_ext (_, _, w, a) -> Printf.sprintf "ext%d(%s)" w (node_string a)
  | N_mux (_, c, a, b) -> Printf.sprintf "(%s ? %s : %s)" (node_string c) (node_string a) (node_string b)

let to_string m =
  let b = Buffer.create 1024 in
  Array.iter (fun st ->
      Printf.bprintf b "S%d (%s):\n" st.sid st.label;
      List.iter (fun (r, n, g) -> Printf.bprintf b "  r%d <= %s%s\n" r (node_string n)
                    (match g with Some g -> " if " ^ node_string g | None -> "")) st.sets;
      List.iter (fun u -> Printf.bprintf b "  fu%d(%s, %s) sel %d\n" u.fu (node_string u.a)
                    (node_string u.b) u.sel) st.fu_in;
      List.iter (fun (r : mem_req) -> Printf.bprintf b "  m%d.port%d %s [%s]\n" r.mem r.port
                    (if r.write = None then "read" else "write") (node_string r.addr)) st.mem_reqs;
      Printf.bprintf b "  -> %s\n" (match st.next with
          | Goto s -> Printf.sprintf "S%d" s
          | If (c, x, y) -> Printf.sprintf "%s ? S%d : S%d" (node_string c) x y
          | Finish r -> "done" ^ (match r with Some n -> " " ^ node_string n | None -> ""))) m.states;
  Buffer.contents b
