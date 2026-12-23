/-
  Dom：支配木と支配辺境（doc/04-ssa.md §2–§3）。Python の `ssa/dom.py`。

  アルゴリズムは Cooper・Harvey・Kennedy の反復法（"A Simple, Fast Dominance Algorithm", 2001。
  Appel, Modern Compiler Implementation 19.2 の Lengauer–Tarjan の代わり）：
    `immediateDominators`（逆後順の不動点）→ `treeChildren` → `dominanceFrontiers` → `numberTree`
  入口は `dominators`。支配の問い合わせ（`DomInfo.dominates`）は前順の番号と部分木の大きさで O(1)。
  支配辺境の集合は要素を足した順に反復する（`OrderedSet`）：φ を置く順がそれで決まる。
-/
import SableC.Opt.Fn
import SableC.Opt.OrderedSet
import SableProof.Dom

namespace SableC.Opt

open Std

/-- 支配の情報（Python の `DomInfo`）。 -/
structure DomInfo where
  rpo : Array BlockId
  idom : HashMap BlockId BlockId              -- 入口は自分自身
  children : HashMap BlockId (Array BlockId)
  frontier : HashMap BlockId OrderedSet
  preds : HashMap BlockId (Array BlockId)
  entry : BlockId
  pre : HashMap BlockId Nat                   -- 支配木の前順の番号
  size : HashMap BlockId Nat                  -- 部分木のブロック数
  deriving Inhabited

namespace DomInfo

/-- `a` は `b` を支配する（どちらも到達できるブロック）。 -/
def dominates (d : DomInfo) (a b : BlockId) : Bool :=
  match d.pre[a]?, d.pre[b]? with
  | some pa, some pb => pa ≤ pb && pb < pa + d.size.getD a 0
  | _, _ => false

/-- 厳密に支配する。 -/
def strictlyDominates (d : DomInfo) (a b : BlockId) : Bool := a != b && d.dominates a b

/-- 子（なければ空）。 -/
def kids (d : DomInfo) (b : BlockId) : Array BlockId := d.children.getD b #[]

/-- 前任（なければ空）。 -/
def predsOf (d : DomInfo) (b : BlockId) : Array BlockId := d.preds.getD b #[]

/-- 到達できるか。 -/
def reached (d : DomInfo) (b : BlockId) : Bool := d.pre.contains b

/-- 支配木の前順（子は順に。Python の `DomInfo.preorder`）。 -/
def preorder (d : DomInfo) : Array BlockId := Id.run do
  let mut out := #[]
  let mut stack := #[d.entry]
  -- 各ブロックは一度だけ積まれる（木）：到達できるブロックの数で足りる
  let bound := d.rpo.size + 1
  for step in [0:bound + 1] do
    if step == bound then return fuelOut "Dom.preorder"
    match stack.back? with
    | none => break
    | some b =>
      stack := stack.pop
      out := out.push b
      stack := stack ++ (d.kids b).reverse
  return out

end DomInfo

/-- 指の交わり（Cooper・Harvey・Kennedy の `intersect`）：`a` と `b` から直接支配者をたどって根へ
    上り、初めて出会うブロック。`num` は逆後順の番号で、番号の大きい方の指を上げる。 -/
private def intersect (num : HashMap BlockId Nat) (idom : HashMap BlockId BlockId) (a0 b0 : BlockId) :
    BlockId := Id.run do
  let mut a := a0
  let mut b := b0
  -- 指はどちらも根へ上る：外の繰り返しは木の高さの 2 倍、内の繰り返しは高さの分で足りる
  let height := num.size + 1
  for step in [0:2 * height + 1] do
    if step == 2 * height then return fuelOut "Dom.intersect"
    if a == b then return a
    for step in [0:height + 1] do
      if step == height then return fuelOut "Dom.intersect"
      if num.getD a 0 > num.getD b 0 then a := idom.getD a a else break
    for step in [0:height + 1] do
      if step == height then return fuelOut "Dom.intersect"
      if num.getD b 0 > num.getD a 0 then b := idom.getD b b else break
  return a

/-- 直接支配者（Cooper・Harvey・Kennedy, "A Simple, Fast Dominance Algorithm", 2001）：逆後順に
    回り、処理済みの前任の `intersect` を新しい idom とする。変わらなくなるまで繰り返す。
    どんなグラフでもよい：`Adce` は逆にした CFG にかけて後支配木を得る。 -/
def immediateDominators (entry : BlockId) (rpo : Array BlockId) (num : HashMap BlockId Nat)
    (preds : HashMap BlockId (Array BlockId)) : HashMap BlockId BlockId := Id.run do
  let mut idom : HashMap BlockId BlockId := HashMap.empty.insert entry entry
  let mut changed := true
  -- 止まる：各ブロックの idom は木を上るだけで、有限なので不動点に着く（Python と同じ while）
  while changed do
    changed := false
    for b in rpo[1:] do
      let done := (preds.getD b #[]).filter idom.contains
      let mut new := done[0]!
      for p in done[1:] do new := intersect num idom p new
      if idom[b]? != some new then
        idom := idom.insert b new
        changed := true
  return idom

/-- 支配木の子（逆後順に並ぶ）。 -/
private def treeChildren (rpo : Array BlockId) (idom : HashMap BlockId BlockId) :
    HashMap BlockId (Array BlockId) := Id.run do
  let mut children : HashMap BlockId (Array BlockId) := rpo.foldl (fun m b => m.insert b #[]) {}
  for b in rpo[1:] do
    let i := idom.getD b b
    children := children.insert i ((children.getD i #[]).push b)
  return children

/-- 支配辺境（Cooper・Harvey・Kennedy の図 5）：合流点 `b`（前任が 2 つ以上）の各前任から `idom b`
    まで木を上り、通ったブロックの辺境に `b` を入れる。入口は、前任があれば（ループの頭）
    入口自身まで上る（Python の `dominators` と同じ）。 -/
def dominanceFrontiers (entry : BlockId) (rpo : Array BlockId) (idom : HashMap BlockId BlockId)
    (preds : HashMap BlockId (Array BlockId)) : HashMap BlockId OrderedSet := Id.run do
  let mut frontier : HashMap BlockId OrderedSet := rpo.foldl (fun m b => m.insert b {}) {}
  let add (fr : HashMap BlockId OrderedSet) (r b : BlockId) := fr.insert r ((fr.getD r {}).insert b)
  -- 木を上る：高さ（ブロック数）の分で足りる
  let height := rpo.size + 1
  for b in rpo do
    let ps := preds.getD b #[]
    if b == entry then
      for p in ps do
        let mut r := p
        for step in [0:height + 1] do
          if step == height then return fuelOut "Dom.frontier"
          frontier := add frontier r b
          if r == b then break
          r := idom.getD r r
    else if ps.size ≥ 2 then
      let stop := idom.getD b b
      for p in ps do
        let mut r := p
        for step in [0:height + 1] do
          if step == height then return fuelOut "Dom.frontier"
          if r == stop then break
          frontier := add frontier r b
          r := idom.getD r r
  return frontier

/-- 支配木の前順の番号と部分木の大きさ（`dominates` を O(1) にする。明示したスタックで）。 -/
private def numberTree (entry : BlockId) (children : HashMap BlockId (Array BlockId)) :
    HashMap BlockId Nat × HashMap BlockId Nat := Id.run do
  let mut pre : HashMap BlockId Nat := {}
  let mut size : HashMap BlockId Nat := {}
  let mut stack : Array (BlockId × Bool) := #[(entry, false)]
  -- 止まる：作業リスト。各要素は印を付けてから積むので、積むのは要素の数（の 2 倍）まで
  while h : stack.size > 0 do
    let (n, done) := stack[stack.size - 1]
    stack := stack.pop
    if done then
      size := size.insert n (pre.size - pre.getD n 0)
      continue
    pre := pre.insert n pre.size
    stack := stack.push (n, true)
    for c in (children.getD n #[]).reverse do stack := stack.push (c, false)
  return (pre, size)

/-- 支配木と支配辺境（Python の `dominators`）。到達できるブロックだけを見る。 -/
def dominators (f : Fn) : DomInfo :=
  let rpo := f.reachable
  let num : HashMap BlockId Nat := rpo.zipWithIndex.foldl (fun m (b, i) => m.insert b i) {}
  let allPreds := f.preds
  let preds : HashMap BlockId (Array BlockId) :=
    rpo.foldl (fun m b => m.insert b ((allPreds.getD b #[]).filter num.contains)) {}
  let idom := immediateDominators f.entry rpo num preds
  let children := treeChildren rpo idom
  let frontier := dominanceFrontiers f.entry rpo idom preds
  let (pre, size) := numberTree f.entry children
  { rpo, idom, children, frontier, preds, entry := f.entry, pre, size }

/-- 支配木の証明書（Python の `dom_cert`）：入口、各ブロックの後継、入口以外の直接支配者。 -/
def domCert (f : Fn) (d : DomInfo) : Sable.DomCert :=
  { entry := f.entry,
    succ := d.rpo.toList.map fun b => (b, successors (f.blk b).term),
    idom := (d.rpo.toList.filter (· != f.entry)).map fun b => (b, d.idom.getD b b) }

end SableC.Opt
