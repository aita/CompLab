/-
  Ssa：SSA の構築と、SSA から出ること（doc/04-ssa.md §4–§8）。Python の `ssa/build.py` と
  `ssa/destruct.py`。

  構築は Cytron, Ferrante, Rosen, Wegman, Zadeck 1991（Appel, Modern Compiler Implementation 19.1）：
    `build` = `blockLiveness` → `placePhis`（繰り返した支配辺境、生きているところだけ：刈り込んだ SSA）
              → `rename`（支配木に沿って名前を付け替える）
  出るのは `destruct`：φ を前任の辺の上の並列コピーにし（臨界辺は先に割る）、`sequentialize` で
  逐次の写しにする（巡回は新しい temp 1 つで断つ。doc/04-ssa.md §8）。
  あわせて、11 章の検査器に渡す証明書（`ssaCert`、`copyCert`）と、証明のない実行時の確かめ
  `reachingCheck`（doc/17-sablec.md §9.2）を作る。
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
def paramSet (f : Fn) : OrderedSet :=
  OrderedSet.union (OrderedSet.ofList f.params) (OrderedSet.ofList f.link.toList)

/-- 定義のあるブロック（Python の `defsites`）：temp ごとに、それを定義するブロックの集合。
    引数と静的リンクは入口で定義されるとみなす。`defOrder` は Python の dict の挿入順。 -/
private def defSites (f : Fn) (params : OrderedSet) : HashMap Temp OrderedSet × Array Temp := Id.run do
  let mut sites : HashMap Temp OrderedSet := {}
  let mut defOrder : Array Temp := #[]
  let add := fun (sites : HashMap Temp OrderedSet) (t : Temp) (b : BlockId) => sites.insert t ((sites.getD t {}).insert b)
  for b in f.blockList do
    for q in b.body do
      for t in defs q do
        if !sites.contains t then defOrder := defOrder.push t
        sites := add sites t b.id
  for t in params.toArray do
    if !sites.contains t then defOrder := defOrder.push t
    sites := add sites t f.entry
  return (sites, defOrder)

/-- φ を置く（Python の `place_phis`。Cytron ら 1991 の「繰り返した支配辺境」、Appel 19.1）：
    各 temp の定義のあるブロックから支配辺境をたどり、temp が入口で生きているブロックにだけ置く
    （刈り込んだ SSA）。置いた φ はそれ自身が新しい定義なので、そのブロックからもたどる。 -/
def placePhis (f0 : Fn) (d : DomInfo) (live : HashMap BlockId (HashSet Temp)) (params : OrderedSet) : Fn := Id.run do
  let mut f := f0
  let (defsites, defOrder) := defSites f params
  for v in defOrder do
    let sites := defsites.getD v {}
    let mut hasPhi : HashSet BlockId := {}
    let mut pending := sites.toArray
    -- 置くたびに 1 ブロックが hasPhi に入る：周回はブロック数と sites の和で抑えられる
    let bound := sites.size + f.order.size + 1
    for step in [0:bound + 1] do
      if step == bound then return fuelOut "Ssa.build (φ placement)"
      let some x := pending.back? | break
      pending := pending.pop
      for y in (d.frontier.getD x {}).toArray do
        if !hasPhi.contains y && (live.getD y {}).contains v then
          hasPhi := hasPhi.insert y
          f := f.modify y fun yb => { yb with phis := yb.phis.push { dst := v, args := #[] } }
          if !sites.contains y then pending := pending.push y
  return f

/-- 名前を付け替える（Python の `rename`。Cytron ら 1991、Appel 19.1 の Rename）：支配木を前順に
    たどり、各定義に新しい temp を与え、各使用をそこに届く名前（temp ごとのスタックの頂上）に替える。
    後継の φ には、この辺の上で届く名前を引数として入れる。再帰の代わりに明示したスタックで、
    ブロックを出るときに、そのブロックが積んだ名前を外す。 -/
def rename (f0 : Fn) (d : DomInfo) (params : OrderedSet) : Fn := Id.run do
  let mut f := f0
  -- 各 φ が置かれた変数（Python では id(φ) で引く）
  let phiVar : HashMap BlockId (Array Temp) := f.order.foldl (fun m b => m.insert b ((f.blk b).phis.map (·.dst))) {}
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

    -- 後継の φ に、b からの辺の引数を入れる
    for s in successors term do
      let svars := phiVar.getD s #[]
      f := f.modify s fun sb => { sb with phis := (sb.phis.zip svars).map fun (p, v) => setArg p b (.temp (top st v)) }
    -- pushed は新しいものが先：出るときは古い順に戻す必要はない（各 temp の積んだ数だけ外す）
    work := work.push (b, true, pushed)
    for c in (d.kids b).reverse do work := work.push (c, false, [])
  return f

/-- SSA にする（Python の `build`）：届かないブロックを除き、入口に前任があれば新しい入口を作り、
    入口で生きている引数でない temp を 0 で始め（厳格さ）、φ を置き（`placePhis`）、名前を付け替える
    （`rename`）。返すのは SSA の関数、φ を置くのに使った支配木、そして名前を付け替える前の関数
    （`reachingCheck` がこれと SSA を比べる）。 -/
def buildPre (f0 : Fn) : Fn × DomInfo × Fn :=
  let f := ensureEntryHasNoPreds f0.removeUnreachable.1
  let d := dominators f
  let live := blockLiveness f
  let params := paramSet f
  let undefined := ((live.getD f.entry {}).toList.filter (!params.contains ·)).toArray.qsort (· < ·)
  let f := f.modify f.entry fun x => { x with body := undefined.map (fun t => Quad.copy t (.imm 0)) ++ x.body }
  let ssa := rename (placePhis f d live params) d params
  (ssa, d, f)

/-- SSA にする（Python の `build`）。SSA の関数と、φ を置くのに使った支配木。 -/
def build (f0 : Fn) : Fn × DomInfo := let (f, d, _) := buildPre f0; (f, d)

/-- 1 ブロックの quad の数の上限より大きい数：（ブロック、添字）を 1 つの数にするための桁。 -/
private def quadsPerBlockBound : Int := 1000000

/-- 定義の位置（ブロック、添字）を 1 つの数に。入口での値は `entryDef`（負）。 -/
private def defSite (b : BlockId) (k : Nat) : Int := (b : Int) * quadsPerBlockBound + k

/-- 変数 `v` の、入口での値（引数、静的リンク、0 で始めたもの）を表す「定義」。 -/
private def entryDef (v : Temp) : Int := -((v : Int) + 1)

/-- 定義の集合の表：変数ごとの、届く定義の位置の集合。 -/
private abbrev DefSets := HashMap Temp (HashSet Int)

/-- 付け替える前の関数で、各ブロックの入口に届く定義（到達定義、前向きの不動点。Appel 17.2）。
    ブロックをまたいで届く定義が要るのは、あるブロックで定義より前に使われる変数だけ
    （ブロックの中で定義してから使うものは、ブロックの中をたどるだけで決まる）。 -/
private def reachingDefinitions (pre : Fn) : HashMap BlockId DefSets := Id.run do
  let preds := pre.preds
  let order := pre.reachable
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
      for t in defs body[k]! do if globals.contains t then g := g.insert t (defSite b k)
    gen := gen.insert b g

  -- 入口での値：どの変数にも「入口の値」が届く（引数、静的リンク）
  let entryIn : DefSets := globals.fold (fun m t => m.insert t (HashSet.empty.insert (entryDef t))) {}
  let mut rdIn : HashMap BlockId DefSets := {}
  let mut rdOut : HashMap BlockId DefSets := {}
  let mut changed := true
  -- 止まる：集合は増えるだけで、有限（定義の位置）なので不動点に着く
  while changed do
    changed := false
    for b in order do
      let mut inn : DefSets := if b == pre.entry then entryIn else {}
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
  return rdIn

/-- SSA の各名前が表す元の定義：本体の定義はその位置、定義のない名前は入口の値（`standsFor` が
    補う）、φ は引数が表すものの和（不動点）。 -/
private def ssaMeanings (ssa : Fn) : DefSets := Id.run do
  let mut rep : DefSets := {}
  for b in ssa.order do
    let body := (ssa.blk b).body
    for k in [0:body.size] do
      for t in defs body[k]! do rep := rep.insert t (HashSet.empty.insert (defSite b k))
  let phis := ssa.blockList.foldl (fun a x => a ++ x.phis) #[]
  for p in phis do rep := rep.insert p.dst {}
  let mut changed := true
  -- 止まる：φ の集合は増えるだけで、有限（定義の位置）
  while changed do
    changed := false
    for p in phis do
      let old := rep.getD p.dst {}
      let mut new := old
      for (_, a) in p.args do
        if let .temp t := a then new := (rep.getD t (HashSet.empty.insert (entryDef t))).fold (·.insert ·) new
      if new.size != old.size then
        rep := rep.insert p.dst new
        changed := true
  return rep

/-- 到達する定義の検査（証明はない、実行時の確かめ。doc/17-sablec.md §9.2）：SSA の各使用（本体と
    終端の、位置で対応するオペランド）が表す元の定義の集合が、付け替える前の関数でその位置に届く
    元の定義の集合と等しいか。φ が足りない、名前の付け替えを誤った、支配木を誤って φ の場所を
    誤った SSA は、どこかの使用で集合が食い違う。支配木にも φ の置き方にもよらない（前任と
    データフローだけで決まる）。食い違えば、その場所を返す。 -/
def reachingCheck (pre ssa : Fn) : Option String := Id.run do
  let rdIn := reachingDefinitions pre
  let rep := ssaMeanings ssa
  let standsFor (t : Temp) : HashSet Int := rep.getD t (HashSet.empty.insert (entryDef t))
  let check (cur : DefSets) (what : String) (pu su : List Temp) : Option String :=
    if pu.length != su.length then some s!"{what}: {pu.length} operands before SSA, {su.length} after"
    else (pu.zip su).findSome? fun (v, x) =>
      if hsEq (standsFor x) (cur.getD v {}) then none
      else some s!"{what}: %{x} does not stand for the definitions of %{v} that reach it"
  for b in pre.reachable do
    let px := pre.blk b
    let sx := ssa.blk b
    if px.body.size != sx.body.size then return some s!"block {b}: {px.body.size} quads before SSA, {sx.body.size} after"
    let mut cur := rdIn.getD b {}
    for k in [0:px.body.size] do
      if let some e := check cur s!"block {b} quad {k}" (uses px.body[k]!) (uses sx.body[k]!) then return some e
      for t in defs px.body[k]! do cur := cur.insert t (HashSet.empty.insert (defSite b k))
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
  let bound := 2 * pending.size + 2
  for step in [0:bound + 1] do
    if step == bound then return fuelOut "Ssa.sequentialize"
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

/-- 証明書で即値に与える名前の始まりの、`fresh` からの隔たり：関数のどの temp よりも大きい名前に
    するため（Python の `copy_cert` と同じ数）。 -/
private def immNameOffset : Nat := 1000000

/-- 並列コピー 1 つの証明書（Python の `copy_cert`）。検査器は temp の間の写ししか知らないので、
    即値は、どの写しも書かない名前（`fresh + immNameOffset` から）にする。 -/
def copyCert (par seq : Array (Temp × Operand)) (fresh : Temp) : Sable.PCopyCert := Id.run do
  let mut names : Array (Int × Nat) := #[]
  let base := fresh + immNameOffset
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
  -- 辺（pred → 行き先）ごとの並列コピー。出会った順に並べる
  let mut copies : HashMap (BlockId × BlockId) (Array (Temp × Operand)) := {}
  let mut corder : Array (BlockId × BlockId) := #[]
  for b in f.order do
    let x := f.blk b
    for p in x.phis do
      for (pred, a) in p.args do
        if !copies.contains (pred, b) then corder := corder.push (pred, b)
        copies := copies.insert (pred, b) ((copies.getD (pred, b) #[]).push (p.dst, a))
    f := f.set { x with phis := #[] }
  let preds := f.preds
  let mut certs := #[]
  for (pred, into) in corder do
    let par := copies.getD (pred, into) #[]
    let (fresh, f') := f.newTemp
    f := f'
    let seq := sequentialize par fresh
    let moves := seq.map fun (d, s) => Quad.copy d s
    let blk := f.blk pred
    match blk.term with
    | .jump _ => f := f.set { blk with body := blk.body ++ moves }
    | _ =>
      -- 分岐から入る辺は臨界辺でないので、行き先の入口は pred だけ。引数 1 つの φ
      -- （コピー伝播が消すもの。--skip copyprop のとき残る）で、写しは行き先の先頭に置く
      if preds.getD into #[] != #[pred] then throw s!"B{pred} ends in a branch but feeds φs"
      let t := f.blk into
      f := f.set { t with body := moves ++ t.body }
    certs := certs.push (copyCert par seq fresh)
  return (f, certs)

end SableC.Opt
