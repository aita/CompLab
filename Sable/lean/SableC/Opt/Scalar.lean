/-
  Scalar：SSA の上のスカラー最適化（doc/05-scalar.md）。Python の `opt/sccp.py` と `opt/simple.py`。
    `sccp`      疎な条件付き定数伝播（Wegman・Zadeck 1991。§1）
    `copyprop`  写しの伝播（§2）
    `dvnt`      支配木に沿った値番号付け（Briggs・Cooper・Simpson 1997 の DVNT。§3）
    `dce`       不要コードの除去（使われるものに印を付ける、Appel 19.3。§4）
    `addrfold`  番地の畳み込み（§5）
  どれも「何か変えたか」を返し、`Pipeline.scalar` が不動点まで回す（§6）。
-/
import SableC.Opt.Dom
import SableC.Real

namespace SableC.Opt

open Std

/-! RV64 の演算（Python の `Q.evaluate`） -/

private def two64 : Int := 2 ^ 64

/-- 64 ビットの符号なしの値（2 の補数）。 -/
def unsigned (v : Int) : Nat := (v % two64).toNat

/-- 全ての二項演算の意味（RV64 と同じ）。値は 64 ビットの符号つきの範囲にあるとする。 -/
def evaluate (op : Op) (a b : Int) : Int :=
  let ua := unsigned a
  let ub := unsigned b
  let ofBool (c : Bool) : Int := if c then 1 else 0
  match op with
  | .add => wrap (a + b)
  | .sub => wrap (a - b)
  | .mul => wrap (a * b)
  | .div =>
    if b == 0 then -1
    else if a == -(2 ^ 63) && b == -1 then a
    else
      let q : Int := (a.natAbs / b.natAbs : Nat)
      if (a < 0) == (b < 0) then q else -q
  | .rem =>
    if b == 0 then a
    else if a == -(2 ^ 63) && b == -1 then 0
    else
      let r : Int := (a.natAbs % b.natAbs : Nat)
      if a ≥ 0 then r else -r
  | .and => wrap (ua &&& ub : Nat)
  | .or => wrap (ua ||| ub : Nat)
  | .xor => wrap (ua ^^^ ub : Nat)
  | .shl => wrap ((ua <<< (ub % 64)) % 2 ^ 64 : Nat)
  | .shr => wrap (ua >>> (ub % 64) : Nat)
  | .sar => Int.fdiv a (2 ^ (ub % 64))
  | .eq => ofBool (a == b)
  | .ne => ofBool (a != b)
  | .lt => ofBool (a < b)
  | .le => ofBool (a ≤ b)
  | .gt => ofBool (a > b)
  | .ge => ofBool (a ≥ b)
  | .ltu => ofBool (ua < ub)
  | .leu => ofBool (ua ≤ ub)
  | .gtu => ofBool (ua > ub)
  | .geu => ofBool (ua ≥ ub)
  -- 実数（Python の `evaluate_real`）
  | .fadd => Real.add a b
  | .fsub => Real.sub a b
  | .fmul => Real.mul a b
  | .fdiv => Real.div a b
  | .feq => ofBool (Real.eq a b)
  | .flt => ofBool (Real.lt a b)
  | .fle => ofBool (Real.le a b)
  | .fneg => Real.neg a
  | .fabs => Real.abs a
  | .fsqrt => Real.sqrt a
  | .i2f => Real.ofInt a
  | .f2i => Real.toInt a
  | .f2b | .b2f => a

/-- 比較が成り立つか（0 でない）。 -/
def holds (op : Op) (a b : Int) : Bool := evaluate op a b != 0

/-! SCCP -/

/-- 格子の値：⊤（まだ定義を見ていない）、定数、⊥（変わる）。 -/
inductive Lat where
  | top
  | const (v : Int)
  | bot
  deriving BEq, Inhabited

/-- 交わり。 -/
def Lat.meet : Lat → Lat → Lat
  | .top, b => b
  | a, .top => a
  | a, b => if a == b then a else .bot

/-- 評価し直す命令：φ（ブロックの何番目か）、本体の命令、終端。 -/
inductive Item where
  | phi (p : Phi)
  | quad (q : Quad)
  | term (t : Term)

/-- 辺 `(前任, 後)`。前任 `none` は関数の始まり。 -/
abbrev Edge := Option BlockId × BlockId

private structure SccpSt where
  val : HashMap Temp Lat := {}
  execEdges : HashSet Edge := {}
  reached : HashSet BlockId := {}
  edgeWork : Array Edge := #[]
  ssaWork : Array Temp := #[]

private def SccpSt.get (s : SccpSt) : Operand → Lat
  | .imm v => .const v
  | .temp t => s.val.getD t .top

private def SccpSt.setv (s : SccpSt) (t : Temp) (v : Lat) : SccpSt :=
  let old := s.get (.temp t)
  let new := if old != .top then old.meet v else v
  if new != old then { s with val := s.val.insert t new, ssaWork := s.ssaWork.push t } else s

private def visit (s : SccpSt) (b : BlockId) : Item → SccpSt
  | .phi p =>
    let v := p.args.foldl (init := Lat.top) fun v (k, a) =>
      if s.execEdges.contains (some k, b) then v.meet (s.get a) else v
    s.setv p.dst v
  | .quad q => match q with
    | .bin d op x y =>
      match s.get x, s.get y with
      | .const vx, .const vy => s.setv d (.const (wrap (evaluate op vx vy)))
      | vx, vy =>
        if vx == .bot || vy == .bot then
          if (op == .mul || op == .and) && (vx == .const 0 || vy == .const 0) then s.setv d (.const 0)
          else s.setv d .bot
        else s
    | .copy d x => s.setv d (s.get x)
    | .load d .. | .frameAddr d .. | .addr d _ => s.setv d .bot
    | .call (some d) .. => s.setv d .bot
    | _ => s
  | .term t => match t with
    | .branch r x y th el =>
      match s.get x, s.get y with
      | .const vx, .const vy => { s with edgeWork := s.edgeWork.push (some b, if holds r vx vy then th else el) }
      | vx, vy =>
        if vx == .bot || vy == .bot then { s with edgeWork := s.edgeWork.push (some b, th) |>.push (some b, el) }
        else s
    | .jump t => { s with edgeWork := s.edgeWork.push (some b, t) }
    | .ret _ => s

/-- 各 temp を使う命令（`ssaWork` から評価し直すもの）。 -/
private def sccpUsers (f : Fn) : HashMap Temp (Array (BlockId × Item)) := Id.run do
  let mut users : HashMap Temp (Array (BlockId × Item)) := {}
  let addUse (users : HashMap Temp (Array (BlockId × Item))) (ts : List Temp) (b : BlockId) (it : Item) :=
    ts.foldl (fun u t => u.insert t ((u.getD t #[]).push (b, it))) users
  for x in f.blockList do
    for p in x.phis do users := addUse users (phiUses p) x.id (.phi p)
    for q in x.body do users := addUse users (uses q) x.id (.quad q)
    users := addUse users (termUses x.term) x.id (.term x.term)
  return users

/-- 伝播（Python の `SCCP.run`）：2 つの作業リストを空になるまで回す。辺の作業リストは、初めて
    実行される辺の行き先の φ を（初めて届いたブロックなら本体と終端も）評価し、SSA の作業リストは、
    値が下がった temp の使用を（届いたブロックにあれば）評価し直す。 -/
private def SccpSt.run (f : Fn) : SccpSt := Id.run do
  let users := sccpUsers f
  let mut s : SccpSt := { edgeWork := #[(none, f.entry)] }
  for t in f.params ++ f.link.toList do s := { s with val := s.val.insert t .bot }
  -- 各段で格子は下がるか辺が増えるかするので止まる（Python と同じ while）
  while !s.edgeWork.isEmpty || !s.ssaWork.isEmpty do
    while h : s.edgeWork.size > 0 do
      let e := s.edgeWork[s.edgeWork.size - 1]
      s := { s with edgeWork := s.edgeWork.pop }
      if s.execEdges.contains e then continue
      s := { s with execEdges := s.execEdges.insert e }
      let b := e.2
      let blk := f.blk b
      for p in blk.phis do s := visit s b (.phi p)
      if !s.reached.contains b then
        s := { s with reached := s.reached.insert b }
        for q in blk.body do s := visit s b (.quad q)
        s := visit s b (.term blk.term)
    while h : s.ssaWork.size > 0 do
      let t := s.ssaWork[s.ssaWork.size - 1]
      s := { s with ssaWork := s.ssaWork.pop }
      for (b, it) in users.getD t #[] do
        if s.reached.contains b then s := visit s b it
  return s

/-- 書き換え（Python の `SCCP.rewrite`）：定数になった temp の定義を定数の写しに、使用を即値に。
    実行されない辺の φ の引数を外し、片側にしか行かない分岐をジャンプにし、成り立つ検査を消す。
    届かなかったブロックは最後に除く。何か変えたか。 -/
private def SccpSt.rewrite (st : SccpSt) (f0 : Fn) : Fn × Bool := Id.run do
  let sub (o : Operand) : Operand := match o, st.get o with
    | .temp _, .const v => .imm v
    | o, _ => o
  let mut f := f0
  let mut changed := false
  for b in f0.order do
    if !st.reached.contains b then continue
    let x := f.blk b
    let phis := x.phis.map fun p =>
      { p with args := (p.args.filter fun (k, _) => st.execEdges.contains (some k, b)).map fun (k, a) => (k, sub a) }
    let mut body := #[]
    for q in x.body do
      if let some d := def? q then
        if let .const v := st.get (.temp d) then
          if isPure q && !(match q with | .copy .. => true | _ => false) then
            body := body.push (.copy d (.imm v))
            changed := true
            continue
      let q := mapOperands sub q
      if let .check _ r (.imm a) (.imm c) := q then
        if holds r a c then
          changed := true
          continue
      body := body.push q
    let term := mapTerm sub x.term
    f := f.set { x with phis, body, term }

    if let .branch _ _ _ th el := term then
      let live := [th, el].filter fun s => st.execEdges.contains (some b, s)
      if let [l] := live then
        f := f.set { f.blk b with term := .jump l }
        changed := true
        let dead := if l == th then el else th
        if dead != l then
          f := f.modify dead fun y => { y with phis := y.phis.map (popArg · b) }
  let (f', gone) := f.removeUnreachable
  return (f', changed || !gone.isEmpty)

/-- 疎な条件付き定数伝播（SCCP。Wegman・Zadeck 1991、Appel 19.3、doc/05-scalar.md §1）：
    実行されうる辺だけを通って定数を伝える。何か変えたか。 -/
def sccp (f : Fn) : Fn × Bool := (SccpSt.run f).rewrite f

/-! 写しの伝播 -/

private def bases : Quad → List Temp
  | .load _ b .. | .store b .. => [b]
  | .frameAddr _ _ (some b) => [b]
  | _ => []

/-- 写しの伝播（`x := y` なら x を y に。引数が全て同じ φ も写し）。番地の基底は temp のまま残す。 -/
def copyprop (f0 : Fn) : Fn × Bool := Id.run do
  let mut f := f0
  let mut changed := false
  let mut kept : HashSet Temp := {}
  -- 1 周ごとに写しか φ が消える（または kept が増える）：命令の数の分で足りる
  let n := f.order.foldl (fun n b => n + (f.blk b).body.size + (f.blk b).phis.size) 0
  let bound := 2 * n + 2
  for step in [0:bound + 1] do
    if step == bound then return fuelOut "Scalar.copyprop"
    let mut alias : HashMap Temp Operand := {}
    for x in f.blockList do
      for p in x.phis do
        let vals := p.args.foldl (init := (#[] : Array Operand)) fun vs (_, a) =>
          if a == .temp p.dst || vs.contains a then vs else vs.push a
        if vals.size == 1 then alias := alias.insert p.dst vals[0]!
      for q in x.body do
        if let .copy d s := q then
          if !kept.contains d then alias := alias.insert d s
    if alias.isEmpty then return (f, changed)
    changed := true
    let al := alias
    let find (o : Operand) : Operand := Id.run do
      let mut o := o
      let bound := al.size + 1
      for step in [0:bound + 1] do
        if step == bound then return fuelOut "Scalar.copyprop.find"
        match o with
        | .temp t => match al[t]? with
          | some n => o := n
          | none => return o
        | .imm _ => return o
      return o
    let findBase (t : Temp) : Temp := Id.run do
      let mut t := t
      let bound := al.size + 1
      for step in [0:bound + 1] do
        if step == bound then return fuelOut "Scalar.copyprop.findBase"
        match al[t]? with
        | some (.temp n) => t := n
        | _ => return t
      return t
    let fixBase : Quad → Quad
      | .load d b o w => .load d (findBase b) o w
      | .store b o s w => .store (findBase b) o s w
      | .frameAddr d s (some b) => .frameAddr d s (some (findBase b))
      | q => q
    for b in f.order do
      let x := f.blk b
      let body := x.body.map fixBase
      for q in body do
        for t in bases q do
          if al.contains t then kept := kept.insert t
      f := f.set { x with body }
    for b in f.order do
      let x := f.blk b
      let pinned := (x.phis.filter (kept.contains ·.dst)).map fun p => Quad.copy p.dst (find (.temp p.dst))
      let phis := x.phis.filter (!al.contains ·.dst)
      let body := (pinned ++ x.body).filter fun q => match q with
        | .copy d _ => !(al.contains d && !kept.contains d)
        | _ => true
      f := f.set { x with phis := phis.map (mapPhi find), body := body.map (mapOperands find),
                          term := mapTerm find x.term }
  return (f, changed)

/-! 値番号 -/

/-- 演算の番号（値番号の鍵に）。 -/
def opIdx : Op → Nat
  | .add => 0 | .sub => 1 | .mul => 2 | .div => 3 | .rem => 4 | .and => 5 | .or => 6 | .xor => 7
  | .shl => 8 | .shr => 9 | .sar => 10 | .eq => 11 | .ne => 12 | .lt => 13 | .le => 14 | .gt => 15
  | .ge => 16 | .ltu => 17 | .leu => 18 | .gtu => 19 | .geu => 20
  | .fadd => 21 | .fsub => 22 | .fmul => 23 | .fdiv => 24 | .feq => 25 | .flt => 26 | .fle => 27
  | .fneg => 28 | .fabs => 29 | .fsqrt => 30 | .i2f => 31 | .f2i => 32 | .f2b => 33 | .b2f => 34

/-- 値番号の表の鍵（オペランドは（即値か、値））。 -/
private inductive VKey where
  | bin (op : Nat) (a b : Bool × Int)
  | addr (s : String)
  | frame (s : Option Nat) (b : Option Nat)
  | check (code : Nat) (rel : Nat) (a b : Bool × Int)
  deriving BEq, Hashable

private def kOf : Operand → Bool × Int
  | .imm v => (true, v)
  | .temp t => (false, t)

/-- 可換な演算。 -/
def commutative : Op → Bool
  | .add | .mul | .and | .or | .xor | .eq | .ne => true
  | _ => false

private def vkey : Quad → Option VKey
  | .bin _ op a b =>
    let x := kOf a
    let y := kOf b
    -- 可換な演算は左右を正規の順に（鍵が等しいかだけが効くので、順序はどれでもよい）
    let less (p q : Bool × Int) : Bool := if p.1 != q.1 then q.1 else p.2 < q.2
    let (x, y) := if commutative op && less y x then (y, x) else (x, y)
    some (.bin (opIdx op) x y)
  | .addr _ s => some (.addr s)
  | .frameAddr _ s b => some (.frame s b)
  | _ => none

/-- 支配木に沿った値番号（Briggs・Cooper・Simpson）。同じ計算と同じ検査は、支配する方に任せる。 -/
def dvnt (f0 : Fn) : Fn × Bool := Id.run do
  let d := dominators f0
  let mut f := f0
  let mut changed := false
  let mut table : HashMap VKey Temp := {}
  let mut checks : HashSet VKey := {}
  let mut stack : Array (BlockId × Bool × Array VKey × Array VKey) := #[(f.entry, false, #[], #[])]
  -- 止まる：作業リスト。各要素は印を付けてから積むので、積むのは要素の数（の 2 倍）まで
  while h : stack.size > 0 do
    let (b, leaving, added0, addedChecks0) := stack[stack.size - 1]
    stack := stack.pop
    if leaving then
      for k in added0 do table := table.erase k
      for k in addedChecks0 do checks := checks.erase k
      continue
    let mut added := #[]
    let mut addedChecks := #[]
    let x := f.blk b
    let mut body := #[]
    for q in x.body do
      match vkey q with
      | some k =>
        let dst := (def? q).getD 0
        match table[k]? with
        | some t =>
          body := body.push (.copy dst (.temp t))
          changed := true
          continue
        | none =>
          table := table.insert k dst
          added := added.push k
      | none =>
        if let .check c r a b := q then
          let ck := VKey.check c (opIdx r) (kOf a) (kOf b)
          if checks.contains ck then
            changed := true
            continue
          checks := checks.insert ck
          addedChecks := addedChecks.push ck
      body := body.push q
    f := f.set { x with body }
    stack := stack.push (b, true, added, addedChecks)
    for c in (d.kids b).reverse do stack := stack.push (c, false, #[], #[])
  return (f, changed)

/-! 不要コードの除去 -/

/-- 純粋か load：結果が使われなければ効果がない。 -/
def removable (q : Quad) : Bool :=
  isPure q || (match q with | .load .. => true | _ => false)

/-- 効果のある命令（store、呼出し、検査、終端）と、それが（推移的に）使う定義だけを残す。 -/
def dce (f0 : Fn) : Fn × Bool := Id.run do
  let mut defsOf : HashMap Temp (List Temp) := {}
  for x in f0.blockList do
    for p in x.phis do defsOf := defsOf.insert p.dst (phiUses p)
    for q in x.body do
      for t in defs q do defsOf := defsOf.insert t (uses q)
  let mut live : HashSet Temp := {}
  let mut work : Array Temp := #[]
  for x in f0.blockList do
    for q in x.body do
      if !removable q then
        for t in uses q do
          if !live.contains t then live := live.insert t; work := work.push t
    for t in termUses x.term do
      if !live.contains t then live := live.insert t; work := work.push t
  -- 止まる：作業リスト。各要素は印を付けてから積むので、積むのは要素の数（の 2 倍）まで
  while h : work.size > 0 do
    let t := work[work.size - 1]
    work := work.pop
    if let some us := defsOf[t]? then
      for u in us do
        if !live.contains u then live := live.insert u; work := work.push u
  let mut f := f0
  let mut changed := false
  for b in f0.order do
    let x := f.blk b
    let n := x.phis.size + x.body.size
    let phis := x.phis.filter (live.contains ·.dst)
    let body := x.body.filter fun q => !removable q || (defs q).any live.contains
    let term := match x.term with
      | .branch _ _ _ th el => if th == el then .jump th else x.term
      | t => t
    if n != phis.size + body.size then changed := true
    -- 結果の使われない呼出しは、呼出しを残して結果を捨てる
    let body := body.map fun q => match q with
      | .call (some d) fn a l => if live.contains d then q else .call none fn a l
      | q => q
    f := f.set { x with phis, body, term }
  return (f, changed)

/-! 番地の畳み込み -/

/-- `t := b + c` の後の `[t + o]` を `[b + (c + o)]` に（12 ビットに収まるとき）。 -/
def addrfold (f0 : Fn) : Fn × Bool := Id.run do
  let mut sums : HashMap Temp (Temp × Int) := {}
  for x in f0.blockList do
    for q in x.body do
      if let .bin d op (.temp a) (.imm c) := q then
        if op == .add then sums := sums.insert d (a, c)
        else if op == .sub then sums := sums.insert d (a, -c)
  let mut f := f0
  let mut changed := false
  for b in f0.order do
    let x := f.blk b
    let mut body := x.body
    for i in [0:body.size] do
      match body[i]! with
      | .load d t o w =>
        if let some (base, c) := sums[t]? then
          if -2048 ≤ o + c && o + c < 2048 then
            body := body.set! i (.load d base (o + c) w)
            changed := true
      | .store t o s w =>
        if let some (base, c) := sums[t]? then
          if -2048 ≤ o + c && o + c < 2048 then
            body := body.set! i (.store base (o + c) s w)
            changed := true
      | _ => pure ()
    f := f.set { x with body }
  return (f, changed)

end SableC.Opt
