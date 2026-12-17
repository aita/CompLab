/-
  Emit：アセンブリの出力（フレーム、プロローグとエピローグ、データ、ランタイム）。Python の `sable/emit.py`。
  本：doc/09-emit.md §1–§4。

  フレームの配置（フレームポインタ s0 は入口での sp）：
      fp -  8   ra
      fp - 16   呼出し元の fp
      fp - ...  スロット：逃げる変数、一時領域、spill
      sp + ...  外向きの引数：呼出しの 9 個目から（sp, sp+8, ...）
      sp        （16 バイト境界）
  スロットのオフセットは割付が spill スロットを足した後に決まるので、選択した命令は `{off}` とスロット ID を持つ。
  12 ビットに収まらないオフセットは、そのために予約した t6 で作る。

  ここで受け取る命令列は、検査器が受理した `result`（物理レジスタだけ、恒等 move は除去済み）そのもの。
-/
import SableC.Quad
import SableC.Assem
import SableC.Runtime
import Std.Data.HashMap

namespace SableC.Emit

open Assem Std

/-- 12 ビットの符号つき即値に収まるか。 -/
def fits12 (v : Int) : Bool := -2048 ≤ v && v < 2048

/-- 呼出しの 9 個目からの引数を置く、フレームの底（sp から上）の大きさ：最も多い呼出しに合わせる。
    `quadinterp.outgoing_size` と同じ。 -/
def outgoingSize (f : Function) : Nat :=
  8 * f.blocks.foldl (init := 0) fun n b =>
    b.body.foldl (init := n) fun n q =>
      match q with
      | .call _ _ args _ => max n (args.length - 8)
      | _ => n

/-- スロットの fp からのオフセット（ra と古い fp が 16 バイト）と、フレームの大きさ（スロットと、
    その下の外向きの引数の領域）。`quadinterp.frame_layout` と同じ。 -/
def frameLayout (f : Function) : Array (SlotId × Int) × Nat := Id.run do
  let mut off := 16
  let mut offs : Array (SlotId × Int) := #[]
  for s in f.slots do
    let a := max s.align 1
    off := off + s.size
    off := (off + a - 1) / a * a
    offs := offs.push (s.id, -(off : Int))
  return (offs, (off + outgoingSize f + 15) / 16 * 16)

/-- フレームが要るか：スロットがある、呼出しがある、fp を使う。 -/
def needsFrame (f : Function) (code : Array Instr) : Bool :=
  !f.slots.isEmpty || code.any fun i => match i with
    | .oper a d s _ _ => a.startsWith "call " || a.startsWith "jal " || s.contains FP || d.contains FP
    | .move _ d s => d == FP || s == FP
    | .label .. => false

/-- `{off}` を置き換える。収まらなければ t6 で番地を作る。 -/
def substOff (text : String) (off : Int) : Except BackError String := do
  if fits12 off then return text.replace "{off}" (toString off)
  if text == "addi `d0, `s0, {off}" then
    return s!"li t6, {off}\n    add `d0, `s0, t6"
  -- (ld|lbu|sd|sb|fld|fsd) `[sd]0, {off}(`sN)
  for ins in ["ld", "lbu", "sd", "sb", "fld", "fsd"] do
    for kind in ["s", "d"] do
      for base in ["0", "1", "2", "3", "4", "5", "6", "7", "8", "9"] do
        if text == s!"{ins} `{kind}0, \{off}(`s{base})" then
          return s!"li t6, {off}\n    add t6, `s{base}, t6\n    {ins} `{kind}0, 0(t6)"
  throw (.largeOffset text)

/-- 命令 1 つの出力。`start` はフレームを作るラベル（ふつうは関数の名前、shrink-wrap した手続きでは
    フレームのラベル）、`inside` はその後か、`light`（-O）は 2 KiB 未満のフレームを sp 相対で作るか。 -/
def emitInstr (start : String) (framed inside light : Bool) (f : Function) (size : Nat)
    (offsets : HashMap SlotId Int) (i : Instr) : Except BackError (Array String) := do
  match i with
  | .label _ l =>
    let mut out := #[s!"{l}:"]
    if l == start && framed && light then
      out := out ++ #[s!"    addi sp, sp, {-(size : Int)}", s!"    sd ra, {size - 8}(sp)",
                      s!"    sd s0, {size - 16}(sp)", s!"    addi s0, sp, {size}"]
    else if l == start && framed then
      out := out ++ #["    addi sp, sp, -16", "    sd ra, 8(sp)", "    sd s0, 0(sp)", "    addi s0, sp, 16"]
      if size > 16 then
        let d : Int := 16 - (size : Int)
        if fits12 d then out := out.push s!"    addi sp, sp, {d}"
        else out := out ++ #[s!"    li t6, {size - 16}", "    sub sp, sp, t6"]
    return out
  | .move a d s =>
    -- 書式の最初の語（mv か fmv.d）
    let ins := ((a.split Char.isWhitespace).filter (!·.isEmpty)).headD "mv"
    return if d != s then #[s!"    {ins} {regName d (phys := f.phys)}, {regName s (phys := f.phys)}"] else #[]
  | .oper a d s _ sl =>
    if a == "ret" then
      let epi := if framed && inside && light then
        #[s!"    ld ra, {size - 8}(sp)", s!"    ld s0, {size - 16}(sp)", s!"    addi sp, sp, {size}"]
      else if framed && inside then
        #["    ld ra, -8(s0)", "    mv t6, s0", "    ld s0, -16(s0)", "    mv sp, t6"] else #[]
      return epi.push "    ret"
    let text ← match sl with
      | some slot => do
        let some off := offsets[slot]? | throw (.unknownSlot f.name slot)
        substOff a off
      | none => pure a
    return #["    " ++ subst text d s (phys := f.phys)]

/-- 関数 1 つの出力（行の並び）。 -/
def emitFunction (f : Function) (code : Array Instr) (offsets : HashMap SlotId Int) (globl : Bool := false)
    (light : Bool := false) : Except BackError (Array String) := do
  let (_, size) := frameLayout f
  let framed := needsFrame f code
  let wrap := Assem.frameLabel f.name
  let start := if code.any (fun i => match i with | .label _ l => l == wrap | _ => false) then wrap else f.name
  let light := light && size < 2048
  let mut inside := false
  let mut out : Array String :=
    #[if globl || f.name == "sable_main" then s!"    .globl {f.name}" else "", "    .p2align 2"]
  for i in code do
    if let .label _ l := i then
      if l == start then inside := true
    out := out ++ (← emitInstr start framed inside light f size offsets i)
  return out

/-- 整列の log2（Python の `max(align, 1).bit_length() - 1`）。 -/
def log2 (n : Nat) : Nat := (max n 1).log2

/-- `lines` が読む実数の定数のリテラルプール（`.rodata`）。Python の `target/common.pool`：
    ラベルの 16 進の重複を除いて並べ、1 つ 16 バイト（`.quad` 2 つ）。 -/
def pool (lines : Array String) : Array String :=
  let isHex (c : Char) : Bool := c.isDigit || ('a' ≤ c && c ≤ 'f')
  let seen := lines.foldl (init := ({} : Std.HashSet String)) fun acc l =>
    ((l.splitOn poolPrefix).drop 1).foldl (init := acc) fun acc piece =>
      let h := String.mk (piece.toList.take 16)
      if h.length == 16 && h.all isHex then acc.insert h else acc
  if seen.isEmpty then #[]
  else
    seen.toArray.qsort (· < ·) |>.foldl (init := #["    .section .rodata", "    .p2align 4"]) fun out h =>
      out ++ #[s!"{poolPrefix}{h}:", s!"    .quad 0x{h}, 0"]

/-- モジュール全体の .s：本文、データ、（`runtime` なら）ランタイム。 -/
def emitModule (m : Module) (code : Array (Array Instr)) (runtime : Bool := true) (light : Bool := false) :
    Except BackError String := do
  let mut offsets : HashMap SlotId Int := {}
  for f in m.functions do
    for (s, o) in (frameLayout f).1 do offsets := offsets.insert s o
  let mut lines : Array String := #["# generated by Sable", "    .text"]
  for (f, c) in m.functions.zip code do
    lines := lines ++ (← emitFunction f c offsets (m.exports.contains f.name) light)
  lines := lines ++ pool lines            -- 実数の定数（doc/23-real.md §6）
  let ro := m.data.filter (·.readonly)
  let dat := m.data.filter fun d => !d.readonly && d.init.isSome
  let bss := m.data.filter (·.init.isNone)
  for (sec, items) in [(".section .rodata", ro), (".data", dat)] do
    if !items.isEmpty then
      lines := lines.push s!"    {sec}"
      for d in items do
        let some init := d.init | throw (.noInit d.label)
        lines := lines.push s!"    .p2align {log2 d.align}"
        if m.exports.contains d.label then lines := lines.push s!"    .globl {d.label}"
        lines := lines.push s!"{d.label}:"
        for k in [0:init.size:16] do
          let chunk := (init.extract k (k + 16)).toList
          lines := lines.push ("    .byte " ++ ", ".intercalate (chunk.map (toString ·.toNat)))
        if d.size > init.size then
          lines := lines.push s!"    .zero {d.size - init.size}"
  if !bss.isEmpty then
    lines := lines.push "    .bss"
    for d in bss do
      lines := lines.push s!"    .p2align {log2 d.align}"
      if m.exports.contains d.label then lines := lines.push s!"    .globl {d.label}"
      lines := lines.push s!"{d.label}:"
      lines := lines.push s!"    .zero {d.size}"
  let program := "\n".intercalate (lines.filter (· != "")).toList ++ "\n"
  -- Python の compiler.py と同じく、プログラムの後にランタイム（crt0.s + rt.s）をそのままつなぐ
  return if runtime then program ++ runtimeSource else program

end SableC.Emit
