/-
  Assem：temp の上の機械命令（Appel の Assem モジュールの形）。Python の `sable/assem.py` と同じ。
  本：doc/07-select.md §1（Appel, Modern Compiler Implementation 9 章の Assem）。

  命令は書式文字列と、読む temp・書く temp の列。書式の ``d0`` は最初の dst、``s1`` は 2 番目の src。
  割付器は文字列を見ず、dst・src・jumps だけを見る。レジスタ名の代入は emit が最後に行う。
  temp 0..31 は物理レジスタ x0..x31、32 以上が仮想。
-/
import SableC.Quad
import SableProof.Remat

namespace SableC.Assem

/-- リテラルプール（実数の定数、`.rodata`）のラベルの接頭辞。 -/
def poolPrefix : String := "__sable_real_"

/-- 実数の定数 `v`（ビット）のプールのラベル：接頭辞と 16 桁の 16 進（小文字）。
    Python の `target/common.literal`。 -/
def literal (v : Int) : String :=
  let ds := (Nat.toDigits 16 (v % 2 ^ 64).toNat).asString
  poolPrefix ++ "".pushn '0' (16 - ds.length) ++ ds

/-- レジスタ x0..x31 の ABI 名。 -/
def NAMES : Array String :=
  #["zero", "ra", "sp", "gp", "tp", "t0", "t1", "t2", "s0", "s1",
    "a0", "a1", "a2", "a3", "a4", "a5", "a6", "a7",
    "s2", "s3", "s4", "s5", "s6", "s7", "s8", "s9", "s10", "s11",
    "t3", "t4", "t5", "t6"]

/-- 実数を使うモジュールの手続き（`Function.fregs`）では D 拡張の f0..f31 が temp 32..63。ABI 名。 -/
def FNAMES : Array String :=
  #["ft0", "ft1", "ft2", "ft3", "ft4", "ft5", "ft6", "ft7", "fs0", "fs1",
    "fa0", "fa1", "fa2", "fa3", "fa4", "fa5", "fa6", "fa7",
    "fs2", "fs3", "fs4", "fs5", "fs6", "fs7", "fs8", "fs9", "fs10", "fs11",
    "ft8", "ft9", "ft10", "ft11"]
/-- fa0..fa7 -/
def FARGS : List Temp := [42, 43, 44, 45, 46, 47, 48, 49]
/-- ft0..ft11 -/
def FTEMPS : List Temp := [32, 33, 34, 35, 36, 37, 38, 39, 60, 61, 62, 63]
/-- fs0..fs11 -/
def FCALLEE : List Temp := [40, 41, 50, 51, 52, 53, 54, 55, 56, 57, 58, 59]
/-- 実数の色を試す順。 -/
def FALLOCATABLE : List Temp := FTEMPS ++ FARGS.reverse ++ FCALLEE

/-- 実数の最初の `k` 色（`colours` と同じ形。k は検査済み）。 -/
def fcolours (k : Nat) : List Temp :=
  if k ≥ FALLOCATABLE.length then FALLOCATABLE
  else
    let rest := (FTEMPS ++ FCALLEE).take (k - 8)
    FALLOCATABLE.filter fun r => FARGS.contains r || rest.contains r

/-- 固定の役目を持つレジスタ（zero、ra、sp、fp = s0、静的リンクの t2、予約の t6）。 -/
def ZERO : Temp := 0
def RA : Temp := 1
def SP : Temp := 2
def FP : Temp := 8
def T2 : Temp := 7
def T6 : Temp := 31
/-- a0..a7 -/
def ARGS : List Temp := [10, 11, 12, 13, 14, 15, 16, 17]
/-- t0..t5（t6 は予約） -/
def TEMPS : List Temp := [5, 6, 7, 28, 29, 30]
/-- s1..s11（s0 は fp） -/
def CALLEE : List Temp := [9, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27]
/-- 呼出しで壊れるレジスタ -/
def CALLER : List Temp := TEMPS ++ ARGS
/-- 色を試す順：呼出し側保存が先、呼ばれ側保存（退避と復元が要る）は最後の手段。 -/
def ALLOCATABLE : List Temp := TEMPS ++ ARGS.reverse ++ CALLEE

/-- 最初の `k` 色：a0..a7 は常に、その後 t0..、s1..。 -/
def colours (k : Nat) : Except BackError (List Temp) :=
  if k ≥ ALLOCATABLE.length then .ok ALLOCATABLE
  else if k < 9 then .error .kTooSmall
  else
    let rest := (TEMPS ++ CALLEE).take (k - 8)
    .ok (ALLOCATABLE.filter fun r => ARGS.contains r || rest.contains r)

/-- temp の上の機械命令。 -/
inductive Instr where
  /-- `jumps = none` なら次へ落ちる。条件分岐は両方の行き先を持つ。`slot` は `{off}` を置き換えるスロット。 -/
  | oper (asm : String) (dst src : List Temp) (jumps : Option (List String)) (slot : Option SlotId)
  | move (asm : String) (dst src : Temp)
  | label (asm : String) (label : String)
  deriving Repr, Inhabited, BEq

namespace Instr

/-- 命令が書く temp。 -/
def defs : Instr → List Temp
  | oper _ d _ _ _ => d
  | move _ d _ => [d]
  | label .. => []

/-- 命令が読む temp。 -/
def uses : Instr → List Temp
  | oper _ _ s _ _ => s
  | move _ _ s => [s]
  | label .. => []

/-- レジスタ間の move か（合併の候補）。 -/
def isMove : Instr → Bool
  | move .. => true
  | _ => false

/-- 検査器（SableProof.Mach）の命令に写す。スロットは asm の一部にする（`Sable.slotAsm`、
    証明書を読むときと同じ）。 -/
def toMach : Instr → Sable.Instr
  | oper a d s j sl => .oper (Sable.slotAsm a sl) d s j
  | move a d s => .move a d s
  | label _ l => .label l

end Instr

/-- 物理レジスタ（0..63）の名前。 -/
def physName (t : Temp) : String := if t < 32 then NAMES[t]! else FNAMES[t - 32]!

/-- temp の表示：`phys` 未満は物理レジスタでその名前（64：D 拡張のレジスタもある手続き）、
    仮想は色があれば色の名前、なければ `%n`。 -/
def regName (t : Temp) (colour : Temp → Option Temp := fun _ => none) (phys : Nat := 32) : String :=
  if t < phys then physName t
  else match colour t with
    | some c => physName c
    | none => s!"%{t}"

/-- 書式の ``dN`` / ``sN`` を名前に置き換える。 -/
def subst (asm : String) (d s : List Temp) (colour : Temp → Option Temp := fun _ => none)
    (phys : Nat := 32) : String := Id.run do
  let cs := asm.toList.toArray
  let mut out := ""
  let mut i := 0
  while i < cs.size do
    let c := cs[i]!
    if c == '`' && i + 2 < cs.size && (cs[i+1]! == 'd' || cs[i+1]! == 's') && cs[i+2]!.isDigit then
      let kind := cs[i+1]!
      let mut j := i + 2
      let mut n := 0
      while j < cs.size && cs[j]!.isDigit do
        n := n * 10 + (cs[j]!.toNat - '0'.toNat)
        j := j + 1
      let lst := if kind == 'd' then d else s
      out := out ++ regName (lst.getD n 0) colour phys
      i := j
    else
      out := out.push c
      i := i + 1
  return out

/-- shrink-wrap した手続き（-O）のフレームを作る所のラベル（Select が置き、emit と `wrapOk` が探す）。 -/
def frameLabel (name : String) : String := s!".L{name}.frame"

/-- 命令 1 行の表示（ラベルは `l:`、ほかは字下げして書式を埋める）。 -/
def formatInstr (i : Instr) (colour : Temp → Option Temp := fun _ => none) (phys : Nat := 32) : String :=
  match i with
  | .label _ l => s!"{l}:"
  | _ => "    " ++ subst (match i with | .oper a .. => a | .move a .. => a | _ => "") i.defs i.uses colour phys

end SableC.Assem
