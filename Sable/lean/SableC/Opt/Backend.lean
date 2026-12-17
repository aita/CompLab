/-
  Backend：SSA を出た後の -O の変形と、命令選択に渡す -O の情報（doc/21-backopt.md §1–§3、§7、§9）。
  （advanced：-O だけ。RISC-V に向けた後半の調整で、教科書の核の外にある。）
  Python の `ssa/destruct.merge_latch_copies`、`cfg.py`（peel_entry、shrink_wrap、hoist_homes、
  rotated_layout）、`compiler.py`（wrap_ok、near_routines）。

  - mergeLatchCopies：ループのラッチの末尾のコピー `d := v` を、二つが干渉しなければ v を d と呼んで消す。
  - shrinkWrap（peelEntry を含む）：入口と、入口だけから入って返るブロックをフレームなしで走らせ、
    残りへの辺にフレームを作るブロックを置く。
  - hoistHomes：ループの中の定数を作る前ヘッダと、そこで作ってよい数。
  - rotatedLayout：ループを回転したブロックの順と、then へ飛ぶ分岐。
-/
import SableC.Opt.Ssa
import SableC.Opt.Loops
import SableC.Assem

namespace SableC.Opt

open Std

/-- SSA の外の生存（各ブロックの入口と出口）。 -/
def liveness (f : Fn) : HashMap BlockId (HashSet Temp) × HashMap BlockId (HashSet Temp) :=
  let liveIn := blockLiveness f
  let liveOut := f.order.foldl (init := {}) fun m b =>
    m.insert b ((successors (f.blk b).term).foldl (fun s x => (liveIn.getD x {}).fold (·.insert ·) s) {})
  (liveIn, liveOut)

/-- 名前の付け替え（オペランドと定義先）。 -/
private def renameQuad (ren : Temp → Temp) (q : Quad) : Quad :=
  let q := mapOperands (·.mapTemp ren) q
  match def? q with
  | some d => setDst q (ren d)
  | none => q

/-- `mergeLatchCopies` の回数の上限（Python と同じ数）：1 回に 1 つ融合するので、ふつうは
    ループの数だけで終わる。届いても誤りではない（そこまで融合したものを使う）。 -/
def mergeRounds : Nat := 64

/-- G：ラッチの末尾のコピーの融合（Python の `merge_latch_copies`。advanced：-O だけ、
    doc/21-backopt.md §7）。融合した数も返す。 -/
def mergeLatchCopies (f0 : Fn) : Fn × Nat := Id.run do
  let mut f := f0
  let mut merged := 0
  for _ in [0:mergeRounds] do
    let d := dominators f
    let (_, liveOut) := liveness f
    let mut defsAt : HashMap Temp (Array (BlockId × Nat)) := {}
    for x in f.blockList do
      for k in [0:x.body.size] do
        for t in defs x.body[k]! do defsAt := defsAt.insert t ((defsAt.getD t #[]).push (x.id, k))
    let after (b : BlockId) (k : Nat) : HashSet Temp := Id.run do
      let blk := f.blk b
      let mut live : HashSet Temp := (termUses blk.term).foldl (·.insert ·) (liveOut.getD b {})
      for j in [0:blk.body.size - (k + 1)] do
        let q := blk.body[blk.body.size - 1 - j]!
        for t in defs q do live := live.erase t
        for t in uses q do live := live.insert t
      return live
    let mergeable (dst v : Temp) : Bool := Id.run do
      if f.params.contains v || f.link == some v || (defsAt.getD v #[]).size != 1 then return false
      let (vb, vk) := (defsAt.getD v #[])[0]!
      if (after vb vk).contains dst then return false
      for (b, k) in defsAt.getD dst #[] do
        match (f.blk b).body[k]! with
        | .copy _ (.temp s) => if s == v then continue
        | _ => pure ()
        if (after b k).contains v then return false
      return true
    let mut found : Option (Temp × Temp) := none
    for x in f.blockList do
      let .jump tg := x.term | continue
      if !(d.reached tg && d.reached x.id && d.dominates tg x.id) then continue
      for j in [0:x.body.size] do
        match x.body[x.body.size - 1 - j]! with
        | .copy dst (.temp s) =>
          if s != dst && mergeable dst s then
            found := some (dst, s)
            break
        | .copy .. => pure ()
        | _ => break
      if found.isSome then break
    let some (dst, v) := found | break
    let ren (t : Temp) : Temp := if t == v then dst else t
    for b in f.order do
      f := f.modify b fun x =>
        let body := (x.body.map (renameQuad ren)).filter fun q => match q with
          | .copy a (.temp s) => a != s
          | _ => true
        { x with body, term := mapTerm (·.mapTemp ren) x.term }
    merged := merged + 1
  return (f, merged)

/-- 呼出しもフレームの番地も無いブロック。 -/
def frameless (x : OBlock) : Bool :=
  !x.body.any fun q => match q with | .call .. | .frameAddr .. => true | _ => false

/-- ブロックの終わる return：自分のか、返るだけのブロックへのジャンプの先のもの。 -/
def returns (f : Fn) (x : OBlock) : Option (Option Operand) :=
  match x.term with
  | .ret v => some v
  | .jump t =>
    let r := f.blk t
    match r.term with
    | .ret v => if r.body.isEmpty then some v else none
    | _ => none
  | _ => none

/-- 写すブロックの quad の上限。 -/
def PEEL_MAX : Nat := 8

/-- 再帰がループになった手続きの入口に、ループのヘッダの判定を写す（Python の `peel_entry`）。 -/
def peelEntry (f : Fn) : Option Fn := Id.run do
  let preds := f.preds
  if f.params.length > 8 || !(preds.getD f.entry #[]).isEmpty then return none
  let entry := f.blk f.entry
  let mut body := entry.body
  let mut cur := f.entry
  let mut t := entry.term
  let bound := f.order.size + 1
  for step in [0:bound + 1] do
    if step == bound then return fuelOut "Backend.peelEntry"
    match t with
    | .jump tg =>
      if preds.getD tg #[] == #[cur] && tg != f.entry then
        cur := tg
        body := body ++ (f.blk cur).body
        t := (f.blk cur).term
      else break
    | _ => break
  let .jump ht0 := t | return none
  if ht0 == f.entry then return none
  let h := f.blk ht0
  let .branch rel a b th el := h.term | return none
  if th == el || h.body.size > PEEL_MAX || !frameless h
      || body.any (fun q => match q with | .call .. | .frameAddr .. => true | _ => false)
      || f.blockList.all frameless then return none
  for x in [th, el] do
    let xb := f.blk x
    let some ret := returns f xb | continue
    if preds.getD x #[] != #[h.id] || !xb.body.isEmpty then continue
    let (xc, f1) := f.newBlock
    let f1 := f1.modify xc fun y => { y with term := .ret ret }
    let f1 := f1.modify f.entry fun y =>
      { y with body := body ++ h.body,
               term := .branch rel a b (if th == x then xc else th) (if el == x then xc else el) }
    return some f1.removeUnreachable.1
  return none

/-- shrink-wrapping の準備（Python の `shrink_wrap`）。フレームを作るブロックと、変えた関数。 -/
def shrinkWrap (f0 : Fn) : Option (Fn × BlockId) := Id.run do
  let mut f := f0
  if let .jump _ := (f.blk f.entry).term then
    match peelEntry f with
    | some f' => f := f'
    | none => return none
  let preds := f.preds
  let entry := f.blk f.entry
  let .branch rel a b th el := entry.term | return none
  if f.params.length > 8 || !(preds.getD f.entry #[]).isEmpty || th == el || !frameless entry then return none
  for (x, y) in [(th, el), (el, th)] do
    let xb := f.blk x
    if preds.getD x #[] != #[f.entry] || !frameless xb then continue
    let some ret := returns f xb | continue
    let rest0 := f.reachable.filter fun b => b != f.entry && b != x
    if rest0.all fun b => frameless (f.blk b) then return none
    let mut g := (f.modify x fun y => { y with term := .ret ret }).removeUnreachable.1
    let rest := g.reachable.filter fun b => b != g.entry && b != x
    let live := ((liveness g).1.getD y {}).toArray.qsort (· < ·)
    let mut new : HashMap Temp Temp := {}
    for v in live do
      let (t, g') := g.newTemp
      g := g'
      new := new.insert v t
    let (fb, g') := g.newBlock
    g := g'.modify fb fun z => { z with body := live.map fun v => .copy new[v]! (.temp v), term := .jump y }
    g := g.modify g.entry fun z =>
      { z with term := .branch rel a b (if th == y then fb else th) (if th == y then el else fb) }
    let ren (t : Temp) : Temp := new.getD t t
    for bid in rest do
      g := g.modify bid fun z =>
        { z with body := z.body.map (renameQuad ren),
                 term := mapTerm (·.mapTemp ren) z.term }
    return some (g, fb)
  return none

/-- ループの中の定数を作る前ヘッダと、前ヘッダごとの作ってよい数（Python の `hoist_homes`）。 -/
def hoistHomes (f : Fn) (saved : Nat) : HashMap BlockId BlockId × HashMap BlockId (Option Nat) := Id.run do
  let preds := f.preds
  let mut homes : HashMap BlockId BlockId := {}
  let mut room : HashMap BlockId (Option Nat) := {}
  let mut lo : Option (HashMap BlockId (HashSet Temp)) := none
  for lp in findLoops f (dominators f) do
    let h := lp.header
    let outside := (preds.getD h #[]).filter (!lp.blocks.contains ·)
    if outside.size != 1 then continue
    let pre := outside[0]!
    match (f.blk pre).term with
    | .jump t => if t != h then continue
    | _ => continue
    let mut across : Int := -1
    for b in lp.blocks.toArray.qsort (· < ·) do
      let blk := f.blk b
      if !blk.body.any (fun q => match q with | .call .. => true | _ => false) then continue
      let liveOut ← match lo with
        | some l => pure l
        | none => do
          let l := (liveness f).2
          lo := some l
          pure l
      let mut live : HashSet Temp := (termUses blk.term).foldl (·.insert ·) (liveOut.getD b {})
      for j in [0:blk.body.size] do
        let q := blk.body[blk.body.size - 1 - j]!
        for t in defs q do live := live.erase t
        if let .call .. := q then across := max across live.size
        for t in uses q do live := live.insert t
    room := room.insert pre (if across < 0 then none else some (saved - across.toNat))
    for b in lp.blocks.toArray do
      if across < 0 || !homes.contains b then homes := homes.insert b pre
  return (homes, room)

/-- 辺の重みの、ループの深さの上限：重みは 10^（辺の両端を共に含むループの数）で、深いところの
    違いは効かないので 9 で止める（Python の `rotated_layout` と同じ）。 -/
private def maxWeightDepth : Nat := 9

/-- 各ブロックを含むループ（添字の昇順）。 -/
private def loopsWithin (loops : Array Loop) : HashMap BlockId (Array Nat) := Id.run do
  let mut m : HashMap BlockId (Array Nat) := {}
  for i in [0:loops.size] do
    for b in loops[i]!.blocks.toArray do m := m.insert b ((m.getD b #[]).push i)
  return m

/-- 辺 a → b の重み（実行される回数の見積もり）：10^（a と b を共に含むループの数）。 -/
private def edgeWeight (within : HashMap BlockId (Array Nat)) (a b : BlockId) : Nat :=
  let la := within.getD a #[]
  let lb := within.getD b #[]
  10 ^ min maxWeightDepth (la.foldl (fun n i => if lb.contains i then n + 1 else n) 0)

/-- 重みでたどる配置（Python の `weighted_trace`）：まだ置いていないブロックから、分岐では重い方
    （同じなら else）へ、置いたブロックに着くまで一続きに置く。 -/
private def weightedTrace (f : Fn) (weight : BlockId → BlockId → Nat) : Array BlockId := Id.run do
  let mut order : Array BlockId := #[]
  let mut placed : HashSet BlockId := {}
  for start in f.reachable do
    let mut b := start
    let bound := f.order.size + 1
    for step in [0:bound + 1] do
      if step == bound then return fuelOut "Backend.rotatedLayout"
      if placed.contains b then break
      order := order.push b
      placed := placed.insert b
      match (f.blk b).term with
      | .branch _ _ _ th el =>
        let (first, second) := if weight b el ≥ weight b th then (el, th) else (th, el)
        b := if !placed.contains first then first else second
      | .jump t => b := t
      | .ret _ => break
  return order

/-- 配置の費用：落下しない辺（ジャンプが要る辺）の重みの和。 -/
private def layoutCost (f : Fn) (weight : BlockId → BlockId → Nat) (order : Array BlockId) : Nat := Id.run do
  let mut total := 0
  for k in [0:order.size] do
    let b := order[k]!
    let nxt := order[k + 1]?
    match (f.blk b).term with
    | .jump t => if some t != nxt then total := total + weight b t
    | .branch _ _ _ th el =>
      if nxt != some th && nxt != some el then total := total + min (weight b th) (weight b el)
    | .ret _ => pure ()
  return total

/-- ループの回転（Python の `rotate_loops`、doc/21-backopt.md §1）：ヘッダから始まって並ぶループの
    ブロックの列を、出口の分岐の後ろで切って回し、ラッチがヘッダへ落下するようにする。費用が
    下がるときだけ。 -/
private def rotateLoops (f : Fn) (loops : Array Loop) (weight : BlockId → BlockId → Nat)
    (order0 : Array BlockId) : Array BlockId := Id.run do
  let mut inner : HashMap BlockId BlockId := {}
  for lp in loops do
    for b in lp.blocks.toArray do
      if !inner.contains b then inner := inner.insert b lp.header
  let term (b : BlockId) := (f.blk b).term
  let jumpsTo (b h : BlockId) : Bool := match term b with | .jump t => t == h | _ => false
  let mut order := order0
  for lp in loops do
    let h := lp.header
    let some pos := order.indexOf? h | continue
    let pos := pos.val
    if pos == 0 || lp.blocks.contains order[pos - 1]! then continue
    let mut stop := pos
    -- 止まる：数が 1 周ごとに減る（増える）
    while h : stop < order.size do
      if lp.blocks.contains order[stop] then stop := stop + 1 else break
    let run := order.extract pos stop
    let some latch := run.findIdx? (jumpsTo · h) | continue
    let top := run.extract 0 (latch + 1)
    let rest := run.extract (latch + 1) run.size
    for j in [0:top.size - 1] do
      let e := top.size - 2 - j
      let .branch _ _ _ th el := term top[e]! | continue
      if inner.getD top[e]! top[e]! != h then continue
      let nxt := top[e + 1]!
      let other := if el == nxt then some th else if th == nxt then some el else none
      let some other := other | continue
      if lp.blocks.contains other then continue
      let cand := order.extract 0 pos ++ rest ++ top.extract (e + 1) top.size ++ top.extract 0 (e + 1)
        ++ order.extract stop order.size
      if layoutCost f weight cand < layoutCost f weight order then order := cand
      break
  return order

/-- 回転したブロックの順と、then へ飛ぶ分岐（Python の `rotated_layout`。advanced：-O だけ、
    doc/21-backopt.md §1）：`weightedTrace` で並べ、`rotateLoops` で回し、どちらの後継も次に来ない
    分岐は軽い方へ飛ぶ。 -/
def rotatedLayout (f : Fn) : Array BlockId × HashSet BlockId := Id.run do
  let loops := findLoops f (dominators f)
  let weight := edgeWeight (loopsWithin loops)
  let order := weightedTrace f weight
  if loops.isEmpty then return (order, {})
  let order := rotateLoops f loops weight order
  let mut flip : HashSet BlockId := {}
  for k in [0:order.size] do
    let b := order[k]!
    let nxt := order[k + 1]?
    if let .branch _ _ _ th el := (f.blk b).term then
      if nxt != some th && nxt != some el && weight b el > weight b th then flip := flip.insert b
  return (order, flip)

/-- 1 つの quad とそのオペランドごとに見積もる、コードのバイト数（多めに：どの quad の命令列も
    これより短い）。 -/
private def bytesPerQuadPart : Nat := 64

/-- `jal` の届く範囲（±1 MiB）。 -/
private def jalReach : Nat := 2 ^ 20

/-- jal で届く手続き（Python の `near_routines`、doc/21-backopt.md §2）：モジュールの、外に出さないもの。
    コードが 1 MiB 未満と分かるときだけ。 -/
def nearRoutines (fns : Array Fn) (exports : List String) : List String :=
  let size := fns.foldl (init := 0) fun n f => f.blockList.foldl (init := n) fun n x =>
    let n := x.body.foldl (fun n q => n + bytesPerQuadPart * ((operands q).length + 1)) n
    n + bytesPerQuadPart * ((termOperands x.term).length + 1)
  if size ≥ jalReach then [] else (fns.filter (!exports.contains ·.name)).toList.map (·.name)

/-- フレームのラベルより前で何もフレームを使わないか（Python の `wrap_ok`）。 -/
def wrapOk (name : String) (code : Array Assem.Instr) : Bool := Id.run do
  for i in code do
    match i with
    | .label _ l => if l == Assem.frameLabel name then return true
    | .move _ d s => if d == Assem.FP || s == Assem.FP then return false
    | .oper _ d s _ sl => if sl.isSome || s.contains Assem.FP || d.contains Assem.FP then return false
  return true

end SableC.Opt
