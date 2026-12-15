/-
  Regalloc：反復レジスタ合併（George と Appel, 1996; Appel 11 章）。Python の `sable/regalloc.py`（trace・snapshot は除く）。

    Build ─► MakeWorklist ─► repeat { Simplify | Coalesce | Freeze | SelectSpill }
          ─► AssignColors ─►（実際の spill があれば）RewriteProgram してやり直す

  * Simplify：次数 < K で move に関わらない節点を外し、選択スタックに積む。
  * Coalesce：彩色不能にならないときだけ move の両端を併合する。仮想同士は Briggs の判定、
    片方が機械レジスタなら George の判定。
  * Freeze：次数の低い節点の move を諦め、単純化できるようにする。
  * SelectSpill：Chaitin のコスト（使用と定義を 10^ループ深さで重み付け、次数で割る）で spill 候補を選ぶ。
  * AssignColors：スタックから降ろして色を塗る。色が残らなければ実際の spill。プログラムを
    使用の前の load と定義の後の store に書き換える（新しい temp は寿命が短く、二度と spill しない）。

  機械レジスタは次数無限の彩色済み節点。状態は ST の参照に持ち、配列を破壊的に更新する。
-/
import SableC.Assem
import SableC.Liveness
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

/-- 各命令のループの深さ：命令のグラフの自然ループから（Appel 18.1）。
    `k` から前のラベル `h` への飛越しは、`h` が `k` を支配するときだけループ
    （then 部が合流の後に置かれたときの後ろ向きジャンプは深さを足さない）。 -/
def loopDepth (code : Array Instr) : Array Nat := Id.run do
  let succ := Liveness.successors code
  let mut pred : Array (Array Nat) := Array.mkArray code.size #[]
  for n in [0:code.size] do
    for m in succ[n]! do
      pred := pred.modify m (·.push n)
  let mut depth : Array Nat := Array.mkArray code.size 0
  let mut avoid : HashMap Nat (Array Bool) := {}
  for k in [0:code.size] do
    let .oper .. := code[k]! | continue
    for h in succ[k]! do
      let .label .. := code[h]! | continue
      if h > k then continue
      if !avoid.contains h then avoid := avoid.insert h (reachableWithout succ h)
      if avoid[h]![k]! then continue           -- h は k を支配しない：ループではない
      for n in loopBody pred h k do
        depth := depth.modify n (· + 1)
  return depth

/-- move の状態（Python の 5 つの集合のどれにいるか。`idle` はどれにもいない）。 -/
inductive MoveState where
  | idle | work | active | coalesced | constrained | frozen
  deriving BEq, DecidableEq, Inhabited, Repr

/-- 作業リスト：小さい番号から取り出す（Python の順序と同じ）。 -/
abbrev Tree := RBTree Nat compare

/-- IRC の状態：干渉グラフ、作業リスト、move の表、色。全て ST の参照。 -/
structure G (σ : Type) where
  K : Nat
  colours : List Temp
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

variable {σ : Type}

/-- 節点 `n` 個分の空の状態。 -/
def G.new (n : Nat) (colours : List Temp) (noSpill : Array Bool) : ST σ (G σ) := do
  return {
    K := colours.length
    colours := colours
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
    noSpill := ← ST.mkRef (noSpill ++ Array.mkArray (n - noSpill.size) false) }

namespace G
variable (g : G σ)

@[inline] private def at! {α} [Inhabited α] (r : ST.Ref σ (Array α)) (i : Nat) : ST σ α := do
  return (← r.get)[i]!

@[inline] private def setAt {α} (r : ST.Ref σ (Array α)) (i : Nat) (v : α) : ST σ Unit :=
  r.modify (·.set! i v)

/-! ### Build -/

private def node (n : Nat) : ST σ Unit := do
  if ← at! g.isNode n then return
  setAt g.isNode n true
  if n < 32 then
    setAt g.degree n INF
    setAt g.color n (some n)
  else
    g.initial.modify (·.push n)

private def addEdge (u v : Nat) : ST σ Unit := do
  if u == v || (← g.adjSet.get).contains (u, v) then return
  g.adjSet.modify fun s => (s.insert (u, v)).insert (v, u)
  if u ≥ 32 then
    g.adjList.modify (·.modify u (·.push v))
    g.degree.modify (·.modify u (· + 1))
  if v ≥ 32 then
    g.adjList.modify (·.modify v (·.push u))
    g.degree.modify (·.modify v (· + 1))

/-- 命令 1 つ分の Build。（長いループの本体は関数に分ける：ST の中で継続のクロージャを作るとスタックが伸びるため） -/
private def buildInstr (i : Instr) (liveOut : Array Nat) (depth : Nat) : ST σ Unit := do
  let d := i.defs
  let u := i.uses
  let w := Float.pow 10.0 (min depth 300).toFloat
  for n in d ++ u do
    node g n
    if n ≥ 32 then g.cost.modify (·.modify n (· + w))
  let live ← match i with
    | .move _ dst src => do
      let ok := [src, dst].all fun t => t ≥ 32 || g.colours.contains t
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

private def build (code : Array Instr) (liveOut : Array (Array Nat)) : ST σ Unit := do
  let depth := loopDepth code
  for k in [0:code.size] do
    buildInstr g code[k]! liveOut[k]! depth[k]!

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
  if m < 32 then return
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
  if u ≥ 32 && !(← moveRelated g u) && (← at! g.degree u) < g.K then
    g.freezeWL.modify (·.erase u)
    g.simplifyWL.modify (·.insert u)

private def okTest (t r : Nat) : ST σ Bool := do
  return (← at! g.degree t) < g.K || t < 32 || (← g.adjSet.get).contains (t, r)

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
  if u ≥ 32 && (← at! g.degree u) ≥ g.K && (← g.freezeWL.get).contains u then
    g.freezeWL.modify (·.erase u)
    g.spillWL.modify (·.insert u)

private def coalesce : ST σ Unit := do
  let some m := (← g.worklistMoves.get).min | return
  g.worklistMoves.modify (·.erase m)
  let (dst, src) := (← g.moves.get)[m]!
  let x ← getAlias g dst
  let y ← getAlias g src
  let (u, v) := if y < 32 then (y, x) else (x, y)
  if u == v then
    setAt g.moveState m .coalesced
    g.nCoalescedMoves.modify (· + 1)
    addWorklist g u
  else if v < 32 || (← g.adjSet.get).contains (u, v) then
    setAt g.moveState m .constrained
    addWorklist g u
    addWorklist g v
  else
    let canMerge ←
      if u < 32 then do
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
    if v ≥ 32 && (← nodeMoves g v).isEmpty && (← at! g.degree v) < g.K then
      g.freezeWL.modify (·.erase v)
      g.simplifyWL.modify (·.insert v)

private def freeze : ST σ Unit := do
  let some u := (← g.freezeWL.get).min | return
  g.freezeWL.modify (·.erase u)
  g.simplifyWL.modify (·.insert u)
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
  let some (m, _) := best | return
  g.spillWL.modify (·.erase m)
  g.simplifyWL.modify (·.insert m)
  freezeMoves g m

/-! ### 彩色 -/

private def assignOne (n : Nat) : ST σ Unit := do
  setAt g.onStack n false
  let mut ok := g.colours
  for w in ← at! g.adjList n do
    let a ← getAlias g w
    if (← at! g.colored a) || a < 32 then
      if let some c ← at! g.color a then
        ok := ok.erase c
  match ok with
  | [] => g.spilled.modify (·.push n)
  | c :: _ =>
    setAt g.colored n true
    setAt g.color n (some c)

private def propagate (n : Nat) : ST σ Unit := do
  let a ← getAlias g n
  if let some c ← at! g.color a then setAt g.color n (some c)

private def assignColors : ST σ Unit := do
  let stk ← g.stack.get
  g.stack.set #[]
  for r in [0:stk.size] do
    assignOne g stk[stk.size - 1 - r]!
  for n in ← g.coalescedList.get do
    propagate g n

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

/-- 1 回の IRC。`n` は temp の番号の上限。 -/
def ircRound (code : Array Instr) (n : Nat) (colours : List Temp) (noSpill : Array Bool) : Round :=
  runST fun _ => do
    let g ← G.new n colours noSpill
    g.build code (Liveness.liveness code)
    g.makeWorklist
    g.loop
    g.assignColors
    return { spilled := ← g.spilled.get, color := ← g.color.get, coalesced := ← g.nCoalescedMoves.get }

/-- 書き換え：spill した temp の使用の前に load、定義の後に store。新しい temp は二度と spill しない。 -/
def rewrite (code : Array Instr) (spilled : Array Nat) (nextTemp nextSlot : Nat)
    (fresh : Array Nat) : Array Instr × Nat × Nat × Array Slot × Array Nat := Id.run do
  let mut slotOf : HashMap Nat SlotId := {}
  let mut slots : Array Slot := #[]
  let mut ns := nextSlot
  for t in spilled do
    slotOf := slotOf.insert t ns
    slots := slots.push { id := ns, size := 8, align := 8, name := "spill" }
    ns := ns + 1
  let mut out : Array Instr := #[]
  let mut nt := nextTemp
  let mut fresh := fresh
  for i in code do
    if let .label .. := i then
      out := out.push i
      continue
    let mut ren : HashMap Nat Nat := {}
    let mut src : List Temp := []
    for t in i.uses do
      if slotOf.contains t then
        if !ren.contains t then
          ren := ren.insert t nt; fresh := fresh.push nt; nt := nt + 1
        src := src ++ [ren[t]!]
      else src := src ++ [t]
    for t in i.uses do
      if let some s := slotOf[t]? then
        out := out.push (.oper "ld `d0, {off}(`s0)" [ren[t]!] [FP] none (some s))
    let mut dst : List Temp := []
    for t in i.defs do
      if slotOf.contains t then
        if !ren.contains t then
          ren := ren.insert t nt; fresh := fresh.push nt; nt := nt + 1
        dst := dst ++ [ren[t]!]
      else dst := dst ++ [t]
    match i with
    | .move a _ _ => out := out.push (.move a dst.head! src.head!)
    | .oper a _ _ js sl => out := out.push (.oper a dst src js sl)
    | .label .. => pure ()
    for t in i.defs do
      if let some s := slotOf[t]? then
        out := out.push (.oper "sd `s0, {off}(`s1)" [] [ren[t]!, FP] none (some s))
  return (out, nt, ns, slots, fresh)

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

/-- 命令列に現れる最大の temp。 -/
def maxTemp (code : Array Instr) : Nat :=
  code.foldl (fun m i => (i.defs ++ i.uses).foldl max m) 0

/-- IRC を spill がなくなるまで繰り返す（20 回で諦める）。 -/
def allocate (fname : String) (code0 : Array Instr) (k : Nat) (nextTemp nextSlot : Nat) :
    Except BackError Result := do
  let colours ← Assem.colours k
  let mut code := code0
  let mut fresh : Array Nat := #[]
  let mut spilledAll : Array Nat := #[]
  let mut slots : Array Slot := #[]
  let mut nt := nextTemp
  let mut ns := nextSlot
  let mut rounds := 0
  repeat
    rounds := rounds + 1
    let n := max nt (maxTemp code + 1)
    let mut noSpill : Array Bool := Array.mkArray n false
    for t in fresh do noSpill := noSpill.set! t true
    let r := ircRound code n colours noSpill
    if r.spilled.isEmpty then
      let colour := (List.range n).filterMap fun t =>
        if t ≥ 32 then (r.color[t]!).map (t, ·) else none
      return { code, colour := colour.toArray, rounds, spilled := spilledAll, coalesced := r.coalesced,
               nextTemp := nt, nextSlot := ns, newSlots := slots }
    if rounds > 20 then throw (.noConvergence fname)
    spilledAll := spilledAll ++ r.spilled
    let (c, nt', ns', sl, fr) := rewrite code r.spilled nt ns fresh
    code := c; nt := nt'; ns := ns'; slots := slots ++ sl; fresh := fr
  throw (.unreachable fname)

/-! ## 証明書：割付の結果を検査器（SableProof）の形にする -/

def applyColour (code : Array Instr) (colour : Array (Temp × Temp)) : Array Instr :=
  let m : HashMap Temp Temp := colour.foldl (fun m (t, r) => m.insert t r) {}
  let c (t : Temp) : Temp := m.getD t t
  code.filterMap fun i => match i with
    | .move a d s => if c d != c s then some (.move a (c d) (c s)) else none
    | .oper a d s js sl => some (.oper a (d.map c) (s.map c) js sl)
    | .label .. => some i

/-- 検査器 `Sable.checkRegalloc` に渡す割付けの証明書。 -/
def certificate (code : Array Instr) (colour : Array (Temp × Temp)) (colours : List Temp)
    (result : Array Instr) : Sable.RegallocCert :=
  { allocatable := colours
    instrs := code.toList.map (·.toMach)
    liveOut := (Liveness.liveness code).toList.map (·.toList)
    color := colour.toList
    result := result.toList.map (·.toMach) }

end SableC.Regalloc
