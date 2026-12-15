/-
  Pipeline：-O の道筋。Python の `compiler.compile_module`（-O・IRC）と `pipeline.optimize`。

    in-place ─ tidy ─ 末尾再帰と展開 ─（関数ごとに）tidy ─ 昇格 ─ SSA ─ スカラー ─ ループ ─ スカラー
      ─（検査器：支配木・厳格 SSA）─ SSA から出る（検査器：並列コピー）─ tidy ─ ラッチの写しの融合
      ─ shrink-wrapping ─ 命令選択 ─ IRC（検査器）─ emit

  段ごとのダンプ（`--dump quad,ssa,opt,dessa,asm,alloc`）は Python と同じ文字列になる。
  `skip` に挙げたパスは飛ばす（Python 側は `lean/tests/pyopt.py --skip` が同じものを飛ばす）。
-/
import SableC.Back
import SableC.Opt.Ssa
import SableC.Opt.Loops
import SableC.Opt.Promote
import SableC.Opt.Inline
import SableC.Opt.Inplace
import SableC.Opt.Loads
import SableC.Opt.Arith
import SableC.Opt.Backend

namespace SableC.Opt

open Std

/-- -O のパスの名前（`--skip` に書くもの）。 -/
def passNames : List String :=
  ["inplace", "inline", "promote", "sccp", "copyprop", "dvnt", "loadvn", "divconst", "divchecks", "dce", "addrfold", "loops", "licm",
   "checkelim", "strength", "ivpointers", "merge", "wrap", "rotate", "hoist", "near", "light"]

/-- ダンプの段（Python の `STAGES`）。 -/
def stages : List String := ["quad", "ssa", "opt", "dessa", "asm", "alloc"]

/-- -O の設定。 -/
structure Config where
  k : Nat := 25
  skip : List String := []
  dumps : List String := []
  /-- 試験用：最初の関数の頭で `fuelOut` を呼ぶ（燃料が尽きたときの道を試す。§9.5）。sablec は
      環境変数 `SABLEC_DEBUG_FUEL_OUT` があればこれを立てる。 -/
  debugFuelOut : Bool := false

/-- -O の出力：アセンブリと、段ごとのダンプ（関数ごとの文字列）。 -/
structure Output where
  asm : String
  dumps : List (String × Array String)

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
        ("divconst", divconst), ("divchecks", divchecks), ("copyprop", copyprop), ("dce", dce)] do
      let (f', ch) := c.run n p f
      f := f'
      changed := changed || ch
    if !changed then break
  return f

/-- ループの最適化（Python の `pipeline.loops`）。 -/
def loops (c : Config) (f : Fn) : Fn := Id.run do
  if c.skip.contains "loops" then return f
  let (f, ls, d) := loopsWithPreheaders f
  let f := if c.skip.contains "licm" then f else (licm f ls).1
  let f := if c.skip.contains "checkelim" then f else (checkelim f ls d).1
  let f := if c.skip.contains "strength" then f else (strengthReduce f ls d).1
  if c.skip.contains "ivpointers" then f else (ivpointers f ls d).1

/-- SSA の上のパス（Python の `pipeline.optimize`）。 -/
def optimize (c : Config) (f : Fn) : Fn :=
  let f := scalar c f
  let f := loops c f
  let f := scalar c f
  let f := (c.run "addrfold" addrfold f).1
  (c.run "dce" dce f).1

/-- 1 関数を割付けまで（Python の compile_module の、関数ごとの -O の部分）。 -/
def compileFunction (c : Config) (promo : Promotion) (near : List String) (f0 : Fn) (nextSlot0 : Nat) :
    OptM (Function × Array Assem.Instr × Nat) := do
  let f0 : Fn := if c.debugFuelOut then fuelOut "debug (SABLEC_DEBUG_FUEL_OUT)" else f0
  let f := f0.tidy
  dump c "quad" (showFn f)
  let f := if c.skip.contains "promote" then f else promo.rewrite f
  let (f, dBuild, renamed) := buildPre f
  -- 検査器：φ を置くのに使った支配木と、できたばかりの SSA（最適化が誤りを隠す前に）。そして
  -- 各使用が、付け替える前の関数でそこに届く定義を表すか（φ の不足、付け替えの誤り）
  if !Sable.checkDom (domCert f dBuild) then throw s!"{f.name}: dominator tree of SSA construction rejected by the checker"
  let sc0 := ssaCert f dBuild
  if !Sable.checkSSAF sc0 then
    throw s!"{f.name}: SSA (as built) rejected by the checker: {", ".intercalate ((Sable.ssaChecksF sc0).filter (!·.2) |>.map (·.1))}"
  if let some e := reachingCheck renamed f then throw s!"{f.name}: SSA construction: {e}"
  dump c "ssa" (showFn f)
  let f := optimize c f
  dump c "opt" (showFn f)
  -- 検査器：支配木と厳格 SSA（証明済みの検査器が受理しなければ止まる）
  let d := dominators f
  if !Sable.checkDom (domCert f d) then throw s!"{f.name}: dominator tree rejected by the checker"
  let sc := ssaCert f d
  if !Sable.checkSSAF sc then
    throw s!"{f.name}: SSA rejected by the checker: {", ".intercalate ((Sable.ssaChecksF sc).filter (!·.2) |>.map (·.1))}"
  let (f, pcs) ← match destruct f with
    | .ok r => pure r
    | .error e => throw s!"{f.name}: {e}"
  for pc in pcs do
    if !Sable.checkPCopy pc then throw s!"{f.name}: parallel copy rejected by the checker"
  let f := f.tidy
  -- ラッチの末尾のコピーの融合（G）と shrink-wrapping（§3。うまく行かなければ peel_entry も戻す）
  let f := if c.skip.contains "merge" then f else (mergeLatchCopies f).1
  let unwrapped := f
  let (f, wrap0) := if c.skip.contains "wrap" then (f, none) else
    match shrinkWrap f with
    | some (g, w) => (g, some w)
    | none => (f, none)
  dump c "dessa" (showFn f)
  let colours ← lift (Assem.colours c.k)
  let callee := Assem.CALLEE.filter colours.contains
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
    let (instrs, nt) ← lift (Select.select fn callee long (some tune))
    let r ← lift (Regalloc.allocate fn.name instrs c.k nt nextSlot (tuned := true))
    let result := Regalloc.applyColour r.code r.colour
    let cert := Regalloc.certificate r.code r.colour colours result
    if !Sable.checkRegalloc cert then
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
  let some (f', instrs, result, r) := last | throw s!"{f.name}: no selection"
  let cm : HashMap Temp Temp := r.colour.foldl (fun m (t, x) => m.insert t x) {}
  dump c "asm" ("\n".intercalate (instrs.toList.map (Assem.formatInstr ·)))
  dump c "alloc" ("\n".intercalate (r.code.toList.map (Assem.formatInstr · (cm[·]?))))
  return (f', result, r.nextSlot)

/-- モジュール全体を -O でコンパイルする。 -/
def compile (m : Module) (c : Config) : Except String Output := do
  let go : OptM String := do
    let mut nextSlot := Back.firstSpillSlot m
    let mut fs : Array Function := #[]
    let mut codes : Array (Array Assem.Instr) := #[]
    -- モジュール全体のパス：in-place の更新、tidy、末尾再帰と展開（Python の compile_module の頭）
    let mut fns := m.functions.map Fn.ofFunction
    if !c.skip.contains "inplace" then fns := inplaceModule fns m.data
    fns := fns.map Fn.tidy
    if !c.skip.contains "inline" then fns := inlineModule fns m.exports m.main
    let near := if c.skip.contains "near" then [] else nearRoutines fns m.exports.toList
    -- モジュール全体の事実（どの関数も変える前に。19 章）
    let promo := Promotion.make fns
    for f in fns do
      let (f', code, ns) ← compileFunction c promo near f nextSlot
      nextSlot := ns
      fs := fs.push f'
      codes := codes.push code
    lift (Emit.emitModule { m with functions := fs } codes (light := !c.skip.contains "light"))
  let (asm, ds) ← go.run {}
  return { asm, dumps := stages.filterMap fun s => (ds[s]?).map (s, ·) }

/-- モジュール全体を -O0 でコンパイルする（`Back.compile` と同じ .s）。ダンプは Python の -O0 と同じく
    quad・asm・alloc の段だけ。 -/
def compileO0 (m : Module) (c : Config) (runtime : Bool := true) : Except String Output := do
  let go : OptM String := do
    let mut nextSlot := Back.firstSpillSlot m
    let mut fs : Array Function := #[]
    let mut codes : Array (Array Assem.Instr) := #[]
    for f0 in m.functions do
      let f ← lift (Cfg.tidy f0)
      dump c "quad" (showFn (Fn.ofFunction f))
      let (f', code, ns, instrs, r) ← lift (Back.compileFunction f c.k nextSlot)
      nextSlot := ns
      fs := fs.push f'
      codes := codes.push code
      let cm : HashMap Temp Temp := r.colour.foldl (fun m (t, x) => m.insert t x) {}
      dump c "asm" ("\n".intercalate (instrs.toList.map (Assem.formatInstr ·)))
      dump c "alloc" ("\n".intercalate (r.code.toList.map (Assem.formatInstr · (cm[·]?))))
    lift (Emit.emitModule { m with functions := fs } codes runtime)
  let (asm, ds) ← go.run {}
  return { asm, dumps := stages.filterMap fun s => (ds[s]?).map (s, ·) }

end SableC.Opt
