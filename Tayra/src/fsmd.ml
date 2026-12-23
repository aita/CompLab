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
  recvs : (int * node option) list;      (** stream, predicate *)
  sends : (int * node * node option) list;  (** stream, data, predicate *)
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
  | N_const (w, _) | N_bin (_, _, w, _, _) | N_not (w, _) | N_ext (_, _, w, _) | N_mux (w, _, _,
      _) -> w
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

let plan_of c b = Pipe.find c.bd.plans b
let chain (p : Pipe.plan) id = List.assoc id p.chains

(* The node for value [v] in step [step] of block [blk] (in a pipelined
   block, [step] is the cycle within the iteration, and -1 the drain). *)
let rec src c blk step (v : value) =
  let i = Hashtbl.find c.instr_of v.id in
  let d = Hashtbl.find c.defs v.id in
  match (i.op, plan_of c d.dblock) with
  | Const k, _ -> N_const (v.width, Hwops.norm v.width false k)
  | Phi _, Some p -> pipe_phi c p blk step v
  | _, Some p when not (Sched.unscheduled i) -> pipe_value c p blk step v d i
  | (Phi _ | Param _), _ -> read_reg c v (Hashtbl.find c.bd.reg_of v.id)
  | Ext a, _ when Bind.remat c.s d.dblock i && not (d.dblock = blk && d.avail = step) ->
      ext a.signed a.width v.width (src c blk step a)
  | _ ->
      if d.dblock = blk && d.avail = step then comb c d v i
      else
        match Hashtbl.find_opt c.bd.reg_of v.id with
        | Some r -> read_reg c v r
        | None -> failwith
            (Printf.sprintf "Fsmd: %%%d has no register (used in B%d.%d)" v.id blk step)

(* A register read as the value it holds (registers may be wider). *)
and read_reg c (v : value) r = ext false c.bd.regs.(r).rwidth v.width (N_reg r)

(* A value of a pipelined loop: a wire in the cycle it is ready, else the
   chain register for the delay; after the loop, the last iteration's. *)
and pipe_value c (p : Pipe.plan) blk t v d i =
  if blk = p.block && t >= 0 && t = d.avail then comb c d v i
  else
    let ch = chain p v.id in
    if blk = p.block && t >= 0 then N_reg ch.regs.((t - ch.ta - 1) / p.ii) else N_reg ch.regs.(0)

and pipe_phi c (p : Pipe.plan) blk t (v : value) =
  let r = List.assoc v.id p.roots in
  if blk = p.block && t >= 0 then src c blk (t + (r.depth * p.ii)) r.y
  else N_reg (chain p r.y.id).regs.(0)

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
      | Load (m, a) -> [ { mem = m; port = Option.get port; addr = src c b.bid step a; write =
          None } ]
      | Store (m, a, d, p) ->
          [ { mem = m; port = Option.get port; addr = src c b.bid step a;
              write = Some (src c b.bid step d, pred c b.bid step p) } ]
      | _ -> [])

let recv c b step =
  at_step c b step (fun _ i -> match i.op with
      | Recv (s, p) -> [ (s, pred c b.bid step p) ] | _ -> [])

let send c b step =
  at_step c b step (fun _ i -> match i.op with
      | Send (s, d, p) -> [ (s, src c b.bid step d, pred c b.bid step p) ] | _ -> [])

(* Register writes of the values that become available in this step. *)
let value_sets c (b : block) step =
  List.filter_map (fun (i : instr) -> match (i.dst, i.op) with
      | Some v, (Phi _ | Param _ | Const _) -> ignore v; None
      | Some v, _ -> (
          let d = Hashtbl.find c.defs v.id in
          match Hashtbl.find_opt c.bd.reg_of v.id with
          | Some r when d.dblock = b.bid && d.avail = step -> Some (r, to_reg c r v (comb c d v i),
              None)
          | _ -> None)
      | None, _ -> None) b.instrs

let one = N_const (1, 1)
let zero = N_const (1, 0)
let and_ a b = N_bin (And, false, 1, a, b)
let not_ a = N_bin (Eq, false, 1, a, zero)

(* Entering a pipelined loop: stage 0 valid, the others not, and the
   initial values in the queues and chains of the values phis read. *)
let enter_pipe c (b : block) step (p : Pipe.plan) guard =
  let flags = Array.to_list (Array.mapi (fun s r -> (r, (if s = 0 then one else zero),
      guard)) p.valid) in
  let queues = List.concat_map (fun (_, (ch : Pipe.chain)) ->
      Array.to_list (Array.map (fun (_, f) -> (f, one, guard)) ch.iq)) p.chains in
  let inits = List.filter_map (fun (_, (r : Modulo.root)) ->
      let ch = chain p r.y.id in
      let s = Array.length ch.iq in
      let x = src c b.bid step r.init in
      if r.depth <= s then Some (fst ch.iq.(s - r.depth), x, guard)
      else
        let j = r.depth - s - 1 in
        if j < Array.length ch.regs then Some (ch.regs.(j), x, guard) else None) p.roots in
  flags @ queues @ inits

(* Phi copies on the edge to [t], guarded when the block branches. *)
let rec phi_copies c (b : block) step t guard =
  match plan_of c t with
  | Some p when t <> b.bid -> enter_pipe c b step p guard
  | Some _ -> []
  | None -> phi_copies_plain c b step t guard

and phi_copies_plain c (b : block) step t guard =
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
    if step = n - 1 then ending c b step else ([], Goto (Hashtbl.find c.sid_of (b.bid,
        step + 1))) in
  { sid; label = Printf.sprintf "B%d.%d" b.bid step; sets = value_sets c b step @ copies;
    fu_in = fu_inputs c b step; mem_reqs = mem_reqs c b step; recvs = recv c b step;
    sends = send c b step; next }

(* ---------- pipelined loops ---------- *)

let in_slot c (b : block) (p : Pipe.plan) slot f =
  List.concat (List.mapi (fun j (i : instr) ->
      let t = c.s.blocks.(b.bid).slots.(j).step in
      if (not (Sched.unscheduled i)) && t mod p.ii = slot then f j i t else []) b.instrs)

let valid_at (p : Pipe.plan) t = N_reg p.valid.(t / p.ii)
let gated p t q = Some (match q with Some q -> and_ q (valid_at p t) | None -> valid_at p t)

(* What the kernel does in one slot, for the operations of every stage. *)
let kernel_ops c (b : block) (p : Pipe.plan) slot =
  let at t = src c b.bid t in
  let fu_in = in_slot c b p slot (fun j i t -> match (Hashtbl.find_opt c.bd.fu_of (b.bid, j),
      i.op) with
      | Some u, Bin (op, x, y) ->
          let w = c.bd.fus.(u).width in
          let inp (v : value) = ext v.signed v.width w (at t v) in
          [ { fu = u; a = inp x; b = inp y; sel = sel_of op } ]
      | _ -> []) in
  let mem_reqs = in_slot c b p slot (fun j i t ->
      let port = Hashtbl.find_opt c.port_of (b.bid, j) in
      match i.op with
      | Load (m, a) -> [ { mem = m; port = Option.get port; addr = at t a; write = None } ]
      | Store (m, a, d, q) ->
          [ { mem = m; port = Option.get port; addr = at t a;
              write = Some (at t d, gated p t (Option.map (test c b.bid t) q)) } ]
      | _ -> []) in
  let recvs = in_slot c b p slot (fun _ i t -> match i.op with
      | Recv (s, q) -> [ (s, gated p t (Option.map (test c b.bid t) q)) ] | _ -> []) in
  let sends = in_slot c b p slot (fun _ i t -> match i.op with
      | Send (s, d, q) -> [ (s, at t d, gated p t (Option.map (test c b.bid t) q)) ] | _ -> []) in
  (fu_in, mem_reqs, recvs, sends)

(* The chain and queue moves of the values ready in this slot. *)
let chain_moves c (p : Pipe.plan) slot =
  List.concat_map (fun (_, (ch : Pipe.chain)) ->
      if ch.ta mod p.ii <> slot then []
      else
        let d = Hashtbl.find c.defs ch.v.id in
        let i = Hashtbl.find c.instr_of ch.v.id in
        let valid = valid_at p ch.ta in
        let r0 = (ch.regs.(0), comb c d ch.v i, Some valid) in
        let shifts = List.init (Array.length ch.regs - 1) (fun k ->
            (ch.regs.(k + 1), N_reg ch.regs.(k), None)) in
        let n = Array.length ch.iq in
        let queue =
          if n = 0 then []
          else
            (ch.regs.(0), N_reg (fst ch.iq.(0)), Some (and_ (not_ valid) (N_reg (snd ch.iq.(0)))))
            :: List.concat (List.init n (fun j ->
                if j + 1 < n then [ (fst ch.iq.(j), N_reg (fst ch.iq.(j + 1)), None);
                                    (snd ch.iq.(j), N_reg (snd ch.iq.(j + 1)), None) ]
                else [ (snd ch.iq.(j), zero, None) ])) in
        (* Shifts read the old values: nonblocking writes, so order is free. *)
        shifts @ (r0 :: queue)) p.chains

let pipe_states c (b : block) (p : Pipe.plan) =
  let sid slot = Hashtbl.find c.sid_of (b.bid, slot) in
  let kernel slot =
    let fu_in, mem_reqs, recvs, sends = kernel_ops c b p slot in
    let sets = chain_moves c p slot in
    let sets, next =
      if slot < p.ii - 1 then (sets, Goto (sid (slot + 1)))
      else
        let cond = match b.term with Branch (k, _, _) -> test c b.bid (p.ii - 1) k | _ -> zero in
        let go = and_ (N_reg p.valid.(0)) cond in
        let flags = (p.valid.(0), go, None)
                    :: List.init (p.stages - 1) (fun s -> (p.valid.(s + 1), N_reg p.valid.(s),
                        None)) in
        let any = List.fold_left (fun acc s -> N_bin (Or, false, 1, acc, N_reg p.valid.(s))) go
            (List.init (p.stages - 1) Fun.id) in
        (sets @ flags, If (any, sid 0, sid p.ii)) in
    { sid = sid slot; label = Printf.sprintf "B%d.k%d" b.bid slot; sets; fu_in; mem_reqs; recvs;
        sends; next } in
  let exit = List.find (fun t -> t <> b.bid) (succs b) in
  let drain =
    { sid = sid p.ii; label = Printf.sprintf "B%d.drain" b.bid;
      sets = phi_copies c b (-1) exit None; fu_in = []; mem_reqs = []; recvs = []; sends = [];
      next = Goto (Hashtbl.find c.sid_of (exit, 0)) } in
  List.init p.ii kernel @ [ drain ]

(* Memory ports: the k-th access to a memory in a step uses port k. *)
let assign_ports (f : func) (s : Sched.t) =
  let t = Hashtbl.create 32 in
  Array.iter (fun (b : block) ->
      let count = Hashtbl.create 8 in
      List.iteri (fun j (i : instr) -> match i.op with
          | Load (m, _) | Store (m, _, _, _) ->
              let step = s.blocks.(b.bid).slots.(j).step in
              let step = match s.blocks.(b.bid).pipe with Some p -> step mod p.ii | None -> step in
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
      for st = 0 to s.blocks.(b.bid).n_steps - 1 do Hashtbl.replace sid_of (b.bid, st) !n;
          incr n done)
    f.blocks;
  let c = { f; s; bd; defs = Bind.defs f s; instr_of; port_of = assign_ports f s; sid_of } in
  let states = Array.make !n None in
  Array.iter (fun (b : block) ->
      match Pipe.find bd.plans b.bid with
      | Some p -> List.iter (fun st -> states.(st.sid) <- Some st) (pipe_states c b p)
      | None ->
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
  { name = f.name; states = Array.map Option.get states; entry = Hashtbl.find sid_of (f.entry, 0);
      regs = bd.regs; fus = bd.fus;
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
  | N_bin (op, _, _, a, b) -> Printf.sprintf "(%s %s %s)" (node_string a) (binop_name op)
      (node_string b)
  | N_not (_, a) -> "~" ^ node_string a
  | N_ext (_, _, w, a) -> Printf.sprintf "ext%d(%s)" w (node_string a)
  | N_mux (_, c, a, b) -> Printf.sprintf "(%s ? %s : %s)" (node_string c) (node_string a)
      (node_string b)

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
          | Finish r -> "done" ^ (match r with Some n -> " " ^ node_string n | None ->
              ""))) m.states;
  Buffer.contents b
