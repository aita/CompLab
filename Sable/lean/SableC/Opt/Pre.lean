/-
  Pre：部分冗長性の除去を遅延コード移動で（doc/24-pre.md）。Python の `opt/pre.py`。

  Knoop・Rüthing・Steffen の Lazy Code Motion（1992、1994）を、Cooper・Torczon（Engineering a
  Compiler §10.3）の辺の上の形で。式ごとに 1 ビットのビット列（`Nat`）で 4 つのデータフロー問題を解く：
  利用可能（前向き、∩）、予期（後ろ向き、∩。最小の解：終わらないかもしれないループの前には置かない）、
  辺ごとの Earliest、Later（前向き、∩）。Insert(i, j) = Later(i, j) − LaterIn(j)、
  Delete(k) = UE(k) − LaterIn(k)。

  式の鍵は字面（演算と SSA の temp）。動かした後の値は定義が複数になるので、消した計算が読む値を
  合流点の φ でつなぐ（生存で刈った SSA、支配木を上って名前を引く）。動かすのは `bin`（純粋で全域）と
  `check`（予期される所へだけ、呼出しと他の検査を越えずに）。番地（`addr`・`frameAddr`）は動かさない。
-/
import SableC.Opt.Dom

namespace SableC.Opt

open Std

namespace Pre

/-- 動かせる式の鍵（オペランドは（即値か、値））。 -/
inductive Key where
  | bin (op : String) (a b : Bool × Int)
  | check (code : Nat) (rel : String) (a b : Bool × Int)
  deriving BEq, Hashable

private def kOf : Operand → Bool × Int
  | .imm v => (true, v)
  | .temp t => (false, t)

private def commutative : Op → Bool
  | .add | .mul | .and | .or | .xor | .eq | .ne => true
  | _ => false

/-- 遅延コード移動が動かせるなら、q の計算するもの。 -/
def key : Quad → Option Key
  | .bin _ op a b =>
    let x := kOf a
    let y := kOf b
    -- 可換な演算は左右を正規の順に（鍵が等しいかだけが効く）
    let less (p q : Bool × Int) : Bool := if p.1 != q.1 then q.1 else p.2 < q.2
    let (x, y) := if commutative op && less y x then (y, x) else (x, y)
    some (.bin op.spelling x y)
  | .check c r a b => some (.check c r.spelling (kOf a) (kOf b))
  | _ => none

/-- ビット列の差 a − b。 -/
private def diff (a b : Nat) : Nat := a ^^^ (a &&& b)

/-- ビット列の要素（小さい順）。 -/
def bits (s : Nat) : Array Nat := Id.run do
  let mut out := #[]
  for n in [0:s.log2 + 1] do
    if s.testBit n then out := out.push n
  return out

/-- 手続きの式。最初に現れた順に番号を付ける。 -/
structure Exprs where
  index : HashMap Key Nat := {}
  /-- それぞれの最初の計算（挿入はこれを写す） -/
  first : Array Quad := #[]
  /-- 検査のビット -/
  checks : Nat := 0
  /-- temp ごとに、それをオペランドにする式のビット -/
  users : HashMap Temp Nat := {}

/-- q の式の番号（動かせる式なら）。 -/
def Exprs.number (e : Exprs) (q : Quad) : Option Nat := (key q).bind (e.index[·]?)

/-- 到達できるブロックの計算する全ての式。 -/
def expressions (f : Fn) (rpo : Array BlockId) : Exprs := Id.run do
  let mut e : Exprs := {}
  for b in rpo do
    for q in (f.blk b).body do
      let some k := key q | continue
      if e.index.contains k then continue
      let n := e.first.size
      e := { e with index := e.index.insert k n, first := e.first.push q }
      if let .check .. := q then e := { e with checks := e.checks ||| (1 <<< n) }
      for t in uses q do
        e := { e with users := e.users.insert t (e.users.getD t 0 ||| (1 <<< n)) }
  return e

/-- 1 つのブロックが各式にすること（ビット列）。 -/
structure Local where
  /-- 殺される前に計算する（上向きに露出） -/
  ue : Nat := 0
  /-- 最後に殺された後に計算する（下向きに露出） -/
  de : Nat := 0
  /-- オペランドを定義する、または（検査には）呼出しか他の検査 -/
  kill : Nat := 0

/-- 1 つのブロックの局所的な集合。 -/
def localSets (x : OBlock) (e : Exprs) : Local := Id.run do
  let mut out : Local := {}
  for p in x.phis do
    out := { out with kill := out.kill ||| e.users.getD p.dst 0 }
  for q in x.body do
    let bit := match e.number q with | some n => 1 <<< n | none => 0
    out := { out with ue := out.ue ||| diff bit out.kill, de := out.de ||| bit }
    let mut kills := (defs q).foldl (fun k t => k ||| e.users.getD t 0) 0
    match q with
    | .call .. => kills := kills ||| e.checks
    | .check .. => kills := kills ||| diff e.checks bit
    | _ => pure ()
    out := { out with kill := out.kill ||| kills, de := diff out.de kills }
  return out

/-- 解：辺ごとに挿入するもの（`rpo` と後継の順）と、ブロックごとに消すもの。 -/
structure Motion where
  insert : Array ((BlockId × BlockId) × Nat)
  delete : HashMap BlockId Nat

/-- 4 つのデータフロー問題を解き、Insert と Delete を出す。 -/
def lazyCodeMotion (rpo : Array BlockId) (succs preds : HashMap BlockId (List BlockId))
    (loc : HashMap BlockId Local) (every : Nat) : Motion := Id.run do
  let entry := rpo[0]!
  let lc (b : BlockId) : Local := loc.getD b {}
  -- 利用可能：最大の解（「全て」から下へ）
  let mut availOut : HashMap BlockId Nat := rpo.foldl (fun m b => m.insert b every) {}
  availOut := availOut.insert entry (lc entry).de
  let mut changed := true
  -- 止まる：値は単調に減り、ビットの数は有限
  while changed do
    changed := false
    for b in rpo[1:] do
      let into := (preds.getD b []).foldl (fun s p => s &&& availOut.getD p 0) every
      let new := (lc b).de ||| diff into (lc b).kill
      if new != availOut.getD b 0 then
        availOut := availOut.insert b new
        changed := true
  -- 予期：最小の解（空から上へ）
  let mut antIn : HashMap BlockId Nat := {}
  let mut antOut : HashMap BlockId Nat := {}
  changed := true
  -- 止まる：値は単調に増え、ビットの数は有限
  while changed do
    changed := false
    for b in rpo.reverse do
      let ss := succs.getD b []
      let out := ss.foldl (fun s x => s &&& antIn.getD x 0) (if ss.isEmpty then 0 else every)
      let new := (lc b).ue ||| diff out (lc b).kill
      antOut := antOut.insert b out
      if new != antIn.getD b 0 then
        antIn := antIn.insert b new
        changed := true
  let earliest (i j : BlockId) : Nat :=
    diff (antIn.getD j 0) (availOut.getD i 0) &&& ((lc i).kill ||| diff every (antOut.getD i 0))
  -- Later：最大の解。入口は外からの辺で入り、そこでは予期する全てが Earliest
  let mut laterIn : HashMap BlockId Nat := rpo.foldl (fun m b => m.insert b every) {}
  laterIn := laterIn.insert entry (antIn.getD entry 0)
  changed := true
  -- 止まる：値は単調に減り、ビットの数は有限
  while changed do
    changed := false
    for b in rpo[1:] do
      let new := (preds.getD b []).foldl (init := every) fun s p =>
        s &&& (earliest p b ||| diff (laterIn.getD p 0) (lc p).ue)
      if new != laterIn.getD b 0 then
        laterIn := laterIn.insert b new
        changed := true
  let later (i j : BlockId) : Nat := earliest i j ||| diff (laterIn.getD i 0) (lc i).ue
  let mut insert := #[]
  let mut delete : HashMap BlockId Nat := {}
  for i in rpo do
    for j in succs.getD i [] do
      let s := diff (later i j) (laterIn.getD j 0)
      if s != 0 then insert := insert.push ((i, j), s)
  for b in rpo do
    let s := diff (lc b).ue (laterIn.getD b 0)
    if s != 0 then delete := delete.insert b s
  return { insert, delete }

/-- 辺 i → j の上の新しいブロック。j の φ は i の代わりにそれを名指す。 -/
def split (f0 : Fn) (i j : BlockId) : Fn × BlockId :=
  let (m, f) := f0.newBlock
  let f := f.modify m fun y => { y with term := .jump j }
  let f := f.modify i fun x => match x.term with
    | .branch r a b th el => { x with term := .branch r a b (if th == j then m else th) (if el == j then m else el) }
    | _ => x
  let move (p : Phi) : Phi := match argOf p i with
    | some v => setArg (popArg p i) m v
    | none => p
  (f.modify j fun y => { y with phis := y.phis.map move }, m)

/-- 各ブロックの末尾に置くもの（置いた順）。ブロックから出る全ての辺に挿入するものはその末尾に 1 度、
    残りは辺の上の新しいブロックの末尾に。 -/
def place (f0 : Fn) (rpo : Array BlockId) (insert : HashMap (BlockId × BlockId) Nat) :
    Fn × Array (BlockId × Nat) := Id.run do
  let mut f := f0
  let mut ends := #[]
  for i in rpo do
    let out := successors (f.blk i).term
    -- ∩ の始まりは全ての辺の和（後継がなければ 0）
    let any := out.foldl (fun s j => s ||| insert.getD (i, j) 0) 0
    let common := out.foldl (fun s j => s &&& insert.getD (i, j) 0) any
    if common != 0 then ends := ends.push (i, common)
    for j in out do
      let rest := diff (insert.getD (i, j) 0) common
      if rest != 0 then
        let (f', m) := split f i j
        f := f'
        ends := ends.push (m, rest)
  return (f, ends)

/-- q と同じものを計算する、新しい temp への命令。 -/
def copyOf (f : Fn) (q : Quad) : Fn × Quad :=
  match q with
  | .check .. => (f, q)
  | _ => let (t, f) := f.newTemp; (f, setDst q t)

/-- 値が入口で生きている所：消した計算が読み、定義するブロックが後ろ向きに生存を断つ。 -/
def liveIn (f : Fn) (d : DomInfo) (defs delete : HashMap BlockId Nat) : HashMap BlockId Nat := Id.run do
  let mut live : HashMap BlockId Nat := {}
  let mut changed := true
  -- 止まる：値は単調に増え、ビットの数は有限
  while changed do
    changed := false
    for b in d.rpo.reverse do
      let out := (successors (f.blk b).term).foldl (fun s x => s ||| live.getD x 0) 0
      let new := delete.getD b 0 ||| diff out (defs.getD b 0)
      if new != live.getD b 0 then
        live := live.insert b new
        changed := true
  return live

/-- 値が要る φ ごとの新しい temp：定義の反復支配辺境の、値が生きている所（刈った SSA）。
    temp は `rpo` と式の順に作る。 -/
def placePhis (f0 : Fn) (d : DomInfo) (defs delete : HashMap BlockId Nat) (values : Nat) :
    Fn × HashMap (BlockId × Nat) Temp := Id.run do
  let live := liveIn f0 d defs delete
  let mut wanted : HashSet (BlockId × Nat) := {}
  for n in bits values do
    let mut work := d.rpo.filter fun b => (defs.getD b 0).testBit n
    let mut seen : HashSet BlockId := work.foldl (·.insert ·) {}
    -- 止まる：作業リスト。各ブロックは一度だけ積まれる
    while h : work.size > 0 do
      let b := work[work.size - 1]
      work := work.pop
      for y in (d.frontier.getD b {}).toArray do
        wanted := wanted.insert (y, n)
        if !seen.contains y then
          seen := seen.insert y
          work := work.push y
  let mut f := f0
  let mut phis : HashMap (BlockId × Nat) Temp := {}
  for b in d.rpo do
    for n in bits values do
      if wanted.contains (b, n) && (live.getD b 0).testBit n then
        let (t, f') := f.newTemp
        f := f'
        phis := phis.insert (b, n) t
  return (f, phis)

/-- 値を持つ temp を引く表：φ、ブロックの末尾の値（挿入したものか、残る最初の計算）、直接支配者。 -/
structure Values where
  idom : HashMap BlockId BlockId
  phis : HashMap (BlockId × Nat) Temp
  ends : HashMap (BlockId × Nat) Temp
  /-- 支配木の深さの上限（上る回数） -/
  bound : Nat

/-- ブロック b の始めで式 n を持つ temp：そこの φ か、直接支配者の末尾のもの。 -/
def Values.atStart (v : Values) (b0 n : Nat) : Temp := Id.run do
  let mut b := b0
  -- 支配木を上る：深さはブロックの数まで
  for step in [0:v.bound + 1] do
    if step == v.bound then return fuelOut "Pre.atStart"
    if let some t := v.phis[(b, n)]? then return t
    let up := v.idom.getD b b
    if up == b then return fuelOut "Pre.atStart: no definition reaches"
    b := up
    if let some t := v.ends[(b, n)]? then return t
  return fuelOut "Pre.atStart"

/-- ブロック b の末尾で式 n を持つ temp。 -/
def Values.atEnd (v : Values) (b n : Nat) : Temp := (v.ends[(b, n)]?).getD (v.atStart b n)

/-- ブロックの末尾の値：そこに挿入したもの、なければ消さない最初の計算。 -/
def valueEnds (f : Fn) (d : DomInfo) (e : Exprs) (made : HashMap (BlockId × Nat) Temp)
    (delete : HashMap BlockId Nat) (values : Nat) : HashMap (BlockId × Nat) Temp := Id.run do
  let mut ends := made
  for b in d.rpo do
    let mut gone := delete.getD b 0
    for q in (f.blk b).body do
      let some n := e.number q | continue
      if values.testBit n && !ends.contains (b, n) && !gone.testBit n then
        ends := ends.insert (b, n) ((def? q).getD 0)
      gone := diff gone (1 <<< n)
  return ends

/-- 消す計算を除いたブロック：値はコピーに、検査はなくなる。 -/
def deleteIn (x : OBlock) (e : Exprs) (v : Values) (gone0 : Nat) : OBlock := Id.run do
  let mut gone := gone0
  let mut body := #[]
  for q in x.body do
    if let some n := e.number q then
      if gone.testBit n then
        gone := diff gone (1 <<< n)
        if let some dst := def? q then body := body.push (.copy dst (.temp (v.atStart x.id n)))
        continue
    body := body.push q
  return { x with body }

/-- 挿入し、消し、消した計算が読む値を φ でつなぐ。 -/
def rewrite (f0 : Fn) (e : Exprs) (ends : Array (BlockId × Nat)) (delete defs : HashMap BlockId Nat)
    (values : Nat) : Fn := Id.run do
  let mut f := f0
  let mut made : HashMap (BlockId × Nat) Temp := {}
  for (b, s) in ends do
    for n in bits s do
      let (f', q) := copyOf f e.first[n]!
      f := f'.modify b fun x => { x with body := x.body.push q }
      if values.testBit n then made := made.insert (b, n) ((def? q).getD 0)
  let d := dominators f
  let (f', phis) := placePhis f d defs delete values
  f := f'
  let v : Values := { idom := d.idom, phis, ends := valueEnds f d e made delete values,
                      bound := d.rpo.size + 1 }
  for b in d.rpo do
    for n in bits values do
      if let some t := phis[(b, n)]? then
        let args := (d.predsOf b).map fun p => (p, Operand.temp (v.atEnd p n))
        f := f.modify b fun x => { x with phis := x.phis.push { dst := t, args } }
  for (b, gone) in delete.toList do
    f := f.modify b fun x => deleteIn x e v gone
  return f

/-- ブロックの計算する式。 -/
private def computed (x : OBlock) (e : Exprs) : Nat :=
  x.body.foldl (fun s q => match e.number q with | some n => s ||| (1 <<< n) | none => s) 0

end Pre

open Pre in
/-- 部分冗長性の除去：何かを動かしたか。入口が合流点の手続きと、届かないブロックのある手続きは
    そのままにする。 -/
def pre (f0 : Fn) : Fn × Bool := Id.run do
  let rpo := f0.reachable
  let preds := f0.preds
  if !(preds.getD f0.entry #[]).isEmpty || rpo.size != f0.order.size then return (f0, false)
  let e := expressions f0 rpo
  if e.first.isEmpty then return (f0, false)
  let succs : HashMap BlockId (List BlockId) := rpo.foldl (fun m b => m.insert b (successors (f0.blk b).term)) {}
  let predsL : HashMap BlockId (List BlockId) := rpo.foldl (fun m b => m.insert b (preds.getD b #[]).toList) {}
  let loc : HashMap BlockId Local := rpo.foldl (fun m b => m.insert b (localSets (f0.blk b) e)) {}
  let m := lazyCodeMotion rpo succs predsL loc ((1 <<< e.first.size) - 1)
  if m.insert.isEmpty && m.delete.isEmpty then return (f0, false)
  let onEdge : HashMap (BlockId × BlockId) Nat := m.insert.foldl (fun t (e, s) => t.insert e s) {}
  let (f, ends) := place f0 rpo onEdge
  let union (xs : List Nat) : Nat := xs.foldl (· ||| ·) 0
  let values := diff (union (m.delete.toList.map (·.2)) ||| union (ends.toList.map (·.2))) e.checks
  let endOf : HashMap BlockId Nat := ends.foldl (fun t (b, s) => t.insert b s) {}
  let defs : HashMap BlockId Nat := f.order.foldl (init := {}) fun t b =>
    t.insert b ((diff (computed (f.blk b) e) (m.delete.getD b 0) ||| endOf.getD b 0) &&& values)
  return (rewrite f e ends m.delete defs values, true)

end SableC.Opt
