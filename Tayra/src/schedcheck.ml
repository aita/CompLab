open Cdfg

let err out fmt = Printf.ksprintf (fun s -> out := s :: !out) fmt

let is_free (i : instr) = match i.op with Phi _ | Const _ | Param _ -> true | _ -> false

let mem_order a b =
  match (a, b) with
  | Store (m, _, _, _), Load (m', _) when m = m' -> Some 1
  | Store (m, _, _, _), Store (m', _, _, _) when m = m' -> Some 1
  | Load (m, _), Store (m', _, _, _) when m = m' -> Some 0
  | (Recv (s, _) | Send (s, _, _)), (Recv (s', _) | Send (s', _, _)) when s = s' -> Some 1
  | _ -> None

let check_deps (cfg : Sched.config) out bid instrs (slots : Sched.slot array) is_const =
  let def = Hashtbl.create 32 in
  Array.iteri (fun j (i : instr) ->
      if not (is_free i) then (
        let sj = slots.(j) in
        List.iter (fun (v : value) -> match Hashtbl.find_opt def v.id with
            | Some k ->
                let sk = slots.(k) and lat = Cost.latency instrs.(k) in
                if sj.step < sk.step + lat then
                  err out "B%d: instr %d in step %d uses %%%d before step %d" bid j sj.step v.id
                      (sk.step + lat);
                if lat = 0 && sj.step = sk.step && sj.start < sk.finish -. 1e-9 then
                  err out "B%d: instr %d starts at %.2f ns before its operand finishes (%.2f)" bid j
                    sj.start sk.finish
            | None -> ()) (operands i.op);
        for k = 0 to j - 1 do
          match mem_order instrs.(k).op i.op with
          | Some d when sj.step < slots.(k).step + d ->
              err out "B%d: instr %d (step %d) breaks the order after instr %d (step \
                %d)" bid j sj.step
                k slots.(k).step
          | _ -> ()
        done;
        let dl = Cost.delay ~is_const i in
        if sj.start > 0. && sj.start +. dl > cfg.clock +. 1e-9 then
          err out "B%d: instr %d ends at %.2f ns, past the %.1f ns clock" bid j
              (sj.start +. dl) cfg.clock);
      Option.iter (fun (d : value) -> Hashtbl.replace def d.id j) i.dst) instrs

let check_resources cfg f out bid instrs (slots : Sched.slot array) n_steps pipe =
  let used = Hashtbl.create 32 in
  let wrap t = match pipe with Some (p : Sched.pipe) -> t mod p.ii | None -> t in
  let horizon = match pipe with Some p -> p.stages * p.ii | None -> n_steps in
  Array.iteri (fun j (i : instr) ->
      if not (is_free i) then (
        let s = slots.(j).step in
        let fin = match i.dst with Some _ -> s + Cost.latency i | None -> s in
        if fin >= horizon then err out "B%d: instr %d finishes in step %d of %d" bid j fin horizon;
        match Cost.resource i.op with
        | Some r -> for x = 0 to Cost.busy i - 1 do
              let k = (r, wrap (s + x)) in
              Hashtbl.replace used k (1 + Option.value (Hashtbl.find_opt used k) ~default:0) done
        | None -> ())) instrs;
  Hashtbl.iter (fun (r, s) n -> match Sched.limit cfg f r with
      | Some k when n > k -> err out "B%d: step %d uses %d %s, limit %d" bid s n (Cost.res_name r) k
      | _ -> ()) used

(* Across iterations: carried dependences, and the loop test ready in the
   first II cycles. *)
let check_pipe out (f : func) (b : block) (slots : Sched.slot array) (p : Sched.pipe) =
  (match Modulo.edges f b with
   | Error e -> err out "B%d: pipelined, but %s" b.bid e
   | Ok es ->
       List.iter (fun (e : Modulo.edge) ->
           if e.dist > 0 && slots.(e.dst).step + (p.ii * e.dist) < slots.(e.src).step + e.delay then
             err out "B%d: instr %d (cycle %d) reads instr %d (cycle %d) of %d iteration(s) \
                      before too early at II=%d" b.bid e.dst slots.(e.dst).step e.src
               slots.(e.src).step e.dist p.ii)
         es);
  match b.term with
  | Branch (c, _, _) ->
      List.iteri (fun j (i : instr) -> match i.dst with
          | Some d when d.id = c.id && slots.(j).step + Cost.latency i > p.ii - 1 ->
              err out "B%d: the loop test is ready in cycle %d, after the first II=%d" b.bid
                (slots.(j).step + Cost.latency i) p.ii
          | _ -> ()) b.instrs
  | _ -> ()

let check_units out (f : func) (s : Sched.t) (bd : Bind.t) =
  let busy = Hashtbl.create 64 in
  Array.iter (fun (b : block) -> List.iteri (fun j (i : instr) ->
      match Hashtbl.find_opt bd.fu_of (b.bid, j) with
      | Some u ->
          let fu = bd.fus.(u) in
          if Some fu.kind <> Cost.resource i.op || fu.latency <> Cost.latency i then
            err out "B%d: instr %d on a unit of another kind" b.bid j;
          if fu.width < Bind.unit_width i then err out "B%d: instr %d on a unit too narrow" b.bid j;
          for x = 0 to Cost.busy i - 1 do
            let t = s.blocks.(b.bid).slots.(j).step + x in
            let t = match s.blocks.(b.bid).pipe with Some p -> t mod p.ii | None -> t in
            let k = (u, b.bid, t) in
            if Hashtbl.mem busy k then err out "B%d: unit %d runs two operations in one \
              step" b.bid u;
            Hashtbl.replace busy k ()
          done
      | None -> ()) b.instrs) f.blocks

let check_regs out f s (bd : Bind.t) =
  let lts = Bind.lifetimes f s in
  let by_reg = Hashtbl.create 32 in
  List.iter (fun ((v : value), pts) ->
      match Hashtbl.find_opt bd.reg_of v.id with
      | None -> err out "%%%d needs a register and has none" v.id
      | Some r ->
          if bd.regs.(r).rwidth < v.width then err out "register %d is narrower than %%%d" r v.id;
          List.iter (fun ((w : value), qs) ->
              if List.exists (fun p -> List.mem p qs) pts then
                err out "%%%d and %%%d share register %d while both live" v.id w.id r)
            (Option.value (Hashtbl.find_opt by_reg r) ~default:[]);
          Hashtbl.replace by_reg r ((v, pts) :: Option.value
              (Hashtbl.find_opt by_reg r) ~default:[]))
    lts

let check (cfg : Sched.config) (f : func) (s : Sched.t) bd =
  let out = ref [] in
  let consts = Sched.const_table f in
  let is_const (v : value) = Hashtbl.mem consts v.id in
  Array.iter (fun (b : block) ->
      let instrs = Array.of_list b.instrs and bs = s.blocks.(b.bid) in
      check_deps cfg out b.bid instrs bs.slots is_const;
      check_resources cfg f out b.bid instrs bs.slots bs.n_steps bs.pipe;
      Option.iter (check_pipe out f b bs.slots) bs.pipe) f.blocks;
  check_units out f s bd;
  check_regs out f s bd;
  List.rev !out
