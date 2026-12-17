/-
  Pipeline：-O の道筋。Python の `compiler.compile_module`（-O・IRC）と `pipeline.optimize`。

    in-place ─ tidy ─ 末尾再帰と展開 ─（関数ごとに）tidy ─ 昇格 ─ SSA ─ スカラー ─ ループ ─ スカラー
      ─（検査器：支配木・厳格 SSA）─ SSA から出る（検査器：並列コピー）─ tidy ─ ラッチの写しの融合
      ─ shrink-wrapping ─ 命令選択 ─ IRC ─ 覗き穴の最適化 ─ 命令のスケジューリング（検査器）─ emit

  段ごとのダンプ（`--dump quad,ssa,opt,dessa,asm,alloc,peep,sched`）は Python と同じ文字列になる。
  `skip` に挙げたパスは飛ばす（Python 側は `lean/tests/pyopt.py --skip` が同じものを飛ばす）。
-/
import SableC.Back
import SableC.Opt.Ssa
import SableC.Opt.Loops
import SableC.Opt.Promote
import SableC.Opt.Inline
import SableC.Opt.Inplace
import SableC.Opt.SinCos
import SableC.Opt.Loads
import SableC.Opt.Arith
import SableC.Opt.Backend
import SableC.Opt.Report
import SableC.Opt.Post

namespace SableC.Opt

open Std

/-- -O のパスの名前（`--skip` に書くもの）。 -/
def passNames : List String :=
  ["inplace", "inline", "sincos", "promote", "sccp", "copyprop", "dvnt", "loadvn", "divconst", "divchecks", "dce", "deadslots",
   "addrfold", "loops", "licm",
   "checkelim", "strength", "ivpointers", "merge", "wrap", "rotate", "hoist", "near", "light", "peephole", "sched"]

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

/-- パスを 1 つ（`skip` にあれば何もしない）。 -/
def Config.run (c : Config) (name : String) (p : Fn → Fn × Bool) (f : Fn) : Fn × Bool :=
  if c.skip.contains name then (f, false) else p f

/-- スカラーのパスを、どれも何も変えなくなるまで（10 回まで）繰り返す（Python の `pipeline.scalar`）。 -/
def scalar (c : Config) (f0 : Fn) : Fn := Id.run do
  let mut f := f0
  for _ in [0:10] do
    let mut changed := false
    for (n, p) in [("sccp", sccp), ("copyprop", copyprop), ("dvnt", dvnt), ("loadvn", loadvn),
        ("divconst", divconst), ("divchecks", divchecks), ("copyprop", copyprop), ("dce", dce),
        ("deadslots", deadslots)] do
      let (f', ch) := c.run n p f
      f := f'
      changed := changed || ch
    if !changed then break
  return f

/-- ループの最適化（Python の `pipeline.loops`）。数えたもの（`--stats`）も、Python の dict の順に返す。 -/
def loops (c : Config) (f : Fn) : Fn × Array (String × Nat) := Id.run do
  let zero := #[("loops", 0), ("licm", 0), ("checks", 0), ("strength", 0), ("pointers", 0), ("lftr", 0)]
  if c.skip.contains "loops" then return (f, zero)
  let (f, ls, d) := loopsWithPreheaders f
  let (f, nl) := if c.skip.contains "licm" then (f, 0) else licm f ls
  let (f, nc) := if c.skip.contains "checkelim" then (f, 0) else checkelim f ls d
  let (f, ns) := if c.skip.contains "strength" then (f, 0) else strengthReduce f ls d
  let (f, np, nt) := if c.skip.contains "ivpointers" then (f, 0, 0) else ivpointers f ls d
  return (f, #[("loops", ls.size), ("licm", nl), ("checks", nc), ("strength", ns), ("pointers", np), ("lftr", nt)])

/-- SSA の上のパス（Python の `pipeline.optimize`）。返す数は `loops` のもの。 -/
def optimize (c : Config) (f : Fn) : Fn × Array (String × Nat) :=
  let f := scalar c f
  let (f, st) := loops c f
  let f := scalar c f
  let f := (c.run "addrfold" addrfold f).1
  ((c.run "dce" dce f).1, st)

/-- φ と本体の quad の数（`--stats` の quads）。 -/
private def quadCount (f : Fn) : Nat := f.blockList.foldl (fun n x => n + x.body.size + x.phis.size) 0

/-- 割付けの数（`--stats` の rounds・spilled・coalesced）。 -/
private def allocStats (r : Regalloc.Result) : Array (String × String) :=
  #[("rounds", toString r.rounds), ("spilled", toString r.spilled.size), ("coalesced", toString r.coalesced)]

/-- 1 関数を割付けまで（Python の compile_module の、関数ごとの -O の部分）。`pre` は関数より前の
    `--stats`（inplace・tail・inlined）。 -/
def compileFunction (c : Config) (promo : Promotion) (near : List String) (f0 : Fn) (nextSlot0 : Nat)
    (pre : Array (String × String) := #[]) (fsig : HashMap String FSig := {}) :
    OptM (Function × Array Assem.Instr × Nat × FnReport) := do
  let showFn (f : Fn) := showFn f (some fsig)
  let f0 : Fn := if c.debugFuelOut then fuelOut "debug (SABLEC_DEBUG_FUEL_OUT)" else f0
  let f := f0.tidy
  dump c "quad" (showFn f)
  let quadShown := if c.trace then showFn f else ""
  let f := if c.skip.contains "promote" then f else promo.rewrite f
  let (f, dBuild, renamed) := buildPre f
  -- 検査器：φ を置くのに使った支配木と、できたばかりの SSA（最適化が誤りを隠す前に）。そして
  -- 各使用が、付け替える前の関数でそこに届く定義を表すか（φ の不足、付け替えの誤り）
  if !Sable.checkDom (domCert f dBuild) then throw s!"{f.name}: dominator tree of SSA construction rejected by the checker"
  let sc0 := ssaCert f dBuild
  if !Sable.checkSSAF sc0 then
    throw s!"{f.name}: SSA (as built) rejected by the checker: {", ".intercalate ((Sable.ssaChecksF sc0).filter (!·.2) |>.map (·.1))}"
  if let some e := reachingCheck renamed f then throw s!"{f.name}: SSA construction: {e}"
  let domTrace := if c.trace then Report.domTrace f dBuild else .null
  dump c "ssa" (showFn f)
  let ssaShown := if c.trace then showFn f else ""
  let before := quadCount f
  let (f, loopStats) := optimize c f
  let stats := pre ++ loopStats.map (fun (k, n) => (k, toString n)) ++ #[("quads", s!"({before}, {quadCount f})")]
  dump c "opt" (showFn f)
  let optShown := if c.trace then showFn f else ""
  -- 検査器：支配木と厳格 SSA（証明済みの検査器が受理しなければ止まる。`--verify` なら証明書で）
  let d := dominators f
  let dc := domCert f d
  if !c.verify && !Sable.checkDom dc then throw s!"{f.name}: dominator tree rejected by the checker"
  let sc := ssaCert f d
  if !c.verify && !Sable.checkSSAF sc then
    throw s!"{f.name}: SSA rejected by the checker: {", ".intercalate ((Sable.ssaChecksF sc).filter (!·.2) |>.map (·.1))}"
  let (f, pcs) ← match destruct f with
    | .ok r => pure r
    | .error e => throw s!"{f.name}: {e}"
  for pc in pcs do
    if !c.verify && !Sable.checkPCopy pc then throw s!"{f.name}: parallel copy rejected by the checker"
  let f := f.tidy
  -- ラッチの末尾のコピーの融合（G）と shrink-wrapping（§3。うまく行かなければ peel_entry も戻す）
  let (f, merged) := if c.skip.contains "merge" then (f, 0) else mergeLatchCopies f
  let unwrapped := f
  let (f, wrap0) := if c.skip.contains "wrap" then (f, none) else
    match shrinkWrap f with
    | some (g, w) => (g, some w)
    | none => (f, none)
  dump c "dessa" (showFn f)
  let colours ← lift (Assem.colours c.k)
  let callee := Assem.CALLEE.filter colours.contains
  let fcallee := if f.fregs then Assem.FCALLEE.filter (Assem.fcolours c.k).contains else []
  -- 短い条件分岐で選び、割り付けた関数が届かなければ長い形で選び直す。shrink-wrap した手続きの
  -- フレームなしの部分が（spill で）フレームを使えば、shrink_wrap の前の形で選び直す（Python と同じ順）
  let mut f := f
  let mut wrap := wrap0
  let mut long := false
  let mut nextSlot := nextSlot0
  let mut last : Option (Function × Array Assem.Instr × Array Assem.Instr × Regalloc.Result) := none
  -- 選び直しは高々 2 度（shrink-wrap をやめる、長い条件分岐にする）なので 3 周で止まる
  let fuelBound := 4
  for fuelStep in [0:fuelBound + 1] do
    if fuelStep == fuelBound then throw s!"internal error: {f.name}: selection did not settle in {fuelBound} tries"
    let (order, flip) := if c.skip.contains "rotate" then
        (match Cfg.layout f.toFunction with | .ok o => o | .error _ => f.reachable, {})
      else rotatedLayout f
    let (homes, room) := if c.skip.contains "hoist" then ({}, {}) else hoistHomes f callee.length
    let tune : Select.Tuning := { order, flip, homes, room, near, wrap }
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
    last := some (f', instrs, result, r)
    nextSlot := r.nextSlot
    if wrap.isSome && !wrapOk fn.name r.code then
      wrap := none                                 -- shrink_wrap の前の形
      f := unwrapped
      modify fun m => match m["dessa"]? with
        | some a => if a.isEmpty then m else m.insert "dessa" (a.set! (a.size - 1) (showFn f))
        | none => m
    else if long || !Back.outOfReach f' result then break
    else
      long := true
      f := { f with nextTemp := r.nextTemp }
  let some (f', instrs, _, r0) := last | throw s!"{f.name}: no selection"
  let cm : HashMap Temp Temp := r0.colour.foldl (fun m (t, x) => m.insert t x) {}
  let phys := f'.phys
  let shown (code : Array Assem.Instr) := "\n".intercalate (code.toList.map (Assem.formatInstr · (cm[·]?) phys))
  dump c "asm" ("\n".intercalate (instrs.toList.map (Assem.formatInstr · (phys := phys))))
  dump c "alloc" (shown r0.code)
  -- 覗き穴の最適化、そして命令のスケジューリング（21 章 §17、§18）。証明書は割付けの出力のもの（上で検査
  -- 済み）のままで、この 2 つは入らない。変形した後の命令は、色の塗り方が今も正しいこと（生存、干渉、
  -- `result`）だけを同じ検査器で確かめる。意味が変わらないことは確かめない（21 章 §19）
  let copies : HashSet Temp := r0.remat.foldl (fun s (_, _, cs) => cs.foldl (·.insert ·) s) {}
  let spills : HashSet SlotId := r0.newSlots.foldl (fun s x => s.insert x.id) {}
  let (code1, peeps) := if c.skip.contains "peephole" then (r0.code, 0) else Post.peephole r0.code cm copies spills
  dump c "peep" (shown code1)
  let (code2, moved) := if c.skip.contains "sched" then (code1, 0) else Post.schedule code1 cm
  dump c "sched" (shown code2)
  let r := { r0 with code := code2 }
  let result := Regalloc.applyColour r.code r.colour
  -- 変形した後の命令の証明書：`remat` も `removed` も載せず、`input` はその命令列自身（作り直しはなく、
  -- (h) の対応は自明）。証明書（`--cert`、`--verify`）には入らないので、`--verify` でも止めずに確かめる
  -- （外の検査器はこれを見ないため）。外れれば内部の誤りで、終了コード 1。試験用に色を壊したとき
  -- （`debugBadColour`）だけは、`--verify` の道（証明書の拒否、終了コード 3）を見るために確かめない
  let post := Regalloc.certificate r.code r.colour colours result #[] r.code #[] r.phys r.classes
  if !c.debugBadColour && !Sable.checkRegalloc post then
    throw (toString (BackError.rejected f'.name ((Sable.regallocChecks post).filter (!·.2) |>.map (·.1))))
  let report : FnReport := {
    name := f'.name
    stats := stats ++ #[("merged", toString merged)] ++ allocStats r ++
      #[("peephole", toString peeps), ("scheduled", toString moved)]
    cert := if c.cert then some (.obj #[("name", .str f'.name), ("dom", Report.dom dc), ("ssa", Report.ssa sc),
      ("pcopies", .arr (pcs.map Report.pcopy)), ("regalloc", Report.regallocOf r0 colours)]) else none
    trace := if c.trace then some (.obj #[("name", .str f'.name), ("quad", .str quadShown),
      ("dom", domTrace), ("ssa", .str ssaShown), ("opt", .str optShown),
      ("select", .arr (instrs.map fun i => .str (Assem.formatInstr i (phys := phys)))),
      ("regalloc", Report.regallocTrace r0),
      ("sched", .arr (result.map fun i => .str (Assem.formatInstr i (phys := phys))))])
      else none }
  return (f', result, r.nextSlot, report)

/-- モジュール全体を -O でコンパイルする。 -/
def compile (m : Module) (c : Config) : Except String Output := do
  let go : OptM (String × Array FnReport) := do
    let mut nextSlot := Back.firstSpillSlot m
    let mut fs : Array Function := #[]
    let mut codes : Array (Array Assem.Instr) := #[]
    let mut reports : Array FnReport := #[]
    -- モジュール全体のパス：in-place の更新、tidy、末尾再帰と展開（Python の compile_module の頭）
    let mut fns := m.functions.map Fn.ofFunction
    let mut places : HashMap String Nat := {}
    if !c.skip.contains "inplace" then (fns, places) := inplaceModule fns m.data
    fns := fns.map Fn.tidy
    -- 末尾再帰が先（枠の場所がある手続きは飛ばし、対を作るとその場所ができる）。Sin と Cos の対は
    -- 展開の前に作る（展開した本体は 2 つの間でブロックを切る。23 章 §6）
    let mut tails : Option (HashMap String Nat) := none
    if !c.skip.contains "inline" then
      let (tf, t) := tailrecModule fns
      fns := tf
      tails := some t
    let mut fsig := m.fsig
    if !c.skip.contains "sincos" then (fns, fsig) := sincosModule fns fsig
    let mut calls : HashMap String (Nat × Nat) := {}
    if !c.skip.contains "inline" then (fns, calls) := inlineModule fns m.exports m.main tails
    let near := if c.skip.contains "near" then [] else nearRoutines fns m.exports.toList
    -- モジュール全体の事実（どの関数も変える前に。19 章）
    let promo := Promotion.make fns
    for f in fns do
      let (tail, inlined) := calls.getD f.name (0, 0)
      let pre := #[("inplace", toString (places.getD f.name 0)), ("tail", toString tail), ("inlined", toString inlined)]
      let (f', code, ns, rep) ← compileFunction c promo near f nextSlot pre fsig
      nextSlot := ns
      fs := fs.push f'
      codes := codes.push code
      reports := reports.push rep
    return (← lift (Emit.emitModule { m with functions := fs, fsig } codes (light := !c.skip.contains "light")), reports)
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
