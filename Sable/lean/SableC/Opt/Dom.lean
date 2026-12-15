/-
  Dom：支配木と支配辺境。Python の `ssa/dom.py`（Cooper・Harvey・Kennedy の反復法）。
  支配辺境の集合は CPython の `set` と同じ順に反復する（`ProbeSet`）：φ を置く順がそれで決まる。
-/
import SableC.Opt.Fn
import SableC.Opt.ProbeSet
import SableProof.Dom

namespace SableC.Opt

open Std

/-- 支配の情報（Python の `DomInfo`）。 -/
structure DomInfo where
  rpo : Array BlockId
  idom : HashMap BlockId BlockId              -- 入口は自分自身
  children : HashMap BlockId (Array BlockId)
  frontier : HashMap BlockId ProbeSet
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
  let fuelBound := d.rpo.size + 1
  for fuelStep in [0:fuelBound + 1] do
    if fuelStep == fuelBound then return fuelOut "Dom.preorder"
    match stack.back? with
    | none => break
    | some b =>
      stack := stack.pop
      out := out.push b
      stack := stack ++ (d.kids b).reverse
  return out

end DomInfo

/-- 支配木（Python の `dominators`）。 -/
def dominators (f : Fn) : DomInfo := Id.run do
  let rpo := f.reachable
  let num : HashMap BlockId Nat := (rpo.zipWithIndex).foldl (fun m (b, i) => m.insert b i) {}
  let allPreds := f.preds
  let preds : HashMap BlockId (Array BlockId) :=
    rpo.foldl (fun m b => m.insert b ((allPreds.getD b #[]).filter num.contains)) {}
  let mut idom : HashMap BlockId BlockId := HashMap.empty.insert f.entry f.entry
  let intersect (idom : HashMap BlockId BlockId) (a0 b0 : BlockId) : BlockId := Id.run do
    let mut a := a0
    let mut b := b0
    -- 指はどちらも根へ上る：木の高さ（ブロック数）の分で足りる
    let fuelBound := 2 * rpo.size + 2
    for fuelStep in [0:fuelBound + 1] do
      if fuelStep == fuelBound then return fuelOut "Dom.intersect"
      if a == b then return a
      let fuelBound := rpo.size + 1
      for fuelStep in [0:fuelBound + 1] do
        if fuelStep == fuelBound then return fuelOut "Dom.intersect"
        if num.getD a 0 > num.getD b 0 then a := idom.getD a a else break
      let fuelBound := rpo.size + 1
      for fuelStep in [0:fuelBound + 1] do
        if fuelStep == fuelBound then return fuelOut "Dom.intersect"
        if num.getD b 0 > num.getD a 0 then b := idom.getD b b else break
    return a
  let mut changed := true
  -- 止まる：集合は増えるだけで、有限（ブロック・temp・スロット）なので不動点に着く（Python と同じ while）
  while changed do
    changed := false
    for b in rpo[1:] do
      let done := (preds.getD b #[]).filter idom.contains
      let mut new := done[0]!
      for p in done[1:] do new := intersect idom p new
      if idom[b]? != some new then
        idom := idom.insert b new
        changed := true
  let mut children : HashMap BlockId (Array BlockId) := rpo.foldl (fun m b => m.insert b #[]) {}
  for b in rpo[1:] do
    let i := idom.getD b b
    children := children.insert i ((children.getD i #[]).push b)
  let mut frontier : HashMap BlockId ProbeSet := rpo.foldl (fun m b => m.insert b {}) {}
  let add (fr : HashMap BlockId ProbeSet) (r b : BlockId) := fr.insert r ((fr.getD r {}).insert b)
  for b in rpo do
    let ps := preds.getD b #[]
    if b == f.entry then
      for p in ps do
        let mut r := p
        let fuelBound := rpo.size + 1
        for fuelStep in [0:fuelBound + 1] do
          if fuelStep == fuelBound then return fuelOut "Dom.frontier"
          frontier := add frontier r b
          if r == b then break
          r := idom.getD r r
    else if ps.size ≥ 2 then
      let stop := idom.getD b b
      for p in ps do
        let mut r := p
        let fuelBound := rpo.size + 1
        for fuelStep in [0:fuelBound + 1] do
          if fuelStep == fuelBound then return fuelOut "Dom.frontier"
          if r == stop then break
          frontier := add frontier r b
          r := idom.getD r r
  -- 前順の番号と部分木の大きさ（明示したスタックで）
  let mut pre : HashMap BlockId Nat := {}
  let mut size : HashMap BlockId Nat := {}
  let mut stack : Array (BlockId × Bool) := #[(f.entry, false)]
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
  return { rpo, idom, children, frontier, preds, entry := f.entry, pre, size }

/-- 支配木の証明書（Python の `dom_cert`）：入口、各ブロックの後継、入口以外の直接支配者。 -/
def domCert (f : Fn) (d : DomInfo) : Sable.DomCert :=
  { entry := f.entry,
    succ := d.rpo.toList.map fun b => (b, successors (f.blk b).term),
    idom := (d.rpo.toList.filter (· != f.entry)).map fun b => (b, d.idom.getD b b) }

end SableC.Opt
