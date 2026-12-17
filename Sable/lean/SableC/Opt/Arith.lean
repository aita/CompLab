/-
  Arith：定数での割り算と 0 除算の検査（doc/21-backopt.md §11・§12、I と J）。Python の `opt/arith.py`。
  （advanced：-O だけ。2^k の割り算は Granlund・Montgomery 1994 の特別な場合、区間は値域解析。）

  どちらも「この temp はここで何を持ちうるか」を `Ranges`（SSA の上の一度きりの区間解析）に問う。
  区間は 64 ビット符号つきの閉区間か、なし（何でも）。ブロックに条件分岐の片側からしか入らなければ、
  そのブロックと支配するブロックでは分岐の条件が成り立つ（`at`・`nonzero` が支配木を上って狭める）。

  divconst：2^k（k ≥ 1）の掛け算・割り算・剰余をシフトとマスクに（負の x にはゼロへの丸めの偏り）。
  divchecks：割る数が 0 でないと分かる `check200 x ≠ 0` を消す。
  x86-64 の逆数（`magic`）は Lean の後半（RISC-V）には要らない。
-/
import SableC.Opt.Dom
import SableC.Real

namespace SableC.Opt

open Std

namespace Arith

/-- 64 ビット符号つきの下限と上限。 -/
def LO : Int := -(2 ^ 63)
def HI : Int := 2 ^ 63 - 1

/-- 区間。 -/
abbrev Interval := Int × Int

private def fits (lo hi : Int) : Option Interval := if LO ≤ lo && hi ≤ HI then some (lo, hi) else none

/-- ゼロへ丸める割り算。 -/
def truncDiv (a c : Int) : Int :=
  let q : Int := (a.natAbs / c.natAbs : Nat)
  if (a < 0) == (c < 0) then q else -q

/-- Python の `int.bit_length`（非負）。 -/
def bitLength (n : Nat) : Nat := if n == 0 then 0 else Nat.log2 n + 1

/-- c = 2^k（1 ≤ k ≤ 62）なら k。 -/
def powerOfTwo (c : Int) : Option Nat :=
  if c ≥ 2 then
    let n := c.toNat
    if n &&& (n - 1) == 0 && bitLength n - 1 ≤ 62 then some (bitLength n - 1) else none
  else none

/-- 区間解析（Python の `Ranges`）。 -/
structure Ranges where
  f : Fn
  d : DomInfo
  iv : HashMap Temp Interval := {}
  ors : HashSet Temp := {}          -- x or c（c ≠ 0）：0 にならない

namespace Ranges

def of (r : Ranges) : Operand → Option Interval
  | .imm v => some (v, v)
  | .temp t => r.iv[t]?

def binop (op : Op) (x y : Option Interval) : Option Interval :=
  match op with
  | .add | .sub | .mul =>
    match x, y with
    | some (x0, x1), some (y0, y1) =>
      match op with
      | .add => fits (x0 + y0) (x1 + y1)
      | .sub => fits (x0 - y1) (x1 - y0)
      | _ =>
        let cs := [x0 * y0, x0 * y1, x1 * y0, x1 * y1]
        fits (cs.foldl min (x0 * y0)) (cs.foldl max (x0 * y0))
    | _, _ => none
  | .and =>
    let his := [x, y].filterMap fun r => match r with
      | some (lo, hi) => if lo ≥ 0 then some hi else none
      | none => none
    match his with
    | [] => none
    | h :: t => some (0, t.foldl min h)
  | .or | .xor =>
    match x, y with
    | some (x0, x1), some (y0, y1) =>
      if x0 ≥ 0 && y0 ≥ 0 then some (0, (2 ^ bitLength (max x1 y1).toNat : Int) - 1) else none
    | _, _ => none
  | _ =>
    match y with
    | some (c, c') =>
      if c != c' then none else
      let k := (c % 64).toNat
      match op with
      | .shr =>
        if k == 0 then none
        else match x with
          | some (lo, hi) => if lo ≥ 0 then some (lo / 2 ^ k, hi / 2 ^ k) else some (0, 2 ^ (64 - k) - 1)
          | none => some (0, 2 ^ (64 - k) - 1)
      | .sar =>
        let (lo, hi) := x.getD (LO, HI)
        some (Int.fdiv lo (2 ^ k), Int.fdiv hi (2 ^ k))
      | .div =>
        if c > 0 then
          let (lo, hi) := x.getD (LO, HI)
          some (truncDiv lo c, truncDiv hi c)
        else none
      | .rem =>
        if c != 0 && c != LO then
          let m : Int := c.natAbs - 1
          match x with
          | some (lo, hi) =>
            if lo ≥ 0 then some (0, min m hi)
            else if hi ≤ 0 then some (max (-m) lo, 0)
            else some (-m, m)
          | none => some (-m, m)
        else none
      | _ => none
    | none => none

def transfer (r : Ranges) : Quad → Option Interval
  | .copy _ s => r.of s
  | .load _ _ _ 1 => some (0, 255)
  | .bin _ op a b => if op.isRel then some (0, 1) else binop op (r.of a) (r.of b)
  | _ => none

/-- 区間を逆後順に一度で（Python の `Ranges.__init__`）。 -/
def make (f : Fn) : Ranges := Id.run do
  let d := dominators f
  let mut r : Ranges := { f, d }
  for b in d.rpo do
    let blk := f.blk b
    for p in blk.phis do
      let parts := p.args.map fun (_, a) => r.of a
      if !parts.isEmpty && parts.all (·.isSome) then
        let ps := parts.filterMap id
        r := { r with iv := r.iv.insert p.dst (ps.foldl (fun m x => min m x.1) ps[0]!.1,
                                               ps.foldl (fun m x => max m x.2) ps[0]!.2) }
    for q in blk.body do
      if let .bin dst .or a b := q then
        let isC (o : Operand) := match o with | .imm v => v != 0 | _ => false
        if isC a || isC b then r := { r with ors := r.ors.insert dst }
      if let some iv := r.transfer q then
        if let some t := def? q then r := { r with iv := r.iv.insert t iv }
  return r

/-- `block` で成り立つ条件：支配木を上る途中で、分岐の片側からしか入らないブロックごとに一つ。 -/
def conditions (r : Ranges) (block : BlockId) : Array (Op × Operand × Operand) := Id.run do
  let mut out := #[]
  let mut b := block
  let bound := r.d.rpo.size + 1
  for step in [0:bound + 1] do
    if step == bound then return fuelOut "Arith.conditions"
    let ps := r.d.predsOf b
    if ps.size == 1 then
      if let .branch rel a c th el := (r.f.blk ps[0]!).term then
        if th != el then
          out := out.push (if b == th then (rel, a, c) else (rel.negate, a, c))
    if b == r.d.entry then break
    b := r.d.idom.getD b b
  return out

/-- `block` で成り立つ、x と定数の条件 `x rel c`。 -/
def facts (r : Ranges) (x : Temp) (block : BlockId) : Array (Op × Int) :=
  (r.conditions block).filterMap fun (rel, a, b) =>
    match a, b with
    | .temp t, .imm c => if t == x then some (rel, c) else none
    | .imm c, .temp t => if t == x then some (rel.swap, c) else none
    | _, _ => none

/-- `block` での o の区間（成り立つ条件で狭めたもの）。 -/
def atBlock (r : Ranges) (o : Operand) (block : BlockId) : Option Interval :=
  match o with
  | .imm v => some (v, v)
  | .temp x => Id.run do
    let (lo0, hi0) := r.iv.getD x (LO, HI)
    let mut lo := lo0
    let mut hi := hi0
    for (rel, c) in r.facts x block do
      match rel with
      | .eq => lo := max lo c; hi := min hi c
      | .ne =>
        if lo == c && lo < HI then lo := lo + 1
        if hi == c && hi > LO then hi := hi - 1
      | .lt => if c > LO then hi := min hi (c - 1)
      | .le => hi := min hi c
      | .gt => if c < HI then lo := max lo (c + 1)
      | .ge => lo := max lo c
      | .ltu => if c > 0 then lo := max lo 0; hi := min hi (c - 1)
      | .leu => if c ≥ 0 then lo := max lo 0; hi := min hi c
      | _ => pure ()
    if lo == LO && hi == HI then return none
    return some (lo, hi)

def nonneg (r : Ranges) (o : Operand) (block : BlockId) : Bool :=
  match r.atBlock o block with
  | some (lo, _) => lo ≥ 0
  | none => false

def nonzero (r : Ranges) (o : Operand) (block : BlockId) : Bool :=
  match o with
  | .imm v => v != 0
  | .temp x =>
    if r.ors.contains x || (r.facts x block).any (fun (rel, c) => rel == .ne && c == 0) then true
    else match r.atBlock o block with
      | some (lo, hi) => lo > 0 || hi < 0
      | none => false

end Ranges

/-- 使われる所が全て 0 との（不）等の比較である temp。 -/
def testedAgainstZero (f : Fn) : HashSet Temp := Id.run do
  let mut ok : HashSet Temp := {}
  let mut bad : HashSet Temp := {}
  let pair? (rel : Op) (a b : Operand) : Option Temp :=
    if rel == .eq || rel == .ne then
      match a, b with
      | .temp t, .imm 0 => some t
      | .imm 0, .temp t => some t
      | _, _ => none
    else none
  for blk in f.blockList do
    for p in blk.phis do
      for t in phiUses p do bad := bad.insert t
    for q in blk.body do
      match (match q with | .bin _ rel a b => pair? rel a b | _ => none) with
      | some t => ok := ok.insert t
      | none => for t in uses q do bad := bad.insert t
    match (match blk.term with | .branch rel a b _ _ => pair? rel a b | _ => none) with
    | some t => ok := ok.insert t
    | none => for t in termUses blk.term do bad := bad.insert t
  return ok.filter (!bad.contains ·)

/-- `x * 2^k`、`2^k * x`、`x div 2^k`、`x mod 2^k` の (k, x)。 -/
def candidate : Quad → Option (Nat × Temp)
  | .bin _ op a b =>
    if !(op == .mul || op == .div || op == .rem) then none
    else
      let xc : Option (Temp × Int) := match a, b with
        | .temp x, .imm c => some (x, c)
        | .imm c, .temp x => if op == .mul then some (x, c) else none
        | _, _ => none
      xc.bind fun (x, c) => (powerOfTwo c).map (·, x)
  | _ => none

def zeroCheck : Quad → Bool
  | .check 200 .ne _ (.imm 0) => true
  | _ => false

end Arith

/-- c（ビット v）が ±2^k で 1/c が double なら 1/c のビット（Python の `real_reciprocal`）。 -/
def realReciprocal (v : Int) : Option Int :=
  let u := Real.u64 v
  let e := (u >>> 52) % 2048
  let m := u % 2 ^ 52
  -- 有限で 0 でなく、仮数（frexp）がちょうど ±0.5：正規数なら仮数部が 0、非正規数なら仮数部が 2 の冪
  let pow2 := e != 2047 && (if e == 0 then m != 0 && m &&& (m - 1) == 0 else m == 0)
  if !pow2 then none
  else
    let c := Real.toFloat v
    let r := 1.0 / c
    if r.isFinite && r * c == 1.0 then some (Real.bits r) else none

open Arith in
/-- I：2 の冪での掛け算・割り算・剰余（Python の `divconst`）。 -/
def divconst (f0' : Fn) : Fn × Bool := Id.run do
  let mut f0 := f0'
  let mut changed := false
  -- 実数を ±2^k で割るのは逆数を掛けるのと同じ
  for b in f0'.order do
    let blk := f0.blk b
    if blk.body.any fun q => match q with | .bin _ .fdiv _ (.imm _) => true | _ => false then
      let mut body : Array Quad := #[]
      let mut any := false
      for q in blk.body do
        match q with
        | .bin d .fdiv a (.imm v) => match realReciprocal v with
          | some r => body := body.push (.bin d .fmul a (.imm r)); any := true
          | none => body := body.push q
        | _ => body := body.push q
      if any then
        changed := true
        f0 := f0.set { blk with body }
  let mut f := f0
  let mut rg : Option Ranges := none
  let tested := testedAgainstZero f0
  for b in f0.order do
    let blk := f.blk b
    if !blk.body.any fun q => (candidate q).isSome then continue
    let r := rg.getD (Ranges.make f)
    rg := some r
    if !r.d.reached b then continue
    let mut body : Array Quad := #[]
    for q in blk.body do
      match candidate q, q with
      | some (k, x), .bin d op _ _ =>
        changed := true
        let c : Int := 2 ^ k
        if op == .mul then body := body.push (.bin d .shl (.temp x) (.imm k))
        else if op == .rem && tested.contains d then body := body.push (.bin d .and (.temp x) (.imm (c - 1)))
        else if r.nonneg (.temp x) b then
          body := body.push (if op == .div then .bin d .sar (.temp x) (.imm k) else .bin d .and (.temp x) (.imm (c - 1)))
        else
          let (bias, f1) := f.newTemp
          f := f1
          if k == 1 then body := body.push (.bin bias .shr (.temp x) (.imm 63))
          else
            let (sign, f2) := f.newTemp
            f := f2
            body := body.push (.bin sign .sar (.temp x) (.imm 63))
            body := body.push (.bin bias .shr (.temp sign) (.imm (64 - k)))
          let (t, f3) := f.newTemp
          f := f3
          body := body.push (.bin t .add (.temp x) (.temp bias))
          if op == .div then body := body.push (.bin d .sar (.temp t) (.imm k))
          else
            let (u, f4) := f.newTemp
            f := f4
            body := body.push (.bin u .and (.temp t) (.imm (-c)))
            body := body.push (.bin d .sub (.temp x) (.temp u))
      | _, _ => body := body.push q
    f := f.set { blk with body }
  return (f, changed)

open Arith in
/-- J：割る数が 0 になりえない 0 除算の検査を消す（Python の `divchecks`）。 -/
def divchecks (f0 : Fn) : Fn × Bool := Id.run do
  let mut f := f0
  let mut rg : Option Ranges := none
  let mut changed := false
  for b in f0.order do
    let blk := f.blk b
    if !blk.body.any zeroCheck then continue
    let r := rg.getD (Ranges.make f)
    rg := some r
    if !r.d.reached b then continue
    let keep := blk.body.filter fun q => !(zeroCheck q && match q with
      | .check _ _ a _ => r.nonzero a b
      | _ => false)
    if keep.size != blk.body.size then
      changed := true
      f := f.set { blk with body := keep }
  return (f, changed)

end SableC.Opt
