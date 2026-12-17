/-
  Regalloc：反復レジスタ合併（IRC。George と Appel, 1996; Appel, Modern Compiler Implementation 11 章。
  doc/08-regalloc.md）。Python の `sable/regalloc/`（irc.py。trace・snapshot は除く）。入口は `allocate`。

    Build ─► MakeWorklist ─► repeat { Simplify | Coalesce | Freeze | SelectSpill }
          ─► AssignColors ─►（実際の spill があれば）RewriteProgram してやり直す

  * Simplify：次数 < K で move に関わらない節点を外し、選択スタックに積む。
  * Coalesce：彩色不能にならないときだけ move の両端を併合する。仮想同士は Briggs の判定、
    片方が機械レジスタなら George の判定。
  * Freeze：次数の低い節点の move を諦め、単純化できるようにする。
  * SelectSpill：Chaitin のコスト（使用と定義を 10^ループ深さで重み付け、次数で割る）で spill 候補を選ぶ。
  * AssignColors：スタックから降ろして色を塗る。色が残らなければ実際の spill。プログラムを
    使用の前の load と定義の後の store に書き換える（新しい temp は寿命が短く、二度と spill しない）。

  -O（`tuned`）では、定数や番地の temp を spill するとき枠に置かず使う所で作り直し（再実体化）、
  色は move の相手の色に寄せる（doc/08-regalloc.md §12）。

  機械レジスタは次数無限の彩色済み節点。状態は ST の参照に持ち、配列を破壊的に更新する。
-/
import SableC.Assem
import SableC.Liveness
import SableC.PyJson
import SableProof.Coloring
import Lean.Data.RBTree
import Std.Data.HashSet

namespace SableC.Regalloc

open Assem Std Lean

/-- 機械レジスタの次数（無限）。 -/
def INF : Nat := 1 <<< 60

/-- 入口（命令 0）から `h` を通らずに着く命令。 -/
def reachableWithout (succ : Array (List Nat)) (h : Nat) : Array Bool := Id.run do
  let mut seen : Array Bool := Array.mkArray succ.size false
  let mut todo : Array Nat := if succ.size > 0 && h != 0 then #[0] else #[]
  while !todo.isEmpty do
    let n := todo.back!
    todo := todo.pop
    if seen[n]! || n == h then continue
    seen := seen.set! n true
    todo := todo ++ succ[n]!.toArray
  return seen

/-- 自然ループの本体：`k` から前任を逆に辿り `h` を越えない命令と `h` 自身。 -/
def loopBody (pred : Array (Array Nat)) (h k : Nat) : Array Nat := Id.run do
  let mut inBody : Array Bool := (Array.mkArray pred.size false).set! h true
  let mut body : Array Nat := #[h]
  let mut todo : Array Nat := #[k]
  while !todo.isEmpty do
    let n := todo.back!
    todo := todo.pop
    if !inBody[n]! then
      inBody := inBody.set! n true
      body := body.push n
      todo := todo ++ pred[n]!
  return body

/-- 入口からの深さ優先探索で後退する辺（Python の `loop_depth` の `retreating`）。 -/
def retreating (succ : Array (List Nat)) : HashSet (Nat × Nat) := Id.run do
  let mut out : HashSet (Nat × Nat) := {}
  if succ.size == 0 then return out
  let mut state : Array Nat := (Array.mkArray succ.size 0).set! 0 1     -- 0 未訪問、1 スタック上、2 済み
  let mut stack : Array (Nat × Nat) := #[(0, 0)]
  -- 各辺を一度ずつ見る：辺の数と節点の数の和で足りる
  let fuel := succ.foldl (fun n s => n + s.length + 1) 1
  for _ in [0:fuel] do
    let some (n, k) := stack.back? | break
    stack := stack.pop
    let ss := succ[n]!
    if h : k < ss.length then
      stack := stack.push (n, k + 1)
      let m := ss[k]
      if state[m]! == 0 then
        state := state.set! m 1
        stack := stack.push (m, 0)
      else if state[m]! == 1 then
        out := out.insert (n, m)
    else
      state := state.set! n 2
  return out

/-- `body` の中を `h` から `avoid` を通らずに `k` へ着くか。 -/
def reachesWithout (succ : Array (List Nat)) (h k : Nat) (body : HashSet Nat) (avoid : Nat) : Bool := Id.run do
  let mut seen : HashSet Nat := {}
  let mut todo : Array Nat := #[h]
  for _ in [0:succ.foldl (fun n s => n + s.length + 1) 1] do
    let some n := todo.back? | break
    todo := todo.pop
    if seen.contains n || n == avoid || !body.contains n then continue
    if n == k then return true
    seen := seen.insert n
    todo := todo ++ succ[n]!.toArray
  return false

/-- 自分を呼ぶ命令か（`jal me` か `call me`）。 -/
def callsItself (i : Instr) (me : Option String) : Bool :=
  match me, i with
  | some me, .oper asm _ _ none _ =>
    match (asm.split Char.isWhitespace).filter (!·.isEmpty) with
    | [w0, w1] => (w0 == "jal" || w0 == "call" || w0 == "bl") && w1 == me
    | _ => false
  | _, _ => false

/-- 空白で区切った語（Python の `str.split()`）。 -/
private def words (s : String) : List String := (s.split Char.isWhitespace).filter (!·.isEmpty)

/-- -O の再実体化（doc/08-regalloc.md §12、Python の `Target.remat`）：仮想 temp を 1 つだけ書き、
    変わらないものだけから値を作る命令。定数（`li`）、記号の番地（`la`）、フレームの番地
    （fp だけを読む `addi`）。どこでもう一度やっても同じ値で、ほかに何もしない。 -/
def isRemat (phys : Nat := 32) : Instr → Bool
  | .oper asm [d] src none _ =>
    d ≥ phys && match words asm, src with
      | w0 :: _, [] => w0 == "li" || w0 == "la"
      | w0 :: _, [s] => s == FP && w0 == "addi"
      | _, _ => false
  | _ => false

/-- その命令が機械の命令でいくつか：`la` は auipc と addi、`li` は 1〜8（`Back.maxSize` と同じ数え方）。
    実数の定数は `li t6` と `fmv.d.x`、または `la t6` と `fld`（2 行目からは 1 行 1 命令）。 -/
def rematSize (i : Instr) : Nat :=
  let lines := (match i with | .oper a .. => a | _ => "").splitOn "\n"
  match words lines.head! with
  | "la" :: _ => 2 + (lines.length - 1)
  | "li" :: w =>
    let v := w.getLast!.toInt!
    (if -2048 ≤ v && v < 2048 then 1 else if -(2 ^ 31 : Int) ≤ v && v < 2 ^ 31 then 2 else 8) + (lines.length - 1)
  | _ => 1

/-- もう一度作れる仮想 temp → その命令（Python の `remat_values`）：定義が 1 つでそれが `isRemat`
    の temp と、そうした temp からの move で定義が 1 つの temp（同じ値を持つ）。 -/
def rematValues (code : Array Instr) (phys : Nat := 32) : HashMap Nat Instr := Id.run do
  let mut count : HashMap Nat Nat := {}
  let mut wh : HashMap Nat Instr := {}
  for i in code do
    for t in i.defs do
      count := count.insert t (count.getD t 0 + 1)
      wh := wh.insert t i
  let mut v : HashMap Nat Instr := {}
  for (t, i) in wh.toList do
    if count.getD t 0 == 1 && isRemat phys i then v := v.insert t i
  let mut changed := true
  while changed do
    changed := false
    for i in code do
      if let .move _ d s := i then
        if d ≥ phys && count.getD d 0 == 1 && !v.contains d then
          if let some x := v[s]? then
            v := v.insert d x
            changed := true
  return v

/-- 各命令のループの深さ：命令のグラフの自然ループから（Appel 18.1）。
    後退する辺 `k → h`（h はラベル）は、`h` が `k` を支配するときだけループ
    （then 部が合流の後に置かれたときの後ろ向きジャンプは深さを足さない）。
    `recursion`（-O）なら、毎回の繰り返しが自分を呼ぶループは深さを足さない（doc/08-regalloc.md §9）。 -/
def loopDepth (code : Array Instr) (recursion : Bool := false) : Array Nat := Id.run do
  let succ := Liveness.successors code
  let mut pred : Array (Array Nat) := Array.mkArray code.size #[]
  for n in [0:code.size] do
    for m in succ[n]! do
      pred := pred.modify m (·.push n)
  let back := retreating succ
  let me : Option String := if recursion then
      match code[0]? with | some (Instr.label _ l) => some l | _ => none
    else none
  let mut depth : Array Nat := Array.mkArray code.size 0
  let mut avoid : HashMap Nat (Array Bool) := {}
  for k in [0:code.size] do
    for h in succ[k]! do
      if !back.contains (k, h) then continue
      let .label .. := code[h]! | continue
      if !avoid.contains h then avoid := avoid.insert h (reachableWithout succ h)
      if avoid[h]![k]! then continue           -- h は k を支配しない：ループではない
      let body := loopBody pred h k
      if me.isSome then
        let bs : HashSet Nat := body.foldl (·.insert ·) {}
        if body.any fun c => callsItself code[c]! me && !reachesWithout succ h k bs c then
          continue                             -- 呼出しごとに高々一度
      for n in body do
        depth := depth.modify n (· + 1)
  return depth

/-- move の状態（Python の 5 つの集合のどれにいるか。`idle` はどれにもいない）。 -/
inductive MoveState where
  | idle | work | active | coalesced | constrained | frozen
  deriving DecidableEq, Inhabited, Repr

/-- アルゴリズムの 1 歩（`--viz` のため。Python の `regalloc.Event`）。 -/
structure Event where
  kind : String
  node : Option Nat := none
  other : Option Nat := none
  note : String := ""

/-- Build が作ったグラフ（`--viz` のため。Python の `IRC.snapshot`）。 -/
structure Snapshot where
  nodes : Array Nat
  /-- 仮想 temp 同士の辺 (u, v)、u < v、昇順。 -/
  edges : Array (Nat × Nat)
  /-- 仮想 temp → 干渉する機械レジスタ（昇順）。 -/
  precolored : Array (Nat × Array Nat)
  /-- 作業リストの move (dst, src)、重複なし、昇順。 -/
  moves : Array (Nat × Nat)
  cost : Array (Nat × Float)
  K : Nat
  colours : List Temp

/-- 2 つのクラスのグラフを並べて 1 つに（K は最初のもの）。 -/
def Snapshot.merge (a b : Snapshot) : Snapshot :=
  { nodes := a.nodes ++ b.nodes
    edges := a.edges ++ b.edges
    precolored := a.precolored ++ b.precolored
    moves := a.moves ++ b.moves
    cost := a.cost ++ b.cost
    K := a.K
    colours := a.colours ++ b.colours }

/-- 作業リスト：小さい番号から取り出す（Python の順序と同じ）。 -/
abbrev Tree := RBTree Nat compare

/-- IRC の状態：干渉グラフ、作業リスト、move の表、色。全て ST の参照。 -/
structure G (σ : Type) where
  K : Nat
  colours : List Temp
  /-- 色を試す順（-O：呼ばれ側保存のレジスタは後、前の回で退避したものはその前）。 -/
  order : List Temp
  /-- 呼ばれ側保存レジスタの値を持つ temp → そのレジスタ（-O）。 -/
  keeps : HashMap Nat Temp
  degree : ST.Ref σ (Array Nat)
  isNode : ST.Ref σ (Array Bool)
  initial : ST.Ref σ (Array Nat)
  simplifyWL : ST.Ref σ Tree
  freezeWL : ST.Ref σ Tree
  spillWL : ST.Ref σ Tree
  spilled : ST.Ref σ (Array Nat)
  coalesced : ST.Ref σ (Array Bool)
  coalescedList : ST.Ref σ (Array Nat)
  colored : ST.Ref σ (Array Bool)
  stack : ST.Ref σ (Array Nat)
  onStack : ST.Ref σ (Array Bool)
  moveState : ST.Ref σ (Array MoveState)
  worklistMoves : ST.Ref σ Tree
  nCoalescedMoves : ST.Ref σ Nat
  adjSet : ST.Ref σ (HashSet (Nat × Nat))
  adjList : ST.Ref σ (Array (Array Nat))
  moveList : ST.Ref σ (Array (Array Nat))
  moves : ST.Ref σ (Array (Temp × Temp))      -- (dst, src)
  alias : ST.Ref σ (Array Nat)
  color : ST.Ref σ (Array (Option Nat))
  cost : ST.Ref σ (Array Float)
  noSpill : ST.Ref σ (Array Bool)
  /-- 事象を記録するか（`--viz`）。 -/
  trace : Bool
  events : ST.Ref σ (Array Event)
  /-- -O か（彩色の好み、doc/08-regalloc.md §12）。 -/
  tuned : Bool
  /-- -O：もう一度作れる temp → その命令の大きさ（§12）。 -/
  remat : HashMap Nat Nat
  /-- そのうち、spill するとき作り直す方が枠より安いもの。 -/
  cheap : ST.Ref σ (Array Nat)
  /-- これより下の temp は機械のレジスタ（実数を使う手続きでは 64）。 -/
  phys : Nat := 32
  /-- このグラフの temp（レジスタのクラスが 2 つのとき、doc/23-real.md §5）。none なら全て。 -/
  member : Option (HashSet Nat) := none

variable {σ : Type}

/-- 節点 `n` 個分の空の状態。 -/
def G.new (n : Nat) (colours : List Temp) (noSpill : Array Bool) (order : List Temp := colours)
    (keeps : HashMap Nat Temp := {}) (trace : Bool := false) (tuned : Bool := false)
    (remat : HashMap Nat Nat := {}) (phys : Nat := 32) (member : Option (HashSet Nat) := none) :
    ST σ (G σ) := do
  return {
    K := colours.length
    colours := colours
    order := order
    keeps := keeps
    degree := ← ST.mkRef (Array.mkArray n 0)
    isNode := ← ST.mkRef (Array.mkArray n false)
    initial := ← ST.mkRef #[]
    simplifyWL := ← ST.mkRef {}
    freezeWL := ← ST.mkRef {}
    spillWL := ← ST.mkRef {}
    spilled := ← ST.mkRef #[]
    coalesced := ← ST.mkRef (Array.mkArray n false)
    coalescedList := ← ST.mkRef #[]
    colored := ← ST.mkRef (Array.mkArray n false)
    stack := ← ST.mkRef #[]
    onStack := ← ST.mkRef (Array.mkArray n false)
    moveState := ← ST.mkRef #[]
    worklistMoves := ← ST.mkRef {}
    nCoalescedMoves := ← ST.mkRef 0
    adjSet := ← ST.mkRef {}
    adjList := ← ST.mkRef (Array.mkArray n #[])
    moveList := ← ST.mkRef (Array.mkArray n #[])
    moves := ← ST.mkRef #[]
    alias := ← ST.mkRef (Array.mkArray n 0)
    color := ← ST.mkRef (Array.mkArray n none)
    cost := ← ST.mkRef (Array.mkArray n 0.0)
    noSpill := ← ST.mkRef (noSpill ++ Array.mkArray (n - noSpill.size) false)
    trace := trace
    events := ← ST.mkRef #[]
    tuned := tuned
    remat := remat
    cheap := ← ST.mkRef #[]
    phys := phys
    member := member }

/-- 作り直す temp の費用（Python の `IRC.build` の後半、doc/08-regalloc.md §12）：spill したら、
    使う所ごとにその命令、store はなく、定義が消える。それが store と load（今の費用 `cost`）より
    安いか同じなら、(temp, 新しい費用) を返す。消える定義は、move ならその元が他で使われていないとき
    その元の定義も（`deadDefs`）。ST の外の純粋な関数にしてある：ST の中の長いループはスタックを伸ばす。 -/
def rematCosts (code : Array Instr) (depth : Array Nat) (remat : HashMap Nat Nat) (cost : Array Float)
    (member : Option (HashSet Nat) := none) : Array (Nat × Float) := Id.run do
  if remat.isEmpty then return #[]
  let mut used : HashMap Nat Float := {}
  let mut count : HashMap Nat Nat := {}
  let mut made : HashMap Nat (Instr × Float) := {}
  for k in [0:code.size] do
    let i := code[k]!
    let w := Float.pow 10.0 (min depth[k]! 300).toFloat
    for n in i.uses do
      count := count.insert n (count.getD n 0 + 1)
      if remat.contains n then used := used.insert n (used.getD n 0.0 + w)
    for n in i.defs do
      if remat.contains n then made := made.insert n (i, w)
  let mut out : Array (Nat × Float) := #[]
  for (n, size) in remat.toList do
    if let some m := member then
      if !m.contains n then continue
    -- 消える定義の重み（鎖をたどる。鎖は定義が 1 つの temp の move なので有限）。
    -- Python は w₁ + (w₂ + (… + w·大きさ)) と右から足す：同じ順に足す
    let mut terms : Array Float := #[]
    let mut t := n
    for _ in [0:code.size + 1] do
      match made[t]? with
      | some (.move _ _ s, w) =>
        terms := terms.push w
        if count.getD s 0 == 1 && made.contains s then t := s
        else
          terms := terms.push 0.0
          break
      | some (_, w) =>
        terms := terms.push (w * (remat.getD t 1).toFloat)
        break
      | none => break
    let saved := if terms.isEmpty then 0.0 else terms.pop.foldr (· + ·) terms.back!
    let x := used.getD n 0.0 * size.toFloat - saved
    let again := if 0.0 > x then 0.0 else x
    if again ≤ cost[n]! then out := out.push (n, again)
  return out

namespace G
variable (g : G σ)

@[inline] private def at! {α} [Inhabited α] (r : ST.Ref σ (Array α)) (i : Nat) : ST σ α := do
  return (← r.get)[i]!

@[inline] private def setAt {α} (r : ST.Ref σ (Array α)) (i : Nat) (v : α) : ST σ Unit :=
  r.modify (·.set! i v)

/-- 事象を 1 つ記録する（`trace` のときだけ）。 -/
private def ev (kind : String) (node : Option Nat := none) (other : Option Nat := none) (note : String := "") :
    ST σ Unit :=
  if g.trace then g.events.modify (·.push { kind, node, other, note }) else pure ()

/-! ### Build -/

private def node (n : Nat) : ST σ Unit := do
  if ← at! g.isNode n then return
  setAt g.isNode n true
  if n < g.phys then
    setAt g.degree n INF
    setAt g.color n (some n)
  else
    g.initial.modify (·.push n)

private def addEdge (u v : Nat) : ST σ Unit := do
  if u == v || (← g.adjSet.get).contains (u, v) then return
  g.adjSet.modify fun s => (s.insert (u, v)).insert (v, u)
  if u ≥ g.phys then
    g.adjList.modify (·.modify u (·.push v))
    g.degree.modify (·.modify u (· + 1))
  if v ≥ g.phys then
    g.adjList.modify (·.modify v (·.push u))
    g.degree.modify (·.modify v (· + 1))

/-- spill のコストの重み 10^深さ の、深さの上限：10^308 を超えると `Float` があふれる。 -/
private def maxCostDepth : Nat := 300

/-- 命令 1 つ分の Build。（長いループの本体は関数に分ける：ST の中で継続のクロージャを作るとスタックが伸びるため） -/
private def buildInstr (i : Instr) (liveOut : Array Nat) (depth : Nat) : ST σ Unit := do
  let inG (n : Nat) : Bool := match g.member with | some m => m.contains n | none => true
  let d := i.defs.filter inG
  let w := Float.pow 10.0 (min depth maxCostDepth).toFloat
  for n in i.defs ++ i.uses do
    if !inG n then continue
    node g n
    if n ≥ g.phys then g.cost.modify (·.modify n (· + w))
  let liveOut := if g.member.isSome then liveOut.filter inG else liveOut
  if let .move _ dst _ := i then
    if !inG dst then return
  let live ← match i with
    | .move _ dst src => do
      let ok := [src, dst].all fun t => t ≥ g.phys || g.colours.contains t
      let m := (← g.moves.get).size
      g.moves.modify (·.push (dst, src))
      g.moveState.modify (·.push .idle)
      if ok && src != dst then
        g.moveList.modify (·.modify src (·.push m))
        g.moveList.modify (·.modify dst (·.push m))
        setAt g.moveState m .work
        g.worklistMoves.modify (·.insert m)
      pure (liveOut.filter (· != src))
    | _ => pure liveOut
  let live := Liveness.union live (Liveness.sortDedup d.toArray)
  for x in d do
    for y in live do
      node g y
      addEdge g x y

private def build (code : Array Instr) (liveOut : Array (Array Nat)) (depth : Array Nat) : ST σ Unit := do
  for k in [0:code.size] do
    buildInstr g code[k]! liveOut[k]! depth[k]!
  for (n, c) in rematCosts code depth g.remat (← g.cost.get) g.member do
    setAt g.cost n c
    g.cheap.modify (·.push n)

/-! ### 作業リスト -/

private def adjacent (n : Nat) : ST σ (Array Nat) := do
  let adj ← at! g.adjList n
  let on ← g.onStack.get
  let co ← g.coalesced.get
  return adj.filter fun m => !on[m]! && !co[m]!

private def nodeMoves (n : Nat) : ST σ (Array Nat) := do
  let ml ← at! g.moveList n
  let st ← g.moveState.get
  return ml.filter fun m => st[m]! == .active || st[m]! == .work

private def moveRelated (n : Nat) : ST σ Bool := do
  return !(← nodeMoves g n).isEmpty

private def classify (n : Nat) : ST σ Unit := do
  if (← at! g.degree n) ≥ g.K then g.spillWL.modify (·.insert n)
  else if ← moveRelated g n then g.freezeWL.modify (·.insert n)
  else g.simplifyWL.modify (·.insert n)

private def makeWorklist : ST σ Unit := do
  let init := (← g.initial.get).qsort (· < ·)
  for n in init do classify g n
  g.initial.set #[]

private def enableMoves (nodes : Array Nat) : ST σ Unit := do
  for n in nodes do
    for m in ← nodeMoves g n do
      if (← at! g.moveState m) == .active then
        setAt g.moveState m .work
        g.worklistMoves.modify (·.insert m)

private def decrementDegree (m : Nat) : ST σ Unit := do
  if m < g.phys then return
  let d ← at! g.degree m
  setAt g.degree m (d - 1)
  if d == g.K then
    enableMoves g (#[m] ++ (← adjacent g m))
    g.spillWL.modify (·.erase m)
    if ← moveRelated g m then g.freezeWL.modify (·.insert m)
    else g.simplifyWL.modify (·.insert m)

private def simplify : ST σ Unit := do
  let some n := (← g.simplifyWL.get).min | return
  g.simplifyWL.modify (·.erase n)
  g.stack.modify (·.push n)
  setAt g.onStack n true
  ev g "simplify" n
  for m in ← adjacent g n do
    decrementDegree g m

/-! ### Coalesce -/

private def getAlias (n0 : Nat) : ST σ Nat := do
  let co ← g.coalesced.get
  let al ← g.alias.get
  let mut n := n0
  for _ in [0:co.size + 1] do
    if !co[n]! then break
    n := al[n]!
  return n

private def addWorklist (u : Nat) : ST σ Unit := do
  if u ≥ g.phys && !(← moveRelated g u) && (← at! g.degree u) < g.K then
    g.freezeWL.modify (·.erase u)
    g.simplifyWL.modify (·.insert u)

private def okTest (t r : Nat) : ST σ Bool := do
  return (← at! g.degree t) < g.K || t < g.phys || (← g.adjSet.get).contains (t, r)

private def conservative (nodes : Array Nat) : ST σ Bool := do
  let deg ← g.degree.get
  return (nodes.filter fun n => deg[n]! ≥ g.K).size < g.K

private def combine (u v : Nat) : ST σ Unit := do
  if (← g.freezeWL.get).contains v then g.freezeWL.modify (·.erase v)
  else g.spillWL.modify (·.erase v)
  setAt g.coalesced v true
  g.coalescedList.modify (·.push v)
  setAt g.alias v u
  let mv ← at! g.moveList v
  g.moveList.modify fun ml => ml.modify u fun mu =>
    mv.foldl (fun acc m => if acc.contains m then acc else acc.push m) mu
  enableMoves g #[v]
  let cv ← at! g.cost v
  g.cost.modify (·.modify u (· + cv))
  if ← at! g.noSpill v then setAt g.noSpill u true
  for t in ← adjacent g v do
    addEdge g t u
    decrementDegree g t
  if u ≥ g.phys && (← at! g.degree u) ≥ g.K && (← g.freezeWL.get).contains u then
    g.freezeWL.modify (·.erase u)
    g.spillWL.modify (·.insert u)

private def coalesce : ST σ Unit := do
  let some m := (← g.worklistMoves.get).min | return
  g.worklistMoves.modify (·.erase m)
  let (dst, src) := (← g.moves.get)[m]!
  let x ← getAlias g dst
  let y ← getAlias g src
  let (u, v) := if y < g.phys then (y, x) else (x, y)
  if u == v then
    setAt g.moveState m .coalesced
    g.nCoalescedMoves.modify (· + 1)
    addWorklist g u
    ev g "coalesce" u v "same"
  else if v < g.phys || (← g.adjSet.get).contains (u, v) then
    setAt g.moveState m .constrained
    addWorklist g u
    addWorklist g v
    ev g "constrain" u v
  else
    let canMerge ←
      if u < g.phys then do
        let mut all := true
        for t in ← adjacent g v do
          if !(← okTest g t u) then all := false; break
        pure all
      else do
        let au ← adjacent g u
        let av ← adjacent g v
        let inU : HashSet Nat := au.foldl (·.insert ·) {}
        conservative g (au ++ av.filter (!inU.contains ·))
    if canMerge then
      setAt g.moveState m .coalesced
      g.nCoalescedMoves.modify (· + 1)
      combine g u v
      addWorklist g u
      ev g "coalesce" u v (if u < g.phys then "George" else "Briggs")
    else
      setAt g.moveState m .active

/-! ### Freeze, spill -/

private def freezeMoves (u : Nat) : ST σ Unit := do
  let au ← getAlias g u
  for m in ← nodeMoves g u do
    let (x, y) := (← g.moves.get)[m]!
    let v ← if (← getAlias g y) == au then getAlias g x else getAlias g y
    -- active から frozen へ（ここでは worklist は空）
    if (← at! g.moveState m) == .work then g.worklistMoves.modify (·.erase m)
    setAt g.moveState m .frozen
    if v ≥ g.phys && (← nodeMoves g v).isEmpty && (← at! g.degree v) < g.K then
      g.freezeWL.modify (·.erase v)
      g.simplifyWL.modify (·.insert v)

private def freeze : ST σ Unit := do
  let some u := (← g.freezeWL.get).min | return
  g.freezeWL.modify (·.erase u)
  g.simplifyWL.modify (·.insert u)
  ev g "freeze" u
  freezeMoves g u

private def selectSpill : ST σ Unit := do
  let cands := (← g.spillWL.get).toArray     -- 昇順。同じ優先度なら番号の小さいもの
  let ns ← g.noSpill.get
  let deg ← g.degree.get
  let cost ← g.cost.get
  -- 優先度は（spill 禁止か, コスト/次数）の辞書順：spill で作った temp は、どれほど深いループのコストよりも後
  let prio (n : Nat) : Bool × Float := (ns[n]!, cost[n]! / (max deg[n]! 1).toUInt64.toFloat)
  let less (p q : Bool × Float) : Bool := (!p.1 && q.1) || (p.1 == q.1 && p.2 < q.2)
  let best := cands.foldl (init := (none : Option (Nat × (Bool × Float)))) fun b n =>
    let p := prio n
    match b with
    | some (_, bp) => if less p bp then some (n, p) else b
    | none => some (n, p)
  let some (m, (_, c)) := best | return
  g.spillWL.modify (·.erase m)
  g.simplifyWL.modify (·.insert m)
  ev g "potential-spill" m (note := s!"cost {PyJson.fmtG 3 c}")
  freezeMoves g m

/-! ### 彩色 -/

/-- -O：n の move（融合しなかったもの）のどれかが消える色（Python の `IRC.biased`、Briggs の
    偏りのある彩色に 1 歩の先読み）：相手が塗ってあればその色、まだなら相手の move の相手の色。
    退避の要る呼ばれ側保存レジスタ（`keeps` の行き先）は選ばない。なければ最初の色。 -/
private def biased (n : Nat) (ok : List Temp) (c0 : Temp) : ST σ Temp := do
  let saved := g.keeps.toList.map (·.2)
  let usable (c : Temp) := ok.contains c && !saved.contains c
  let mvs ← g.moves.get
  let ml ← g.moveList.get
  let sorted (a : Array Nat) := a.qsort (· < ·)
  let mut later : Array Nat := #[]
  for m in sorted ml[n]! do
    let (d, s) := mvs[m]!
    for x in [d, s] do
      let a ← getAlias g x
      if a == n then continue
      if (← at! g.colored a) || a < g.phys then
        if let some c ← at! g.color a then
          if usable c then return c
      else if !later.contains a then later := later.push a
  for a in later do
    for m in sorted ml[a]! do
      let (d, s) := mvs[m]!
      for x in [d, s] do
        let b ← getAlias g x
        if b != a && b != n && ((← at! g.colored b) || b < g.phys) then
          if let some c ← at! g.color b then
            if usable c then return c
  return c0

private def assignOne (n : Nat) (bias : Bool) : ST σ Unit := do
  setAt g.onStack n false
  let mut ok := g.order
  for w in ← at! g.adjList n do
    let a ← getAlias g w
    if (← at! g.colored a) || a < g.phys then
      if let some c ← at! g.color a then
        ok := ok.erase c
  match ok with
  | [] =>
    g.spilled.modify (·.push n)
    ev g "actual-spill" n
  | c0 :: _ =>
    -- 呼ばれ側保存レジスタの値を持つ temp は、空いていればそのレジスタを取る
    let c ← match g.keeps[n]? with
      | some r => if ok.contains r then pure r else if bias then biased g n ok c0 else pure c0
      | none => if bias then biased g n ok c0 else pure c0
    setAt g.colored n true
    setAt g.color n (some c)
    ev g "select" n c

private def propagate (n : Nat) : ST σ Unit := do
  let a ← getAlias g n
  if let some c ← at! g.color a then setAt g.color n (some c)

private def paint (stk : Array Nat) (bias : Bool) : ST σ Unit := do
  for r in [0:stk.size] do
    assignOne g stk[stk.size - 1 - r]! bias

/-- -O では、偏りのある彩色（§12）が、最初の空いた色なら塗れた temp を spill にすることがある。
    spill の費用が増えないときだけそれを使う（Python の `IRC.assign_colors`）。 -/
private def assignColors : ST σ Unit := do
  let stk ← g.stack.get
  g.stack.set #[]
  if g.tuned then
    let colored ← g.colored.get
    let color ← g.color.get
    let onStack ← g.onStack.get
    let spilled ← g.spilled.get
    let events ← g.events.get
    paint g stk true
    let sp ← g.spilled.get
    if sp.size > spilled.size then
      let cost ← g.cost.get
      let lost := sp.foldl (fun s n => s + cost[n]!) 0.0
      let bColored ← g.colored.get
      let bColor ← g.color.get
      let bOnStack ← g.onStack.get
      let bEvents ← g.events.get
      g.colored.set colored
      g.color.set color
      g.onStack.set onStack
      g.spilled.set spilled
      g.events.set events
      paint g stk false
      let sp2 ← g.spilled.get
      if !(sp2.foldl (fun s n => s + cost[n]!) 0.0 < lost) then
        g.colored.set bColored
        g.color.set bColor
        g.onStack.set bOnStack
        g.spilled.set sp
        g.events.set bEvents
  else
    paint g stk false
  for n in ← g.coalescedList.get do
    propagate g n

/-- 呼ばれ側保存レジスタを退避する代わりに、その色の temp を spill する（安くつくとき。
    Python の `weigh_callee_saved`、doc/08-regalloc.md §6）。`saves` はレジスタ → その値を持つ temp。 -/
private def weighCalleeSaved (saves : Array (Temp × Nat)) : ST σ Unit := do
  for (r, keep) in saves do
    let spilled ← g.spilled.get
    if !spilled.contains keep || (← at! g.noSpill keep) then continue
    let colored ← g.colored.get
    let color ← g.color.get
    let co ← g.coalesced.get
    let users := (List.range colored.size).filter fun n => colored[n]! && color[n]! == some r && !co[n]!
    let ns ← g.noSpill.get
    if users.isEmpty || users.any (ns[·]!) then continue
    let cost ← g.cost.get
    if users.foldl (fun s n => s + cost[n]!) 0.0 ≤ cost[keep]! then
      g.spilled.set ((spilled.filter (· != keep)) ++ users.toArray)
      for n in users do setAt g.colored n false
      ev g "callee-saved" r (note := s!"spill {users.length} rather than save")

/-- Build の直後のグラフ（Python の `snapshot`）。 -/
private def snapshot : ST σ Snapshot := do
  let isNode ← g.isNode.get
  let virt := (List.range isNode.size).filter (fun n => n ≥ g.phys && isNode[n]!) |>.toArray
  let edges := ((← g.adjSet.get).toArray.filter fun (u, v) => g.phys ≤ u && u < v).qsort
    fun a b => a.1 < b.1 || (a.1 == b.1 && a.2 < b.2)
  let adj ← g.adjList.get
  let st ← g.moveState.get
  let mvs ← g.moves.get
  let moves := ((List.range mvs.size).filter (st[·]! == .work)).toArray.map (mvs[·]!)
  let moves := (moves.qsort fun a b => a.1 < b.1 || (a.1 == b.1 && a.2 < b.2)).toList.eraseReps.toArray
  let cost ← g.cost.get
  return { nodes := virt, edges
           precolored := virt.map fun n => (n, (adj[n]!.filter (· < g.phys)).qsort (· < ·))
           moves
           cost := virt.map fun n => (n, cost[n]!)
           K := g.K, colours := g.colours }

/-- 1 歩進める。何もすることがなければ false。 -/
private def step : ST σ Bool := do
  if !(← g.simplifyWL.get).isEmpty then simplify g
  else if !(← g.worklistMoves.get).isEmpty then coalesce g
  else if !(← g.freezeWL.get).isEmpty then freeze g
  else if !(← g.spillWL.get).isEmpty then selectSpill g
  else return false
  return true

private def loop : ST σ Unit := do
  repeat
    if !(← step g) then break

end G

/-- 1 回の IRC の結果：色と、実際に spill した temp。 -/
structure Round where
  spilled : Array Nat
  color : Array (Option Nat)
  coalesced : Nat
  /-- `trace` のとき：この回の事象と、Build の直後のグラフ。 -/
  events : Array Event := #[]
  graph : Option Snapshot := none
  /-- -O：spill するなら作り直す temp（doc/08-regalloc.md §12）。 -/
  cheap : Array Nat := #[]
  deriving Inhabited

/-- 1 回の IRC。`n` は temp の番号の上限。 -/
def ircRound (code : Array Instr) (n : Nat) (colours : List Temp) (noSpill : Array Bool)
    (saves : Array (Temp × Nat) := #[]) (opened : List Temp := []) (tuned : Bool := false)
    (trace : Bool := false) (remat : HashMap Nat Nat := {}) (phys : Nat := 32)
    (member : Option (HashSet Nat) := none) (live : Option (Array (Array Nat)) := none)
    (depth : Option (Array Nat) := none) : Round :=
  runST fun _ => do
    let inSaves (c : Temp) := saves.any (·.1 == c)
    let order := colours.filter (fun c => !inSaves c && !opened.contains c)
      ++ colours.filter opened.contains ++ colours.filter (fun c => inSaves c && !opened.contains c)
    let keeps : HashMap Nat Temp := saves.foldl (fun m (r, t) => m.insert t r) {}
    let g ← G.new n colours noSpill order keeps trace tuned remat phys member
    g.build code (live.getD (Liveness.liveness code)) (depth.getD (loopDepth code tuned))
    let graph ← if trace then some <$> g.snapshot else pure none
    g.makeWorklist
    g.loop
    g.assignColors
    g.weighCalleeSaved saves
    return { spilled := ← g.spilled.get, color := ← g.color.get, coalesced := ← g.nCoalescedMoves.get,
             events := ← g.events.get, graph, cheap := ← g.cheap.get }

/-- 作り直す spill が消す定義の位置（Python の `dead_defs`）：spill した temp の唯一の定義と、
    それが move なら、元の temp がほかで使われていなければその定義も（鎖をたどる）。 -/
def deadDefs (code : Array Instr) (spilled : Array Nat) (remat : HashMap Nat Instr) : HashSet Nat := Id.run do
  let mut uses : HashMap Nat Nat := {}
  let mut wh : HashMap Nat Nat := {}
  for k in [0:code.size] do
    for t in code[k]!.uses do uses := uses.insert t (uses.getD t 0 + 1)
    for t in code[k]!.defs do wh := wh.insert t k
  let mut gone : HashSet Nat := {}
  let mut todo := (spilled.filter remat.contains).toList
  for _ in [0:code.size + spilled.size + 1] do
    match todo with
    | [] => break
    | t :: rest =>
      todo := rest
      let k := wh.getD t 0
      if gone.contains k then continue
      gone := gone.insert k
      if let .move _ _ s := code[k]! then
        if remat.contains s then
          let u := uses.getD s 0 - 1
          uses := uses.insert s u
          if u == 0 then todo := s :: todo
  return gone

/-- `rewrite` の結果。 -/
structure Rewritten where
  code : Array Instr
  nextTemp : Nat
  nextSlot : Nat
  /-- spill のために足したスロット。 -/
  slots : Array Slot
  /-- spill のコードが作った temp（これまでのものも。二度と spill しない）。 -/
  fresh : Array Nat
  /-- 作り直した temp、その命令、コピーの temp（証明書の `remat` のため）。 -/
  made : Array (Nat × Instr × Nat)
  /-- 定義を消した temp（証明書の `removed`）。 -/
  removed : Array Nat
  /-- 実数の temp（spill で作ったものも）。 -/
  freal : HashSet Nat

/-- 書き換え（Appel 11.4 の RewriteProgram）：spill した temp の使用の前に load、定義の後に store。
    新しい temp は寿命が短く、二度と spill しない。
    -O で `cheap` の temp（命令は `remat`）は枠を持たない：定義を消し、使う所ごとに命令をやり直す
    （advanced：再実体化、doc/08-regalloc.md §12）。 -/
def rewrite (code : Array Instr) (spilled : Array Nat) (nextTemp nextSlot : Nat)
    (fresh : Array Nat) (remat : HashMap Nat Instr := {}) (cheap : Array Nat := #[])
    (freal0 : HashSet Nat := {}) : Rewritten := Id.run do
  let mut freal := freal0
  let again : HashMap Nat Instr := spilled.foldl (init := {}) fun m t =>
    if cheap.contains t then match remat[t]? with | some i => m.insert t i | none => m else m
  let gone := if again.isEmpty then {} else deadDefs code (spilled.filter again.contains) remat
  -- 証明書の `removed`：消す定義の temp（spill で作った temp でないもの）
  let removed := (List.range code.size).foldl (init := #[]) fun acc k =>
    if gone.contains k then acc ++ (code[k]!.defs.filter (!fresh.contains ·)).toArray else acc
  let mut slotOf : HashMap Nat SlotId := {}
  let mut slots : Array Slot := #[]
  let mut ns := nextSlot
  for t in spilled do
    if again.contains t then continue
    slotOf := slotOf.insert t ns
    slots := slots.push { id := ns, size := 8, align := 8, name := "spill" }
    ns := ns + 1
  let mut out : Array Instr := #[]
  let mut nt := nextTemp
  let mut fresh := fresh
  -- 証明書の `remat` のために：作り直した temp、その命令、コピーの temp
  let mut made : Array (Nat × Instr × Nat) := #[]
  for k in [0:code.size] do
    let i := code[k]!
    if let .label .. := i then
      out := out.push i
      continue
    if gone.contains k then continue
    let mut ren : HashMap Nat Nat := {}
    let mut src : List Temp := []
    for t in i.uses do
      if slotOf.contains t || again.contains t then
        if !ren.contains t then
          ren := ren.insert t nt; fresh := fresh.push nt
          if freal.contains t then freal := freal.insert nt
          nt := nt + 1
        src := src ++ [ren[t]!]
      else src := src ++ [t]
    for t in i.uses do
      if let some s := slotOf[t]? then
        out := out.push (.oper (if freal.contains t then "fld `d0, {off}(`s0)" else "ld `d0, {off}(`s0)")
          [ren[t]!] [FP] none (some s))
      else if let some o@(.oper a _ s' _ sl) := again[t]? then
        out := out.push (.oper a [ren[t]!] s' none sl)
        made := made.push (t, o, ren[t]!)
    let mut dst : List Temp := []
    for t in i.defs do
      if slotOf.contains t then
        if !ren.contains t then
          ren := ren.insert t nt; fresh := fresh.push nt
          if freal.contains t then freal := freal.insert nt
          nt := nt + 1
        dst := dst ++ [ren[t]!]
      else dst := dst ++ [t]
    match i with
    | .move a _ _ => out := out.push (.move a dst.head! src.head!)
    | .oper a _ _ js sl => out := out.push (.oper a dst src js sl)
    | .label .. => pure ()
    for t in i.defs do
      if let some s := slotOf[t]? then
        out := out.push (.oper (if freal.contains t then "fsd `s0, {off}(`s1)" else "sd `s0, {off}(`s1)")
          [] [ren[t]!, FP] none (some s))
  return { code := out, nextTemp := nt, nextSlot := ns, slots, fresh, made, removed, freal }

/-- 割付けの結果：書き換えた命令列、色、足したスロット、次の temp とスロットの番号。 -/
structure Result where
  code : Array Instr            -- 最終のプログラム（temp の上）
  colour : Array (Temp × Temp)  -- 仮想 temp → 機械レジスタ（昇順）
  rounds : Nat
  spilled : Array Nat
  coalesced : Nat
  nextTemp : Nat
  nextSlot : Nat
  newSlots : Array Slot         -- spill で足したスロット（作った順）
  /-- `trace` のとき：回ごとの事象と Build の直後のグラフ（`--viz`）。 -/
  traceRounds : Array (Array Event × Option Snapshot) := #[]
  /-- 作り直した temp（証明書の `remat`、Python の `remat_json`）：temp の番号の順に、その命令と、
      `code` に残っているコピーの temp（昇順）。 -/
  remat : Array (Nat × Instr × Array Nat) := #[]
  /-- 割付けに渡された命令列（証明書の `input`、Python の `allocate` の `given`）。 -/
  input : Array Instr := #[]
  /-- 定義を消した temp（証明書の `removed`、昇順）。 -/
  removed : Array Nat := #[]
  /-- これより下の temp は機械のレジスタ。 -/
  phys : Nat := 32
  /-- レジスタのクラスが 2 つのとき、それぞれの色（整数、浮動小数点。証明書の `classes`）。 -/
  classes : List (List Temp) := []
  /-- 実数の temp（spill で作ったものも）。 -/
  freal : HashSet Nat := {}
  /-- `trace` のとき：最後の回の、クラスごとの事象（色の表の順のため）。 -/
  lastEvents : Array (Array Event) := #[]

/-- 命令列に現れる最大の temp。 -/
def maxTemp (code : Array Instr) : Nat :=
  code.foldl (fun m i => (i.defs ++ i.uses).foldl max m) 0

/-- 作り直した temp ごとに、その命令と、最終の `code` で定義されているコピー（Python の `remat_json`）。
    後の回で、コピーの唯一の使用が作り直した move なら、コピーも消える。コピーが残っていない temp も
    書く（検査器は、書かれた temp の鎖の定義だけを `input` から消してよいとする）。 -/
def rematOf (code : Array Instr) (made : Array (Nat × Instr × Nat)) : Array (Nat × Instr × Array Nat) := Id.run do
  let defined : HashSet Nat := code.foldl (fun s i => i.defs.foldl (·.insert ·) s) {}
  let temps := ((made.map (·.1)).qsort (· < ·)).toList.eraseDups
  let mut out := #[]
  for t in temps do
    let recs := made.filter (·.1 == t)
    let copies := ((recs.map (·.2.2)).filter defined.contains).qsort (· < ·) |>.toList.eraseDups
    if let some (_, o, _) := recs[0]? then
      out := out.push (t, o, copies.toArray)
  return out

/-- spill と書き換えを繰り返す回数の上限（Python の `allocate` と同じ数）：書き換えで作る temp は
    二度と spill しないので、実際には数回で spill がなくなる。届けば内部の誤り（`noConvergence`）。 -/
def maxRounds : Nat := 20

/-- -O：呼ばれ側保存レジスタ → それを入口で受け取る temp（spill で作った temp でないもの）と、
    前の回で退避したレジスタ（Python の `allocate` の `saves` と `opened`、doc/08-regalloc.md §6、§9）。 -/
private def calleeSaveHints (code : Array Instr) (callee : List Temp) (phys : Nat) (fresh : Array Nat) :
    Array (Temp × Nat) × List Temp := Id.run do
  let mut saves : Array (Temp × Nat) := #[]
  let mut opened : List Temp := []
  for i in code do
    if let .move _ d s := i then
      if callee.contains s then
        if d ≥ phys && !fresh.contains d then
          saves := match saves.findIdx? (·.1 == s) with
            | some j => saves.set! j (s, d)
            | none => saves.push (s, d)
        else if fresh.contains d && !opened.contains s then opened := opened ++ [s]
  return (saves, opened)

/-- 割付けの全ての回に共通の設定。 -/
private structure Setup where
  colours : List Temp
  /-- 浮動小数点のレジスタの色（実数を使う手続きだけ）。 -/
  fcolours : List Temp
  callee : List Temp
  phys : Nat
  /-- 実数を使うか（レジスタのクラスが 2 つ）。 -/
  real : Bool
  tuned : Bool
  trace : Bool

/-- 1 回の彩色：実数を使わなければ 1 つのグラフ、使えばレジスタのクラスごとに 1 つのグラフを、
    それぞれ別に塗る（doc/23-real.md §5）。 -/
private def colourClasses (st : Setup) (code : Array Instr) (n : Nat) (fresh : Array Nat) (freal : HashSet Nat) :
    Array Round := Id.run do
  let mut noSpill : Array Bool := Array.mkArray n false
  for t in fresh do noSpill := noSpill.set! t true
  let (saves, opened) := if st.tuned then calleeSaveHints code st.callee st.phys fresh else (#[], [])
  let remat := if st.tuned then rematValues code st.phys else {}
  let sizes : HashMap Nat Nat := remat.fold (init := {}) fun m t i => m.insert t (rematSize i)
  let round (cs : List Temp) (member : Option (HashSet Nat)) (live : Option (Array (Array Nat)))
      (depth : Option (Array Nat)) :=
    ircRound code n cs noSpill saves opened st.tuned st.trace sizes st.phys member live depth
  if !st.real then return #[round st.colours none none none]
  let temps : HashSet Nat := code.foldl (fun s i => (i.defs ++ i.uses).foldl (·.insert ·) s) {}
  let isF (t : Nat) : Bool := (32 ≤ t && t < 64) || freal.contains t
  let ints : HashSet Nat := temps.fold (fun s t => if isF t then s else s.insert t) {}
  let fl : HashSet Nat := temps.fold (fun s t => if isF t then s.insert t else s) {}
  let live := Liveness.liveness code
  let depth := loopDepth code st.tuned
  return #[round st.colours (some ints) (some live) (some depth),
           round st.fcolours (some fl) (some live) (some depth)]

/-- `--viz` の記録の 1 回分：事象と、グラフ（浮動小数点のグラフは整数のものの後に並べて 1 つにする。
    Python の `regalloc_trace`）。 -/
private def traceOfRound (rs : Array Round) : Array Event × Option Snapshot :=
  let graph := rs.foldl (init := none) fun (g : Option Snapshot) r => match g, r.graph with
    | none, x => x
    | some a, some b => some (Snapshot.merge a b)
    | some a, none => some a
  (rs.foldl (fun e r => e ++ r.events) #[], graph)

/-- 割付け（Python の `allocate`。Appel 11.4 の Main）：IRC で塗り、spill があれば書き換えて
    （`rewrite`）やり直す。spill がなくなるまで、`maxRounds` 回まで。実数を使う手続き（`fregs`）では
    レジスタのクラスごとに 1 つのグラフを、それぞれ別に塗る（doc/23-real.md §5）。 -/
def allocate (fname : String) (code0 : Array Instr) (k : Nat) (nextTemp nextSlot : Nat) (tuned : Bool := false)
    (trace : Bool := false) (fregs : Bool := false) (freal0 : HashSet Nat := {}) : Except BackError Result := do
  let colours ← Assem.colours k
  let phys := if fregs then 64 else 32
  let real := fregs && (!freal0.isEmpty ||
    code0.any fun i => (i.defs ++ i.uses).any fun t => 32 ≤ t && t < 64)
  let fcolours := if real then Assem.fcolours k else []
  let st : Setup := { colours, fcolours, callee := CALLEE ++ (if real then FCALLEE else []), phys, real, tuned, trace }
  let mut freal := freal0
  let mut code := code0
  let mut fresh : Array Nat := #[]
  let mut spilledAll : Array Nat := #[]
  let mut slots : Array Slot := #[]
  let mut nt := nextTemp
  let mut ns := nextSlot
  let mut rounds := 0
  let mut traced : Array (Array Event × Option Snapshot) := #[]
  let mut made : Array (Nat × Instr × Nat) := #[]
  let mut removed : Array Nat := #[]
  -- 止まる：`maxRounds` 回を超えれば誤りで抜ける
  repeat
    rounds := rounds + 1
    let n := max (max nt (maxTemp code + 1)) phys
    let rs := colourClasses st code n fresh freal
    if trace then traced := traced.push (traceOfRound rs)
    let spilled := rs.foldl (fun a r => a ++ r.spilled) #[]
    if spilled.isEmpty then
      let colour := (List.range n).filterMap fun t =>
        if t ≥ phys then rs.foldl (fun c r => c <|> r.color[t]!) none |>.map (t, ·) else none
      return { code, colour := colour.toArray, rounds, spilled := spilledAll,
               coalesced := rs.foldl (fun c r => c + r.coalesced) 0,
               nextTemp := nt, nextSlot := ns, newSlots := slots, traceRounds := traced,
               remat := rematOf code made, input := code0,
               removed := (removed.qsort (· < ·)).toList.eraseDups.toArray,
               phys, classes := if real then [colours, fcolours] else [], freal,
               lastEvents := if trace then rs.map (·.events) else #[] }

    if rounds > maxRounds then throw (.noConvergence fname)
    spilledAll := spilledAll ++ spilled
    let cheap := rs.foldl (fun a r => a ++ r.cheap) #[]
    let remat := if tuned then rematValues code phys else {}
    let w := rewrite code spilled nt ns fresh remat cheap freal
    code := w.code; nt := w.nextTemp; ns := w.nextSlot; slots := slots ++ w.slots; fresh := w.fresh
    made := made ++ w.made; removed := removed ++ w.removed; freal := w.freal
  throw (.unreachable fname)

/-! ## 証明書：割付の結果を検査器（SableProof）の形にする -/

def applyColour (code : Array Instr) (colour : Array (Temp × Temp)) : Array Instr :=
  let m : HashMap Temp Temp := colour.foldl (fun m (t, r) => m.insert t r) {}
  let c (t : Temp) : Temp := m.getD t t
  code.filterMap fun i => match i with
    | .move a d s => if c d != c s then some (.move a (c d) (c s)) else none
    | .oper a d s js sl => some (.oper a (d.map c) (s.map c) js sl)
    | .label .. => some i

/-- 証明書のスロットの番号（Python の `slot_numbers`）：`code`（最終の命令列、続けて `input`）が最初に名指す順に 0, 1, …。
    検査器に要るのはどの命令が同じスロットかだけで、スロットそのものの番号はプログラムのモジュールを
    またいで続く（Python）か、モジュールごとに始まる（sablec）かで違うため。 -/
def slotNumbers (code : Array Instr) : HashMap Nat Nat :=
  code.foldl (init := {}) fun m i => match i with
    | .oper _ _ _ _ (some s) => if m.contains s then m else m.insert s m.size
    | _ => m

/-- 命令のスロットを証明書の番号に。 -/
def numberSlot (m : HashMap Nat Nat) : Instr → Instr
  | .oper a d s js (some sl) => .oper a d s js (some (m.getD sl sl))
  | i => i

/-- 検査器 `Sable.checkRegalloc` に渡す割付けの証明書。 -/
def certificate (code : Array Instr) (colour : Array (Temp × Temp)) (colours : List Temp)
    (result : Array Instr) (remat : Array (Nat × Instr × Array Nat) := #[]) (input : Array Instr := #[])
    (removed : Array Nat := #[]) (phys : Nat := 32) (classes : List (List Temp) := []) : Sable.RegallocCert :=
  let sm := slotNumbers (code ++ input)
  let mach (i : Instr) := (numberSlot sm i).toMach
  { allocatable := if classes.isEmpty then colours else classes.foldr (· ++ ·) []
    instrs := code.toList.map mach
    liveOut := (Liveness.liveness code).toList.map (·.toList)
    color := colour.toList
    result := result.toList.map mach
    remat := remat.toList.map fun (t, o, cs) => { temp := t, orig := mach o, copies := cs.toList }
    removed := removed.toList
    input := some (input.toList.map mach)
    physical := phys
    classes }

end SableC.Regalloc
