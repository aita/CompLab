/-
  Loops：自然ループ、ループの入れ子の森、前ヘッダ、そして SSA の上のループ最適化。
  本：doc/06-loops.md（Appel 18 章：自然ループ 18.1、LICM 18.2、帰納変数 18.3、範囲検査 18.4）。
  番地の帰納変数と LFTR は advanced（-O だけ、doc/21-backopt.md §4）。
  Python の `loop/forest.py` と `loop/opts.py`：
    不変式の移動（LICM）、基本帰納変数と範囲検査の除去、強さの低減、帰納変数としての番地（ポインタ）と
    出口の検査の付け替え（LFTR）。
  ループの本体のブロックの集合は、要素を足した順に反復する（`OrderedSet`）。
  Python が命令の同一性（`is`）で指すところは、命令の位置（`Loc`）で指す。
-/
import SableC.Opt.Scalar

namespace SableC.Opt

open Std

/-- 自然ループ（Python の `Loop`）。`parent` は `loops` の中の添字。 -/
structure Loop where
  header : BlockId
  blocks : OrderedSet
  latches : Array BlockId
  parent : Option Nat := none
  preheader : Option BlockId := none
  deriving Inhabited

/-- 全ての自然ループ。内側（小さい）ものが先。 -/
def findLoops (f : Fn) (d : DomInfo) : Array Loop := Id.run do
  let mut byHeader : Array Loop := #[]
  let mut idx : HashMap BlockId Nat := {}
  for b in d.rpo do
    for s in successors (f.blk b).term do
      if d.dominates s b then
        let i ← match idx[s]? with
          | some i => pure i
          | none => do
            idx := idx.insert s byHeader.size
            byHeader := byHeader.push { header := s, blocks := OrderedSet.ofList [s], latches := #[] }
            pure (byHeader.size - 1)
        let mut lp := byHeader[i]!
        lp := { lp with latches := lp.latches.push b }
        let mut work := #[b]
        -- 止まる：作業リスト。各要素は印を付けてから積むので、積むのは要素の数（の 2 倍）まで
        while h : work.size > 0 do
          let x := work[work.size - 1]
          work := work.pop
          if !lp.blocks.contains x then
            lp := { lp with blocks := lp.blocks.insert x }
            work := work ++ d.predsOf x
        byHeader := byHeader.set! i lp
  -- 大きさの順（安定な整列）
  let mut loops := (byHeader.zipWithIndex.qsort fun (a, i) (b, j) =>
    a.blocks.size < b.blocks.size || (a.blocks.size == b.blocks.size && i < j)).map (·.1)
  for i in [0:loops.size] do
    for j in [i + 1:loops.size] do
      if loops[j]!.blocks.contains loops[i]!.header then
        loops := loops.set! i { loops[i]! with parent := some j }
        break
  return loops

/-- ループの外からヘッダに入る全ての辺に、前ヘッダを置く。ヘッダの φ はそれに合わせて分ける。 -/
def insertPreheader (f0 : Fn) (loops : Array Loop) (li : Nat) (d : DomInfo) : Fn × Array Loop := Id.run do
  let l := loops[li]!
  let mut f := f0
  let outside := (d.predsOf l.header).filter (!l.blocks.contains ·)
  let (pre, f') := f.newBlock
  f := f'.modify pre fun x => { x with term := .jump l.header }
  for p in outside do
    f := f.modify p fun x => { x with term := match x.term with
      | .jump t => .jump (if t == l.header then pre else t)
      | .branch r a b th el => .branch r a b (if th == l.header then pre else th) (if el == l.header then pre else el)
      | t => t }
  let h := f.blk l.header
  let mut phis := #[]
  for phi0 in h.phis do
    let mut phi := phi0
    let mut args : Array (BlockId × Operand) := #[]
    for p in outside do
      if let some v := argOf phi p then
        args := args.push (p, v)
        phi := popArg phi p
    let vals := args.foldl (fun vs (_, v) => if vs.contains v then vs else vs.push v) (#[] : Array Operand)
    if vals.size == 1 then
      phi := setArg phi pre vals[0]!
    else
      let (t, f') := f.newTemp
      f := f'.modify pre fun x => { x with phis := x.phis.push { dst := t, args } }
      phi := setArg phi pre (.temp t)
    phis := phis.push phi
  f := f.modify l.header fun x => { x with phis }
  let mut loops := loops
  let mut p := l.parent
  let bound := loops.size
  for step in [0:bound + 1] do
    if step == bound then return fuelOut "Loops.insertPreheader"
    let some pi := p | break
    loops := loops.set! pi { loops[pi]! with blocks := loops[pi]!.blocks.insert pre }
    p := loops[pi]!.parent
  loops := loops.set! li { loops[li]! with preheader := some pre }
  return (f, loops)

/-- ループを見つけ、それぞれに前ヘッダを置く（Python の `loops_with_preheaders`）。 -/
def loopsWithPreheaders (f0 : Fn) : Fn × Array Loop × DomInfo := Id.run do
  let mut f := f0
  let mut d := dominators f
  let mut loops := findLoops f d
  for i in [0:loops.size] do
    (f, loops) := insertPreheader f loops i d
    d := dominators f
  return (f, loops, dominators f)

/-- 各 temp の定義の場所（ブロックと命令。φ は `none`）。 -/
def defsite (f : Fn) : HashMap Temp (BlockId × Option Quad) := Id.run do
  let mut out := {}
  for x in f.blockList do
    for p in x.phis do out := out.insert p.dst (x.id, none)
    for q in x.body do
      for t in defs q do out := out.insert t (x.id, some q)
  return out

/-- ループの中で定義される temp。 -/
private def insideDefs (f : Fn) (l : Loop) : HashSet Temp := Id.run do
  let mut s := {}
  for b in l.blocks.toArray do
    let x := f.blk b
    for p in x.phis do s := s.insert p.dst
    for q in x.body do
      for t in defs q do s := s.insert t
  return s

/-! LICM -/

/-- ループ不変な純粋命令を前ヘッダの末尾へ。動かした数。 -/
def licm (f0 : Fn) (loops : Array Loop) : Fn × Nat := Id.run do
  let mut f := f0
  let mut moved := 0
  for l in loops do
    let some pre := l.preheader | continue
    let mut inside := insideDefs f l
    let sorted := l.blocks.toArray.qsort (· < ·)
    let mut changed := true
    -- 止まる：集合は増えるだけで、有限（ブロック・temp・スロット）なので不動点に着く（Python と同じ while）
    while changed do
      changed := false
      for b in sorted do
        let x := f.blk b
        let mut keep := #[]
        for q in x.body do
          let inv := (operands q).all fun o => match o with | .imm _ => true | .temp t => !inside.contains t
          let movable := match q with | .bin .. | .addr .. | .frameAddr .. => true | _ => false
          if movable && inv then
            f := f.modify pre fun y => { y with body := y.body.push q }
            if let some t := def? q then inside := inside.erase t
            moved := moved + 1
            changed := true
          else keep := keep.push q
        f := f.modify b fun y => { y with body := keep }
  return (f, moved)

/-! 帰納変数 -/

/-- 基本帰納変数（Python の `BasicIV`）。φ はヘッダの `phiIdx` 番目。 -/
structure BasicIV where
  phiIdx : Nat
  dst : Temp
  init : Operand
  step : Int
  inc : Temp
  incBlock : BlockId
  whole : Option (Int × Int) := none
  after : Option (Int × Int) := none
  testOk : Option BlockId := none

/-- 1 ずつ動く帰納変数を抑える出口の検査を探す（Python の `bound_iv`）。 -/
def boundIv (f : Fn) (l : Loop) (iv : BasicIV) (d : DomInfo) : BasicIV := Id.run do
  let .imm c0 := iv.init | return iv
  if iv.step != 1 && iv.step != -1 then return iv
  for b in l.blocks.toArray do
    let .branch rel (.temp a) (.imm n) th el := (f.blk b).term | continue
    if a != iv.dst then continue
    for (rel, stay) in [(rel, th), (rel.negate, el)] do
      if !l.blocks.contains stay || (d.predsOf stay).size != 1 then continue
      if !d.dominates stay iv.incBlock then continue
      let r : Option ((Int × Int) × (Int × Int)) :=
        if iv.step == 1 && rel == .ne && c0 ≤ n then some ((c0, n), (c0, n - 1))
        else if iv.step == 1 && rel == .lt && c0 ≤ n then some ((c0, n), (c0, n - 1))
        else if iv.step == -1 && rel == .ne && c0 ≥ n then some ((n, c0), (n + 1, c0))
        else if iv.step == -1 && rel == .gt && c0 ≥ n then some ((n, c0), (n + 1, c0))
        else none
      if let some (w, a) := r then
        return { iv with whole := some w, after := some a, testOk := some stay }
  return iv

/-- ループの基本帰納変数（Python の `basic_ivs`）。 -/
def basicIvs (f : Fn) (l : Loop) (d : DomInfo) : Array BasicIV := Id.run do
  if l.latches.size != 1 then return #[]
  let some pre := l.preheader | return #[]
  let latch := l.latches[0]!
  let wh := defsite f
  let mut out := #[]
  let phis := (f.blk l.header).phis
  for i in [0:phis.size] do
    let phi := phis[i]!
    let ks := phi.args.map (·.1)
    if !(ks.all (fun k => k == pre || k == latch) && ks.contains pre && ks.contains latch) then continue
    let some (.temp inc) := argOf phi latch | continue
    let some (ib, some q) := wh[inc]? | continue
    if !l.blocks.contains ib then continue
    let step : Option Int := match q with
      | .bin _ .add (.temp a) (.imm v) => if a == phi.dst then some v else
          match q with | .bin _ .add (.imm v') (.temp b) => if b == phi.dst then some v' else none | _ => none
      | .bin _ .add (.imm v) (.temp b) => if b == phi.dst then some v else none
      | .bin _ .sub (.temp a) (.imm v) => if a == phi.dst then some (-v) else none
      | _ => none
    let some step := step | continue
    let some init := argOf phi pre | continue
    let iv : BasicIV := { phiIdx := i, dst := phi.dst, init, step, inc, incBlock := ib }
    out := out.push (boundIv f l iv d)
  return out

/-! 範囲検査の除去 -/

/-- 帰納変数の範囲から、外れることのない `check 0 ≤u i - lo ≤u hi - lo` を消す。消した数。 -/
def checkelim (f0 : Fn) (loops : Array Loop) (d : DomInfo) : Fn × Nat := Id.run do
  let mut f := f0
  let mut removed := 0
  for l in loops do
    let mut ivs : HashMap Temp BasicIV := {}
    for iv in basicIvs f l d do
      if iv.whole.isSome then ivs := ivs.insert iv.dst iv
    if ivs.isEmpty then continue
    let wh := defsite f
    let rec rng (fuel : Nat) (o : Operand) (b : BlockId) : Option (Int × Int) :=
      -- 燃料は定義の数：厳格な SSA では足し算の連鎖は同じ定義を 2 度通らない（φ はたどらない）
      match fuel with
      | 0 => fuelOut "Loops.checkelim.rng"
      | fuel + 1 =>
        match o with
        | .imm v => some (v, v)
        | .temp t =>
          match ivs[t]? with
          | some iv =>
            if d.dominates (iv.testOk.getD 0) b then iv.after else iv.whole
          | none =>
            match wh[t]? with
            | some (_, some (.bin _ op a (.imm k))) =>
              if op == .add || op == .sub then
                match rng fuel a b with
                | some (lo, hi) => let k := if op == .add then k else -k; some (lo + k, hi + k)
                | none => none
              else none
            | some (_, some (.bin _ .sub (.imm a) x)) =>
              match rng fuel x b with
              | some (lo, hi) => some (a - hi, a - lo)
              | none => none
            | _ => none
    let fuel := wh.size + 1
    for b in l.blocks.toArray do
      let x := f.blk b
      let mut keep := #[]
      for q in x.body do
        if let .check _ .leu a (.imm hi) := q then
          if let some (lo', hi') := rng fuel a b then
            if 0 ≤ lo' && hi' ≤ hi then
              removed := removed + 1
              continue
        keep := keep.push q
      f := f.set { x with body := keep }
  return (f, removed)

/-! 強さの低減 -/

/-- 命令列の中で `t` を定義する最初の位置。 -/
private def defIdx (body : Array Quad) (t : Temp) : Nat := (body.findIdx? fun q => (defs q).contains t).getD body.size

/-- `j = i × c`（`i shl k`）を新しい帰納変数 `p = φ(c₀ × c, p + c·s)` に。置き換えた数。 -/
def strengthReduce (f0 : Fn) (loops : Array Loop) (d : DomInfo) : Fn × Nat := Id.run do
  let mut f := f0
  let mut count := 0
  for l in loops do
    let mut ivs : HashMap Temp BasicIV := {}
    for iv in basicIvs f l d do ivs := ivs.insert iv.dst iv
    if ivs.isEmpty then continue
    let some pre := l.preheader | continue
    let latch := l.latches[0]!
    for b in l.blocks.toArray.qsort (· < ·) do
      -- Python の `for k, q in enumerate(blk.body)`：書き換わっていく本体を添字でたどる
      let mut k := 0
      -- 止まる：添字は 1 周ごとに 1 つ進む（書き換えで本体が伸びても、伸びるのは書き換えた分だけ）
      while k < (f.blk b).body.size do
        let q := (f.blk b).body[k]!
        k := k + 1
        let .bin dst op (.temp a) (.imm v) := q | continue
        let some iv := ivs[a]? | continue
        let c : Int ← match op with
          | .mul => pure v
          | .shl => pure (wrap (2 ^ (v % 64).toNat))
          | _ => continue
        let start : Operand ← match iv.init with
          | .imm i => pure (.imm (wrap (i * c)))
          | init => do
            let (s, f') := f.newTemp
            f := f'.modify pre fun y => { y with body := y.body.push (.bin s .mul init (.imm c)) }
            pure (.temp s)
        let (p, f1) := f.newTemp
        let (nxt, f2) := f1.newTemp
        f := f2.modify l.header fun y => { y with phis := y.phis.push { dst := p, args := #[(pre, start), (latch, .temp nxt)] } }
        f := f.modify b fun y => { y with body := y.body.set! (k - 1) (.copy dst (.temp p)) }
        let at_ := defIdx (f.blk iv.incBlock).body iv.inc
        f := f.modify iv.incBlock fun y =>
          { y with body := y.body.insertIdx! (at_ + 1) (.bin nxt .add (.temp p) (.imm (wrap (c * iv.step)))) }
        count := count + 1
  return (f, count)

/-! 帰納変数としての番地と、出口の検査の付け替え -/

/-- 命令の位置（Python の同一性の代わり）。 -/
inductive Loc where
  | phi (b : BlockId) (i : Nat)
  | body (b : BlockId) (i : Nat)
  | term (b : BlockId)
  deriving BEq, Inhabited

/-- `t` を読む全ての命令（φ と終端も）。 -/
def readers (f : Fn) (t : Temp) : Array Loc := Id.run do
  let mut out := #[]
  for x in f.blockList do
    for i in [0:x.phis.size] do
      if (phiUses x.phis[i]!).contains t then out := out.push (.phi x.id i)
    for i in [0:x.body.size] do
      if (uses x.body[i]!).contains t then out := out.push (.body x.id i)
    if (termUses x.term).contains t then out := out.push (.term x.id)
  return out

private def quadAt (f : Fn) : Loc → Option Quad
  | .body b i => (f.blk b).body[i]?
  | _ => none

/-- 帰納変数（基本のものと、作ったポインタ）の、ループの入口での値・歩幅・増分の temp とそのブロック。 -/
private structure IvInfo where
  start : Operand
  step : Int
  inc : Temp
  incBlock : BlockId
  deriving Inhabited

/-- `ivpointers` の 1 つのループの間の状態。 -/
private structure PtrSt where
  f : Fn
  /-- ループの中で定義される temp（作ったポインタも）。 -/
  inside : HashSet Temp
  /-- 帰納変数（φ の temp → その情報）。 -/
  ivs : HashMap Temp IvInfo

/-- `x := y` の写しの鎖を元へたどる。 -/
private def copyRoot (copies : HashMap Temp Temp) (t0 : Temp) : Temp := Id.run do
  let mut t := t0
  let bound := copies.size + 1
  for step in [0:bound + 1] do
    if step == bound then return fuelOut "Loops.root"
    match copies[t]? with
    | some s => t := s
    | none => return t
  return t

/-- ループ `l` の `x = p + inv`（p は帰納変数、inv は不変）を、それ自身の帰納変数にする（Python の
    `_make_pointers`）。x を読むのが同じ 1 つのオフセットの load・store だけなら、オフセットも
    ポインタの初期値に畳む。返すのは（ポインタ、x）の列。作ったポインタは `ivs` と `inside` に入る。 -/
private def makePointers (st0 : PtrSt) (l : Loop) (d : DomInfo) (copies : HashMap Temp Temp)
    (pre latch : BlockId) : PtrSt × Array (Temp × Temp) := Id.run do
  let mut st := st0
  let mut alias : HashMap Temp Temp := {}
  let mut madeHere : Array (Temp × Temp) := #[]
  for b in l.blocks.toArray.qsort (· < ·) do
    if !d.dominates b latch then continue
    let mut k := 0
    -- 止まる：添字は 1 周ごとに 1 つ進む（書き換えで本体が伸びても、伸びるのは書き換えた分だけ）
    while k < (st.f.blk b).body.size do
      let q := (st.f.blk b).body[k]!
      k := k + 1
      let .bin dst .add (.temp qa) (.temp qb) := q | continue
      let (a, c) := (copyRoot copies qa, copyRoot copies qb)
      let (a, c) := (alias.getD a a, alias.getD c c)
      let (p, inv) ← if st.ivs.contains a && !st.inside.contains c then pure (a, c)
        else if st.ivs.contains c && !st.inside.contains a then pure (c, a)
        else continue
      let iv := st.ivs[p]!
      let mut f := st.f
      let us := readers f dst
      let uqs := us.map (quadAt f)
      let offs := uqs.foldl (init := (#[] : Array Int)) fun os u => match u with
        | some (.load _ base o _) | some (.store base o _ _) => if base == dst && !os.contains o then os.push o else os
        | _ => os
      let fold := offs.size == 1 && !offs.contains 0 && uqs.all fun u => match u with
        | some (.load _ base _ _) => base == dst
        | some (.store base _ s _) => base == dst && s != .temp dst
        | _ => false

      -- ポインタの初期値：inv + init（+ 畳んだオフセット）を前ヘッダで
      let mut start : Operand := .temp inv
      if iv.start != .imm 0 then
        let (s, f') := f.newTemp
        f := f'.modify pre fun y => { y with body := y.body.push (.bin s .add (.temp inv) iv.start) }
        start := .temp s
      if fold then
        let o := offs[0]!
        let (mv, f') := f.newTemp
        f := f'.modify pre fun y => { y with body := y.body.push (.bin mv .add start (.imm o)) }
        start := .temp mv
        for u in us do
          if let .body ub ui := u then
            f := f.modify ub fun y => { y with body := y.body.modify ui fun q => match q with
              | .load d base _ w => .load d base 0 w
              | .store base _ s w => .store base 0 s w
              | q => q }

      -- ptr = φ(start, nxt)、x := ptr、増分の直後に nxt = ptr + step
      let (ptr, f1) := f.newTemp
      let (nxt, f2) := f1.newTemp
      f := f2.modify l.header fun y => { y with phis := y.phis.push { dst := ptr, args := #[(pre, start), (latch, .temp nxt)] } }
      f := f.modify b fun y => { y with body := y.body.set! (k - 1) (.copy dst (.temp ptr)) }
      let at_ := defIdx (f.blk iv.incBlock).body iv.inc
      f := f.modify iv.incBlock fun y =>
        { y with body := y.body.insertIdx! (at_ + 1) (.bin nxt .add (.temp ptr) (.imm (wrap iv.step))) }
      if iv.incBlock == b && at_ + 1 < k then k := k + 1
      st := { f, inside := st.inside.insert ptr |>.insert nxt,
              ivs := st.ivs.insert ptr { start, step := iv.step, inc := nxt, incBlock := iv.incBlock } }
      alias := alias.insert dst ptr
      madeHere := madeHere.push (ptr, dst)
  return (st, madeHere)

/-- `if i = n`（ブロック `bb` の分岐、初期値 `init`・歩幅 `s` の帰納変数 i）を、歩幅 `c` のポインタ
    `ptr`（`x` を置き換えたもの）の検査にしてよいか（Python の `_lftr_safe`、doc/21-backopt.md §4）。
    k 周目のポインタの検査は k·c ≡ K·c（mod 2⁶⁴、K = (n − i₀)·s）で成り立つ。これが k ≡ K と同じ周で
    初めて成り立つのは、c が奇数のとき、n と i₀ が定数で K·|c| < 2⁶⁴ のとき、または判定が唯一の出口で、
    呼び出しも検査も内側のループもなく、`ptr` を通る読み書きが毎周走るとき（K·|c| ≥ 2⁶⁴ なら、その
    番地が番地の空間を一回りして変数の外に落ちる）。 -/
private def lftrSafe (f : Fn) (loops : Array Loop) (l : Loop) (d : DomInfo) (bb : BlockId)
    (n init : Operand) (s : Int) (ptr x : Temp) (c : Int) : Bool := Id.run do
  if c % 2 != 0 then return true
  if let (.imm nv, .imm iv) := (n, init) then
    let k := ((nv - iv) * s) % (2 ^ 64 : Int)
    return k.toNat * c.natAbs < 2 ^ 64
  -- i = n のときちょうど抜けること：ポインタの検査が早く成り立つのは、元のループが回らない回だけになる
  let .branch rel _ _ thn els := (f.blk bb).term | return false
  let (onEq, onNe) := if rel == .eq then (thn, els) else (els, thn)
  if l.blocks.contains onEq || !l.blocks.contains onNe then return false
  if loops.any (fun m => m.header != l.header && l.blocks.contains m.header) then return false
  for b in l.blocks.toArray do
    let blk := f.blk b
    if let .ret _ := blk.term then return false
    if blk.body.any (fun q => match q with | .call .. | .check .. => true | _ => false) then return false
    if b != bb && (successors blk.term).any (fun t => !l.blocks.contains t) then return false
  let latch := l.latches[0]!
  return l.blocks.toArray.any fun b => d.dominates b latch && (f.blk b).body.any fun q => match q with
    | .load _ base _ _ | .store base _ _ _ => base == x || base == ptr
    | _ => false

/-- 出口の検査の付け替え（LFTR、Python の `_replace_tests`）：歩幅 ±1 の基本帰納変数 i を
    ループの不変量 n と比べる `i = n`・`i ≠ n` を、ポインタ `ptr` と、前ヘッダで計算した
    `start + (n − init) * (c * step)` との比較にする（i をほかで使わないときだけ、`lftrSafe` が
    許すときだけ）。`ptr` は `x` を置き換えたもの。付け替えた数。 -/
private def replaceTests (st : PtrSt) (loops : Array Loop) (l : Loop) (d : DomInfo) (basics : Array BasicIV)
    (pre : BlockId) (ptr x : Temp) : Fn × Nat := Id.run do
  let mut f := st.f
  let mut tests := 0
  for iv in basics do
    let i := iv.dst
    if iv.step != 1 && iv.step != -1 then continue
    let us := readers f i
    let some br := us.find? (fun u => match u with | .term _ => true | _ => false) | continue
    let other := us.filter (· != br)
    if us.size != 2 then continue
    let okInc := match quadAt f other[0]! with
      | some (.bin d ..) => d == iv.inc
      | _ => false
    if !okInc then continue
    let ri := readers f iv.inc
    if ri.size != 1 || ri[0]! != Loc.phi l.header iv.phiIdx then continue
    let .term bb := br | continue
    if !l.blocks.contains bb then continue
    let .branch rel ba bb' th el := (f.blk bb).term | continue
    if rel != .eq && rel != .ne then continue
    if (ba == .temp i) == (bb' == .temp i) then continue
    let n := if ba == .temp i then bb' else ba
    if let .temp nt := n then
      if st.inside.contains nt then continue
    let p := st.ivs[ptr]!
    if !lftrSafe f loops l d bb n iv.init iv.step ptr x p.step then continue

    let mut delta := n
    if iv.init != .imm 0 then
      let (t, f') := f.newTemp
      f := f'.modify pre fun y => { y with body := y.body.push (.bin t .sub n iv.init) }
      delta := .temp t
    let mut scaled := delta
    if wrap (p.step * iv.step) != 1 then
      let (t, f') := f.newTemp
      f := f'.modify pre fun y => { y with body := y.body.push (.bin t .mul delta (.imm (wrap (p.step * iv.step)))) }
      scaled := .temp t
    let (e, f') := f.newTemp
    f := f'.modify pre fun y => { y with body := y.body.push (.bin e .add p.start scaled) }
    f := f.modify bb fun y => { y with term := .branch rel (.temp ptr) (.temp e) th el }
    tests := tests + 1
  return (f, tests)

/-- 付け替えに使うポインタの歩幅の上限（試すポインタを絞るため。正しさは `lftrSafe` が確かめる）。 -/
private def maxPointerStep : Nat := 2 ^ 20

/-- 帰納変数と不変量の和の番地を、それ自身の帰納変数に。ループの出口の検査をその 1 つに移す
    （Python の `ivpointers`。advanced：-O だけ、doc/21-backopt.md §4）。
    （作ったポインタの数、付け替えた検査の数）。 -/
def ivpointers (f0 : Fn) (loops : Array Loop) (d : DomInfo) : Fn × Nat × Nat := Id.run do
  let mut f := f0
  let mut made := 0
  let mut tests := 0
  let mut copies : HashMap Temp Temp := {}
  for x in f.blockList do
    for q in x.body do
      if let .copy dst (.temp s) := q then copies := copies.insert dst s
  for l in loops do
    let basics := basicIvs f l d
    if basics.isEmpty then continue
    let some pre := l.preheader | continue
    let latch := l.latches[0]!
    let ivs := basics.foldl (init := {}) fun m iv =>
      m.insert iv.dst { start := iv.init, step := iv.step, inc := iv.inc, incBlock := iv.incBlock }
    let (st, madeHere) := makePointers { f, inside := insideDefs f l, ivs } l d copies pre latch
    f := st.f
    made := made + madeHere.size
    -- 長い和の途中のほかに、まだ何かが読むポインタ
    let useful := madeHere.filterMap fun (p, x) =>
      let step := (st.ivs[p]!).step
      if !(readers f x).isEmpty && 0 < step.natAbs && step.natAbs < maxPointerStep then some (p, x) else none
    if useful.isEmpty then continue
    let (f', n) := replaceTests st loops l d basics pre useful[0]!.1 useful[0]!.2
    f := f'
    tests := tests + n
  return (f, made, tests)

end SableC.Opt
