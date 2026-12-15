/-
  Ssa：SSA の構築（Cytron ら。刈り込んだ φ と名前の付け替え）と、SSA から出ること。
  Python の `ssa/build.py` と `ssa/destruct.py`。
  あわせて、11 章の検査器に渡す証明書（支配木・厳格 SSA・並列コピー）を作る。
-/
import SableC.Opt.Dom
import SableProof.SSAFast
import SableProof.PCopy

namespace SableC.Opt

open Std

/-- 各ブロックの入口で生きている temp（φ は入口で定義し、入ってくる辺の上で使うとみなす）。 -/
def blockLiveness (f : Fn) : HashMap BlockId (HashSet Temp) := Id.run do
  let mut use : HashMap BlockId (HashSet Temp) := {}
  let mut dfn : HashMap BlockId (HashSet Temp) := {}
  for b in f.blockList do
    let mut u : HashSet Temp := {}
    let mut d : HashSet Temp := b.phis.foldl (·.insert ·.dst) {}
    for q in b.body do
      for t in uses q do if !d.contains t then u := u.insert t
      for t in defs q do d := d.insert t
    for t in termUses b.term do if !d.contains t then u := u.insert t
    use := use.insert b.id u
    dfn := dfn.insert b.id d
  let mut liveIn : HashMap BlockId (HashSet Temp) := f.order.foldl (fun m b => m.insert b {}) {}
  let mut changed := true
  while changed do
    changed := false
    for b in f.order.reverse do
      let blk := f.blk b
      let mut out : HashSet Temp := {}
      for s in successors blk.term do
        let sb := f.blk s
        let phiDsts : HashSet Temp := sb.phis.foldl (·.insert ·.dst) {}
        for t in liveIn.getD s {} do if !phiDsts.contains t then out := out.insert t
        for p in sb.phis do
          if let some (.temp a) := argOf p b then out := out.insert a
      let dfnb := dfn.getD b {}
      let mut new := use.getD b {}
      for t in out do if !dfnb.contains t then new := new.insert t
      let old := liveIn.getD b {}
      if new.size != old.size || new.toList.any (!old.contains ·) then
        liveIn := liveIn.insert b new
        changed := true
  return liveIn

/-- 入口に前任があれば、`jump 入口` だけの新しい入口を作る。 -/
def ensureEntryHasNoPreds (f : Fn) : Fn :=
  if f.order.any fun b => (successors (f.blk b).term).contains f.entry then
    let (e, f) := f.newBlock
    let f := f.modify e fun x => { x with term := .jump f.entry }
    { f with entry := e }
  else f

/-- 引数と静的リンク（Python の `set(f.params) | {f.link}`。反復の順まで）。 -/
def paramSet (f : Fn) : ProbeSet :=
  ProbeSet.union (ProbeSet.ofList f.params) (ProbeSet.ofList f.link.toList)

/-- SSA にする（Python の `build`）。 -/
def build (f0 : Fn) : Fn × DomInfo := Id.run do
  let mut f := ensureEntryHasNoPreds f0.removeUnreachable.1
  let d := dominators f
  let live := blockLiveness f
  let params := paramSet f
  -- 厳格さ：入口で生きていて引数でないものは 0 から始める
  let undefined := ((live.getD f.entry {}).toList.filter (!params.contains ·)).toArray.qsort (· < ·)
  f := f.modify f.entry fun x => { x with body := undefined.map (fun t => Quad.copy t (.imm 0)) ++ x.body }
  -- 繰り返した支配辺境に φ を置く
  let mut defsites : HashMap Temp ProbeSet := {}
  let mut defOrder : Array Temp := #[]
  for b in f.blockList do
    for q in b.body do
      for t in defs q do
        match defsites[t]? with
        | some s => defsites := defsites.insert t (s.insert b.id)
        | none => defsites := defsites.insert t (ProbeSet.ofList [b.id]); defOrder := defOrder.push t
  for t in params.toArray do
    match defsites[t]? with
    | some s => defsites := defsites.insert t (s.insert f.entry)
    | none => defsites := defsites.insert t (ProbeSet.ofList [f.entry]); defOrder := defOrder.push t
  for v in defOrder do
    let sites := defsites.getD v {}
    let mut hasPhi : HashSet BlockId := {}
    let mut pending := sites.toArray
    -- 置くたびに 1 ブロックが hasPhi に入る：周回はブロック数と sites の和で抑えられる
    for _ in [0:sites.size + f.order.size + 1] do
      let some x := pending.back? | break
      pending := pending.pop
      for y in (d.frontier.getD x {}).toArray do
        if !hasPhi.contains y && (live.getD y {}).contains v then
          hasPhi := hasPhi.insert y
          f := f.modify y fun yb => { yb with phis := yb.phis.push { dst := v, args := #[] } }
          if !sites.contains y then pending := pending.push y
  -- 各 φ が置かれた変数（Python では id(φ) で引く）
  let phiVar : HashMap BlockId (Array Temp) := f.order.foldl (fun m b => m.insert b ((f.blk b).phis.map (·.dst))) {}
  -- 支配木に沿って名前を付け替える
  let mut stacks : HashMap Temp (List Temp) := params.toArray.foldl (fun m t => m.insert t [t]) {}
  let top (stacks : HashMap Temp (List Temp)) (t : Temp) : Temp := ((stacks.getD t []).head?).getD t
  let mut work : Array (BlockId × Bool × List Temp) := #[(f.entry, false, [])]
  while h : work.size > 0 do
    let (b, leaving, pushed) := work[work.size - 1]
    work := work.pop
    if leaving then
      for t in pushed.reverse do stacks := stacks.insert t ((stacks.getD t []).tail)
      continue
    let mut pushed : List Temp := []
    let blk := f.blk b
    let vars := phiVar.getD b #[]
    let mut phis := blk.phis
    for i in [0:phis.size] do
      let n := f.nextTemp
      f := { f with nextTemp := n + 1 }
      let t := vars[i]!
      stacks := stacks.insert t (n :: stacks.getD t [])
      pushed := t :: pushed
      phis := phis.set! i { phis[i]! with dst := n }
    let mut body := #[]
    for q in blk.body do
      let st := stacks
      let q := mapOperands (fun o => match o with | .temp t => .temp (top st t) | o => o) q
      match def? q with
      | some t =>
        let n := f.nextTemp
        f := { f with nextTemp := n + 1 }
        stacks := stacks.insert t (n :: stacks.getD t [])
        pushed := t :: pushed
        body := body.push (setDst q n)
      | none => body := body.push q
    let st := stacks
    let term := mapTerm (fun o => match o with | .temp t => .temp (top st t) | o => o) blk.term
    f := f.set { blk with phis, body, term }
    for s in successors term do
      let svars := phiVar.getD s #[]
      f := f.modify s fun sb => { sb with phis := (sb.phis.zip svars).map fun (p, v) => setArg p b (.temp (top st v)) }
    -- pushed は新しいものが先：出るときは古い順に戻す必要はない（各 temp の積んだ数だけ外す）
    work := work.push (b, true, pushed)
    for c in (d.kids b).reverse do work := work.push (c, false, [])
  return (f, d)

/-! 証明書 -/

/-- 厳格 SSA の証明書（Python の `ssa_cert`）。 -/
def ssaCert (f : Fn) (d : DomInfo) : Sable.SSACert :=
  { entry := f.entry,
    params := f.params ++ f.link.toList,
    blocks := d.rpo.toList.map fun b =>
      let x := f.blk b
      { id := b,
        phis := x.phis.toList.map fun p =>
          { dst := p.dst,
            args := ((p.args.qsort (fun a c => a.1 < c.1)).toList.filterMap fun (k, v) =>
              match v with | .temp t => some (k, t) | .imm _ => none) },
        body := x.body.toList.map fun q => { defs := defs q, uses := uses q },
        termUses := termUses x.term,
        termSucc := successors x.term },
    idom := (domCert f d).idom }

/-! SSA から出る -/

/-- 並列コピーを逐次の写しにする（巡回は `fresh` で断つ）。 -/
def sequentialize (par : Array (Temp × Operand)) (fresh : Temp) : Array (Temp × Operand) := Id.run do
  let mut pending := par.filter fun (d, s) => s != .temp d
  let mut out := #[]
  -- 1 周ごとに pending が 1 つ減るか、巡回が 1 つ断たれる（その後は必ず減る）：2 倍で足りる
  for _ in [0:2 * pending.size + 2] do
    if pending.isEmpty then break
    let reads : HashSet Temp := pending.foldl (fun s (_, x) => match x with | .temp t => s.insert t | _ => s) {}
    match pending.findIdx? fun (d, _) => !reads.contains d with
    | some i =>
      out := out.push pending[i]!
      pending := pending.eraseIdx! i
    | none =>
      let (d, s) := pending[0]!
      out := out.push (fresh, s)
      pending := pending.set! 0 (d, .temp fresh)
  return out

/-- 並列コピー 1 つの証明書。即値は、どの写しも書かない名前（fresh + 1000000 から）にする。 -/
def pcopyCert (par seq : Array (Temp × Operand)) (fresh : Temp) : Sable.PCopyCert := Id.run do
  let mut names : Array (Int × Nat) := #[]
  let base := fresh + 1000000
  let mut nm : Array (Temp × Temp) := #[]
  let mut nmSeq : Array (Temp × Temp) := #[]
  for (isSeq, xs) in [(false, par), (true, seq)] do
    for (d, s) in xs do
      let t ← match s with
        | .temp t => pure t
        | .imm v => match names.find? (·.1 == v) with
          | some (_, n) => pure n
          | none => do
            let n := base + names.size
            names := names.push (v, n)
            pure n
      if isSeq then nmSeq := nmSeq.push (d, t) else nm := nm.push (d, t)
  return { parallel := nm.toList, fresh, seq := nmSeq.toList }

/-- SSA から出る（Python の `destruct`）：φ を辺の上の並列コピーにし、逐次の写しにする。
    返すのは関数と、並列コピーごとの証明書。 -/
def destruct (f0 : Fn) : Except String (Fn × Array Sable.PCopyCert) := do
  let mut f := f0.splitCriticalEdges
  let mut copies : HashMap BlockId (Array (Temp × Operand)) := {}
  let mut corder : Array BlockId := #[]
  for b in f.order do
    let x := f.blk b
    for p in x.phis do
      for (pred, a) in p.args do
        if !copies.contains pred then corder := corder.push pred
        copies := copies.insert pred ((copies.getD pred #[]).push (p.dst, a))
    f := f.set { x with phis := #[] }
  let mut certs := #[]
  for pred in corder do
    let par := copies.getD pred #[]
    let blk := f.blk pred
    let .jump _ := blk.term | throw s!"B{pred} ends in a branch but feeds φs"
    let (fresh, f') := f.newTemp
    f := f'
    let seq := sequentialize par fresh
    f := f.set { blk with body := blk.body ++ seq.map fun (d, s) => Quad.copy d s }
    certs := certs.push (pcopyCert par seq fresh)
  return (f, certs)

end SableC.Opt
