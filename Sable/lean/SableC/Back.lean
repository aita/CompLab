/-
  Back：コンパイラの後半（-O0）。Python の `compiler.compile_module` の -O0・IRC の道筋。
  本：doc/17-sablec.md §3（検査器を関門にする）、各段は doc/07・08・09 章。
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

/-- 割付け後の命令列を emit が最大で何命令に書くか（RV64IM、1 命令 4 バイト）。
    Python の `target/riscv64.max_size`。`f` は spill スロットを足した関数、`code` は色を塗った命令列
    （恒等 move は除去済みなので、残る move は 1 命令ずつ）。 -/
def maxSize (f : Function) (code : Array Assem.Instr) : Nat := Id.run do
  let offsets : Std.HashMap SlotId Int := (Emit.frameLayout f).1.foldl (fun m (s, o) => m.insert s o) {}
  let mut n := 7                                    -- いちばん長いプロローグ
  for i in code do
    match i with
    | .move .. => n := n + 1
    | .label .. => pure ()
    | .oper asm _ _ _ slot =>
      if asm == "ret" then
        n := n + 5
        continue
      for line in asm.splitOn "\n" do
        let w := (line.split Char.isWhitespace).filter (!·.isEmpty)
        match w with
        | [] => pure ()
        | w0 :: _ =>
          if w0.endsWith ":" then continue
          if w0 == "li" then
            let v := (w.getLast!).toInt!
            n := n + (if Emit.fits12 v then 1 else if -(2 ^ 31 : Int) ≤ v && v < 2 ^ 31 then 2 else 8)
          else if w0 == "call" || w0 == "la" then n := n + 2      -- auipc と jalr、auipc と addi
          else n := n + 1
      if let some s := slot then
        if !Emit.fits12 (offsets.getD s (-(2 ^ 20))) then n := n + 3   -- li t6（2）と add
  return n

/-- 条件分岐は ±4 KiB（1024 命令）しか届かない：短い条件分岐が残っていて、emit が 1024 命令を
    超えて書くかもしれない関数は届かない。Python の `target/riscv64.out_of_reach`。 -/
def outOfReach (f : Function) (code : Array Assem.Instr) : Bool :=
  let short := code.any fun i => match i with
    | .oper asm _ _ (some (_ :: _)) _ => asm.startsWith "b" && !asm.contains '\n'
    | _ => false
  short && maxSize f code > 1024

/-- 1 関数を割付けまで。返すのは spill スロットを足した関数と、検査器が受理した割付後の命令列、
    次の spill スロット、（ダンプのために）選んだ命令列と割付けの結果。
    Python の `compiler.compile_module` と同じく、まず短い条件分岐で選び（900 命令を超えれば長い形）、
    割付け後の関数が分岐の届く範囲を超えれば、長い条件分岐で選び直して、元のスロットから割り付け直す。
    spill スロットと temp の番号は 1 回目の続きから取る（Python では大域の数と `f.new_temp`）。
    `check` でなければ（sablec の `--verify`）検査器で止まらず、証明書の検査に任せる。 -/
def compileFunction (f0 : Function) (k : Nat) (nextSlot : Nat) (trace : Bool := false) (check : Bool := true)
    (tidied : Bool := false) (fsig : Std.HashMap String FSig := {}) :
    Except BackError (Function × Array Assem.Instr × Nat × Array Assem.Instr × Regalloc.Result) := do
  -- `tidied`：呼ぶ側がもう tidy した（Python と同じく 1 回だけ。tidy は 2 回目で変わりうる：
  -- 1 回目に分岐がジャンプになったブロックへのジャンプは、2 回目で初めて短絡される）
  let f ← if tidied then pure f0 else Cfg.tidy f0
  let colours ← Assem.colours k
  -- 色になっている呼ばれ側保存レジスタだけを temp へ移す（Python の compiler.py と同じ）
  let callee := Assem.CALLEE.filter colours.contains
  -- 実数を使うモジュールでは浮動小数点の呼ばれ側保存レジスタも（Select が、触れない手続きでは除く）
  let callee := if f.fregs then callee ++ Assem.FCALLEE.filter (Assem.fcolours k).contains else callee
  let attempt (f : Function) (long : Bool) (nextSlot : Nat) :
      Except BackError (Function × Array Assem.Instr × Nat × Array Assem.Instr × Regalloc.Result) := do
    let (instrs, nt, freal) ← Select.select f callee long (fsig := fsig)
    let r ← Regalloc.allocate f.name instrs k nt nextSlot (trace := trace) (fregs := f.fregs) (freal0 := freal)
    let result := Regalloc.applyColour r.code r.colour
    let cert := Regalloc.certificate r.code r.colour colours result r.remat r.input r.removed r.phys r.classes
    if check && !Sable.checkRegalloc cert then
      throw (.rejected f.name ((Sable.regallocChecks cert).filter (!·.2) |>.map (·.1)))
    let f' := { f with slots := f.slots ++ r.newSlots, nextTemp := r.nextTemp }
    return (f', result, r.nextSlot, instrs, r)
  let first ← attempt f false nextSlot
  let (f', result, ns, _) := first
  -- temp の番号も 1 回目の続きから（Python の `f.new_temp` は関数の数を進める）
  if outOfReach f' result then attempt { f with nextTemp := f'.nextTemp } true ns
  else return first

/-- 最初の spill スロットの ID。モジュール全体で一意（Python と同じく 1000000 から、既存のスロットの後）。 -/
def firstSpillSlot (m : SableC.Module) : Nat :=
  max 1000000 (m.functions.foldl (fun a f => f.slots.foldl (fun a s => max a (s.id + 1)) a) 0)

/-- モジュール全体を .s の本文にする。`runtime` なら後にランタイム（crt0.s と rt.s）をつなぐ
    （Python の `Output.asm`）。でなければモジュールだけ（`Output.program`：ユニットと `-c`）。 -/
def compile (m : SableC.Module) (k : Nat := 25) (runtime : Bool := true) : Except BackError String := do
  let mut nextSlot := firstSpillSlot m
  let mut fs : Array Function := #[]
  let mut codes : Array (Array Assem.Instr) := #[]
  for f in m.functions do
    let (f', code, ns, _) ← compileFunction f k nextSlot (fsig := m.fsig)
    nextSlot := ns
    fs := fs.push f'
    codes := codes.push code
  Emit.emitModule { m with functions := fs } codes runtime

end SableC.Back
