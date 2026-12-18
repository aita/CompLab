(* Loop optimisations on SSA: invariant code motion, range-check
   elimination and strength reduction.

   Python counterpart: Sable/sable/loop/opts.py.
   Book: Sable/doc/06-loops.md §4-§7, Sable/doc/21-backopt.md §4.
   Algorithm: Appel, ch. 18.2-18.4: hoisting, induction variables, strength reduction. *)

open Sable_ir
open Quad
open Forest

let defsite (f : function_) : (temp, block_id * quad) Hashtbl.t =
  let out = Hashtbl.create 64 in
  List.iter
    (fun b ->
      List.iter (fun p -> Hashtbl.replace out p.pdst (b.id, Phi p)) b.phis;
      List.iter (fun q -> List.iter (fun t -> Hashtbl.replace out t (b.id, q)) (defs q)) b.body)
    (blocks f);
  out

let sorted_blocks l = List.sort compare (Probe_set.elements l.blocks)

(* The temps defined in the loop (φs included). *)
let defined_inside (f : function_) l =
  let inside = Hashtbl.create 64 in
  Probe_set.iter
    (fun b ->
      let blk = block f b in
      List.iter (fun p -> Hashtbl.replace inside p.pdst ()) blk.phis;
      List.iter (fun q -> List.iter (fun t -> Hashtbl.replace inside t ()) (defs q)) blk.body)
    l.blocks;
  inside

(* Python's [for k, q in enumerate(blk.body)] while the loop changes the
   list: index by index over the current body, until the index passes its
   end.  [visit k q] returns the next index.  The body is read into an array
   again only when [visit] changed it. *)
let enumerate (blk : block) (visit : int -> quad -> int) =
  let rec go k body arr =
    if k < Array.length arr then begin
      let next = visit k arr.(k) in
      if blk.body == body then go next body arr else go next blk.body (Array.of_list blk.body)
    end
  in
  go 0 blk.body (Array.of_list blk.body)

(* [x] followed by [ins] where the index is [at] *)
let insert_after at ins body = List.concat (List.mapi (fun j x -> if j = at then [ x; ins ] else [ x ]) body)

(* The index of the instruction that defines [t]. *)
let index_of_def what t body =
  let rec index j = function
    | [] -> failwith (what ^ ": no increment")
    | x :: r -> if List.mem t (defs x) then j else index (j + 1) r
  in
  index 0 body

(* Loop-invariant code motion: pure quads whose operands are defined outside the loop move to its preheader. *)

let licm (f : function_) (loops : loop list) : int =
  let hoist_loop l =
    let pre = block f (Option.get l.preheader) in
    let inside = defined_inside f l in
    let invariant = function Imm _ -> true | Temp t -> not (Hashtbl.mem inside t) in
    (* move the invariant instructions of [b], in order, to the end of the
       preheader (one moved makes those that use it invariant); how many *)
    let hoist b =
      let blk = block f b in
      let keep, moved =
        List.fold_left
          (fun (keep, moved) q ->
            match q with
            | (Bin _ | Addr _ | FrameAddr _) when List.for_all invariant (operands q) ->
              Hashtbl.remove inside (List.hd (defs q));
              (keep, q :: moved)
            | _ -> (q :: keep, moved))
          ([], []) blk.body
      in
      blk.body <- List.rev keep;
      pre.body <- pre.body @ List.rev moved;
      List.length moved
    in
    let rec fixpoint total =
      match List.fold_left (fun n b -> n + hoist b) 0 (sorted_blocks l) with 0 -> total | n -> fixpoint (total + n)
    in
    fixpoint 0
  in
  List.fold_left (fun n l -> n + hoist_loop l) 0 loops

(* Induction variables, and the range checks they make redundant. *)

(* Python's unbounded integers, as far as the ranges of checkelim need them:
   sums and differences of a few int64s, exact as 128-bit two's complement
   [hi * 2^64 + lo] ([lo] unsigned), so that a range that leaves the int64s
   does not wrap back into them. *)
module Wide = struct
  type t = { hi : int64; lo : int64 }

  let of_int64 v = { hi = (if v < 0L then -1L else 0L); lo = v }

  let add a b =
    let lo = Int64.add a.lo b.lo in
    let carry = if Int64.unsigned_compare lo a.lo < 0 then 1L else 0L in
    { hi = Int64.add (Int64.add a.hi b.hi) carry; lo }

  let neg a = add { hi = Int64.lognot a.hi; lo = Int64.lognot a.lo } (of_int64 1L)
  let sub a b = add a (neg b)
  let pred a = sub a (of_int64 1L)
  let succ a = add a (of_int64 1L)
  let ( <= ) a b = match Int64.compare a.hi b.hi with 0 -> Int64.unsigned_compare a.lo b.lo <= 0 | c -> c < 0
end

type basic_iv = {
  phi : phi;
  init : operand;
  step : int64;
  inc : temp;
  inc_block : block_id;
  loop : loop;
  mutable whole : (Wide.t * Wide.t) option;  (* the range everywhere in the loop *)
  mutable after : (Wide.t * Wide.t) option;  (* where the test was passed *)
  mutable test_ok : block_id option;
}

(** Find the exit test that bounds a ±1 induction variable. *)
let bound_iv (f : function_) (iv : basic_iv) (d : Dom.t) =
  match iv.init with
  | Imm c0 when iv.step = 1L || iv.step = -1L ->
    let i = iv.phi.pdst in
    (* the ranges of the variable in the loop and after the test, from an
       exit test of [b], and the side of the test that stays in the loop *)
    let test b =
      match (block f b).term with
      | Branch { rel; a = Temp a; b = Imm n; then_; else_ } when a = i ->
        List.find_map
          (fun (rel, stay) ->
            if Probe_set.mem iv.loop.blocks stay && List.length (Dom.preds d stay) = 1
               && Dom.dominates d stay iv.inc_block then
              let w0 = Wide.of_int64 c0 and wn = Wide.of_int64 n in
              if iv.step = 1L && (rel = NE || rel = LT) && c0 <= n then Some ((w0, wn), (w0, Wide.pred wn), stay)
              else if iv.step = -1L && (rel = NE || rel = GT) && c0 >= n then Some ((wn, w0), (Wide.succ wn, w0), stay)
              else None
            else None)
          [ (rel, then_); (negate rel, else_) ]
      | _ -> None
    in
    (* the first such test, in the order Python iterates over the loop's blocks *)
    (match List.find_map test (Probe_set.elements iv.loop.blocks) with
     | Some (whole, after, stay) ->
       iv.whole <- Some whole;
       iv.after <- Some after;
       iv.test_ok <- Some stay
     | None -> ())
  | _ -> ()

let basic_ivs (f : function_) (l : loop) (d : Dom.t) : basic_iv list =
  match l.latches, l.preheader with
  | [ latch ], Some pre ->
    let where = defsite f in
    List.filter_map
      (fun phi ->
        let keys = List.sort_uniq compare (List.map fst phi.pargs) in
        if keys <> List.sort_uniq compare [ pre; latch ] then None
        else
          match phi_get phi latch with
          | Temp inc when Hashtbl.mem where inc -> (
            let ib, q = Hashtbl.find where inc in
            match q with
            | Bin { op; a; b; _ } when Probe_set.mem l.blocks ib -> (
              let me = Temp phi.pdst in
              let step =
                match op, a, b with
                | ADD, a, Imm s when a = me -> Some s
                | ADD, Imm s, b when b = me -> Some s
                | SUB, a, Imm s when a = me -> Some (Int64.neg s)
                | _ -> None
              in
              match step with
              | None -> None
              | Some step ->
                let iv = { phi; init = phi_get phi pre; step; inc; inc_block = ib; loop = l; whole = None;
                           after = None; test_ok = None } in
                bound_iv f iv d;
                Some iv)
            | _ -> None)
          | _ -> None)
      (block f l.header).phis
  | _ -> []

let checkelim (f : function_) (loops : loop list) (d : Dom.t) : int =
  let in_loop l =
    let ivs = Hashtbl.create 8 in
    List.iter (fun iv -> if iv.whole <> None then Hashtbl.replace ivs iv.phi.pdst iv) (basic_ivs f l d);
    if Hashtbl.length ivs = 0 then 0
    else begin
      let where = defsite f in
      (* the range of [o] in block [at], if known *)
      let rec rng o at =
        match o with
        | Imm v -> Some (Wide.of_int64 v, Wide.of_int64 v)
        | Temp t when Hashtbl.mem ivs t ->
          let iv = Hashtbl.find ivs t in
          if Dom.dominates d (Option.get iv.test_ok) at then iv.after else iv.whole
        | Temp t when Hashtbl.mem where t -> (
          match snd (Hashtbl.find where t) with
          | Bin { op = (ADD | SUB) as op; a; b = Imm k; _ } ->
            let k = if op = ADD then Wide.of_int64 k else Wide.neg (Wide.of_int64 k) in
            Option.map (fun (lo, hi) -> (Wide.add lo k, Wide.add hi k)) (rng a at)
          | Bin { op = SUB; a = Imm c; b = x; _ } ->
            let c = Wide.of_int64 c in
            Option.map (fun (lo, hi) -> (Wide.sub c hi, Wide.sub c lo)) (rng x at)
          | _ -> None)
        | _ -> None
      in
      Probe_set.fold
        (fun at removed ->
          let blk = block f at in
          let redundant = function
            | Check { rel = LEU; a; b = Imm hi; _ } -> (
              match rng a at with
              | Some (lo, top) -> Wide.(of_int64 0L <= lo && top <= of_int64 hi)
              | None -> false)
            | _ -> false
          in
          let gone, kept = List.partition redundant blk.body in
          blk.body <- kept;
          removed + List.length gone)
        l.blocks 0
    end
  in
  List.fold_left (fun n l -> n + in_loop l) 0 loops

(* Strength reduction: i * c in a loop becomes a variable stepped by c. *)

let strength_reduce (f : function_) (loops : loop list) (d : Dom.t) : int =
  let count = ref 0 in
  List.iter
    (fun l ->
      let ivs = Hashtbl.create 8 in
      List.iter (fun iv -> Hashtbl.replace ivs iv.phi.pdst iv) (basic_ivs f l d);
      if Hashtbl.length ivs > 0 then begin
        let preid = Option.get l.preheader in
        let pre = block f preid in
        let latch = List.hd l.latches in
        List.iter
          (fun b ->
            let blk = block f b in
            enumerate blk (fun k q ->
                (match q with
                 | Bin { dst; op = (MUL | SHL) as op; a = Temp a; b = Imm v } when Hashtbl.mem ivs a ->
                   let c = if op = MUL then v else Int64.shift_left 1L (Int64.to_int v land 63) in
                   let iv = Hashtbl.find ivs a in
                   let start =
                     match iv.init with
                     | Imm v -> Imm (Int64.mul v c)
                     | init ->
                       let start = new_temp f in
                       pre.body <- pre.body @ [ Bin { dst = start; op = MUL; a = init; b = Imm c } ];
                       Temp start
                   in
                   let p = new_temp f in
                   let nxt = new_temp f in
                   let hb = block f l.header in
                   hb.phis <- hb.phis @ [ { pdst = p; pargs = [ (preid, start); (latch, Temp nxt) ] } ];
                   (* replace q first: an earlier increment in the same block would shift it *)
                   blk.body <- List.mapi (fun j x -> if j = k then Copy { dst; src = Temp p } else x) blk.body;
                   let ib = block f iv.inc_block in
                   let at = index_of_def "strength_reduce" iv.inc ib.body in
                   ib.body <- insert_after at (Bin { dst = nxt; op = ADD; a = Temp p; b = Imm (Int64.mul c iv.step) }) ib.body;
                   incr count
                 | _ -> ());
                (* the index goes on: an increment inserted before it makes it visit q's copy again, as Python *)
                k + 1))
          (sorted_blocks l)
      end)
    loops;
  !count

(* Induction variables as pointers, and linear-function test replacement. *)

type reader = RQ of quad | RP of phi | RT of block_id * term

(** Every instruction (φs and terminators included) that reads [t]. *)
let readers (f : function_) (t : temp) : reader list =
  List.concat_map
    (fun b ->
      List.filter_map (fun p -> if List.mem t (uses (Phi p)) then Some (RP p) else None) b.phis
      @ List.filter_map (fun q -> if List.mem t (uses q) then Some (RQ q) else None) b.body
      @ if List.mem t (term_uses b.term) then [ RT (b.id, b.term) ] else [])
    (blocks f)

(* Whether [if i = n] (a [Branch] in block [bb], on the induction variable
   with start [init] and step [s]) may become a test on pointer [ptr] with
   step [c] ([ptr] replaced [x]): the two tests first hold in the same
   iteration.  The test on the pointer holds when k·c ≡ K·c (mod 2⁶⁴),
   K = (n − i₀)·s; it agrees with k ≡ K when c is odd, when K·|c| < 2⁶⁴
   for constant n and i₀, or when the loop must run all K iterations and
   touch memory through [ptr] in each of them (then K·|c| ≥ 2⁶⁴ would sweep
   the whole address space).  Python's _lftr_safe; doc/21-backopt.md §4. *)
let lftr_safe (f : function_) (l : loop) (d : Dom.t) bb (n : operand) (init : operand) (s : int64)
    (ptr : temp) (c : int64) (x : temp) : bool =
  if Int64.logand c 1L <> 0L then true
  else
    match (n, init) with
    | Imm nv, Imm iv ->
      let k = Int64.mul (Int64.sub nv iv) s in
      Int64.unsigned_compare k (Int64.unsigned_div (-1L) (Int64.abs c)) <= 0
    | _ ->
      (* the loop must leave exactly when i = n: the pointer test may then
         hold early only in iterations the original loop never runs *)
      (match (block f bb).term with
       | Branch { rel; then_; else_; _ } ->
         let on_eq, on_ne = if rel = EQ then (then_, else_) else (else_, then_) in
         (not (Probe_set.mem l.blocks on_eq)) && Probe_set.mem l.blocks on_ne
       | _ -> false)
      && l.children = []
      && List.for_all
           (fun b ->
             let blk = block f b in
             (match blk.term with Ret _ -> false | _ -> true)
             && (not (List.exists (function Call _ | Check _ -> true | _ -> false) blk.body))
             && (b = bb || List.for_all (fun t -> Probe_set.mem l.blocks t) (successors blk.term)))
           (Probe_set.elements l.blocks)
      &&
      let latch = List.hd l.latches in
      List.exists
        (fun b ->
          Dom.dominates d b latch
          && List.exists
               (function Load { base; _ } | Store { base; _ } -> base = x || base = ptr | _ -> false)
               (block f b).body)
        (Probe_set.elements l.blocks)

let ivpointers (f : function_) (loops : loop list) (d : Dom.t) : int * int =
  let made = ref 0 and tests = ref 0 in
  let copies = Hashtbl.create 64 in
  List.iter
    (fun blk ->
      List.iter (function Copy { dst; src = Temp s } -> Hashtbl.replace copies dst s | _ -> ()) blk.body)
    (blocks f);
  let rec root t = match Hashtbl.find_opt copies t with Some s -> root s | None -> t in
  List.iter
    (fun l ->
      let basics = basic_ivs f l d in
      if basics <> [] then begin
        let preid = Option.get l.preheader in
        let latch = List.hd l.latches in
        let pre = block f preid and header = block f l.header in
        let inside = defined_inside f l in
        (* φ -> (start, step, the increment, its block) *)
        let ivs = Hashtbl.create 8 in
        List.iter (fun iv -> Hashtbl.replace ivs iv.phi.pdst (iv.init, iv.step, iv.inc, iv.inc_block)) basics;
        let alias = Hashtbl.create 8 in
        let made_here = ref [] in
        let resolve t = let r = root t in match Hashtbl.find_opt alias r with Some p -> p | None -> r in
        List.iter
          (fun b ->
            if Dom.dominates d b latch then begin
              let blk = block f b in
              enumerate blk (fun k q ->
                  (* the next index *)
                  let k = k + 1 in
                  match q with
                  | Bin { dst; op = ADD; a = Temp a; b = Temp c } -> (
                    let a = resolve a and c = resolve c in
                    let pick =
                      if Hashtbl.mem ivs a && not (Hashtbl.mem inside c) then Some (a, c)
                      else if Hashtbl.mem ivs c && not (Hashtbl.mem inside a) then Some (c, a)
                      else None
                    in
                    match pick with
                    | None -> k
                    | Some (p, inv) ->
                      let init, step, inc, ib = Hashtbl.find ivs p in
                      let us = readers f dst in
                      let offs =
                        List.sort_uniq compare
                          (List.filter_map
                             (function
                               | RQ (Load { base; off; _ }) | RQ (Store { base; off; _ }) when base = dst -> Some off
                               | _ -> None)
                             us)
                      in
                      let fold =
                        (match offs with [ o ] -> o <> 0L | _ -> false)
                        && List.for_all
                             (function
                               | RQ (Load { base; _ }) -> base = dst
                               | RQ (Store { base; src; _ }) -> base = dst && src <> Temp dst
                               | _ -> false)
                             us
                      in
                      let start =
                        if init = Imm 0L then inv
                        else begin
                          let start = new_temp f in
                          pre.body <- pre.body @ [ Bin { dst = start; op = ADD; a = Temp inv; b = init } ];
                          start
                        end
                      in
                      let start =
                        if fold then begin
                          let moved = new_temp f in
                          pre.body <- pre.body @ [ Bin { dst = moved; op = ADD; a = Temp start; b = Imm (List.hd offs) } ];
                          List.iter (function RQ (Load r) -> r.off <- 0L | RQ (Store r) -> r.off <- 0L | _ -> ()) us;
                          moved
                        end
                        else start
                      in
                      let ptr = new_temp f in
                      let nxt = new_temp f in
                      header.phis <- header.phis @ [ { pdst = ptr; pargs = [ (preid, Temp start); (latch, Temp nxt) ] } ];
                      blk.body <- List.mapi (fun j x -> if j = k - 1 then Copy { dst; src = Temp ptr } else x) blk.body;
                      let ibb = block f ib in
                      let at = index_of_def "ivpointers" inc ibb.body in
                      ibb.body <- insert_after at (Bin { dst = nxt; op = ADD; a = Temp ptr; b = Imm step }) ibb.body;
                      Hashtbl.replace inside ptr ();
                      Hashtbl.replace inside nxt ();
                      Hashtbl.replace ivs ptr (Temp start, step, nxt, ib);
                      Hashtbl.replace alias dst ptr;
                      made_here := (ptr, dst) :: !made_here;
                      incr made;
                      (* an increment inserted before the next instruction shifts it *)
                      if ib = b && at + 1 < k then k + 1 else k)
                  | _ -> k)
            end)
          (sorted_blocks l);
        (* the pointers something still reads, besides a longer sum *)
        let small c = c <> 0L && Int64.compare c (-0x100000L) > 0 && Int64.compare c 0x100000L < 0 in
        let useful =
          List.filter
            (fun (p, x) -> let _, c, _, _ = Hashtbl.find ivs p in readers f x <> [] && small c)
            (List.rev !made_here)
        in
        match useful with
        | [] -> ()
        | (ptr, x) :: _ ->
          List.iter
            (fun iv ->
              let i = iv.phi.pdst in
              if iv.step = 1L || iv.step = -1L then begin
                let us = readers f i in
                let inc_ok = function RQ (Bin { dst; _ }) -> dst = iv.inc | _ -> false in
                let phi_only = match readers f iv.inc with [ RP p ] -> p == iv.phi | _ -> false in
                let pair =
                  match us with
                  | [ (RT (_, Branch _) as x); y ] | [ y; (RT (_, Branch _) as x) ] -> Some (x, y)
                  | _ -> None
                in
                match pair with
                | Some (RT (bb, Branch r), o)
                  when inc_ok o && phi_only && Probe_set.mem l.blocks bb && (r.rel = EQ || r.rel = NE)
                       && (r.a = Temp i) <> (r.b = Temp i) -> (
                  let n = if r.a = Temp i then r.b else r.a in
                  match n with
                  | Temp t when Hashtbl.mem inside t -> ()
                  | _ when not (lftr_safe f l d bb n iv.init iv.step ptr (let _, c, _, _ = Hashtbl.find ivs ptr in c) x) -> ()
                  | _ ->
                    let start, c, _, _ = Hashtbl.find ivs ptr in
                    let delta =
                      if iv.init = Imm 0L then n
                      else begin
                        let delta = new_temp f in
                        pre.body <- pre.body @ [ Bin { dst = delta; op = SUB; a = n; b = iv.init } ];
                        Temp delta
                      end
                    in
                    let k = Int64.mul c iv.step in
                    let scaled =
                      if k = 1L then delta
                      else begin
                        let scaled = new_temp f in
                        pre.body <- pre.body @ [ Bin { dst = scaled; op = MUL; a = delta; b = Imm k } ];
                        Temp scaled
                      end
                    in
                    let end_ = new_temp f in
                    pre.body <- pre.body @ [ Bin { dst = end_; op = ADD; a = start; b = scaled } ];
                    r.a <- Temp ptr;
                    r.b <- Temp end_;
                    incr tests)
                | _ -> ()
              end)
            basics
      end)
    loops;
  (!made, !tests)
