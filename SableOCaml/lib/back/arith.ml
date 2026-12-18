(* Division by constants and division-by-zero checks (-O;
   doc/21-backopt.md §11, §12; I and J).

   Python counterpart: Sable/sable/opt/arith.py.
   Book: Sable/doc/21-backopt.md §11, §12.
   Algorithm: Granlund and Montgomery, "Division by invariant integers using multiplication"
   (1994); interval analysis.

   [ranges] is the same one-pass interval analysis as Python's [Ranges]:
   Python's intervals are unbounded integers that [_fits] keeps inside 64
   bits, so here every corner is computed with an overflow test, and a
   corner that overflows gives no interval, as there.  The narrowing by
   branch conditions skips c - 1 below -2^63 and c + 1 above 2^63 - 1, as
   Python does. *)

open Sable_ir
open Quad

type interval = int64 * int64

let lo64 = Int64.min_int
let hi64 = Int64.max_int

let add_ovf a b =
  let s = Int64.add a b in
  if (Int64.compare a 0L >= 0) = (Int64.compare b 0L >= 0)
     && (Int64.compare s 0L >= 0) <> (Int64.compare a 0L >= 0)
  then None else Some s

let sub_ovf a b =
  let s = Int64.sub a b in
  if (Int64.compare a 0L >= 0) <> (Int64.compare b 0L >= 0)
     && (Int64.compare s 0L >= 0) <> (Int64.compare a 0L >= 0)
  then None else Some s

let mul_ovf a b =
  if a = 0L || b = 0L then Some 0L
  else if (a = -1L && b = lo64) || (b = -1L && a = lo64) then None
  else
    let p = Int64.mul a b in
    if Int64.div p b <> a then None else Some p

let bit_length v =  (* of a non-negative v *)
  let rec go v n = if v = 0L then n else go (Int64.shift_right_logical v 1) (n + 1) in
  go v 0

let mask_of_bits n = if n >= 63 then hi64 else Int64.pred (Int64.shift_left 1L n)

(** k if c = 2^k with 1 <= k <= 62. *)
let power_of_two c =
  if Int64.compare c 2L >= 0 && Int64.logand c (Int64.pred c) = 0L && bit_length c - 1 <= 62 then
    Some (bit_length c - 1)
  else None

(** The multiplier M, shift s and correction (+1, -1 or 0) for [x div d] by
    multiplication, 2 <= |d| < 2^63 and d not a power of two (Hacker's
    Delight §10-4; Python's [magic], with Python's unbounded integers as
    unsigned 64-bit words: none of them reaches 2^64). *)
let magic (d : int64) : int64 * int * int =
  let two63 = Int64.min_int in
  let ad = Int64.abs d in
  let t = Int64.add two63 (if Int64.compare d 0L < 0 then 1L else 0L) in
  let anc = Int64.sub (Int64.sub t 1L) (Int64.unsigned_rem t ad) in
  let ge a b = Int64.unsigned_compare a b >= 0 in
  let q1 = ref (Int64.unsigned_div two63 anc) and r1 = ref (Int64.unsigned_rem two63 anc) in
  let q2 = ref (Int64.unsigned_div two63 ad) and r2 = ref (Int64.unsigned_rem two63 ad) in
  let p = ref 63 in
  let continue_ = ref true in
  while !continue_ do
    incr p;
    q1 := Int64.shift_left !q1 1;
    r1 := Int64.shift_left !r1 1;
    if ge !r1 anc then begin q1 := Int64.succ !q1; r1 := Int64.sub !r1 anc end;
    q2 := Int64.shift_left !q2 1;
    r2 := Int64.shift_left !r2 1;
    if ge !r2 ad then begin q2 := Int64.succ !q2; r2 := Int64.sub !r2 ad end;
    let delta = Int64.sub ad !r2 in
    continue_ := Int64.unsigned_compare !q1 delta < 0 || (!q1 = delta && !r1 = 0L)
  done;
  let m = Int64.succ !q2 in
  let m = if Int64.compare d 0L < 0 then Int64.neg m else m in
  let corr =
    if Int64.compare d 0L > 0 && Int64.compare m 0L < 0 then 1
    else if Int64.compare d 0L < 0 && Int64.compare m 0L > 0 then -1
    else 0
  in
  (m, !p - 64, corr)

let imin a b = if Int64.compare a b <= 0 then a else b
let imax a b = if Int64.compare a b >= 0 then a else b

(* The interval of each temp of one routine (Python's Ranges): made by [ranges], read-only. *)
type ranges = {
  f : function_;
  d : Dom.t;  (** the routine's dominators *)
  iv : (temp, interval) Hashtbl.t;  (** the interval of every temp whose range is known *)
  ors : (temp, unit) Hashtbl.t;  (* x or c, c <> 0: never 0 *)
}

let of_ r = function Imm v -> Some (v, v) | Temp t -> Hashtbl.find_opt r.iv t

(* [x op c] for a shift, a division or a remainder by the constant [c]. *)
let by_constant op (x : interval option) c : interval option =
  let k = Int64.to_int (Int64.logand c 63L) in
  match op with
  | SHR when k <> 0 -> (
    match x with
    | Some (l, h) when Int64.compare l 0L >= 0 ->
      Some (Int64.shift_right l k, Int64.shift_right h k)
    | _ -> Some (0L, mask_of_bits (64 - k)))
  | SAR ->
    let l, h = Option.value x ~default:(lo64, hi64) in
    Some (Int64.shift_right l k, Int64.shift_right h k)
  | DIV when Int64.compare c 0L > 0 ->
    let l, h = Option.value x ~default:(lo64, hi64) in
    Some (Int64.div l c, Int64.div h c)
  | REM when c <> 0L && c <> lo64 -> (
    let m = Int64.pred (Int64.abs c) in
    match x with
    | Some (l, h) when Int64.compare l 0L >= 0 -> Some (0L, imin m h)
    | Some (l, h) when Int64.compare h 0L <= 0 -> Some (imax (Int64.neg m) l, 0L)
    | _ -> Some (Int64.neg m, m))
  | _ -> None

let binop op (x : interval option) (y : interval option) : interval option =
  let corners f =
    match (x, y) with
    | Some (a0, a1), Some (b0, b1) -> (
      match (f a0 b0, f a0 b1, f a1 b0, f a1 b1) with
      | Some p, Some q, Some r, Some s ->
        Some (imin (imin p q) (imin r s), imax (imax p q) (imax r s))
      | _ -> None)
    | _ -> None
  in
  match op with
  | ADD -> ( match (x, y) with
    | Some (a0, a1), Some (b0, b1) -> (
      match (add_ovf a0 b0, add_ovf a1 b1) with Some l, Some h -> Some (l, h) | _ -> None)
    | _ -> None)
  | SUB -> ( match (x, y) with
    | Some (a0, a1), Some (b0, b1) -> (
      match (sub_ovf a0 b1, sub_ovf a1 b0) with Some l, Some h -> Some (l, h) | _ -> None)
    | _ -> None)
  | MUL -> corners mul_ovf
  | AND -> (
    let his =
      List.filter_map (function Some (l, h) when Int64.compare l 0L >= 0 -> Some h | _ -> None)
        [ x; y ]
    in
    match his with [] -> None | h :: t -> Some (0L, List.fold_left imin h t))
  | OR | XOR -> (
    match (x, y) with
    | Some (a0, a1), Some (b0, b1) when Int64.compare a0 0L >= 0 && Int64.compare b0 0L >= 0 ->
      Some (0L, mask_of_bits (bit_length (imax a1 b1)))
    | _ -> None)
  | _ -> ( match y with Some (c, c') when c = c' -> by_constant op x c | _ -> None)

let transfer r = function
  | Copy { src; _ } -> of_ r src
  | Load { width = 1; _ } -> Some (0L, 255L)
  | Bin { op; a; b; _ } -> if is_rel op then Some (0L, 1L) else binop op (of_ r a) (of_ r b)
  | _ -> None

let ranges (f : function_) : ranges =
  let r = { f; d = Dom.dominators f; iv = Hashtbl.create 64; ors = Hashtbl.create 8 } in
  List.iter
    (fun b ->
      let blk = block f b in
      List.iter
        (fun p ->
          let parts = List.map (fun (_, a) -> of_ r a) p.args in
          if parts <> [] && List.for_all Option.is_some parts then begin
            let parts = List.filter_map Fun.id parts in
            Hashtbl.replace r.iv p.dst
              ( List.fold_left (fun m (l, _) -> imin m l) hi64 parts,
                List.fold_left (fun m (_, h) -> imax m h) lo64 parts )
          end)
        blk.phis;
      List.iter
        (fun q ->
          (match q with
           | Bin { op = OR; a; b; dst }
             when List.exists (function Imm v -> v <> 0L | Temp _ -> false) [ a; b ] ->
             Hashtbl.replace r.ors dst ()
           | _ -> ());
          match transfer r q with Some i -> Hashtbl.replace r.iv (List.hd (defs q)) i | None -> ())
        blk.body)
    r.d.rpo;
  r

(* The conditions that hold in [block]: one for each block on its way up the
   dominator tree that is entered only by one side of a branch. *)
let conditions r block =
  let rec go b acc =
    let acc =
      match Dom.preds r.d b with
      | [ p ] -> (
        match (Quad.block r.f p).term with
        | Branch { rel; a; b = bb; then_; else_ } when then_ <> else_ ->
          (if b = then_ then (rel, a, bb) else (negate rel, a, bb)) :: acc
        | _ -> acc)
      | _ -> acc
    in
    if b = r.d.entry then List.rev acc else go (Hashtbl.find r.d.idom b) acc
  in
  go block []

let facts r x block =
  List.filter_map
    (fun (rel, a, b) ->
      match (a, b) with
      | Temp a, Imm c when a = x -> Some (rel, c)
      | Imm c, Temp b when b = x -> Some (swap rel, c)
      | _ -> None)
    (conditions r block)

let at r o block : interval option =
  match o with
  | Imm v -> Some (v, v)
  | Temp x ->
    let lo, hi = Option.value (Hashtbl.find_opt r.iv x) ~default:(lo64, hi64) in
    let lo = ref lo and hi = ref hi in
    List.iter
      (fun (rel, c) ->
        match rel with
        | EQ ->
          lo := imax !lo c;
          hi := imin !hi c
        | NE ->
          if !lo = c && Int64.compare !lo hi64 < 0 then lo := Int64.succ !lo;
          if !hi = c && Int64.compare !hi lo64 > 0 then hi := Int64.pred !hi
        | LT when Int64.compare c lo64 > 0 -> hi := imin !hi (Int64.pred c)
        | LE -> hi := imin !hi c
        | GT when Int64.compare c hi64 < 0 -> lo := imax !lo (Int64.succ c)
        | GE -> lo := imax !lo c
        | LTU when Int64.compare c 0L > 0 ->
          lo := imax !lo 0L;
          hi := imin !hi (Int64.pred c)
        | LEU when Int64.compare c 0L >= 0 ->
          lo := imax !lo 0L;
          hi := imin !hi c
        | _ -> ())
      (facts r x block);
    if !lo = lo64 && !hi = hi64 then None else Some (!lo, !hi)

let nonneg r o block =
  match at r o block with Some (l, _) -> Int64.compare l 0L >= 0 | None -> false

let nonzero r o block =
  match o with
  | Imm v -> v <> 0L
  | Temp x ->
    Hashtbl.mem r.ors x || List.mem (NE, 0L) (facts r x block)
    || (match at r o block with
        | Some (l, h) -> Int64.compare l 0L > 0 || Int64.compare h 0L < 0
        | None -> false)

(* The passes: strength reduction of division by constants, and dropping division-by-zero
   checks that cannot fail. *)

(* (k, x) for x * 2^k, 2^k * x, x div 2^k and x mod 2^k *)
let candidate = function
  | Bin { op = (MUL | DIV | REM) as op; a; b; _ } -> (
    let xc = match (a, b) with
      | Temp x, Imm c -> Some (x, c)
      | Imm c, Temp x when op = MUL -> Some (x, c)
      | _ -> None
    in
    match xc with Some (x, c) -> Option.map (fun k -> (k, x)) (power_of_two c) | None -> None)
  | _ -> None

(* The temps whose every use compares them with 0 for (in)equality. *)
let tested_against_zero (f : function_) =
  let ok = Hashtbl.create 16 and bad = Hashtbl.create 64 in
  let pair (a, b) =
    match (a, b) with
    | Temp a, Imm 0L -> Hashtbl.replace ok a (); true
    | Imm 0L, Temp b -> Hashtbl.replace ok b (); true
    | _ -> false
  in
  List.iter
    (fun blk ->
      List.iter (fun p -> List.iter (fun t -> Hashtbl.replace bad t ()) (uses (Phi p))) blk.phis;
      List.iter
        (fun q ->
          let handled = match q with Bin { op = EQ | NE; a; b; _ } -> pair (a, b) | _ -> false in
          if not handled then List.iter (fun t -> Hashtbl.replace bad t ()) (uses q))
        blk.body;
      let handled =
        match blk.term with Branch { rel = EQ | NE; a; b; _ } -> pair (a, b) | _ -> false
      in
      if not handled then List.iter (fun t -> Hashtbl.replace bad t ()) (term_uses blk.term))
    (blocks f);
  fun t -> Hashtbl.mem ok t && not (Hashtbl.mem bad t)

(** The bits of 1/c when c (bits v) is ±2^k and 1/c is a double (arith.py real_reciprocal). *)
let real_reciprocal v =
  let c = to_real v in
  if (not (Float.is_finite c)) || c = 0.0 || Float.abs (fst (Float.frexp c)) <> 0.5 then None
  else
    let r = 1.0 /. c in
    if Float.is_finite r && r *. c = 1.0 then Some (real_bits r) else None

(* The ranges of [f], computed the first time a block needs them. *)
let lazy_ranges (f : function_) = lazy (ranges f)

(* x / c by a real constant becomes x * (1 / c) where that is exact. *)
let real_divisions (f : function_) =
  let changed = ref false in
  let rewrite = function
    | Bin { dst; op = FDIV; a; b = Imm v } as q -> (
      match real_reciprocal v with
      | Some r ->
        changed := true;
        Bin { dst; op = FMUL; a; b = Imm r }
      | None -> q)
    | q -> q
  in
  List.iter (fun blk -> blk.body <- List.map rewrite blk.body) (blocks f);
  !changed

let bin dst op a b = Bin { dst; op; a; b }

(* x / 2^k or x mod 2^k of a signed x: add 2^k - 1 to a negative x first
   (the bias, from its sign), so that the shift rounds toward zero. *)
let signed_pow2 (f : function_) op d x k =
  let bias = new_temp f in
  let pre =
    if k = 1 then [ bin bias SHR (Temp x) (Imm 63L) ]
    else
      let sign = new_temp f in
      [ bin sign SAR (Temp x) (Imm 63L); bin bias SHR (Temp sign) (Imm (Int64.of_int (64 - k))) ]
  in
  let t = new_temp f in
  let sum = bin t ADD (Temp x) (Temp bias) in
  if op = DIV then pre @ [ sum; bin d SAR (Temp t) (Imm (Int64.of_int k)) ]
  else
    let u = new_temp f in
    let mask = Imm (Int64.neg (Int64.shift_left 1L k)) in
    pre @ [ sum; bin u AND (Temp t) mask; bin d SUB (Temp x) (Temp u) ]

(* [d := x op 2^k] as shifts and masks, in block [b]. *)
let pow2_quads (f : function_) r ~tested b op d x k =
  let low = Int64.pred (Int64.shift_left 1L k) in
  if op = MUL then [ bin d SHL (Temp x) (Imm (Int64.of_int k)) ]
  else if op = REM && tested d then [ bin d AND (Temp x) (Imm low) ]
  else if nonneg r (Temp x) b then
    [ (if op = DIV then bin d SAR (Temp x) (Imm (Int64.of_int k))
       else bin d AND (Temp x) (Imm low)) ]
  else signed_pow2 f op d x k

(** I: multiplication, division and remainder by a power of two as shifts and
    masks, and real division by a constant as a multiplication. *)
let divconst (f : function_) : bool =
  let ranges = lazy_ranges f in
  let changed = ref (real_divisions f) in
  let tested = tested_against_zero f in
  let rewrite r b q =
    match (candidate q, q) with
    | Some (k, x), Bin { dst = d; op; _ } ->
      changed := true;
      pow2_quads f r ~tested b op d x k
    | _ -> [ q ]
  in
  List.iter
    (fun blk ->
      let b = blk.id in
      if List.exists (fun q -> candidate q <> None) blk.body then begin
        let r = Lazy.force ranges in
        if Hashtbl.mem r.d.pre b then blk.body <- List.concat_map (rewrite r b) blk.body
      end)
    (blocks f);
  !changed

let zero_check = function Check { code = 200; rel = NE; b = Imm 0L; _ } -> true | _ -> false

(** J: division-by-zero checks whose divisor cannot be zero. *)
let divchecks (f : function_) : bool =
  let ranges = lazy_ranges f in
  let changed = ref false in
  List.iter
    (fun blk ->
      let b = blk.id in
      if List.exists zero_check blk.body then begin
        let r = Lazy.force ranges in
        let redundant q =
          zero_check q && match q with Check { a; _ } -> nonzero r a b | _ -> false
        in
        if Hashtbl.mem r.d.pre b then begin
          let keep = List.filter (fun q -> not (redundant q)) blk.body in
          if List.length keep <> List.length blk.body then begin
            changed := true;
            blk.body <- keep
          end
        end
      end)
    (blocks f);
  !changed
