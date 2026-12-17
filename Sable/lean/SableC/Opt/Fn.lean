/-
  Fn：-O の中間段（SSA とその前後）で使う関数の形。Python の `quad.py` の `Function` を、
  本：doc/17-sablec.md §9、Quad IR の形は doc/03-quad.md §1。
  φ と「辞書の挿入順」まで写したもの。

  - ブロックは `order`（Python の `f.blocks` の挿入順）と、番号からブロックへの表 `blocks` で持つ。
    ブロックを消すと `order` から抜け、作ると末尾に付く（Python の dict と同じ）。
  - φ の引数は（前任、値）の配列で、順序は Python の dict の挿入順。
  - スロットは `Function.slots` と同じく配列（Python の dict の順）。
  -O0 の後半は `SableC.Function` を受け取るので、SSA を出た後で `toFunction` で戻す。
-/
import SableC.Quad
import SableC.Opt.Fuel
import SableC.Cfg
import SableC.Real
import Std.Data.HashMap
import Std.Data.HashSet

namespace SableC.Opt

open Std

/-- φ：`dst = φ(B: v, ...)`。引数の順は Python の dict の挿入順。 -/
structure Phi where
  dst : Temp
  args : Array (BlockId × Operand)
  deriving Inhabited, BEq

/-- -O のブロック：φ、本体、終端。 -/
structure OBlock where
  id : BlockId
  phis : Array Phi := #[]
  body : Array Quad := #[]
  term : Term := .ret none
  deriving Inhabited

/-- -O の関数。 -/
structure Fn where
  name : String
  params : List Temp
  link : Option Temp
  entry : BlockId
  order : Array BlockId
  blocks : HashMap BlockId OBlock
  slots : Array Slot
  nextTemp : Nat
  nextBlock : Nat
  /-- temp 32..63 が浮動小数点レジスタ（`Function.fregs`）。 -/
  fregs : Bool := false
  deriving Inhabited


namespace Fn

/-- `SableC.Function` から。 -/
def ofFunction (f : Function) : Fn :=
  { name := f.name, params := f.params, link := f.link, entry := f.entry,
    order := f.blocks.map (·.id),
    blocks := f.blocks.foldl (fun m b => m.insert b.id { id := b.id, body := b.body, term := b.term }) {},
    slots := f.slots, nextTemp := f.nextTemp, nextBlock := f.nextBlock, fregs := f.fregs }

/-- `SableC.Function` へ（φ は無いこと）。 -/
def toFunction (f : Fn) : Function :=
  { name := f.name, params := f.params, link := f.link, entry := f.entry,
    blocks := f.order.map fun b => let x := f.blocks[b]!; { id := x.id, body := x.body, term := x.term },
    slots := f.slots, nextTemp := f.nextTemp, nextBlock := f.nextBlock, fregs := f.fregs }

/-- ブロック（無ければ空のブロック）。 -/
def blk (f : Fn) (b : BlockId) : OBlock := f.blocks[b]?.getD { id := b }

/-- ブロックがあるか。 -/
def has (f : Fn) (b : BlockId) : Bool := f.blocks.contains b

/-- ブロックを書き戻す。 -/
def set (f : Fn) (x : OBlock) : Fn := { f with blocks := f.blocks.insert x.id x }

/-- ブロックを書き換える。 -/
def modify (f : Fn) (b : BlockId) (g : OBlock → OBlock) : Fn :=
  match f.blocks[b]? with
  | some x => { f with blocks := f.blocks.insert b (g x) }
  | none => f

/-- 全てのブロック（`order` の順）。 -/
def blockList (f : Fn) : Array OBlock := f.order.map f.blk

/-- `f.new_temp()`。 -/
def newTemp (f : Fn) : Temp × Fn := (f.nextTemp, { f with nextTemp := f.nextTemp + 1 })

/-- `f.new_block()`：空で `ret` で終わるブロックを末尾に足す。 -/
def newBlock (f : Fn) : BlockId × Fn :=
  let b := f.nextBlock
  (b, { f with nextBlock := b + 1, order := f.order.push b, blocks := f.blocks.insert b { id := b } })

/-- ブロックを消す（Python の `del f.blocks[b]`）。 -/
def erase (f : Fn) (bs : HashSet BlockId) : Fn :=
  { f with order := f.order.filter (!bs.contains ·), blocks := bs.fold (fun m b => m.erase b) f.blocks }

end Fn

/-! 命令の読み書き -/

/-- 終端の後継（同じ行き先は 1 つ。then が先）。 -/
def successors : Term → List BlockId := Cfg.successors

/-- 全てのオペランド（Python の `Q.operands`）。 -/
def operands : Quad → List Operand
  | .bin _ _ a b => [a, b]
  | .check _ _ a b => [a, b]
  | .copy _ s => [s]
  | .load _ b _ _ => [.temp b]
  | .store b _ s _ => [.temp b, s]
  | .frameAddr _ _ b => match b with | some b => [.temp b] | none => []
  | .addr .. => []
  | .call _ _ args l => args ++ (match l with | some l => [l] | none => [])

/-- 終端のオペランド。 -/
def termOperands : Term → List Operand
  | .branch _ a b _ _ => [a, b]
  | .jump _ => []
  | .ret v => match v with | some v => [v] | none => []

/-- temp なら `g` で付け替える（名前の付け替えに）。 -/
def _root_.SableC.Operand.mapTemp (g : Temp → Temp) : Operand → Operand
  | .temp t => .temp (g t)
  | o => o

/-- 2 つの集合が等しいか。 -/
def hsEq {α : Type} [BEq α] [Hashable α] (a b : HashSet α) : Bool := a.size == b.size && a.toList.all b.contains

private def temps (os : List Operand) : List Temp :=
  os.filterMap fun o => match o with | .temp t => some t | .imm _ => none

/-- 使う temp。 -/
def uses (q : Quad) : List Temp := temps (operands q)
/-- 終端の使う temp。 -/
def termUses (t : Term) : List Temp := temps (termOperands t)
/-- φ の使う temp。 -/
def phiUses (p : Phi) : List Temp := temps (p.args.toList.map (·.2))

/-- 関数の本体と終端が使う全ての temp（φ は除く）。 -/
def usedTemps (f : Fn) : HashSet Temp :=
  f.blockList.foldl (init := {}) fun s x =>
    (termUses x.term).foldl (·.insert ·) (x.body.foldl (fun s q => (uses q).foldl (·.insert ·) s) s)

/-- 定義する temp。 -/
def defs : Quad → List Temp
  | .bin d .. | .copy d _ | .load d .. | .frameAddr d .. | .addr d _ => [d]
  | .call d .. => match d with | some d => [d] | none => []
  | _ => []

/-- 定義する temp（あれば）。 -/
def def? (q : Quad) : Option Temp := (defs q).head?

/-- 定義する temp を付け替える（定義があれば）。 -/
def setDst (q : Quad) (d : Temp) : Quad :=
  match q with
  | .bin _ o a b => .bin d o a b
  | .copy _ s => .copy d s
  | .load _ b o w => .load d b o w
  | .frameAddr _ s b => .frameAddr d s b
  | .addr _ s => .addr d s
  | .call (some _) fn a l => .call (some d) fn a l
  | q => q

/-- 効果がなく、定義先を定めるだけ（使われなければ消せ、不変なら動かせる）。φ も（φ は別扱い）。 -/
def isPure : Quad → Bool
  | .bin .. | .copy .. | .frameAddr .. | .addr .. => true
  | _ => false

/-- `Q.map_operands`（モナドつき。呼ぶ順は Python と同じ）。番地の基底は temp のままにする。 -/
def mapOperandsM {m : Type → Type} [Monad m] (g : Operand → m Operand) : Quad → m Quad
  | .bin d o a b => do let a ← g a; let b ← g b; return .bin d o a b
  | .check c r a b => do let a ← g a; let b ← g b; return .check c r a b
  | .copy d s => return .copy d (← g s)
  | .load d b o w => do
    let b' ← g (.temp b)
    return .load d (match b' with | .temp t => t | .imm _ => b) o w
  | .store b o s w => do
    let b' ← g (.temp b)
    let s ← g s
    return .store (match b' with | .temp t => t | .imm _ => b) o s w
  | .frameAddr d s (some b) => do
    let b' ← g (.temp b)
    return .frameAddr d s (some (match b' with | .temp t => t | .imm _ => b))
  | .frameAddr d s none => return .frameAddr d s none
  | .addr d s => return .addr d s
  | .call d fn args l => do
    let args ← args.mapM g
    let l ← match l with | some l => some <$> g l | none => pure none
    return .call d fn args l

/-- 終端の `map_operands`。 -/
def mapTermM {m : Type → Type} [Monad m] (g : Operand → m Operand) : Term → m Term
  | .branch r a b t e => do let a ← g a; let b ← g b; return .branch r a b t e
  | .jump t => return .jump t
  | .ret (some v) => return .ret (some (← g v))
  | .ret none => return .ret none

/-- `Q.map_operands`。 -/
def mapOperands (g : Operand → Operand) (q : Quad) : Quad := Id.run (mapOperandsM (pure ∘ g) q)
/-- 終端の `map_operands`。 -/
def mapTerm (g : Operand → Operand) (t : Term) : Term := Id.run (mapTermM (pure ∘ g) t)
/-- φ の `map_operands`。 -/
def mapPhi (g : Operand → Operand) (p : Phi) : Phi := { p with args := p.args.map fun (k, v) => (k, g v) }

/-! φ の引数（dict）の操作 -/

/-- `p.args.get(k)`。 -/
def argOf (p : Phi) (k : BlockId) : Option Operand := (p.args.find? (·.1 == k)).map (·.2)

/-- `p.args[k] = v`：あれば置き換え、なければ末尾。 -/
def setArg (p : Phi) (k : BlockId) (v : Operand) : Phi :=
  if p.args.any (·.1 == k) then { p with args := p.args.map fun (k', v') => if k' == k then (k', v) else (k', v') }
  else { p with args := p.args.push (k, v) }

/-- `p.args.pop(k, None)`。 -/
def popArg (p : Phi) (k : BlockId) : Phi := { p with args := p.args.filter (·.1 != k) }

/-! 表示（Python の `show_function`） -/

/-- オペランドの表示。 -/
def showOperand : Operand → String
  | .temp t => s!"%{t}"
  | .imm v => toString v

private def showOpt (o : Option Operand) : String := match o with | some o => showOperand o | none => ""

/-- 実数のオペランドの表示（即値は Python の repr、`Q.show_real`）。 -/
def showReal : Operand → String
  | .temp t => s!"%{t}"
  | .imm v => Real.repr v

/-- 命令の表示。 -/
def showQuad : Quad → String
  | .bin d o a b =>
    if o.isUnary then s!"%{d} = {o.spelling} {if o.realOperands then showReal a else showOperand a}"
    else if o.realOperands then s!"%{d} = {showReal a} {o.spelling} {showReal b}"
    else s!"%{d} = {showOperand a} {o.spelling} {showOperand b}"
  | .copy d x => s!"%{d} = {showOperand x}"
  | .load d b o w => s!"%{d} = load{w} [%{b} + {o}]"
  | .store b o x w => s!"store{w} [%{b} + {o}] = {showOperand x}"
  | .frameAddr d sl b =>
    let wh := match b with | none => "fp" | some b => s!"%{b}"
    s!"%{d} = frameaddr {wh}" ++ (match sl with | none => "" | some s => s!" slot{s}")
  | .addr d n => s!"%{d} = addr {n}"
  | .call d fn args l =>
    let lk := match l with | none => "" | some _ => s!" link {showOpt l}"
    let c := s!"call {fn}({", ".intercalate (args.map showOperand)}){lk}"
    match d with | none => c | some d => s!"%{d} = {c}"
  | .check c r a b => s!"check{c} {showOperand a} {r.spelling} {showOperand b}"

/-- φ の表示。 -/
def showPhi (p : Phi) : String :=
  s!"%{p.dst} = φ(" ++ ", ".intercalate (p.args.toList.map fun (k, v) => s!"B{k}: {showOperand v}") ++ ")"

/-- 終端の表示。 -/
def showTerm : Term → String
  | .branch r a b t e => s!"if {showOperand a} {r.spelling} {showOperand b} goto B{t} else B{e}"
  | .jump t => s!"jump B{t}"
  | .ret none => "ret"
  | .ret (some v) => s!"ret {showOperand v}"

/-- 実数の temp（Python の `fclass.real_temps`、doc/23-real.md §4）：実数を作る・読む演算、`fsig` の
    言う実数の引数・結果・仮引数・戻り値を証拠に、コピーと φ でつながる temp の組（union-find）を
    実数の組とする。 -/
def realTemps (f : Fn) (fsig : HashMap String FSig) : HashSet Temp := Id.run do
  let mut parent : HashMap Temp Temp := {}
  let find (parent : HashMap Temp Temp) (t : Temp) : Temp := Id.run do
    let mut t := t
    -- 止まる：根へ向かう鎖は番号が減り続ける（union は大きい根を小さい根の下に置く）
    for _ in [0:parent.size + 1] do
      match parent[t]? with
      | some p => if p == t then break else t := p
      | none => break
    return t
  let union (parent : HashMap Temp Temp) (a b : Temp) : HashMap Temp Temp :=
    let ra := find parent a
    let rb := find parent b
    if ra == rb then parent else if ra < rb then parent.insert rb ra else parent.insert ra rb
  let mut real : Array Temp := #[]
  let sig := fsig[f.name]?
  if let some (ps, _) := sig then
    for (p, r) in f.params.zip ps do
      if r then real := real.push p
  let tempsOf (os : List Operand) : List Temp := os.filterMap fun o => match o with | .temp t => some t | _ => none
  for x in f.blockList do
    for p in x.phis do
      for (_, v) in p.args do
        if let .temp v := v then parent := union parent p.dst v
    for q in x.body do
      match q with
      | .copy d (.temp s) => parent := union parent d s
      | .bin d op a b =>
        if op.realResult then real := real.push d
        if op.realOperands then real := real ++ (tempsOf [a, b]).toArray
      | .call d fn args _ =>
        if let some (as, r) := fsig[fn]? then
          for (a, ra) in args.zip as do
            if ra then if let .temp t := a then real := real.push t
          if let some d := d then if r then real := real.push d
      | _ => pure ()
    match x.term, sig with
    | .ret (some (.temp v)), some (_, true) => real := real.push v
    | _, _ => pure ()
  let groups : HashSet Temp := real.foldl (fun s t => s.insert (find parent t)) {}
  let mut out : HashSet Temp := {}
  let mut all : Array Temp := f.params.toArray
  for x in f.blockList do
    for p in x.phis do all := (all.push p.dst) ++ (phiUses p).toArray
    for q in x.body do all := all ++ (uses q).toArray ++ (defs q).toArray
    all := all ++ (termUses x.term).toArray
  for t in all do
    if groups.contains (find parent t) then out := out.insert t
  return out

/-- 実数の定数を実数として見せる命令（Python の `show_real_quad`）：実数の temp へのコピー、
    実数の引数、実数の戻り値。でなければ none。 -/
def showRealQuad (q : Quad) (reals : HashSet Temp) (fsig : HashMap String FSig) : Option String :=
  match q with
  | .copy d (.imm v) => if reals.contains d then some s!"%{d} = {Real.repr v}" else none
  | .call d fn args l => match fsig[fn]? with
    | some (as, _) =>
      let lk := match l with | none => "" | some l => s!" link {showOperand l}"
      let shown := (args.zip as).map fun (a, r) => if r then showReal a else showOperand a
      let c := s!"call {fn}({", ".intercalate shown}){lk}"
      some (match d with | none => c | some d => s!"%{d} = {c}")
    | none => none
  | _ => none

/-- 関数の表示（`--dump`）。`fsig`（モジュールの）があれば、実数を使うモジュールの手続きは実数の
    定数を実数として見せる（Python の `show_function(f, m.fsig)`）。 -/
def showFn (f : Fn) (fsig : Option (HashMap String FSig) := none) : String := Id.run do
  let reals : Option (HashSet Temp) := match fsig with
    | some s => if f.fregs then some (realTemps f s) else none
    | none => none
  let sg := fsig.getD {}
  let realRet := match sg[f.name]? with | some (_, r) => r | none => false
  let mut lines : Array String :=
    #[s!"function {f.name}({", ".intercalate (f.params.map (s!"%{·}"))})" ++
      (match f.link with | none => "" | some l => s!" link %{l}")]
  for b in f.blockList do
    lines := lines.push s!"B{b.id}:"
    for p in b.phis do
      let shown := match reals with
        | some rs => if rs.contains p.dst then
            some (s!"%{p.dst} = φ(" ++ ", ".intercalate (p.args.toList.map fun ((k : BlockId), (v : Operand)) => s!"B{k}: {showReal v}") ++ ")")
          else none
        | none => none
      lines := lines.push ("    " ++ shown.getD (showPhi p))
    for q in b.body do
      let shown := match reals with
        | some rs => showRealQuad q rs sg
        | none => none
      lines := lines.push ("    " ++ shown.getD (showQuad q))
    let t := match reals, b.term with
      | some _, .ret (some (.imm v)) => if realRet then s!"ret {Real.repr v}" else showTerm b.term
      | _, _ => showTerm b.term
    lines := lines.push ("    " ++ t)
  return "\n".intercalate lines.toList

/-! 制御フローグラフ（Python の `cfg.py` と `Q.predecessors`） -/

namespace Fn

/-- 各ブロックの前任（`order` の順。Python の `Q.predecessors`）。 -/
def preds (f : Fn) : HashMap BlockId (Array BlockId) := Id.run do
  let mut p : HashMap BlockId (Array BlockId) := f.order.foldl (fun m b => m.insert b #[]) {}
  for b in f.order do
    for s in successors (f.blk b).term do
      p := p.insert s ((p.getD s #[]).push b)
  return p

/-- 入口から到達できるブロック（逆後順）。 -/
def reachable (f : Fn) : Array BlockId := Id.run do
  let mut seen : HashSet BlockId := HashSet.empty.insert f.entry
  let mut post : Array BlockId := #[]
  let mut stack : Array (BlockId × Nat) := #[(f.entry, 0)]
  -- 止まる：作業リスト。各要素は印を付けてから積むので、積むのは要素の数（の 2 倍）まで
  while h : stack.size > 0 do
    let (b, k) := stack[stack.size - 1]
    stack := stack.pop
    let succ := successors (f.blk b).term
    if h2 : k < succ.length then
      stack := stack.push (b, k + 1)
      let s := succ[k]
      if !seen.contains s then
        seen := seen.insert s
        stack := stack.push (s, 0)
    else
      post := post.push b
  return post.reverse

/-- 到達できないブロックを消し、φ から消えた前任の引数を除く。消したブロック（`order` の順）も返す。 -/
def removeUnreachable (f : Fn) : Fn × Array BlockId :=
  let keep : HashSet BlockId := f.reachable.foldl (·.insert ·) {}
  let gone := f.order.filter (!keep.contains ·)
  let f := f.erase (gone.foldl (·.insert ·) {})
  let f := f.order.foldl (init := f) fun f b => f.modify b fun x =>
    if x.phis.isEmpty then x
    else { x with phis := x.phis.map fun p => { p with args := p.args.filter (keep.contains ·.1) } }
  (f, gone)

/-- `jump B` だけのブロックを飛ばす（入口と、φ のあるブロックとその前は除く）。 -/
def threadJumps (f : Fn) : Fn := Id.run do
  let final (f : Fn) (b0 : BlockId) : BlockId := Id.run do
    let mut seen : HashSet BlockId := {}
    let mut b := b0
    let bound := f.order.size + 1
    for step in [0:bound + 1] do
      if step == bound then return fuelOut "Fn.threadJumps"
      let x := f.blk b
      match x.term with
      | .jump nxt =>
        if b == f.entry || !x.body.isEmpty || !x.phis.isEmpty || seen.contains b then return b
        seen := seen.insert b
        if !(f.blk nxt).phis.isEmpty then return b
        b := nxt
      | _ => return b
    return b
  let mut f := f
  for b in f.order do
    let x := f.blk b
    match x.term with
    | .jump t => f := f.set { x with term := .jump (final f t) }
    | .branch r a c th el =>
      let th' := final f th
      let el' := final f el
      f := f.set { x with term := if th' == el' then .jump th' else .branch r a c th' el' }
    | .ret _ => pure ()
  return f

/-- -O0 と同じ整形：ジャンプの短絡、到達不能ブロックの除去。 -/
def tidy (f : Fn) : Fn := (f.threadJumps.removeUnreachable).1

/-- 危険辺（後継が複数のブロックから、前任が複数のブロックへの辺）に、ブロックを置く。 -/
def splitCriticalEdges (f : Fn) : Fn := Id.run do
  let mut preds := f.preds
  let mut f := f
  for b in f.order do
    let x := f.blk b
    let .branch r a c th0 el0 := x.term | continue
    let mut th := th0
    let mut el := el0
    for isThen in [true, false] do
      let s := if isThen then th else el
      if (preds.getD s #[]).size > 1 then
        let (m, f') := f.newBlock
        f := f'.modify m fun y => { y with term := .jump s }
        if isThen then th := m else el := m
        let move (p : Phi) : Phi := match argOf p b with
          | some v => setArg (popArg p b) m v
          | none => p
        f := f.modify s fun y => { y with phis := y.phis.map move }
        preds := preds.insert s ((preds.getD s #[]).map fun p => if p == b then m else p)
    f := f.modify b fun y => { y with term := .branch r a c th el }
  return f

end Fn

end SableC.Opt
