/-
  Adce：積極的な不要コードの除去（doc/05-scalar.md §8）。Python の `opt/adce.py`。

  教科書：Cytron・Ferrante・Rosen・Wegman・Zadeck（TOPLAS 1991）§7.1、Cooper・Torczon
  "Engineering a Compiler" §10.2、Muchnick §18.10。入口は `adce`。

  効果のある命令（store、呼出し、検査）と ret だけを生きているとして始め、印を広げる：
  生きた命令の使う定義、生きた命令のあるブロック（役に立つブロック）が制御依存する分岐
  （後支配木の逆支配辺境）、生きた φ の値の来るブロック。生きていない分岐は、いちばん近い役に立つ
  後支配者への jump にする。後支配木は逆にした CFG の支配木で、仮の出口（使っていないブロックの
  番号）から ret の各ブロックと、ret に届かない各ブロックへ辺を引く。

  止まらないかもしれない閉路は消さない：逆後順で先へ進まない辺（閉路を閉じる辺）の元の終端を生かす。
  ただし回数の決まったループ（`counted`：奇数ずつ進む帰納変数を、ループの変えない値と比べて出る）の
  後ろ向きの辺は除く。ret に届かないブロックの終端も生かす。
-/
import SableC.Opt.Scalar

namespace SableC.Opt

open Std

namespace Adce

/-- 後支配木と制御依存。 -/
structure PostDom where
  /-- 仮の出口（関数のどのブロックの番号でもない） -/
  exit : BlockId
  /-- 直接後支配者（出口は自分自身） -/
  ipdom : HashMap BlockId BlockId
  /-- 逆支配辺境：各ブロックが制御依存する分岐のブロック -/
  rdf : HashMap BlockId OrderedSet
  /-- ret に届かないブロック -/
  stuck : HashSet BlockId

/-- `entry` から届く点の、深さ優先探索の逆後順。 -/
def reversePostorder (entry : BlockId) (succs : HashMap BlockId (Array BlockId)) : Array BlockId := Id.run do
  let mut seen : HashSet BlockId := HashSet.empty.insert entry
  let mut post : Array BlockId := #[]
  let mut stack : Array (BlockId × Nat) := #[(entry, 0)]
  -- 止まる：作業リスト。各点は印を付けてから積み、各点の後継を 1 つずつ進める
  while h : stack.size > 0 do
    let (b, k) := stack[stack.size - 1]
    stack := stack.pop
    let ss := succs.getD b #[]
    if h2 : k < ss.size then
      stack := stack.push (b, k + 1)
      let s := ss[k]
      if !seen.contains s then
        seen := seen.insert s
        stack := stack.push (s, 0)
    else
      post := post.push b
  return post.reverse

/-- 到達できるブロック `rpo` の後支配木：逆にした CFG の支配木（仮の出口から入り、出口から ret の
    ブロックと ret に届かないブロックへ辺がある）と、その支配辺境（逆支配辺境）。 -/
def postdominators (f : Fn) (rpo : Array BlockId) : PostDom := Id.run do
  let exit := f.nextBlock
  let mut succs : HashMap BlockId (Array BlockId) := {}
  let mut preds : HashMap BlockId (Array BlockId) := rpo.foldl (fun m b => m.insert b #[]) {}
  for b in rpo do
    let ss := (successors (f.blk b).term).toArray
    succs := succs.insert b ss
    for s in ss do preds := preds.insert s ((preds.getD s #[]).push b)
  let rets := rpo.filter fun b => match (f.blk b).term with | .ret _ => true | _ => false
  let mut reach : HashSet BlockId := rets.foldl (·.insert ·) {}
  let mut work := rets
  -- 止まる：作業リスト。各ブロックは印を付けてから積む
  while h : work.size > 0 do
    let b := work[work.size - 1]
    work := work.pop
    for p in preds.getD b #[] do
      if !reach.contains p then
        reach := reach.insert p
        work := work.push p
  let stuck := rpo.filter (!reach.contains ·)
  -- 逆にした CFG：後継と前任を入れ替え、出口を足す
  let ends := rets ++ stuck
  let rsuccs := preds.insert exit ends
  let mut rpreds := succs.insert exit #[]
  for b in ends do rpreds := rpreds.insert b ((rpreds.getD b #[]).push exit)
  let rrpo := reversePostorder exit rsuccs
  let rnum : HashMap BlockId Nat := rrpo.zipWithIndex.foldl (fun m (b, i) => m.insert b i) {}
  let ipdom := immediateDominators exit rrpo rnum rpreds
  return { exit, ipdom, rdf := dominanceFrontiers exit rrpo ipdom rpreds, stuck := stuck.foldl (·.insert ·) {} }

/-- temp の定義：ブロックと、φ か命令。 -/
inductive Def where
  | phi (b : BlockId) (p : Phi)
  | quad (b : BlockId) (q : Quad)

/-- 定義のあるブロック。 -/
def Def.block : Def → BlockId
  | .phi b _ | .quad b _ => b

/-- 各 temp の定義。 -/
def definitions (f : Fn) (rpo : Array BlockId) : HashMap Temp Def := Id.run do
  let mut m : HashMap Temp Def := {}
  for b in rpo do
    let x := f.blk b
    for p in x.phis do m := m.insert p.dst (.phi b p)
    for q in x.body do
      for t in defs q do m := m.insert t (.quad b q)
  return m

/-! 必ず止まるループ -/

/-- 頭 `h` の自然なループ：`h` を通らずにラッチに届くブロック。 -/
def loopBody (d : DomInfo) (h : BlockId) (latches : Array BlockId) : HashSet BlockId := Id.run do
  let mut body : HashSet BlockId := HashSet.empty.insert h
  let mut work := latches
  -- 止まる：作業リスト。前任を積むのはブロックを本体に入れたときだけ
  while hw : work.size > 0 do
    let x := work[work.size - 1]
    work := work.pop
    if !body.contains x then
      body := body.insert x
      work := work ++ d.predsOf x
  return body

/-- `q` は `i + c`（`c + i`、`i - c`）で、`c` は奇数の定数か。 -/
def steps (q : Quad) (i : Temp) : Bool :=
  match q with
  | .bin _ .add (.temp a) (.imm c) | .bin _ .add (.imm c) (.temp a) | .bin _ .sub (.temp a) (.imm c) =>
    a == i && c % 2 != 0
  | _ => false

/-- `x rel n` がある x で成り立つか：いつでも（狭義でない関係）、または n が、どの x でも成り立たない
    ただ 1 つの値でなければ。 -/
def holdsForSome (rel : Op) (n : Operand) : Bool :=
  match rel, n with
  | .eq, _ | .ne, _ | .le, _ | .ge, _ | .leu, _ | .geu, _ => true
  | .lt, .imm v => wrap v != -2 ^ 63
  | .gt, .imm v => wrap v != 2 ^ 63 - 1
  | .ltu, .imm v => wrap v != 0
  | .gtu, .imm v => wrap v != -1
  | _, _ => false

/-- 分岐 `t` は、`ivs` の帰納変数と不変な値が、ある値で成り立つ関係を満たすときにループ
    `body` を出るか。 -/
def leaves (t : Term) (ivs : List Temp) (body : HashSet BlockId) (invariant : Operand → Bool) : Bool :=
  match t with
  | .branch rel a b thn els =>
    if body.contains thn == body.contains els then false
    else
      let rel := if !body.contains thn then rel else rel.negate
      let iv : Operand → Bool := fun | .temp x => ivs.contains x | .imm _ => false
      let (a, b, rel) := if iv b && !iv a then (b, a, rel.swap) else (a, b, rel)
      iv a && invariant b && holdsForSome rel b
  | _ => false

/-- 頭 `h` のループは必ず止まるか：`h` の φ の i が、どの後ろ向きの辺でも奇数の定数 c の `i + c` で、
    どの回り方でも通るブロックが、i（か i + c）とループの変えない値がある値で成り立つ関係を満たす
    ときにループを出る。 -/
def counted (f : Fn) (d : DomInfo) (h : BlockId) (latches : Array BlockId) (defMap : HashMap Temp Def) :
    Bool := Id.run do
  let body := loopBody d h latches
  let isBranch (e : BlockId) : Bool := match (f.blk e).term with | .branch .. => true | _ => false
  let tests := body.toArray.filter fun e => isBranch e && latches.all (d.dominates e ·)
  let invariant : Operand → Bool := fun
    | .imm _ => true
    | .temp t => match defMap[t]? with | some df => !body.contains df.block | none => true
  for p in (f.blk h).phis do
    let nxt : Array (Option Operand) := latches.map (argOf p)
    if let some (some (Operand.temp i2)) := nxt[0]? then
      if nxt.all (· == some (Operand.temp i2)) then
        if let some (.quad _ q) := defMap[i2]? then
          if steps q p.dst && tests.any (fun e => leaves (f.blk e).term [p.dst, i2] body invariant) then
            return true
  return false

/-- 止まらないかもしれない閉路を閉じるので、終端が生きているブロック：逆後順で先へ進まない辺の元。
    ただし回数の決まったループの後ろ向きの辺は除く。 -/
def cycleAnchors (f : Fn) (d : DomInfo) (defMap : HashMap Temp Def) : HashSet BlockId := Id.run do
  let num : HashMap BlockId Nat := d.rpo.zipWithIndex.foldl (fun m (b, i) => m.insert b i) {}
  let mut latches : HashMap BlockId (Array BlockId) := {}
  for b in d.rpo do
    for s in successors (f.blk b).term do
      if d.dominates s b then latches := latches.insert s ((latches.getD s #[]).push b)
  let finite : HashSet BlockId :=
    latches.fold (fun acc h ts => if counted f d h ts defMap then acc.insert h else acc) {}
  let mut anchors : HashSet BlockId := {}
  for b in d.rpo do
    for s in successors (f.blk b).term do
      if num.getD s 0 ≤ num.getD b 0 && !(finite.contains s && d.dominates s b) then
        anchors := anchors.insert b
  return anchors

/-! 印を付けて掃く -/

/-- 印：役に立つブロック、生きた temp、終端の生きたブロック、まだ広げていない temp とブロック。 -/
structure Marks where
  useful : HashSet BlockId := {}
  live : HashSet Temp := {}
  liveTerms : HashSet BlockId := {}
  temps : Array Temp := #[]
  blocks : Array BlockId := #[]

namespace Marks

/-- `ts` を生かす。 -/
def use (m : Marks) (ts : List Temp) : Marks :=
  ts.foldl (init := m) fun m t =>
    if m.live.contains t then m else { m with live := m.live.insert t, temps := m.temps.push t }

/-- ブロック `b` は役に立つ（それが制御依存する分岐を後で生かす）。 -/
def makeUseful (m : Marks) (b : BlockId) : Marks :=
  if m.useful.contains b then m else { m with useful := m.useful.insert b, blocks := m.blocks.push b }

/-- `b` の終端を生かす。 -/
def liveTerm (m : Marks) (f : Fn) (b : BlockId) : Marks :=
  if m.liveTerms.contains b then m
  else ({ m with liveTerms := m.liveTerms.insert b }.use (termUses (f.blk b).term)).makeUseful b

end Marks

/-- 効果のある命令、ret、ret に届かないブロック、止まらないかもしれない閉路を閉じるブロックから
    始めて、印を広げる。 -/
def mark (f : Fn) (d : DomInfo) (pd : PostDom) (defMap : HashMap Temp Def) : Marks := Id.run do
  let endless := cycleAnchors f d defMap
  let reached : HashSet BlockId := d.rpo.foldl (·.insert ·) {}
  let mut m : Marks := {}
  for b in d.rpo do
    let x := f.blk b
    for q in x.body do
      if !removable q then m := (m.use (uses q)).makeUseful b
    let anchor := match x.term with | .ret _ => true | _ => pd.stuck.contains b || endless.contains b
    if anchor then m := m.liveTerm f b
  -- 止まる：作業リスト。temp もブロックも、印を付けたときに 1 度だけ積む
  while m.temps.size > 0 || m.blocks.size > 0 do
    if h : m.temps.size > 0 then
      let t := m.temps[m.temps.size - 1]
      m := { m with temps := m.temps.pop }
      match defMap[t]? with
      | none => pure ()                     -- 引数か静的リンク
      | some (.quad b q) => m := (m.use (uses q)).makeUseful b
      | some (.phi b p) =>
        m := (m.use (phiUses p)).makeUseful b
        for (k, _) in p.args do
          if reached.contains k then m := m.makeUseful k
    else if h : m.blocks.size > 0 then
      let b := m.blocks[m.blocks.size - 1]
      m := { m with blocks := m.blocks.pop }
      for c in (pd.rdf.getD b {}).toArray do m := m.liveTerm f c
  return m

/-- `b` のいちばん近い、役に立つ後支配者。 -/
def nearestUseful (pd : PostDom) (m : Marks) (b : BlockId) : BlockId := Id.run do
  let mut p := pd.ipdom.getD b pd.exit
  -- 後支配木を上る：木の高さ（点の数）の分で足りる
  let bound := pd.ipdom.size + 1
  for step in [0:bound + 1] do
    if step == bound then return fuelOut "Adce.nearestUseful"
    if m.useful.contains p then return p
    if p == pd.exit then return panic! s!"adce: no useful post-dominator of B{b}"
    p := pd.ipdom.getD p pd.exit
  return p

end Adce

open Adce in
/-- 積極的な不要コードの除去（Python の `adce`）：印を付け（`mark`）、生きていない φ と命令を消し、
    生きていない分岐をいちばん近い役に立つ後支配者への jump にし、届かなくなったブロックを消す。 -/
def adce (f0 : Fn) : Fn × Bool := Id.run do
  let d := dominators f0
  let pd := postdominators f0 d.rpo
  let m := mark f0 d pd (definitions f0 d.rpo)
  let mut f := f0
  let mut changed := false
  for b in d.rpo do
    let x := f.blk b
    let n := x.phis.size + x.body.size
    let phis := x.phis.filter (m.live.contains ·.dst)
    let body := x.body.filter fun q => !removable q || (defs q).any m.live.contains
    if n != phis.size + body.size then changed := true
    -- 結果の使われない呼出しは、呼出しを残して結果を捨てる
    let body := body.map fun q => match q with
      | .call (some dst) fn a l => if m.live.contains dst then q else .call none fn a l
      | q => q
    let mut term := x.term
    if let .branch .. := x.term then
      if !m.liveTerms.contains b then
        term := .jump (nearestUseful pd m b)
        changed := true
    f := f.set { x with phis, body, term }
  if changed then f := f.removeUnreachable.1
  return (f, changed)

end SableC.Opt
