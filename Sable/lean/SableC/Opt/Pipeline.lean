/-
  Pipeline：-O の道筋（doc/17-sablec.md §9、各パスは doc/05・06・19・21 章）。Python の
  `compiler.compile_module`（-O・IRC）と `pipeline.py`。入口は `compile`（-O）と `compileO0`。

    in-place ─ tidy ─ 末尾再帰と展開 ─（関数ごとに）tidy ─ 昇格 ─ SSA ─ スカラー ─ ループ ─ スカラー
      ─（検査器：支配木・厳格 SSA）─ SSA から出る（検査器：並列コピー）─ tidy ─ ラッチの写しの融合
      ─ shrink-wrapping ─ 命令選択 ─ IRC ─ 覗き穴の最適化 ─ 命令のスケジューリング（検査器）─ emit

  関数ごとの道筋は `compileFunction` = `middleEnd` → `selectAndAllocate` → `afterAllocation`。
  教科書の核（SSA、スカラー、ループ、IRC）の外にある -O だけの変形（in-place、展開、昇格、
  ラッチの融合、shrink-wrapping、回転、覗き穴、スケジューリング）は、それぞれのモジュールにある
  （advanced：doc/21-backopt.md）。

  -O のパスは段ごとの並び（`modulePasses`・`beforeSsa`・`ssaPasses`・`outOfSsa`・`selection`・
  `afterAllocationPasses`）にデータとして書き、`run` が走らせる（Python の `pipeline.py`。パスとは
  何かは `Opt/Passes.lean`）。パスを足すには、パスを 1 つ書き、並びのどこかに置く（Python・OCaml と同じ場所に）。
  段ごとのダンプ（`--dump quad,ssa,opt,dessa,asm,alloc,peep,sched`）は Python と同じ形で書く。
  `skip` に挙げたパスは飛ばす（Python の `--skip` と同じ）。
-/
import SableC.Back
import SableC.Opt.Ssa
import SableC.Opt.Loops
import SableC.Opt.Promote
import SableC.Opt.Inline
import SableC.Opt.Inplace
import SableC.Opt.SinCos
import SableC.Opt.Loads
import SableC.Opt.Adce
import SableC.Opt.Dse
import SableC.Opt.Arith
import SableC.Opt.Pre
import SableC.Opt.Backend
import SableC.Opt.Report
import SableC.Opt.Post
import SableC.Opt.Passes
import SableC.Opt.Reassoc
import SableC.Opt.Gvn

namespace SableC.Opt

open Std

/-- ダンプの段（Python の `STAGES`）。 -/
def stages : List String := ["quad", "ssa", "opt", "dessa", "asm", "alloc", "peep", "sched"]

/-- -O の設定。 -/
structure Config where
  k : Nat := 25
  skip : List String := []
  dumps : List String := []
  /-- 試験用：最初の関数の頭で `fuelOut` を呼ぶ（燃料が尽きたときの道を試す。§9.5）。sablec は
      環境変数 `SABLEC_DEBUG_FUEL_OUT` があればこれを立てる。 -/
  debugFuelOut : Bool := false
  /-- 試験用：割付けの色を全て 1 つのレジスタにする（検査器が退ける証明書。`--verify` の終了コード 3 の道）。
      sablec は環境変数 `SABLEC_DEBUG_BAD_COLOUR` があればこれを立てる。 -/
  debugBadColour : Bool := false
  /-- 証明書の JSON を作るか（`--cert`・`--verify`）。 -/
  cert : Bool := false
  /-- 記録を取るか（`--viz`）。 -/
  trace : Bool := false
  /-- `--verify`：証明書に書く検査（最適化の後の支配木と SSA、並行コピー、割付け）で止まらず、
      全てを書いてから `--verify` が証明書を検査する（Python と同じく `certificate REJECTED`、終了コード 3）。
      証明書に入らない検査（作ったばかりの SSA とその支配木、届く定義）はこれまで通りその場で止まる。 -/
  verify : Bool := false
  /-- SSA の上のパスの後ごとに SSA を確かめる（sablec は環境変数 `SABLE_CHECK_PASSES` があればこれを立てる）。 -/
  checkPasses : Bool := false

/-- 関数ごとの報告（Python の `Output.stats`・`Output.cert` の 1 関数分・`Output.trace` の 1 関数分）。 -/
structure FnReport where
  name : String
  /-- `--stats` の `名前=値`（Python の dict の順、値は Python の `str`）。 -/
  stats : Array (String × String) := #[]
  /-- 証明書（`cert` のとき）。 -/
  cert : Option PyJson.Value := none
  /-- 記録（`trace` のとき）。 -/
  trace : Option PyJson.Value := none

/-- -O の出力：アセンブリと、段ごとのダンプ（関数ごとの文字列）と、関数ごとの報告。 -/
structure Output where
  asm : String
  dumps : List (String × Array String)
  fns : Array FnReport := #[]

/-- 後半の誤りか、-O の段の誤り。 -/
abbrev OptM := StateT (HashMap String (Array String)) (Except String)

private def dump (c : Config) (stage : String) (s : String) : OptM Unit :=
  if c.dumps.contains stage then modify fun m => m.insert stage ((m.getD stage #[]).push s) else pure ()

private def lift {α : Type} (e : Except BackError α) : OptM α :=
  match e with
  | .ok a => pure a
  | .error err => throw (toString err)

/-- モジュールのパスの文脈：手続きと、実数の手続きの型。 -/
structure ModuleCtx where
  m : Module
  fns : Array Fn
  fsig : HashMap String FSig

/-- SSA でない 1 つの手続き（段 `quad`）と、そのパスの決めたこと。 -/
structure Routine where
  fn : Fn
  promo : Promotion
  /-- フレームを作るブロック（shrink-wrap したとき）。 -/
  wrap : Option BlockId := none
  /-- shrink-wrapping の前の形（割付けの後に shrink-wrap をやめるときに戻す）。 -/
  unwrapped : Fn

/-- SSA の手続きのループの森（前ヘッダ付き）と支配木。 -/
structure LoopCtx where
  fn : Fn
  loops : Array Loop
  dom : DomInfo

/-- -O が命令選択と emit に頼むこと（`Select.Tuning`）：段 `select` のパスがこれを立てる。 -/
structure Choices where
  fns : Array Fn
  exports : List String
  rotate : Bool := false
  hoist : Bool := false
  near : List String := []
  light : Bool := false

/-- 1 つの手続きの割り付けた命令と、そのパスの知ること。 -/
structure Code where
  code : Array Assem.Instr
  colour : HashMap Temp Temp
  copies : HashSet Temp
  spills : HashSet SlotId

/-- モジュールのパスの、手続きごとの数。 -/
private def byRoutine (name : String) (counts : HashMap String Nat) : Report :=
  .byRoutine (counts.toArray.map fun (r, n) => (r, #[(name, n)]))

/-- SSA の上の、何かを変えたかを返すパス。 -/
private def onSsa (name doc : String) (run : Fn → Fn × Bool) : Pass Fn :=
  { info := { name, level := .ssa, doc }, run := fun f => let (f, c) := run f; (f, .changed c) }

private def inplacePass : Pass ModuleCtx :=
  { info := { name := "inplace", level := .module, doc := "strings and sets updated in place (ch. 21 §6)",
              stats := ["inplace"] }
    run := fun c => let (fns, places) := inplaceModule c.fns c.m.data; ({ c with fns }, byRoutine "inplace" places) }

/-- 全ての手続きを tidy する（後のパスは tidy した手続きを望む）。 -/
private def tidyPass : Pass ModuleCtx :=
  { info := { name := "tidy", level := .module,
              doc := "jumps to empty blocks bypassed, unreachable blocks removed (ch. 3 §12)" }
    run := fun c => ({ c with fns := c.fns.map Fn.tidy }, .nothing) }

private def tailrecPass : Pass ModuleCtx :=
  { info := { name := "tailrec", level := .module, doc := "tail recursion made a loop (ch. 21 §5)",
              stats := ["tail"] }
    run := fun c => let (fns, tails) := tailrecModule c.fns; ({ c with fns }, byRoutine "tail" tails) }

private def sincosPass : Pass ModuleCtx :=
  { info := { name := "sincos", level := .module,
              doc := "a Sin and a Cos of one value made one SinCos call (ch. 23 §6)" }
    run := fun c => let (fns, fsig) := sincosModule c.fns c.fsig; ({ c with fns, fsig }, .nothing) }

private def inlinePass : Pass ModuleCtx :=
  { info := { name := "inline", level := .module, doc := "small and nested routines inlined (ch. 21 §5, §8)",
              stats := ["inlined"] }
    run := fun c =>
      -- 末尾再帰はそれだけのパス（tailrec）
      let tails := c.fns.foldl (fun t f => t.insert f.name 0) {}
      let (fns, calls) := inlineModule c.fns c.m.exports c.m.main (some tails)
      ({ c with fns }, byRoutine "inlined" (calls.fold (fun t r (_, n) => t.insert r n) {})) }

/-- モジュール全体のパス（手続きをコンパイルする前）。末尾再帰が先（枠の場所がある手続きは飛ばし、
    対を作るとその場所ができる）。Sin と Cos の対は展開の前に作る（展開した本体は 2 つの間でブロックを
    切る。23 章 §6）。 -/
def modulePasses : List (Step ModuleCtx) :=
  [.pass inplacePass, .pass tidyPass, .pass tailrecPass, .pass sincosPass, .pass inlinePass]

/-- SSA を作る前。 -/
def beforeSsa : List (Step Routine) :=
  [.pass { info := { name := "promote", level := .quad,
                     doc := "variables shared with nested routines promoted to temps (ch. 19)" }
           run := fun r => ({ r with fn := r.promo.rewrite r.fn }, .nothing) }]

private def dcePass : Pass Fn := onSsa "dce" "dead code elimination (ch. 5 §4)" dce

/-- スカラーのパスを、どれも何も変えなくなるまで（10 回まで）繰り返す。`gvn` は `dvnt`（§3）の
    見つけるものを全て見つけるので、その代わりに走る（26 章 §2）。どのパスも何かを変えるたびに
    関数を小さくするか定数に近づけるので、実際には数回で不動点に着く。上限は保険で、届いても誤りでは
    ない（そこまでの結果を使う）。 -/
def scalarPasses : Step Fn :=
  let copypropPass := onSsa "copyprop" "copy propagation (ch. 5 §2)" copyprop
  .fixpoint 10 [
    onSsa "sccp" "sparse conditional constant propagation (ch. 5 §1)" sccp,
    copypropPass,
    onSsa "reassoc" "sums and products of integers reassociated by rank (ch. 26 §1)" reassoc,
    onSsa "gvn" "optimistic global value numbering, through φ (ch. 26 §2)" gvn,
    onSsa "loadvn" "value numbering of loads (ch. 21 §10)" loadvn,
    onSsa "divconst" "multiplication and division by constants as shifts and multiplications (ch. 21 §11)"
      divconst,
    onSsa "divchecks" "division-by-zero checks of divisors known not to be 0 removed (ch. 21 §12)" divchecks,
    onSsa "pre" "partial redundancy elimination by lazy code motion (ch. 24)" pre,
    copypropPass,
    dcePass,
    onSsa "adce" "aggressive dead code elimination: branches no live code depends on removed (ch. 5 §8)" adce,
    onSsa "dse" "stores overwritten or never read again removed (ch. 5 §9)" dse,
    onSsa "deadslots" "stores to slots never read again removed (ch. 23 §6)" deadslots]

/-- ループの森の上の、数を 1 つ返すパス。 -/
private def onLoops (name doc stat : String) (run : LoopCtx → Fn × Nat) : Pass LoopCtx :=
  { info := { name, level := .loops, doc, stats := [stat] }
    run := fun x => let (fn, n) := run x; ({ x with fn }, .counts #[(stat, n)]) }

/-- ループのパスを、ループの森の上で 1 度ずつ。 -/
def loopPasses : Step Fn :=
  .nest { name := "loops", level := .ssa, stats := ["loops"],
          doc := "the loop forest with preheaders, for the loop passes (ch. 6 §1-§3)" }
    (fun f => let (fn, loops, dom) := loopsWithPreheaders f; ({ fn, loops, dom }, #[("loops", loops.size)]))
    (·.fn)
    [onLoops "licm" "loop-invariant code motion (ch. 6 §4)" "licm" fun x => licm x.fn x.loops,
     onLoops "checkelim" "range checks an induction variable always passes removed (ch. 6 §6)" "checks"
       fun x => checkelim x.fn x.loops x.dom,
     onLoops "strength" "strength reduction (ch. 6 §7)" "strength" fun x => strengthReduce x.fn x.loops x.dom,
     { info := { name := "ivpointers", level := .loops,
                 doc := "addresses as induction variables, exit tests replaced (LFTR; ch. 21 §4)",
                 stats := ["pointers", "lftr"] }
       run := fun x => let (fn, p, t) := ivpointers x.fn x.loops x.dom
         ({ x with fn }, .counts #[("pointers", p), ("lftr", t)]) }]

/-- SSA の上のパス（Python の `pipeline.SSA`）。 -/
def ssaPasses : List (Step Fn) :=
  [scalarPasses, loopPasses, scalarPasses,
   .pass (onSsa "addrfold" "address arithmetic folded into loads and stores (ch. 5 §5)" addrfold),
   .pass dcePass]

/-- SSA から出た後。shrink-wrapping がうまく行かなければ、peel_entry も戻す。 -/
def outOfSsa : List (Step Routine) :=
  [.pass { info := { name := "merge", level := .quad, doc := "the copies at a loop's latch merged (ch. 21 §7)",
                     stats := ["merged"] }
           run := fun r => let (fn, n) := mergeLatchCopies r.fn; ({ r with fn }, .counts #[("merged", n)]) },
   .pass { info := { name := "wrap", level := .quad,
                     doc := "shrink-wrapping: the frame set up only where it is needed (ch. 21 §3, §9)" }
           run := fun r => match shrinkWrap r.fn with
             | some (fn, w) => ({ r with fn, wrap := some w, unwrapped := r.fn }, .nothing)
             | none => ({ r with unwrapped := r.fn }, .nothing) }]

/-- 命令選択と emit の選ぶことを 1 つ立てるパス。 -/
private def switch (name doc : String) (set : Choices → Choices) : Step Choices :=
  .pass { info := { name, level := .select, doc }, run := fun c => (set c, .nothing) }

/-- 命令選択と emit に頼むこと。 -/
def selection : List (Step Choices) :=
  [switch "near" "calls to the routines in reach made with jal (ch. 21 §2)"
     fun c => { c with near := nearRoutines c.fns c.exports },
   switch "rotate" "loops rotated in the block order (ch. 21 §1)" ({ · with rotate := true }),
   switch "hoist" "the constants a loop uses built before it (ch. 21 §2)" ({ · with hoist := true }),
   switch "light" "small frames set up with fewer instructions (ch. 21 §3)" ({ · with light := true })]

/-- 割り付けた命令の上のパス：覗き穴の最適化、そして命令のスケジューリング。 -/
def afterAllocationPasses : List (Step Code) :=
  [.pass { info := { name := "peephole", level := .code,
                     doc := "peephole optimisation of the allocated code (ch. 21 §17)", stats := ["peephole"] }
           run := fun c => let (code, n) := Post.peephole c.code c.colour c.copies c.spills
             ({ c with code }, .counts #[("peephole", n)]) },
   .pass { info := { name := "sched", level := .code, doc := "instruction scheduling (ch. 21 §18)",
                     stats := ["scheduled"] }
           run := fun c => let (code, n) := Post.schedule c.code c.colour
             ({ c with code }, .counts #[("scheduled", n)]) }]

/-- 全てのパスと入れ子（走る順。`--list-passes`）。 -/
def passInfos : List Info :=
  infos modulePasses ++ infos beforeSsa ++ infos ssaPasses ++ infos outOfSsa ++ infos selection ++
    infos afterAllocationPasses

/-- -O のパスの名前（`--skip` に書くもの）。 -/
def passNames : List String := passInfos.map (·.name)

/-- φ と本体の quad の数（`--stats` の quads）。 -/
private def quadCount (f : Fn) : Nat := f.blockList.foldl (fun n x => n + x.body.size + x.phis.size) 0

/-- 割付けの数（`--stats` の rounds・spilled・coalesced）。 -/
private def allocStats (r : Regalloc.Result) : Array (String × String) :=
  #[("rounds", toString r.rounds), ("spilled", toString r.spilled.size), ("coalesced", toString r.coalesced)]

/-- 検査器の退けた検査の名前（誤りの文のため）。 -/
private def failedChecks (checks : List (String × Bool)) : String :=
  ", ".intercalate (checks.filter (!·.2) |>.map (·.1))

/-- SSA の段（`middleEnd`）の結果：SSA から出た関数と、証明書・報告のための物。 -/
private structure MiddleEnd where
  /-- SSA から出て、tidy・ラッチの写しの融合・shrink-wrapping をした関数。 -/
  fn : Fn
  /-- shrink-wrapping の前の形（割付けの後に shrink-wrap をやめるときに戻す）。 -/
  unwrapped : Fn
  /-- フレームを作るブロック（shrink-wrap したとき）。 -/
  wrap : Option BlockId
  domCert : Sable.DomCert
  ssaCert : Sable.SSACert
  copyCerts : Array Sable.PCopyCert
  /-- `--stats` のうち、割付けより前のもの。 -/
  stats : Array (String × String)
  /-- `--viz` の記録（`trace` のときだけ中身がある）。 -/
  quadShown : String := ""
  ssaShown : String := ""
  optShown : String := ""
  domTrace : PyJson.Value := .null

/-- 作ったばかりの SSA を検査器にかける（最適化が誤りを隠す前に）：φ を置くのに使った支配木、厳格
    SSA、そして各使用が、付け替える前の関数でそこに届く定義を表すか（φ の不足、付け替えの誤り）。
    証明書に入らないので、`--verify` でもここで止まる。 -/
private def checkBuiltSsa (f : Fn) (d : DomInfo) (renamed : Fn) : OptM Unit := do
  if !Sable.checkDom (domCert f d) then throw s!"{f.name}: dominator tree of SSA construction rejected by the checker"
  let sc := ssaCert f d
  if !Sable.checkSSAF sc then
    throw s!"{f.name}: SSA (as built) rejected by the checker: {failedChecks (Sable.ssaChecksF sc)}"
  if let some e := reachingCheck renamed f then throw s!"{f.name}: SSA construction: {e}"

/-- 最適化した SSA を検査器にかけ（支配木と厳格 SSA）、SSA から出る（並列コピーも検査する）。
    `--verify` なら止まらず、証明書に書いて後で検査する。 -/
private def checkAndDestruct (c : Config) (f : Fn) :
    OptM (Fn × Sable.DomCert × Sable.SSACert × Array Sable.PCopyCert) := do
  let d := dominators f
  let dc := domCert f d
  if !c.verify && !Sable.checkDom dc then throw s!"{f.name}: dominator tree rejected by the checker"
  let sc := ssaCert f d
  if !c.verify && !Sable.checkSSAF sc then
    throw s!"{f.name}: SSA rejected by the checker: {failedChecks (Sable.ssaChecksF sc)}"
  let (f, pcs) ← match destruct f with
    | .ok r => pure r
    | .error e => throw s!"{f.name}: {e}"
  for pc in pcs do
    if !c.verify && !Sable.checkPCopy pc then throw s!"{f.name}: parallel copy rejected by the checker"
  return (f, dc, sc, pcs)

/-- `SABLE_CHECK_PASSES`（`Config.checkPasses`）のとき、SSA の上のパスの後ごとに、関数がまだ厳格な
    SSA かを検査器で確かめる（新しいパスを書くときのため）。 -/
private def checkAfter (c : Config) (name : String) (f : Fn) : OptM Unit := do
  if c.checkPasses then
    let sc := ssaCert f (dominators f)
    if !Sable.checkSSAF sc then
      throw s!"{f.name}: not in SSA after {name}: {failedChecks (Sable.ssaChecksF sc)}"

/-- 1 関数の SSA の段（Python の `compile_module` の、命令選択より前）：
    tidy → 昇格 → SSA を作る（検査）→ 最適化 → SSA から出る（検査）→ tidy → ラッチの写しの融合
    → shrink-wrapping。 -/
private def middleEnd (c : Config) (promo : Promotion) (showFn : Fn → String) (pre : Array (String × String))
    (f0 : Fn) : OptM MiddleEnd := do
  let f := f0.tidy
  dump c "quad" (showFn f)
  let quadShown := if c.trace then showFn f else ""
  let (r, _) := runPure c.skip beforeSsa { fn := f, promo, unwrapped := f }
  let f := r.fn

  let (f, dBuild, renamed) := buildPre f
  checkBuiltSsa f dBuild renamed
  let domTrace := if c.trace then Report.domTrace f dBuild else .null
  dump c "ssa" (showFn f)
  let ssaShown := if c.trace then showFn f else ""

  let before := quadCount f
  let (f, s, _) ← run c.skip (checkAfter c) ssaPasses f {}
  let stats := pre ++ s.counts.map (fun (k, n) => (k, toString n)) ++ #[("quads", s!"({before}, {quadCount f})")]
  dump c "opt" (showFn f)
  let optShown := if c.trace then showFn f else ""

  let (f, dc, sc, pcs) ← checkAndDestruct c f
  let f := f.tidy
  let (r, late) := runPure c.skip outOfSsa { fn := f, promo, unwrapped := f }
  dump c "dessa" (showFn r.fn)
  return { fn := r.fn, unwrapped := r.unwrapped, wrap := r.wrap, domCert := dc, ssaCert := sc, copyCerts := pcs,
           stats := stats ++ late.map (fun (k, n) => (k, toString n)), quadShown, ssaShown, optShown, domTrace }

/-- 命令選択と割付けの、最後に受け入れた 1 回。 -/
private structure Allocated where
  /-- 割付けで足したスロットと temp を入れた関数。 -/
  fn : Function
  /-- 選択した命令（割付けの前）。 -/
  selected : Array Assem.Instr
  alloc : Regalloc.Result

/-- 選び直しの回数の上限：選び直すのは高々 2 度（shrink-wrap をやめる、長い条件分岐にする）なので、
    3 回目の選択で必ず決まる。1 回の余裕を持たせる。 -/
private def selectionTries : Nat := 4

/-- 命令選択と IRC（Python の `compile_module` の、選択から割付けまで）。短い条件分岐で選び、割り
    付けた関数が届かなければ長い形で選び直す。shrink-wrap した手続きのフレームなしの部分が（spill で）
    フレームを使えば、shrink_wrap の前の形で選び直す（Python と同じ順）。割付けは検査器にかける
    （`--verify` なら証明書で後に）。 -/
private def selectAndAllocate (c : Config) (ch : Choices) (fsig : HashMap String FSig)
    (showFn : Fn → String) (m : MiddleEnd) (colours : List Temp) (nextSlot0 : Nat) : OptM Allocated := do
  let callee := Assem.CALLEE.filter colours.contains
  let fcallee := if m.fn.fregs then Assem.FCALLEE.filter (Assem.fcolours c.k).contains else []
  let mut f := m.fn
  let mut wrap := m.wrap
  let mut long := false
  -- 選び直すときは、前の割付けが足したスロットの後から番号を振る（Python と同じ）
  let mut nextSlot := nextSlot0
  let mut last : Option Allocated := none
  for step in [0:selectionTries + 1] do
    if step == selectionTries then
      throw s!"internal error: {f.name}: selection did not settle in {selectionTries} tries"
    let (order, flip) := if ch.rotate then rotatedLayout f
      else (match Cfg.layout f.toFunction with | .ok o => o | .error _ => f.reachable, {})
    let (homes, room) := if ch.hoist then hoistHomes f callee.length else ({}, {})
    let tune : Select.Tuning := { order, flip, homes, room, near := ch.near, wrap }
    let fn := f.toFunction
    let (instrs, nt, freal) ← lift (Select.select fn (callee ++ fcallee) long (some tune) fsig)
    let r ← lift (Regalloc.allocate fn.name instrs c.k nt nextSlot (tuned := true) (trace := c.trace)
      (fregs := fn.fregs) (freal0 := freal))
    let r := if c.debugBadColour then { r with colour := r.colour.map fun (t, _) => (t, colours.headD t) } else r
    let result := Regalloc.applyColour r.code r.colour
    let cert := Regalloc.certificate r.code r.colour colours result r.remat r.input r.removed r.phys r.classes
    if !c.verify && !Sable.checkRegalloc cert then
      throw (toString (BackError.rejected fn.name ((Sable.regallocChecks cert).filter (!·.2) |>.map (·.1))))
    let f' := { fn with slots := fn.slots ++ r.newSlots, nextTemp := r.nextTemp }
    last := some { fn := f', selected := instrs, alloc := r }
    nextSlot := r.nextSlot

    if wrap.isSome && !wrapOk fn.name r.code then
      wrap := none                                 -- shrink_wrap の前の形
      f := m.unwrapped
      modify fun d => match d["dessa"]? with
        | some a => if a.isEmpty then d else d.insert "dessa" (a.set! (a.size - 1) (showFn f))
        | none => d
    else if long || !Back.outOfReach f' result then break
    else
      long := true
      f := { f with nextTemp := r.nextTemp }
  let some a := last | throw s!"{f.name}: no selection"
  return a

/-- 割付けの後の -O（`afterAllocation` の並び。21 章 §17、§18）：覗き穴の最適化、そして命令の
    スケジューリング。それぞれの後にダンプを書く。証明書は
    割付けの出力のもの（検査済み）のままで、この 2 つは入らない。変形した後の命令は、色の塗り方が
    今も正しいこと（生存、干渉、`result`）だけを同じ検査器で確かめる。意味が変わらないことは
    確かめない（21 章 §19）。返すのは命令と、覗き穴・スケジューリングの数。 -/
private def afterAllocation (c : Config) (name : String) (r0 : Regalloc.Result) (colours : List Temp)
    (shown : Array Assem.Instr → String) : OptM (Regalloc.Result × Counts) := do
  let cm : HashMap Temp Temp := r0.colour.foldl (fun m (t, x) => m.insert t x) {}
  let copies : HashSet Temp := r0.remat.foldl (fun s (_, _, cs) => cs.foldl (·.insert ·) s) {}
  let spills : HashSet SlotId := r0.newSlots.foldl (fun s x => s.insert x.id) {}
  let after (pass : String) (x : Code) : OptM Unit :=
    dump c (if pass == "peephole" then "peep" else "sched") (shown x.code)
  let (x, s, _) ← run c.skip after afterAllocationPasses { code := r0.code, colour := cm, copies, spills } {}
  let r := { r0 with code := x.code }

  -- 変形した後の命令の証明書：`remat` も `removed` も載せず、`input` はその命令列自身（作り直しはなく、
  -- (h) の対応は自明）。証明書（`--cert`、`--verify`）には入らないので、`--verify` でも止めずに確かめる
  -- （外の検査器はこれを見ないため）。外れれば内部の誤りで、終了コード 1。試験用に色を壊したとき
  -- （`debugBadColour`）だけは、`--verify` の道（証明書の拒否、終了コード 3）を見るために確かめない
  let result := Regalloc.applyColour r.code r.colour
  let post := Regalloc.certificate r.code r.colour colours result #[] r.code #[] r.phys r.classes
  if !c.debugBadColour && !Sable.checkRegalloc post then
    throw (toString (BackError.rejected name ((Sable.regallocChecks post).filter (!·.2) |>.map (·.1))))
  return (r, s.counts)

/-- 1 関数を割付けまで（Python の compile_module の、関数ごとの -O の部分）：
    `middleEnd`（SSA と最適化）→ `selectAndAllocate`（命令選択と IRC）→ `afterAllocation`
    （覗き穴とスケジューリング）。`pre` は関数より前の `--stats`（inplace・tail・inlined）。
    返すのは関数、色を塗った命令、次のスロット、報告。 -/
def compileFunction (c : Config) (promo : Promotion) (ch : Choices) (f0 : Fn) (nextSlot : Nat)
    (pre : Array (String × String) := #[]) (fsig : HashMap String FSig := {}) :
    OptM (Function × Array Assem.Instr × Nat × FnReport) := do
  let showFn (f : Fn) := showFn f (some fsig)
  let f0 : Fn := if c.debugFuelOut then fuelOut "debug (SABLEC_DEBUG_FUEL_OUT)" else f0
  let m ← middleEnd c promo showFn pre f0
  let colours ← lift (Assem.colours c.k)
  let a ← selectAndAllocate c ch fsig showFn m colours nextSlot

  let phys := a.fn.phys
  let cm : HashMap Temp Temp := a.alloc.colour.foldl (fun m (t, x) => m.insert t x) {}
  let shown (code : Array Assem.Instr) := "\n".intercalate (code.toList.map (Assem.formatInstr · (cm[·]?) phys))
  let showPlain (code : Array Assem.Instr) := code.map fun i => Assem.formatInstr i (phys := phys)
  dump c "asm" ("\n".intercalate (showPlain a.selected).toList)
  dump c "alloc" (shown a.alloc.code)
  let (r, late) ← afterAllocation c a.fn.name a.alloc colours shown
  let result := Regalloc.applyColour r.code r.colour

  let name := a.fn.name
  let report : FnReport := {
    name
    stats := m.stats ++ allocStats r ++ late.map fun (k, n) => (k, toString n)
    cert := if c.cert then some (.obj #[("name", .str name), ("dom", Report.dom m.domCert),
      ("ssa", Report.ssa m.ssaCert), ("pcopies", .arr (m.copyCerts.map Report.pcopy)),
      ("regalloc", Report.regallocOf a.alloc colours)]) else none
    trace := if c.trace then some (.obj #[("name", .str name), ("quad", .str m.quadShown),
      ("dom", m.domTrace), ("ssa", .str m.ssaShown), ("opt", .str m.optShown),
      ("select", .arr ((showPlain a.selected).map .str)),
      ("regalloc", Report.regallocTrace a.alloc),
      ("sched", .arr ((showPlain result).map .str))])
      else none }
  return (a.fn, result, r.nextSlot, report)

/-- モジュール全体を -O でコンパイルする。 -/
def compile (m : Module) (c : Config) : Except String Output := do
  let go : OptM (String × Array FnReport) := do
    let mut nextSlot := Back.firstSpillSlot m
    let mut fs : Array Function := #[]
    let mut codes : Array (Array Assem.Instr) := #[]
    let mut reports : Array FnReport := #[]
    -- モジュール全体のパス：in-place の更新、tidy、末尾再帰と展開（Python の compile_module の頭）
    -- モジュール全体のパス（`modulePasses`）、命令選択と emit に頼むこと（`selection`）
    let (mc, ms, _) := Id.run (run c.skip (fun _ _ => pure ()) modulePasses
      { m, fns := m.functions.map Fn.ofFunction, fsig := m.fsig } {})
    let (fns, fsig) := (mc.fns, mc.fsig)
    let (ch, _) := runPure c.skip selection { fns, exports := m.exports.toList }
    -- モジュール全体の事実（どの関数も変える前に。19 章）
    let promo := Promotion.make fns
    for f in fns do
      let pre := (zeros modulePasses).add (ms.routines.getD f.name #[]) |>.map fun (k, n) => (k, toString n)
      let (f', code, ns, rep) ← compileFunction c promo ch f nextSlot pre fsig
      nextSlot := ns
      fs := fs.push f'
      codes := codes.push code
      reports := reports.push rep
    return (← lift (Emit.emitModule { m with functions := fs, fsig } codes (light := ch.light)), reports)
  let ((asm, fns), ds) ← go.run {}
  return { asm, dumps := stages.filterMap fun s => (ds[s]?).map (s, ·), fns }

/-- モジュール全体を -O0 でコンパイルする（`Back.compile` と同じ .s）。ダンプは Python の -O0 と同じく
    quad・asm・alloc の段だけ。 -/
def compileO0 (m : Module) (c : Config) (runtime : Bool := true) : Except String Output := do
  let go : OptM (String × Array FnReport) := do
    let mut nextSlot := Back.firstSpillSlot m
    let mut fs : Array Function := #[]
    let mut codes : Array (Array Assem.Instr) := #[]
    let mut reports : Array FnReport := #[]
    let colours ← lift (Assem.colours c.k)
    for f0 in m.functions do
      let f ← lift (Cfg.tidy f0)
      let quadShown := showFn (Fn.ofFunction f) (some m.fsig)
      dump c "quad" quadShown
      let (f', code, ns, instrs, r) ← lift (Back.compileFunction f c.k nextSlot (trace := c.trace) (check := !c.verify)
        (tidied := true) (fsig := m.fsig))
      nextSlot := ns
      fs := fs.push f'
      codes := codes.push code
      let cm : HashMap Temp Temp := r.colour.foldl (fun m (t, x) => m.insert t x) {}
      let phys := f.phys
      dump c "asm" ("\n".intercalate (instrs.toList.map (Assem.formatInstr · (phys := phys))))
      dump c "alloc" ("\n".intercalate (r.code.toList.map (Assem.formatInstr · (cm[·]?) phys)))
      reports := reports.push {
        name := f.name, stats := allocStats r
        cert := if c.cert then some (.obj #[("name", .str f.name), ("regalloc", Report.regallocOf r colours)]) else none
        trace := if c.trace then some (.obj #[("name", .str f.name), ("quad", .str quadShown),
          ("select", .arr (instrs.map fun i => .str (Assem.formatInstr i (phys := phys)))),
          ("regalloc", Report.regallocTrace r)])
          else none }
    return (← lift (Emit.emitModule { m with functions := fs } codes runtime), reports)
  let ((asm, fns), ds) ← go.run {}
  return { asm, dumps := stages.filterMap fun s => (ds[s]?).map (s, ·), fns }

end SableC.Opt
