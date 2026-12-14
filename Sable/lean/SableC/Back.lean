/-
  Back：コンパイラの後半（-O0）。Python の `compiler.compile_module` の -O0・IRC の道筋。
    tidy ─ 命令選択 ─ IRC ─（検査器 checkRegalloc）─ emit ─► RISC-V アセンブリ
  関数ごとに割付の証明書を作り、証明済みの検査器 `Sable.checkRegalloc` が受理しなければ止まる。
  受理されたので、定理 `Sable.regalloc_sound` が割付後の命令列（= 出力する命令列）に当てはまる。
-/
import SableC.Quad
import SableC.Assem
import SableC.Cfg
import SableC.Select
import SableC.Liveness
import SableC.Regalloc
import SableC.Emit
import SableProof.Coloring

namespace SableC.Back

/-- 1 関数を割付けまで。返すのは spill スロットを足した関数と、検査器が受理した割付後の命令列。 -/
def compileFunction (f0 : Function) (k : Nat) (nextSlot : Nat) :
    Except String (Function × Array Assem.Instr × Nat) := do
  let f ← Cfg.tidy f0
  let colours ← Assem.colours k
  -- 色になっている呼ばれ側保存レジスタだけを temp へ移す（Python の compiler.py と同じ）
  let (instrs, nt) ← Select.select f (Assem.CALLEE.filter colours.contains)
  let r ← Regalloc.allocate f.name instrs k nt nextSlot
  let result := Regalloc.applyColour r.code r.colour
  let cert := Regalloc.certificate r.code r.colour colours result
  if !Sable.checkRegalloc cert then
    let why := ", ".intercalate ((Sable.regallocChecks cert).filter (!·.2) |>.map (·.1))
    throw s!"{f.name}: register allocation rejected by the checker: {why}"
  let f := { f with slots := f.slots ++ r.newSlots, nextTemp := r.nextTemp }
  return (f, result, r.nextSlot)

/-- モジュール全体を .s の本文にする。 -/
def compile (m : SableC.Module) (k : Nat := 25) : Except String String := do
  -- spill スロットの ID はモジュール全体で一意（Python と同じく 1000000 から）
  let maxSlot := m.functions.foldl (fun a f => f.slots.foldl (fun a s => max a (s.id + 1)) a) 0
  let mut nextSlot := max 1000000 maxSlot
  let mut fs : Array Function := #[]
  let mut codes : Array (Array Assem.Instr) := #[]
  for f in m.functions do
    let (f', code, ns) ← compileFunction f k nextSlot
    nextSlot := ns
    fs := fs.push f'
    codes := codes.push code
  Emit.emitModule { m with functions := fs } codes

end SableC.Back
