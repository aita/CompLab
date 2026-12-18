(* Loop optimisations on SSA: invariant code motion, range-check
   elimination and strength reduction.

   Python counterpart: Sable/sable/loop/opts.py.
   Book: Sable/doc/06-loops.md §4-§7, Sable/doc/21-backopt.md §4.
   Algorithm: Appel, ch. 18.2-18.4: hoisting, induction variables, strength reduction. *)

open Sable_ir
open Quad
open Forest

(* Section: helpers. *)

(* The block and the instruction (a φ included) that define each temp. *)
let defsite (f : function_) : (temp, block_id * quad) Hashtbl.t =
  let out = Hashtbl.create 64 in
  List.iter
    (fun b ->
      List.iter (fun phi -> Hashtbl.replace out phi.dst (b.id, Phi phi)) b.phis;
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
      List.iter (fun phi -> Hashtbl.replace inside phi.dst ()) blk.phis;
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
let insert_after at ins body =
  List.concat (List.mapi (fun j x -> if j = at then [ x; ins ] else [ x ]) body)

(* The body with the instruction at index [at] replaced. *)
let replace_at at q body = List.mapi (fun j x -> if j = at then q else x) body

(* The index of the instruction that defines [t]. *)
let index_of_def what t body =
  let rec index j = function
    | [] -> failwith (what ^ ": no increment")
    | x :: r -> if List.mem t (defs x) then j else index (j + 1) r
  in
  index 0 body

(* Add [q] at the end of the preheader. *)
let emit_in (pre : block) q = pre.body <- pre.body @ [ q ]

(* Section: loop-invariant code motion: pure quads whose operands are
   defined outside the loop move to its preheader. *)

(* Move the invariant instructions of [b], in order, to the end of the
   preheader (one moved makes those that use it invariant); how many. *)
let hoist_invariants (f : function_) (pre : block) inside b =
  let invariant = function Imm _ -> true | Temp t -> not (Hashtbl.mem inside t) in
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

let licm (f : function_) (loops : loop list) : int =
  let hoist_loop l =
    let pre = block f (Option.get l.preheader) in
    let inside = defined_inside f l in
    let rec fixpoint total =
      let hoisted b = hoist_invariants f pre inside b in
      let round = List.fold_left (fun n b -> n + hoisted b) 0 (sorted_blocks l) in
      if round = 0 then total else fixpoint (total + round)
    in
    fixpoint 0
  in
  List.fold_left (fun n l -> n + hoist_loop l) 0 loops

(* Section: induction variables, and the range checks they make redundant. *)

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

  let ( <= ) a b =
    match Int64.compare a.hi b.hi with 0 -> Int64.unsigned_compare a.lo b.lo <= 0 | c -> c < 0
end

(* A basic induction variable of a loop (Python's BasicIV): found by [basic_ivs]; the ranges
   are filled in later. *)
type basic_iv = {
  phi : phi;  (** the header's φ that defines it *)
  init : operand;  (** its value on entry, from the preheader *)
  step : int64;  (** what each iteration adds (±1 here) *)
  inc : temp;  (** the temp the increment defines: the φ's value from the latch *)
  inc_block : block_id;  (** the block of the increment *)
  loop : loop;
  mutable whole : (Wide.t * Wide.t) option;  (* the range everywhere in the loop *)
  mutable after : (Wide.t * Wide.t) option;  (* where the test was passed *)
  mutable test_ok : block_id option;  (** the block the test's passing leads to *)
}

(* The ranges of a ±1 variable from [start] in the loop and after an exit
   test [rel n] (the side that stays in the loop), if the test bounds it. *)
let test_ranges (iv : basic_iv) start n rel =
  let w0 = Wide.of_int64 start and wn = Wide.of_int64 n in
  if iv.step = 1L && (rel = NE || rel = LT) && start <= n then Some ((w0, wn), (w0, Wide.pred wn))
  else if iv.step = -1L && (rel = NE || rel = GT) && start >= n then
    Some ((wn, w0), (Wide.succ wn, w0))
  else None

(* Find the exit test that bounds a ±1 induction variable. *)
let bound_iv (f : function_) (iv : basic_iv) (d : Dom.t) =
  match iv.init with
  | Imm start when iv.step = 1L || iv.step = -1L -> (
    let i = iv.phi.dst in
    let stays stay =
      Probe_set.mem iv.loop.blocks stay
      && List.length (Dom.preds d stay) = 1
      && Dom.dominates d stay iv.inc_block
    in
    (* the ranges from an exit test of [b], and the side that stays in the loop *)
    let test b =
      match (block f b).term with
      | Branch { rel; a = Temp a; b = Imm n; then_; else_ } when a = i ->
        List.find_map
          (fun (rel, stay) ->
            if not (stays stay) then None
            else
              Option.map (fun (whole, after) -> (whole, after, stay)) (test_ranges iv start n rel))
          [ (rel, then_); (negate rel, else_) ]
      | _ -> None
    in
    (* the first such test, in the order Python iterates over the loop's blocks *)
    match List.find_map test (Probe_set.elements iv.loop.blocks) with
    | Some (whole, after, stay) ->
      iv.whole <- Some whole;
      iv.after <- Some after;
      iv.test_ok <- Some stay
    | None -> ())
  | _ -> ()

(* The step of [me := a op b] as an increment of [me], if it is one. *)
let increment_step me op a b =
  match (op, a, b) with
  | ADD, a, Imm s when a = me -> Some s
  | ADD, Imm s, b when b = me -> Some s
  | SUB, a, Imm s when a = me -> Some (Int64.neg s)
  | _ -> None

(* The basic induction variables of [l]: header φs incremented by a constant
   in the loop, with their bounds if an exit test gives them. *)
let basic_ivs (f : function_) (l : loop) (d : Dom.t) : basic_iv list =
  match (l.latches, l.preheader) with
  | [ latch ], Some pre ->
    let where = defsite f in
    let of_phi phi =
      let keys = List.sort_uniq compare (List.map fst phi.args) in
      if keys <> List.sort_uniq compare [ pre; latch ] then None
      else
        match phi_get phi latch with
        | Temp inc when Hashtbl.mem where inc -> (
          match Hashtbl.find where inc with
          | inc_block, Bin { op; a; b; _ } when Probe_set.mem l.blocks inc_block ->
            increment_step (Temp phi.dst) op a b
            |> Option.map (fun step ->
                   let iv =
                     { phi; init = phi_get phi pre; step; inc; inc_block; loop = l;
                       whole = None; after = None; test_ok = None }
                   in
                   bound_iv f iv d;
                   iv)
          | _ -> None)
        | _ -> None
    in
    List.filter_map of_phi (block f l.header).phis
  | _ -> []

(* The range of [o] in block [at], if known: a bounded induction variable, or
   a constant added to or subtracted from a known range. *)
let rec range_of ivs where d o at =
  match o with
  | Imm v -> Some (Wide.of_int64 v, Wide.of_int64 v)
  | Temp t when Hashtbl.mem ivs t ->
    let iv = Hashtbl.find ivs t in
    if Dom.dominates d (Option.get iv.test_ok) at then iv.after else iv.whole
  | Temp t when Hashtbl.mem where t -> (
    match snd (Hashtbl.find where t) with
    | Bin { op = (ADD | SUB) as op; a; b = Imm k; _ } ->
      let k = if op = ADD then Wide.of_int64 k else Wide.neg (Wide.of_int64 k) in
      Option.map (fun (lo, hi) -> (Wide.add lo k, Wide.add hi k)) (range_of ivs where d a at)
    | Bin { op = SUB; a = Imm c; b = x; _ } ->
      let c = Wide.of_int64 c in
      Option.map (fun (lo, hi) -> (Wide.sub c hi, Wide.sub c lo)) (range_of ivs where d x at)
    | _ -> None)
  | _ -> None

(* Remove the range checks of loop [l] that always pass; how many. *)
let checkelim_loop (f : function_) d l =
  let ivs = Hashtbl.create 8 in
  List.iter
    (fun iv -> if iv.whole <> None then Hashtbl.replace ivs iv.phi.dst iv)
    (basic_ivs f l d);
  if Hashtbl.length ivs = 0 then 0
  else begin
    let where = defsite f in
    let redundant at = function
      | Check { rel = LEU; a; b = Imm hi; _ } -> (
        match range_of ivs where d a at with
        | Some (lo, top) -> Wide.(of_int64 0L <= lo && top <= of_int64 hi)
        | None -> false)
      | _ -> false
    in
    Probe_set.fold
      (fun at removed ->
        let blk = block f at in
        let gone, kept = List.partition (redundant at) blk.body in
        blk.body <- kept;
        removed + List.length gone)
      l.blocks 0
  end

let checkelim (f : function_) (loops : loop list) (d : Dom.t) : int =
  List.fold_left (fun n l -> n + checkelim_loop f d l) 0 loops

(* Section: strength reduction: i * c in a loop becomes a variable stepped by c. *)

(* Replace [dst := i * c] at index [k] of [blk] by a copy of a new induction
   variable that starts at init * c and steps by c * step. *)
let reduce_product (f : function_) (l : loop) (blk : block) k dst (iv : basic_iv) c =
  let preid = Option.get l.preheader in
  let pre = block f preid in
  let latch = List.hd l.latches in
  let start =
    match iv.init with
    | Imm v -> Imm (Int64.mul v c)
    | init ->
      let start = new_temp f in
      emit_in pre (Bin { dst = start; op = MUL; a = init; b = Imm c });
      Temp start
  in
  let p = new_temp f in
  let next = new_temp f in
  let header = block f l.header in
  header.phis <- header.phis @ [ { dst = p; args = [ (preid, start); (latch, Temp next) ] } ];
  (* replace q first: an earlier increment in the same block would shift it *)
  blk.body <- replace_at k (Copy { dst; src = Temp p }) blk.body;
  let inc_blk = block f iv.inc_block in
  let at = index_of_def "strength_reduce" iv.inc inc_blk.body in
  let increment = Bin { dst = next; op = ADD; a = Temp p; b = Imm (Int64.mul c iv.step) } in
  inc_blk.body <- insert_after at increment inc_blk.body

let strength_reduce (f : function_) (loops : loop list) (d : Dom.t) : int =
  let count = ref 0 in
  let reduce_loop l =
    let ivs = Hashtbl.create 8 in
    List.iter (fun iv -> Hashtbl.replace ivs iv.phi.dst iv) (basic_ivs f l d);
    let visit blk k q =
      (match q with
       | Bin { dst; op = (MUL | SHL) as op; a = Temp a; b = Imm v } when Hashtbl.mem ivs a ->
         let c = if op = MUL then v else Int64.shift_left 1L (Int64.to_int v land 63) in
         reduce_product f l blk k dst (Hashtbl.find ivs a) c;
         incr count
       | _ -> ());
      (* the index goes on: an increment inserted before it makes it visit q's
         copy again, as Python *)
      k + 1
    in
    if Hashtbl.length ivs > 0 then
      List.iter (fun b -> let blk = block f b in enumerate blk (visit blk)) (sorted_blocks l)
  in
  List.iter reduce_loop loops;
  !count

(* Section: induction variables as pointers, and linear-function test
   replacement. *)

type reader = RQ of quad | RP of phi | RT of block_id * term

(* Every instruction (φs and terminators included) that reads [t]. *)
let readers (f : function_) (t : temp) : reader list =
  List.concat_map
    (fun b ->
      List.filter_map (fun phi -> if List.mem t (uses (Phi phi)) then Some (RP phi) else None)
        b.phis
      @ List.filter_map (fun q -> if List.mem t (uses q) then Some (RQ q) else None) b.body
      @ if List.mem t (term_uses b.term) then [ RT (b.id, b.term) ] else [])
    (blocks f)

(* An induction variable as the pointer passes see it (Python's IVStep). *)
type iv_step = { start : operand; stride : int64; increment : temp; increment_block : block_id }

(* Whether the loop leaves exactly when i = n, through the [Branch] of block
   [bb]: no other exit, no call or check, no inner loop. *)
let leaves_only_at (f : function_) (l : loop) bb =
  let in_loop b = Probe_set.mem l.blocks b in
  let exit_ok =
    match (block f bb).term with
    | Branch { rel; then_; else_; _ } ->
      let on_eq, on_ne = if rel = EQ then (then_, else_) else (else_, then_) in
      (not (in_loop on_eq)) && in_loop on_ne
    | _ -> false
  in
  let block_ok b =
    let blk = block f b in
    (match blk.term with Ret _ -> false | _ -> true)
    && (not (List.exists (function Call _ | Check _ -> true | _ -> false) blk.body))
    && (b = bb || List.for_all in_loop (successors blk.term))
  in
  exit_ok && l.children = [] && List.for_all block_ok (Probe_set.elements l.blocks)

(* Whether some block that runs in every iteration loads or stores through [x] or [ptr]. *)
let touches_memory_each_iteration (f : function_) (l : loop) d ~ptr ~x =
  let latch = List.hd l.latches in
  let through = function
    | Load { base; _ } | Store { base; _ } -> base = x || base = ptr
    | _ -> false
  in
  List.exists
    (fun b -> Dom.dominates d b latch && List.exists through (block f b).body)
    (Probe_set.elements l.blocks)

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
      (* the pointer test may then hold early only in iterations the original
         loop never runs *)
      leaves_only_at f l bb && touches_memory_each_iteration f l d ~ptr ~x

(* The start of the pointer that replaces [x = p + inv], computed in the
   preheader: inv + p's start.  If every reader of x is a load or store
   through it at one offset o (not 0), o moves into the start and the
   accesses get offset 0. *)
let pointer_start (f : function_) (pre : block) x inv init =
  let us = readers f x in
  let offset_through_x = function
    | RQ (Load { base; off; _ }) | RQ (Store { base; off; _ }) when base = x -> Some off
    | _ -> None
  in
  let offsets = List.sort_uniq compare (List.filter_map offset_through_x us) in
  let only_through_x = function
    | RQ (Load { base; _ }) -> base = x
    | RQ (Store { base; src; _ }) -> base = x && src <> Temp x
    | _ -> false
  in
  let fold = (match offsets with [ o ] -> o <> 0L | _ -> false) && List.for_all only_through_x us in
  let start =
    if init = Imm 0L then inv
    else begin
      let start = new_temp f in
      emit_in pre (Bin { dst = start; op = ADD; a = Temp inv; b = init });
      start
    end
  in
  if fold then begin
    let moved = new_temp f in
    emit_in pre (Bin { dst = moved; op = ADD; a = Temp start; b = Imm (List.hd offsets) });
    List.iter (function RQ (Load r) -> r.off <- 0L | RQ (Store r) -> r.off <- 0L | _ -> ()) us;
    moved
  end
  else start

(* What [make_pointers] keeps for one loop. *)
type pointer_state = {
  ivs : (temp, iv_step) Hashtbl.t;  (** the induction variables, the new pointers included *)
  inside : (temp, unit) Hashtbl.t;  (** the temps defined in the loop *)
  alias : (temp, temp) Hashtbl.t;  (** x -> the pointer that replaced it *)
  mutable made_here : (temp * temp) list;  (** (pointer, x), the last made first *)
}

(* Make [x = p + inv], at index [k - 1] of block [b], a pointer of its own;
   the index to visit next. *)
let make_pointer (f : function_) (l : loop) st (blk : block) b k x p inv =
  let preid = Option.get l.preheader in
  let latch = List.hd l.latches in
  let iv = Hashtbl.find st.ivs p in
  let start = pointer_start f (block f preid) x inv iv.start in
  let ptr = new_temp f in
  let next = new_temp f in
  let header = block f l.header in
  let phi = { dst = ptr; args = [ (preid, Temp start); (latch, Temp next) ] } in
  header.phis <- header.phis @ [ phi ];
  blk.body <- replace_at (k - 1) (Copy { dst = x; src = Temp ptr }) blk.body;
  let inc_blk = block f iv.increment_block in
  let at = index_of_def "ivpointers" iv.increment inc_blk.body in
  let increment = Bin { dst = next; op = ADD; a = Temp ptr; b = Imm iv.stride } in
  inc_blk.body <- insert_after at increment inc_blk.body;
  Hashtbl.replace st.inside ptr ();
  Hashtbl.replace st.inside next ();
  Hashtbl.replace st.ivs ptr { iv with start = Temp start; increment = next };
  Hashtbl.replace st.alias x ptr;
  st.made_here <- (ptr, x) :: st.made_here;
  (* an increment inserted before the next instruction shifts it *)
  if iv.increment_block = b && at + 1 < k then k + 1 else k

(* Turn each [x = p + inv] in loop [l] (in a block that runs in every
   iteration) into an induction variable of its own. *)
let make_pointers (f : function_) (l : loop) d ~root st =
  let latch = List.hd l.latches in
  let resolve t =
    let r = root t in
    Tbl.find_or st.alias r ~default:r
  in
  let visit blk b k q =
    let next = k + 1 in
    match q with
    | Bin { dst; op = ADD; a = Temp a; b = Temp c } ->
      let a = resolve a and c = resolve c in
      if Hashtbl.mem st.ivs a && not (Hashtbl.mem st.inside c) then
        make_pointer f l st blk b next dst a c
      else if Hashtbl.mem st.ivs c && not (Hashtbl.mem st.inside a) then
        make_pointer f l st blk b next dst c a
      else next
    | _ -> next
  in
  List.iter
    (fun b ->
      if Dom.dominates d b latch then begin
        let blk = block f b in
        enumerate blk (visit blk b)
      end)
    (sorted_blocks l)

(* The branch of [i]'s exit test, if [i] is read only by it and by its
   increment, which only the φ reads. *)
let exit_branch (f : function_) (iv : basic_iv) =
  let inc_ok = function RQ (Bin { dst; _ }) -> dst = iv.inc | _ -> false in
  let phi_only = match readers f iv.inc with [ RP phi ] -> phi == iv.phi | _ -> false in
  let branch_and_other =
    match readers f iv.phi.dst with
    | [ RT (bb, (Branch _ as br)); other ] | [ other; RT (bb, (Branch _ as br)) ] ->
      Some (bb, br, other)
    | _ -> None
  in
  match branch_and_other with
  | Some (bb, br, other) when inc_ok other && phi_only -> Some (bb, br)
  | _ -> None

(* The test [i = n] of [iv] becomes [ptr = start + (n - init) × c × step],
   when that is safe; whether it did. *)
let replace_test (f : function_) (l : loop) d st ~ptr ~x (iv : basic_iv) =
  let i = iv.phi.dst in
  let pre = block f (Option.get l.preheader) in
  match exit_branch f iv with
  | Some (bb, Branch r)
    when (iv.step = 1L || iv.step = -1L) && Probe_set.mem l.blocks bb && (r.rel = EQ || r.rel = NE)
         && (r.a = Temp i) <> (r.b = Temp i) -> (
    let n = if r.a = Temp i then r.b else r.a in
    let { start; stride = c; _ } = Hashtbl.find st.ivs ptr in
    match n with
    | Temp t when Hashtbl.mem st.inside t -> false
    | _ when not (lftr_safe f l d bb n iv.init iv.step ptr c x) -> false
    | _ ->
      let in_preheader op a b =
        let dst = new_temp f in
        emit_in pre (Bin { dst; op; a; b });
        Temp dst
      in
      let delta = if iv.init = Imm 0L then n else in_preheader SUB n iv.init in
      let k = Int64.mul c iv.step in
      let scaled = if k = 1L then delta else in_preheader MUL delta (Imm k) in
      let end_ = in_preheader ADD start scaled in
      r.a <- Temp ptr;
      r.b <- end_;
      true)
  | _ -> false

(* The temp at the start of each temp's chain of copies. *)
let copy_roots (f : function_) =
  let copies = Hashtbl.create 64 in
  List.iter
    (fun blk ->
      List.iter
        (function Copy { dst; src = Temp s } -> Hashtbl.replace copies dst s | _ -> ())
        blk.body)
    (blocks f);
  let rec root t = match Hashtbl.find_opt copies t with Some s -> root s | None -> t in
  root

(* Pointers made and tests replaced in loop [l]. *)
let ivpointers_loop (f : function_) d ~root l =
  let basics = basic_ivs f l d in
  if basics = [] then (0, 0)
  else begin
    let ivs = Hashtbl.create 8 in
    List.iter
      (fun iv ->
        Hashtbl.replace ivs iv.phi.dst
          { start = iv.init; stride = iv.step; increment = iv.inc; increment_block = iv.inc_block })
      basics;
    let st = { ivs; inside = defined_inside f l; alias = Hashtbl.create 8; made_here = [] } in
    make_pointers f l d ~root st;
    let made = List.rev st.made_here in
    (* the pointers something still reads, besides a longer sum *)
    let small c = c <> 0L && Int64.compare c (-0x100000L) > 0 && Int64.compare c 0x100000L < 0 in
    let useful (p, x) = readers f x <> [] && small (Hashtbl.find ivs p).stride in
    match List.filter useful made with
    | [] -> (List.length made, 0)
    | (ptr, x) :: _ ->
      let replaced = List.filter (replace_test f l d st ~ptr ~x) basics in
      (List.length made, List.length replaced)
  end

let ivpointers (f : function_) (loops : loop list) (d : Dom.t) : int * int =
  let root = copy_roots f in
  List.fold_left
    (fun (made, tests) l ->
      let m, t = ivpointers_loop f d ~root l in
      (made + m, tests + t))
    (0, 0) loops
