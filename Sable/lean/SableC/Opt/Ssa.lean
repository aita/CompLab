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

/-- 各ブロックの入口で生きている temp（φ は入口で定義し、入ってくる辺の上で使うとみなす）。
    作業リストで解く（Python の `while changed` の全周と同じ最小の不動点）：集合は増えるだけなので、
    あるブロックの集合が増えたとき、その前任だけを見直し、足りない要素をその場で足す。 -/
def blockLiveness (f : Fn) : HashMap BlockId (HashSet Temp) := Id.run do
  let order := f.order
  let n := order.size
  let idx : HashMap BlockId Nat := order.zipWithIndex.foldl (fun m (b, i) => m.insert b i) {}
  let mut live : Array (HashSet Temp) := Array.mkArray n {}
  let mut dfn : Array (HashSet Temp) := Array.mkArray n {}
  let mut phiDst : Array (HashSet Temp) := Array.mkArray n {}
  for i in [0:n] do
    let b := f.blk order[i]!
    let mut u : HashSet Temp := {}
    let mut d : HashSet Temp := b.phis.foldl (·.insert ·.dst) {}
    for q in b.body do
      for t in uses q do if !d.contains t then u := u.insert t
      for t in defs q do d := d.insert t
    for t in termUses b.term do if !d.contains t then u := u.insert t
    live := live.set! i u
    dfn := dfn.set! i d
    phiDst := phiDst.set! i (b.phis.foldl (·.insert ·.dst) {})
  -- 前任（添字）と、φ の引数として辺の上で使うもの（出口で生きる。定義していなければ入口でも）
  let mut preds : Array (Array Nat) := Array.mkArray n #[]
  for i in [0:n] do
    let b := order[i]!
    for s in successors (f.blk b).term do
      let some j := idx[s]? | continue
      preds := preds.modify j (·.push i)
      for p in (f.blk s).phis do
        if let some (.temp a) := argOf p b then
          if !dfn[i]!.contains a then live := live.modify i (·.insert a)
  let mut work : Array Nat := (Array.range n).reverse
  let mut queued : Array Bool := Array.mkArray n true
  -- 止まる：集合は増えるだけで有限。積むのは集合が増えたときだけ
  while h : work.size > 0 do
    let s := work[work.size - 1]
    work := work.pop
    queued := queued.set! s false
    let ls := live[s]!
    let ps := phiDst[s]!
    for p in preds[s]! do
      let mut grew := false
      for t in ls do
        if !ps.contains t && !dfn[p]!.contains t && !live[p]!.contains t then
          live := live.modify p (·.insert t)
          grew := true
      if grew && !queued[p]! then
        work := work.push p
        queued := queued.set! p true
  let mut out : HashMap BlockId (HashSet Temp) := {}
  for i in [0:n] do out := out.insert order[i]! live[i]!
  return out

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

/-- SSA にする（Python の `build`）。返すのは SSA の関数、φ を置くのに使った支配木、そして名前を
    付け替える前の関数（届かないブロックを除き、入口を整え、入口で 0 から始める写しを足したもの。
    `reachingCheck` がこれと SSA を比べる）。 -/
def buildPre (f0 : Fn) : Fn × DomInfo × Fn := Id.run do
  let mut f := ensureEntryHasNoPreds f0.removeUnreachable.1
  let d := dominators f
  let live := blockLiveness f
  let params := paramSet f
  -- 厳格さ：入口で生きていて引数でないものは 0 から始める
  let undefined := ((live.getD f.entry {}).toList.filter (!params.contains ·)).toArray.qsort (· < ·)
  f := f.modify f.entry fun x => { x with body := undefined.map (fun t => Quad.copy t (.imm 0)) ++ x.body }
  let pre := f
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
    let fuelBound := sites.size + f.order.size + 1
    for fuelStep in [0:fuelBound + 1] do
      if fuelStep == fuelBound then return fuelOut "Ssa.build (φ placement)"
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
  -- 止まる：作業リスト。各要素は印を付けてから積むので、積むのは要素の数（の 2 倍）まで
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
      let q := mapOperands (·.mapTemp (top st)) q
      match def? q with
      | some t =>
        let n := f.nextTemp
        f := { f with nextTemp := n + 1 }
        stacks := stacks.insert t (n :: stacks.getD t [])
        pushed := t :: pushed
        body := body.push (setDst q n)
      | none => body := body.push q
    let st := stacks
    let term := mapTerm (·.mapTemp (top st)) blk.term
    f := f.set { blk with phis, body, term }
    for s in successors term do
      let svars := phiVar.getD s #[]
      f := f.modify s fun sb => { sb with phis := (sb.phis.zip svars).map fun (p, v) => setArg p b (.temp (top st v)) }
    -- pushed は新しいものが先：出るときは古い順に戻す必要はない（各 temp の積んだ数だけ外す）
    work := work.push (b, true, pushed)
    for c in (d.kids b).reverse do work := work.push (c, false, [])
  return (f, d, pre)

/-- SSA にする（Python の `build`）。SSA の関数と、φ を置くのに使った支配木。 -/
def build (f0 : Fn) : Fn × DomInfo := let (f, d, _) := buildPre f0; (f, d)

/-- 到達する定義の検査（証明はない、実行時の確かめ）：SSA の各使用（本体と終端の、位置で対応する
    オペランド）が表す元の定義の集合が、付け替える前の関数でその位置に届く元の定義の集合と等しいか。
    定義は位置（ブロック、添字）で、入口での値は `-(v + 1)` で表す。φ が表すのは引数が表すものの和。
    φ が足りない、名前の付け替えを誤った、支配木を誤って φ の場所を誤った SSA は、どこかの使用で
    集合が食い違う。支配木にも φ の置き方にもよらない（前任とデータフローだけで決まる）。
    食い違えば、その場所を返す。 -/
def reachingCheck (pre ssa : Fn) : Option String := Id.run do
  let site (b : BlockId) (k : Nat) : Int := (b : Int) * 1000000 + k
  let entryOf (v : Temp) : Int := -((v : Int) + 1)
  -- 付け替える前：変数ごとの、ブロックの出口に届く定義（到達定義、前向きの不動点）
  let preds := pre.preds
  let order := pre.reachable
  -- ブロックをまたいで届く定義が要るのは、あるブロックで定義より前に使われる変数だけ
  -- （ブロックの中で定義してから使うものは、ブロックの中をたどるだけで決まる）
  let mut globals : HashSet Temp := {}
  for b in order do
    let x := pre.blk b
    let mut d : HashSet Temp := {}
    for q in x.body do
      for t in uses q do if !d.contains t then globals := globals.insert t
      for t in defs q do d := d.insert t
    for t in termUses x.term do if !d.contains t then globals := globals.insert t
  let mut gen : HashMap BlockId (HashMap Temp Int) := {}
  for b in order do
    let mut g : HashMap Temp Int := {}
    let body := (pre.blk b).body
    for k in [0:body.size] do
      for t in defs body[k]! do if globals.contains t then g := g.insert t (site b k)
    gen := gen.insert b g
  -- 入口での値：どの変数にも「入口の値」が届く（引数、静的リンク）
  let entryIn : HashMap Temp (HashSet Int) := globals.fold (fun m t => m.insert t (HashSet.empty.insert (entryOf t))) {}
  let mut rdIn : HashMap BlockId (HashMap Temp (HashSet Int)) := {}
  let mut rdOut : HashMap BlockId (HashMap Temp (HashSet Int)) := {}
  let mut changed := true
  -- 止まる：集合は増えるだけで、有限（定義の位置）なので不動点に着く
  while changed do
    changed := false
    for b in order do
      let mut inn : HashMap Temp (HashSet Int) := if b == pre.entry then entryIn else {}
      for p in preds.getD b #[] do
        for (t, ss) in (rdOut.getD p {}).toList do
          inn := inn.insert t (ss.fold (·.insert ·) (inn.getD t {}))
      let g := gen.getD b {}
      let out := g.fold (fun m t s => m.insert t (HashSet.empty.insert s)) inn
      let old := rdOut.getD b {}
      if out.size != old.size || out.toList.any (fun (t, ss) => !hsEq ss (old.getD t {})) then
        rdOut := rdOut.insert b out
        changed := true
      rdIn := rdIn.insert b inn
  -- SSA：各名前が表す元の定義。本体の定義はその位置、定義のない名前は入口の値、φ は引数の和
  let mut rep : HashMap Temp (HashSet Int) := {}
  for b in ssa.order do
    let body := (ssa.blk b).body
    for k in [0:body.size] do
      for t in defs body[k]! do rep := rep.insert t (HashSet.empty.insert (site b k))
  let phis := ssa.blockList.foldl (fun a x => a ++ x.phis) #[]
  for p in phis do rep := rep.insert p.dst {}
  let repOf (rep : HashMap Temp (HashSet Int)) (t : Temp) : HashSet Int :=
    rep.getD t (HashSet.empty.insert (entryOf t))
  changed := true
  -- 止まる：φ の集合は増えるだけで、有限（定義の位置）
  while changed do
    changed := false
    for p in phis do
      let old := rep.getD p.dst {}
      let mut new := old
      for (_, a) in p.args do
        if let .temp t := a then new := (repOf rep t).fold (·.insert ·) new
      if new.size != old.size then
        rep := rep.insert p.dst new
        changed := true
  -- 使用ごとに比べる
  for b in order do
    let px := pre.blk b
    let sx := ssa.blk b
    if px.body.size != sx.body.size then return some s!"block {b}: {px.body.size} quads before SSA, {sx.body.size} after"
    let mut cur := rdIn.getD b {}
    let check (cur : HashMap Temp (HashSet Int)) (what : String) (pu su : List Temp) : Option String :=
      if pu.length != su.length then some s!"{what}: {pu.length} operands before SSA, {su.length} after"
      else (pu.zip su).findSome? fun (v, x) =>
        if hsEq (repOf rep x) (cur.getD v {}) then none
        else some s!"{what}: %{x} does not stand for the definitions of %{v} that reach it"
    for k in [0:px.body.size] do
      if let some e := check cur s!"block {b} quad {k}" (uses px.body[k]!) (uses sx.body[k]!) then return some e
      for t in defs px.body[k]! do cur := cur.insert t (HashSet.empty.insert (site b k))
    if let some e := check cur s!"block {b} terminator" (termUses px.term) (termUses sx.term) then return some e
  return none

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
  let fuelBound := 2 * pending.size + 2
  for fuelStep in [0:fuelBound + 1] do
    if fuelStep == fuelBound then return fuelOut "Ssa.sequentialize"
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
