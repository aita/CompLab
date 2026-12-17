/-
  Coloring：干渉の検査、彩色の検査、割付後の命令列の再構成、そして模倣の定理。
  本：doc/11-lean.md §3。主な定理は `regalloc_sound`（割付け前後の模倣）とその変種、`remat_sound`。
-/
import SableProof.Liveness
import SableProof.Fast
import SableProof.Remat

namespace Sable

/-! ## 定義 -/

def lookupD : List (Temp × Temp) → Temp → Option Temp
  | [], _ => none
  | (k, v) :: rest, t => if k = t then some v else lookupD rest t

/-- 色。物理レジスタ（`n` 未満。普通は 0..31、浮動小数点のレジスタもあれば 0..63）は自分自身、
    それ以外は表から（表になければ自分自身。検査 (3) が表にあることを保証する）。 -/
def colorOf (n : Nat) (cm : List (Temp × Temp)) (t : Temp) : Temp :=
  if t < n then t else (lookupD cm t).getD t

/-- 1 命令に色を塗る。src と dst の色が同じ move は消える（`none`）。 -/
def colorInstr (c : Temp → Temp) : Instr → Option Instr
  | .label l => some (.label l)
  | .oper a ds us js => some (.oper a (ds.map c) (us.map c) js)
  | .move a d s => if c d = c s then none else some (.move a (c d) (c s))

/-- 割付後の命令列：色を代入し、恒等 move を除く。 -/
def allocate (c : Temp → Temp) (p : Prog) : Prog := p.filterMap (colorInstr c)

/-- `x` が move の src か（move の dst と src は同じ色でよい）。 -/
def isMoveSrc : Instr → Temp → Bool
  | .move _ _ s, x => decide (x = s)
  | _, _ => false

/-- 命令 1 つの干渉の検査：`d ∈ defs`, `x ∈ live_out`, `x ≠ d`, move の src でなければ色が違う。 -/
def interfOk (c : Temp → Temp) (ins : Instr) (out : List Temp) : Bool :=
  ins.defs.all fun d => out.all fun x =>
    decide (x = d) || isMoveSrc ins x || decide (c d ≠ c x)

/-- 干渉の検査：全ての命令で `interfOk`。 -/
def checkInterf (c : Temp → Temp) (p : Prog) (lo : List (List Temp)) : Bool :=
  (List.range p.length).all fun i =>
    match p[i]? with
    | some ins => interfOk c ins (liveOutAt lo i)
    | none => true

/-- 命令列に現れる全ての temp。 -/
def allTemps (p : Prog) : List Temp := p.flatMap fun ins => ins.defs ++ ins.uses

/-- 割付けの証明書（`CERT.md` の regalloc）。 -/
structure RegallocCert where
  allocatable : List Temp
  instrs : Prog
  liveOut : List (List Temp)
  color : List (Temp × Temp)
  result : Prog
  /-- 対象の機械（`riscv64`・`aarch64`・`x86_64`）。命令のメタデータの検査に使う。 -/
  target : String := "riscv64"
  /-- 作り直した temp（-O の再実体化）：元の命令とコピー。検査は `Remat.lean`。 -/
  remat : List RematEntry := []
  /-- 物理レジスタの数：これより小さい temp はレジスタ。実数を使う関数では 64
      （32..63 が浮動小数点のレジスタ。doc/23-real.md §5）。 -/
  physical : Nat := 32
  /-- レジスタのクラスごとの色（整数のレジスタ、浮動小数点のレジスタ）。1 クラスなら空。 -/
  classes : List (List Temp) := []
  /-- 割付けに渡された命令列（IRC の証明書にある。素朴な割付けにはない）。検査は `Remat.lean`。 -/
  input : Option Prog := none
  /-- 作り直しで定義を消した temp（`input` の命令を除いてよいのは、定義がこれらだけのもの）。 -/
  removed : List Temp := []
  deriving Repr

/-! ## 命令のメタデータの検査

  意味論（Mach）は、一般命令の効果が「宣言した `defs` にだけ及び、後継は `jumps` のとおり」で
  あることを仮定しています。この仮定は asm の文字列と `defs`・`uses`・`jumps`・種類の対応で
  決まるので、証明書がそれを偽れば、定理の前提が実機とずれます。そこで、次の対応を検査します
  （どれも 1 命令ずつ見るだけで、証明の変更は要りません。定理には余分な前提として入ります）。
-/

/-- 対象の機械ごとの表：move の asm、呼出しの命令名、呼出しで壊れる（caller-saved の）レジスタ。
    番号は Python の `sable/target/*.py` の temp の番号（riscv64 は x0..x31、aarch64 は xn が n+1、
    x86_64 は rax=1, rcx=2, rdx=3, rbx=4, rsp=5, rbp=6, rsi=7, rdi=8, r8..r15=9..16）。
    浮動小数点のレジスタ（f0..f31、d0..d31、xmm0..xmm15）は 32 + n で、その move と caller-saved。 -/
structure Arch where
  moveAsm : String
  callPrefixes : List String
  callerSaved : List Temp
  fmoveAsm : String
  fcallerSaved : List Temp

/-- 対象の機械の名前から、その機械の命令のメタデータ。 -/
def archOf : String → Option Arch
  | "riscv64" => some ⟨"mv `d0, `s0", ["call ", "jal ", "jalr "],
      [5, 6, 7, 28, 29, 30, 10, 11, 12, 13, 14, 15, 16, 17],      -- t0..t5, a0..a7
      "fmv.d `d0, `s0",
      [32, 33, 34, 35, 36, 37, 38, 39, 60, 61, 62, 63, 42, 43, 44, 45, 46, 47, 48, 49]⟩
                                                                  -- ft0..ft11, fa0..fa7
  | "aarch64" => some ⟨"mov `d0, `s0", ["bl ", "blr "],
      [9, 10, 11, 12, 13, 14, 15, 16, 19, 1, 2, 3, 4, 5, 6, 7, 8],  -- x8..x15, x18, x0..x7
      "fmov `d0, `s0",
      [48, 49, 50, 51, 52, 53, 54, 55, 56, 57, 58, 59, 60, 61, 62, 63,
       32, 33, 34, 35, 36, 37, 38, 39]⟩                           -- d16..d31, d0..d7
  | "x86_64" => some ⟨"mov `d0, `s0", ["call "],
      [1, 8, 7, 3, 2, 9, 10, 11, 12],                             -- rax と 8 つの引数レジスタ
      "movapd `d0, `s0",
      [32, 33, 34, 35, 36, 37, 38, 39, 40, 41, 42, 43, 44, 45, 46, 47]⟩  -- xmm0..xmm15
  | _ => none

/-- move の asm と、その両端の色が同じクラスか：整数の move は 0..31 の間、浮動小数点の move は 32..63 の間。 -/
def moveOk (a : Arch) (asm : String) (cd cs : Temp) : Bool :=
  (asm == a.moveAsm && decide (cd < 32) && decide (cs < 32)) ||
    (asm == a.fmoveAsm && decide (32 ≤ cd ∧ cd < 64) && decide (32 ≤ cs ∧ cs < 64))

/-- 証明書の `classes`：空（1 クラス）か、整数のレジスタ（0..31）と浮動小数点のレジスタ（32..）の 2 つで、
    並べると `allocatable`。 -/
def classesOk (cl : List (List Temp)) (alloc : List Temp) : Bool :=
  match cl with
  | [] => true
  | [ki, kf] => ki ++ kf == alloc && ki.all (fun r => decide (r < 32)) && kf.all (fun r => decide (32 ≤ r))
  | _ => false

/-! ### レジスタのクラス

  一般命令の asm は、置き場所 `` `dK ``・`` `sK `` ごとに、そこに書けるレジスタのクラスが決まっています
  （`fmul.d` の 3 つは浮動小数点のレジスタ、`feq.d` の定義は整数のレジスタ）。証明書は temp ごとの
  クラスを持たないので、検査器はクラスを asm から読みます：各行の命令名と、置き場所が左から何番目の
  レジスタの位置か（番地の `[…]`・`(…)` の中は整数のレジスタ）から、対象の機械の表 `operandClasses`
  で引きます。割付後の命令列 `result` の全ての命令で、置き場所に入った色がそのクラスのレジスタで
  あることを確かめます（move は `moveOk`）。定理 `regalloc_classes` がその意味です。 -/

/-- レジスタのクラス。`any` は両方のクラスのレジスタを取る命令（AArch64 の `ldr`・`str`・`fmov`、
    x86-64 の `movq`）の位置で、どちらのレジスタでもよい（`fmov`・`movq` は `needsFloat` も見る）。 -/
inductive RegClass where
  | int
  | float
  | any
  deriving Repr, DecidableEq

/-- 色 `r` がクラスのレジスタか：整数のレジスタは 0..31、浮動小数点のレジスタは 32..63（`moveOk` と同じ）。 -/
def RegClass.has : RegClass → Temp → Bool
  | .int, r => decide (r < 32)
  | .float, r => decide (32 ≤ r ∧ r < 64)
  | .any, _ => true

/-- 対象の機械の命令名ごとに、レジスタの位置（番地の中でない置き場所を左から数えたもの）のクラス。
    表にない命令と、並びより後ろの位置は整数のレジスタ。命令名は Python の命令選択
    （`sable/select.py`、`sable/target/*.py`）が浮動小数点のレジスタに使うもの全て。 -/
def operandClasses : String → String → List RegClass
  | "riscv64", "fadd.d" | "riscv64", "fsub.d" | "riscv64", "fmul.d" | "riscv64", "fdiv.d"
  | "riscv64", "fsgnj.d" | "riscv64", "fsgnjn.d" | "riscv64", "fsgnjx.d" | "riscv64", "fsqrt.d"
  | "riscv64", "fneg.d" | "riscv64", "fabs.d" | "riscv64", "fmv.d" | "riscv64", "fld" | "riscv64", "fsd" =>
    [.float, .float, .float]
  | "riscv64", "feq.d" | "riscv64", "flt.d" | "riscv64", "fle.d" => [.int, .float, .float]
  | "riscv64", "fcvt.d.l" | "riscv64", "fmv.d.x" => [.float, .int]
  | "riscv64", "fcvt.l.d" | "riscv64", "fmv.x.d" => [.int, .float]
  | "aarch64", "fadd" | "aarch64", "fsub" | "aarch64", "fmul" | "aarch64", "fdiv"
  | "aarch64", "fneg" | "aarch64", "fabs" | "aarch64", "fsqrt" | "aarch64", "fcmp" =>
    [.float, .float, .float]
  | "aarch64", "scvtf" => [.float, .int]
  | "aarch64", "fcvtzs" => [.int, .float]
  | "aarch64", "fmov" | "aarch64", "ldr" | "aarch64", "str" | "aarch64", "ldur" | "aarch64", "stur" =>
    [.any, .any]
  | "x86_64", "addsd" | "x86_64", "subsd" | "x86_64", "mulsd" | "x86_64", "divsd" | "x86_64", "sqrtsd"
  | "x86_64", "cmpeqsd" | "x86_64", "cmpltsd" | "x86_64", "cmplesd" | "x86_64", "movsd"
  | "x86_64", "movapd" | "x86_64", "xorpd" | "x86_64", "andpd" => [.float, .float]
  | "x86_64", "cvtsi2sd" => [.float, .int]
  | "x86_64", "cvttsd2si" => [.int, .float]
  | "x86_64", "movq" => [.any, .any]
  | _, _ => []

/-- `placesOf` の本体：命令名の後ろを左から 1 文字ずつ読み、置き場所ごとに（定義か、添字、クラス）。
    `depth` は開いている `[`・`(` の数（その中は番地で整数）、`n` はここまでのレジスタの位置の数。 -/
def placesGo (cls : List RegClass) : Nat → Nat → List Char → List (Bool × Nat × RegClass)
  | depth, n, '`' :: k :: rest =>
    if k == 'd' || k == 's' then
      let idx := (String.mk (rest.takeWhile Char.isDigit)).toNat?.getD 0
      (k == 'd', idx, if depth = 0 then cls.getD n .int else .int) ::
        placesGo cls depth (if depth = 0 then n + 1 else n) rest
    else placesGo cls depth n (k :: rest)
  | depth, n, c :: rest =>
    let depth' := if c == '[' || c == '(' then depth + 1 else if c == ']' || c == ')' then depth - 1 else depth
    placesGo cls depth' n rest
  | _, _, [] => []

/-- 1 行の命令名。 -/
def mnemonicOf (ln : String) : String :=
  String.mk (ln.trimLeft.toList.takeWhile (· != ' '))

/-- 1 行の全ての置き場所の（定義か、添字、クラス）。先頭の語が命令名。 -/
def placesLine (target ln : String) : List (Bool × Nat × RegClass) :=
  let cs := ln.trimLeft.toList
  placesGo (operandClasses target (mnemonicOf ln)) 0 0 (cs.dropWhile (· != ' '))

/-- asm の全ての置き場所の（定義か、添字、クラス）。行ごとに `placesLine`。 -/
def placesOf (target asm : String) : List (Bool × Nat × RegClass) :=
  (asm.splitOn "\n").flatMap (placesLine target)

/-- 両方の位置が `any` でも、少なくとも一方は浮動小数点のレジスタの命令（AArch64 の `fmov`、
    x86-64 の `movq`）：`fmov x9, x9` のような整数どうしの形は無い。 -/
def needsFloat : String → String → Bool
  | "aarch64", "fmov" | "x86_64", "movq" => true
  | _, _ => false

/-- 一般命令の置き場所に入ったレジスタが、どれもその位置のクラスのもの。`needsFloat` の命令では、
    番地の外の置き場所の少なくとも 1 つが浮動小数点のレジスタ。 -/
def classOk (target asm : String) (ds us : List Temp) : Bool :=
  let reg := fun (isDef : Bool) (k : Nat) => (if isDef then ds else us).getD k 0
  (placesOf target asm).all (fun (isDef, k, cl) => cl.has (reg isDef k)) &&
  (asm.splitOn "\n").all fun ln =>
    !needsFloat target (mnemonicOf ln) ||
    (placesLine target ln).any fun (isDef, k, cl) => cl == .any && RegClass.float.has (reg isDef k)

/-- 割付後の 1 命令のレジスタのクラス：一般命令は `classOk`、move は `moveOk`。 -/
def instrClassOk (a : Arch) (target : String) : Instr → Bool
  | .oper asm ds us _ => classOk target asm ds us
  | .move asm d s => moveOk a asm d s
  | .label _ => true

/-- 戻らない実行時エラーの手続き（`__rt_error1` など）。呼んだ後のレジスタは問題にならない。 -/
def noReturnPrefix : String := "__rt_error"

/-- asm のどこかの行が呼出しの命令で始まるか（戻らない `__rt_error…` の呼出しは除く）。 -/
def isCall (a : Arch) (asm : String) : Bool :=
  (asm.splitOn "\n").any fun ln => a.callPrefixes.any fun pre =>
    let t := ln.trimLeft
    t.startsWith pre && !((t.drop pre.length).trimLeft.startsWith noReturnPrefix)

/-- 添字の数字列が 1 文字以上あって `n` 未満。 -/
def phIndexOk (n : Nat) (cs : List Char) : Bool :=
  let ds := cs.takeWhile Char.isDigit
  !ds.isEmpty && decide ((String.mk ds).toNat! < n)

/-- asm の `` `dK `` は `K < defs.length`、`` `sK `` は `K < uses.length`。それ以外の `` ` `` は認めない。 -/
def placeholdersOk (nd ns : Nat) (asm : String) : Bool :=
  (asm.splitOn "`").tail.all fun piece => match piece.toList with
    | 'd' :: rest => phIndexOk nd rest
    | 's' :: rest => phIndexOk ns rest
    | _ => false

/-- 名前（ラベル）の一部になる文字。 -/
def isNameChar (ch : Char) : Bool := ch.isAlphanum || ch == '_' || ch == '.' || ch == '$'

/-- `asmLabels` の本体：直前の文字 `prev` を覚えて文字列を一度だけ走査し、名前の途中でない `.L` から
  名前の文字が続く限りをラベルとして拾う。ラベルは元の文字列から取るので、`.LP.Lookup.B3` のように
  ラベルの中にもう一度 `.L` が現れても切れない（中の `.L` は名前の文字の後ろなので拾わない）。 -/
def asmLabelsGo : Char → List Char → List String
  | prev, '.' :: 'L' :: rest =>
    (if isNameChar prev then [] else [".L" ++ String.mk (rest.takeWhile isNameChar)]) ++
      asmLabelsGo 'L' rest
  | _, c :: rest => asmLabelsGo c rest
  | _, [] => []

/-- asm に現れる `.L` で始まるラベル（名前の途中の `.L` は除く）。 -/
def asmLabels (asm : String) : List String := asmLabelsGo ' ' asm.toList

/-- メタデータの検査（名前つき）。 -/
def metaChecks (c : RegallocCert) : List (String × Bool) :=
  match archOf c.target with
  | none => [("unknown target", false)]
  | some a =>
    [ ("move whose asm is not the target's register move of its class",
        c.instrs.all fun ins => match ins with
          | .move asm d s => moveOk a asm (colorOf c.physical c.color d) (colorOf c.physical c.color s)
          | _ => true),
      ("call that does not define every caller-saved allocatable register",
        c.instrs.all fun ins => match ins with
          | .oper asm ds _ _ => !isCall a asm ||
              ((a.callerSaved ++ a.fcallerSaved).filter fun r => decide (r ∈ c.allocatable)).all
                fun r => decide (r ∈ ds)
          | _ => true),
      ("register of the wrong class in result", c.result.all (instrClassOk a c.target)),
      ("physical is neither 32 nor 64", decide (c.physical = 32 ∨ c.physical = 64)),
      ("classes are not the integer and the floating-point registers", classesOk c.classes c.allocatable),
      ("asm placeholder out of range",
        c.instrs.all fun ins => match ins with
          | .oper asm ds us _ => placeholdersOk ds.length us.length asm
          | _ => true),
      ("some instruction defines x0",
        c.instrs.all fun ins => !decide (0 ∈ ins.defs)),
      ("label in asm missing from jumps",
        c.instrs.all fun ins => match ins with
          | .oper asm _ _ js => (asmLabels asm).all fun l => decide (l ∈ js.getD [])
          | _ => true),
      ("entry live-in contains a virtual temp",
        (liveIn c.instrs c.liveOut 0).all fun x => decide (x < c.physical)) ]

/-- 検査の一覧（名前つき）。`checkRegalloc` はこれらの論理積。 -/
def regallocChecks (c : RegallocCert) : List (String × Bool) :=
  [ ("live_out length differs from instrs", c.liveOut.length == c.instrs.length),
    ("undefined jump label", checkLabels c.instrs),
    ("live_out is not a post-fixpoint", checkLive c.instrs c.liveOut),
    ("interference violated", checkInterf (colorOf c.physical c.color) c.instrs c.liveOut),
    ("some virtual temp has no color",
      (allTemps c.instrs).all fun t => decide (t < c.physical) || (lookupD c.color t).isSome),
    ("color not in allocatable",
      c.color.all fun (t, r) => if t < c.physical then decide (r = t) else decide (r ∈ c.allocatable)),
    ("allocatable contains zero or a non-physical register",
      c.allocatable.all fun r => decide (0 < r ∧ r < c.physical)),
    ("result differs from colored program",
      decide (c.result = allocate (colorOf c.physical c.color) c.instrs)) ]
    ++ metaChecks c ++ rematChecks c.target c.instrs c.input c.removed c.remat c.physical

/-- 割付けの検査器：`regallocChecks` が全て通るか。定理 `regalloc_sound` の前提。 -/
def checkRegalloc (c : RegallocCert) : Bool := (regallocChecks c).all (·.2)

/-! ## 位置の対応 -/

/-- 元の位置 `i` に対応する割付後の位置。 -/
def pos (c : Temp → Temp) (p : Prog) (i : Nat) : Nat := ((p.take i).filterMap (colorInstr c)).length

theorem getElem?_pos_some {c : Temp → Temp} {p : Prog} {i : Nat} {ins y : Instr}
    (h : p[i]? = some ins) (hy : colorInstr c ins = some y) :
    (allocate c p)[pos c p i]? = some y := by
  obtain ⟨hi, hget⟩ := List.getElem?_eq_some_iff.1 h
  have hd : p.drop i = ins :: p.drop (i + 1) := by rw [List.drop_eq_getElem_cons hi, hget]
  have key : p.filterMap (colorInstr c) =
      (p.take i).filterMap (colorInstr c) ++ y :: (p.drop (i + 1)).filterMap (colorInstr c) := by
    conv => lhs; rw [← List.take_append_drop i p]
    rw [List.filterMap_append, hd, List.filterMap_cons, hy]
  unfold allocate pos
  rw [key, List.getElem?_append_right (Nat.le_refl _)]
  simp

theorem getElem?_pos_none {c : Temp → Temp} {p : Prog} {i : Nat} (h : p[i]? = none) :
    (allocate c p)[pos c p i]? = none := by
  have hi : p.length ≤ i := by simpa using h
  unfold allocate pos
  rw [List.take_of_length_le hi]
  simp

theorem pos_succ {c : Temp → Temp} {p : Prog} {i : Nat} {ins : Instr} (h : p[i]? = some ins) :
    pos c p (i + 1) = pos c p i + (match colorInstr c ins with | some _ => 1 | none => 0) := by
  unfold pos
  rw [List.take_succ, h, List.filterMap_append]
  simp only [Option.toList, List.filterMap_cons, List.filterMap_nil, List.length_append]
  cases colorInstr c ins <;> simp

theorem pos_zero {c : Temp → Temp} {p : Prog} : pos c p 0 = 0 := by simp [pos]

theorem pos_cons_succ {c : Temp → Temp} {a : Instr} {p : Prog} {j : Nat} :
    pos c (a :: p) (j + 1) = (match colorInstr c a with | some _ => 1 | none => 0) + pos c p j := by
  unfold pos
  rw [List.take_succ_cons, List.filterMap_cons]
  split <;> simp_all <;> omega

theorem labelPos_allocate (c : Temp → Temp) (p : Prog) (l : String) :
    labelPos (allocate c p) l = (labelPos p l).map (pos c p) := by
  induction p with
  | nil => simp [allocate, labelPos]
  | cons a p ih =>
    have hmap : ∀ o : Option Nat, Option.map (pos c (a :: p)) (Option.map (· + 1) o) =
        Option.map (fun j => (match colorInstr c a with | some _ => 1 | none => 0) + pos c p j) o := by
      intro o; cases o <;> simp [pos_cons_succ]
    unfold allocate at *
    rw [List.filterMap_cons]
    cases a with
    | label l' =>
      simp only [colorInstr, labelPos]
      by_cases hl : l' = l
      · simp [hl, pos_zero]
      · simp only [hl, if_false, ih, hmap, colorInstr]
        cases labelPos p l <;> simp; omega
    | oper a ds us js =>
      simp only [colorInstr, labelPos, ih, hmap]
      cases labelPos p l <;> simp; omega
    | move a d s =>
      simp only [colorInstr, labelPos]
      by_cases hc : c d = c s
      · simp only [hc, if_true, ih, hmap, colorInstr]
        cases labelPos p l <;> simp
      · simp only [hc, if_false, labelPos, ih, hmap, colorInstr]
        cases labelPos p l <;> simp; omega

/-! ## 検査から取り出す事実 -/

theorem checkInterf_spec {c : Temp → Temp} {p : Prog} {lo} (h : checkInterf c p lo = true)
    {i : Nat} {ins : Instr} (hp : p[i]? = some ins) {d x : Temp} (hd : d ∈ ins.defs)
    (hx : x ∈ liveOutAt lo i) (hne : x ≠ d) (hm : isMoveSrc ins x = false) : c d ≠ c x := by
  have hi : i < p.length := (List.getElem?_eq_some_iff.1 hp).1
  unfold checkInterf at h
  simp only [List.all_eq_true, List.mem_range] at h
  have := h i hi
  rw [hp] at this
  simp only [interfOk, List.all_eq_true, Bool.or_eq_true, decide_eq_true_eq] at this
  rcases this d hd x hx with (h1 | h1) | h1
  · exact absurd h1 hne
  · rw [hm] at h1; exact absurd h1 (by decide)
  · exact h1

/-! ## 模倣 -/

/-- 不変条件：`live_in(i)` の全ての temp について、割付後の環境の色の値が元の値に等しい。 -/
def Agree {V : Type} (p : Prog) (lo : List (List Temp)) (c : Temp → Temp) (i : Nat)
    (e e' : Temp → V) : Prop :=
  ∀ x ∈ liveIn p lo i, e' (c x) = e x

section Sim

variable {V M : Type} {c : Temp → Temp} {p : Prog} {lo : List (List Temp)}

theorem live_flow (hl : checkLive p lo = true) {i j : Nat} {ins : Instr} (h : p[i]? = some ins)
    (hj : j ∈ succs p i ∨ p[j]? = none) {x : Temp} (hx : x ∈ liveIn p lo j) :
    x ∈ liveOutAt lo i := by
  rcases hj with hj | hj
  · exact checkLive_spec hl (List.getElem?_eq_some_iff.1 h).1 hj hx
  · rw [liveIn_none hj] at hx; cases hx

theorem agree_label (hl : checkLive p lo = true) {i : Nat} {l : String}
    (h : p[i]? = some (.label l)) {e e' : Temp → V} (hag : Agree p lo c i e e') :
    Agree p lo c (i + 1) e e' := by
  intro x hx
  have hout := live_flow hl h (succ_next h (by intros; simp)) hx
  exact hag x (liveIn_out h hout (by simp [Instr.defs]))

theorem agree_move (hl : checkLive p lo = true) (hi : checkInterf c p lo = true) {i : Nat}
    {a : String} {d s : Temp} (h : p[i]? = some (.move a d s)) {e e' : Temp → V}
    (hag : Agree p lo c i e e') :
    Agree p lo c (i + 1) (upd e d (e s))
      (if c d = c s then e' else upd e' (c d) (e' (c s))) := by
  intro x hx
  have hout := live_flow hl h (succ_next h (by intros; simp)) hx
  have hs : e' (c s) = e s := hag s (liveIn_uses h (by simp [Instr.uses]))
  by_cases hxd : x = d
  · subst hxd
    by_cases hc : c x = c s
    · simp [upd, hc, hs]
    · simp [upd, hc, hs]
  · have hx' : e' (c x) = e x := hag x (liveIn_out h hout (by simp [Instr.defs, hxd]))
    by_cases hc : c d = c s
    · simp [upd, hc, hxd, hx']
    · simp only [hc, if_false, upd, hxd]
      by_cases hcx : c x = c d
      · -- 干渉の検査：x は move の src でなければならない
        have hms : isMoveSrc (.move a d s) x = true := by
          cases hm : isMoveSrc (.move a d s) x
          · exact absurd hcx.symm (checkInterf_spec hi h (by simp [Instr.defs]) hout hxd hm)
          · rfl
        have hxs : x = s := by simpa [isMoveSrc] using hms
        subst hxs; rw [← hcx]; simpa using hs
      · simp [hcx, hx']

theorem assign_color [Inhabited V] (e e' : Temp → V) (x : Temp) :
    ∀ (ds : List Temp) (vs : List V), (x ∉ ds → e' (c x) = e x) →
      (∀ d ∈ ds, c d = c x → d = x) →
      assign e' (ds.map c) vs (c x) = assign e ds vs x
  | [], vs, h1, _ => by simp [assign]; exact h1 (by simp)
  | d :: ds, vs, h1, h2 => by
    simp only [List.map_cons, assign]
    by_cases hxd : x = d
    · subst hxd; simp
    · have hc : c x ≠ c d := fun h => hxd (h2 d (by simp) h.symm).symm
      simp only [hc, hxd, if_false]
      exact assign_color e e' x ds vs.tail (fun hn => h1 (by simp [hxd, hn]))
        (fun d' hd' => h2 d' (by simp [hd']))

theorem agree_oper [Inhabited V] (hl : checkLive p lo = true) (hi : checkInterf c p lo = true)
    {i j : Nat} {a ds us js} (h : p[i]? = some (.oper a ds us js)) (hj : j ∈ succs p i ∨ p[j]? = none)
    {e e' : Temp → V} (hag : Agree p lo c i e e') (vs : List V) :
    Agree p lo c j (assign e ds vs) (assign e' (ds.map c) vs) := by
  intro x hx
  have hout := live_flow hl h hj hx
  apply assign_color
  · intro hn; exact hag x (liveIn_out h hout (by simpa [Instr.defs] using hn))
  · intro d hd hcd
    apply Classical.byContradiction
    intro hne
    exact checkInterf_spec hi h (by simpa [Instr.defs] using hd) hout (Ne.symm hne)
      (by simp [isMoveSrc]) hcd

theorem skip_sim (hl : checkLive p lo = true) (hi : checkInterf c p lo = true)
    (pc : Nat) (e e' : Temp → V) (hag : Agree p lo c pc e e') :
    (skip (allocate c p) (pos c p pc) e').1 = pos c p (skip p pc e).1 ∧
      Agree p lo c (skip p pc e).1 (skip p pc e).2 (skip (allocate c p) (pos c p pc) e').2 := by
  match h : p[pc]? with
  | none =>
    rw [skip_none h, skip_none (getElem?_pos_none h)]
    exact ⟨rfl, hag⟩
  | some (.oper a ds us js) =>
    rw [skip_oper h, skip_oper (getElem?_pos_some h rfl)]
    exact ⟨rfl, hag⟩
  | some (.label l) =>
    rw [skip_label h, skip_label (getElem?_pos_some h rfl)]
    have hp : pos c p (pc + 1) = pos c p pc + 1 := by rw [pos_succ h]; simp [colorInstr]
    rw [← hp]
    exact skip_sim hl hi (pc + 1) e e' (agree_label hl h hag)
  | some (.move a d s) =>
    rw [skip_move h]
    have hag' := agree_move hl hi h hag
    by_cases hc : c d = c s
    · have hp : pos c p (pc + 1) = pos c p pc := by rw [pos_succ h]; simp [colorInstr, hc]
      simp only [hc, if_true] at hag'
      rw [← hp]
      exact skip_sim hl hi (pc + 1) _ e' hag'
    · have hy : colorInstr c (.move a d s) = some (.move a (c d) (c s)) := by simp [colorInstr, hc]
      rw [skip_move (getElem?_pos_some h hy)]
      have hp : pos c p (pc + 1) = pos c p pc + 1 := by rw [pos_succ h, hy]
      simp only [hc, if_false] at hag'
      rw [← hp]
      exact skip_sim hl hi (pc + 1) _ _ hag'
termination_by p.length - pc
decreasing_by
  all_goals (have := (List.getElem?_eq_some_iff.1 h).1; omega)

theorem run_sim [Inhabited V] (hl : checkLive p lo = true) (hi : checkInterf c p lo = true)
    (sem : Sem V M) :
    ∀ (n pc : Nat) (e e' : Temp → V) (m : M), Agree p lo c pc e e' →
      run sem (allocate c p) n (pos c p pc) e' m = run sem p n pc e m := by
  intro n
  induction n with
  | zero => intros; simp [run]
  | succ n ih =>
    intro pc e e' m hag
    rw [run, run]
    obtain ⟨h1, h2⟩ := skip_sim hl hi pc e e' hag
    have hs := skip_stops p pc e
    generalize skip p pc e = s at h1 h2 hs
    generalize skip (allocate c p) (pos c p pc) e' = s' at h1 h2
    obtain ⟨q, e1⟩ := s
    obtain ⟨q', e1'⟩ := s'
    simp only at h1 h2 hs
    subst h1
    dsimp only
    rcases hs with hn | ⟨a, ds, us, js, ho⟩
    · simp only [hn, getElem?_pos_none hn]
    · rw [ho, getElem?_pos_some ho rfl]
      have hargs : (us.map c).map e1' = us.map e1 := by
        rw [List.map_map]
        apply List.map_congr_left
        intro u hu
        exact h2 u (liveIn_uses ho (by simpa [Instr.uses] using hu))
      simp only [hargs]
      generalize sem a m (List.map e1 us) = r
      obtain ⟨m', vals, k⟩ := r
      cases js with
      | none =>
        simp only
        have hp : pos c p (q + 1) = pos c p q + 1 := by rw [pos_succ ho]; simp [colorInstr]
        rw [← hp, ih]
        exact agree_oper hl hi ho (succ_next ho (by intros; simp)) h2 vals
      | some ls =>
        simp only
        have hb : ls[k]?.bind (labelPos (allocate c p)) = (ls[k]?.bind (labelPos p)).map (pos c p) := by
          cases ls[k]? <;> simp [labelPos_allocate]
        rw [hb]
        cases hj : ls[k]?.bind (labelPos p) with
        | none => simp
        | some j =>
          simp only [Option.map_some']
          rw [ih]
          apply agree_oper hl hi ho _ h2 vals
          left
          obtain ⟨l, hl1, hl2⟩ := Option.bind_eq_some.1 hj
          exact succ_jump ho (List.mem_of_getElem? hl1) hl2

end Sim

/-! ## 主定理 -/

/-- 割付の検査器が受理すれば、入口の live_in が色を通して一致している任意の環境から、
    割付後の命令列 `result` は元の命令列と同じ観測列（move 以外の命令とその使用値、停止時のメモリ）を出す。
    燃料（実行する一般命令の数）は任意。 -/
theorem regalloc_sound {V M : Type} [Inhabited V] (cert : RegallocCert)
    (hc : checkRegalloc cert = true) (sem : Sem V M) (fuel : Nat) (e e' : Temp → V) (m : M)
    (hentry : ∀ x ∈ liveIn cert.instrs cert.liveOut 0, e' (colorOf cert.physical cert.color x) = e x) :
    run sem cert.result fuel 0 e' m = run sem cert.instrs fuel 0 e m := by
  have hall : ∀ q ∈ regallocChecks cert, q.2 = true := by
    unfold checkRegalloc at hc; simpa [List.all_eq_true] using hc
  have hl : checkLive cert.instrs cert.liveOut = true :=
    hall ("live_out is not a post-fixpoint", checkLive cert.instrs cert.liveOut) (by simp [regallocChecks])
  have hi : checkInterf (colorOf cert.physical cert.color) cert.instrs cert.liveOut = true :=
    hall ("interference violated", checkInterf (colorOf cert.physical cert.color) cert.instrs cert.liveOut) (by simp [regallocChecks])
  have hr : cert.result = allocate (colorOf cert.physical cert.color) cert.instrs := by
    have := hall ("result differs from colored program", decide (cert.result = allocate (colorOf cert.physical cert.color) cert.instrs))
      (by simp [regallocChecks])
    simpa using this
  rw [hr]
  have := run_sim (V := V) (M := M) hl hi sem fuel 0 e e' m hentry
  rwa [pos_zero] at this

/-! ## 割付後は物理レジスタだけ -/

theorem lookupD_mem : ∀ {cm : List (Temp × Temp)} {t r : Temp}, lookupD cm t = some r → (t, r) ∈ cm
  | [], _, _, h => by simp [lookupD] at h
  | (k, v) :: rest, t, r, h => by
    simp only [lookupD] at h
    split at h
    · cases h; subst_vars; simp
    · exact List.mem_cons_of_mem _ (lookupD_mem h)

theorem colorInstr_temps {c : Temp → Temp} {ins y : Instr} (h : colorInstr c ins = some y) :
    ∀ t ∈ y.defs ++ y.uses, ∃ u ∈ ins.defs ++ ins.uses, t = c u := by
  intro t ht
  cases ins with
  | label l => simp [colorInstr] at h; subst h; simp [Instr.defs, Instr.uses] at ht
  | oper a ds us js =>
    simp [colorInstr] at h; subst h
    simp only [Instr.defs, Instr.uses, List.mem_append, List.mem_map] at ht ⊢
    rcases ht with ⟨u, hu, rfl⟩ | ⟨u, hu, rfl⟩
    · exact ⟨u, Or.inl hu, rfl⟩
    · exact ⟨u, Or.inr hu, rfl⟩
  | move a d s =>
    simp only [colorInstr] at h
    split at h
    · cases h
    · cases h
      simp only [Instr.defs, Instr.uses, List.mem_append, List.mem_singleton] at ht ⊢
      rcases ht with rfl | rfl
      · exact ⟨d, Or.inl rfl, rfl⟩
      · exact ⟨s, Or.inr rfl, rfl⟩

/-- 検査器が受理すれば、`result` に現れる temp は全て物理レジスタ（`physical` 未満）で、
    仮想 temp に由来するものは `allocatable` の要素（x0 ではない）。 -/
theorem regalloc_physical (cert : RegallocCert) (hc : checkRegalloc cert = true) :
    ∀ y ∈ cert.result, ∀ t ∈ y.defs ++ y.uses,
      ∃ u ∈ allTemps cert.instrs, t = colorOf cert.physical cert.color u ∧ t < cert.physical ∧
        (cert.physical ≤ u → t ∈ cert.allocatable ∧ 0 < t) := by
  have hall : ∀ q ∈ regallocChecks cert, q.2 = true := by
    unfold checkRegalloc at hc; simpa [List.all_eq_true] using hc
  have hr : cert.result = allocate (colorOf cert.physical cert.color) cert.instrs := by
    have := hall ("result differs from colored program",
      decide (cert.result = allocate (colorOf cert.physical cert.color) cert.instrs)) (by simp [regallocChecks])
    simpa using this
  have hcol := hall ("some virtual temp has no color", _) (by simp [regallocChecks]; first | rfl | exact Or.inl rfl)
  have hal := hall ("color not in allocatable", _) (by simp [regallocChecks]; first | rfl | exact Or.inl rfl)
  have hphys := hall ("allocatable contains zero or a non-physical register", _)
    (by simp [regallocChecks]; first | rfl | exact Or.inl rfl)
  simp only [List.all_eq_true, Bool.or_eq_true, decide_eq_true_eq] at hcol hal hphys
  intro y hy t ht
  rw [hr] at hy
  obtain ⟨ins, hins, hy⟩ := List.mem_filterMap.1 hy
  obtain ⟨u, hu, rfl⟩ := colorInstr_temps hy t ht
  have hu' : u ∈ allTemps cert.instrs := List.mem_flatMap.2 ⟨ins, hins, hu⟩
  refine ⟨u, hu', rfl, ?_⟩
  by_cases h32 : u < cert.physical
  · have : colorOf cert.physical cert.color u = u := by simp [colorOf, h32]
    rw [this]; exact ⟨h32, fun h => (Nat.lt_irrefl _ (Nat.lt_of_lt_of_le h32 h)).elim⟩
  · rcases hcol u hu' with h | h
    · exact absurd h h32
    · obtain ⟨r, hrr⟩ := Option.isSome_iff_exists.1 h
      have hm := hal _ (lookupD_mem hrr)
      simp only [h32, if_false, decide_eq_true_eq] at hm
      have hp := hphys r hm
      simp only [Bool.and_eq_true, decide_eq_true_eq] at hp
      simp only [colorOf, h32, if_false, hrr, Option.getD_some]
      exact ⟨hp.2, fun _ => ⟨hm, hp.1⟩⟩

/-! ## 入口：同じレジスタの中身から始めれば

  検査「entry live-in contains a virtual temp」により、入口で生きている temp は全て物理レジスタで、
  その色は自分自身です。したがって入口の前提は「割付の前後で、レジスタの中身が同じ」になります。 -/

theorem regalloc_sound_regs {V M : Type} [Inhabited V] (cert : RegallocCert)
    (hc : checkRegalloc cert = true) (sem : Sem V M) (fuel : Nat) (e e' : Temp → V) (m : M)
    (hentry : ∀ x, x < cert.physical → e' x = e x) :
    run sem cert.result fuel 0 e' m = run sem cert.instrs fuel 0 e m := by
  have hall : ∀ q ∈ regallocChecks cert, q.2 = true := by
    unfold checkRegalloc at hc; simpa [List.all_eq_true] using hc
  apply regalloc_sound cert hc sem fuel e e' m
  intro x hx
  cases ha : archOf cert.target with
  | none =>
    have := hall ("unknown target", false) (by simp [regallocChecks, metaChecks, ha])
    cases this
  | some a =>
    have h := hall ("entry live-in contains a virtual temp",
      (liveIn cert.instrs cert.liveOut 0).all fun x => decide (x < cert.physical))
      (by simp [regallocChecks, metaChecks, ha])
    simp only [List.all_eq_true, decide_eq_true_eq] at h
    have h32 := h x hx
    simp only [colorOf, h32, if_true]
    exact hentry x h32

/-! ## 割付後のレジスタのクラス

  `regalloc_sound` の意味論にはレジスタの名前空間が 1 つしかないので、それだけでは浮動小数点の値に
  整数のレジスタを塗った証明書も通ります（意味論の上では値は保たれ、実機では組み立てられないか、
  ビットを運ぶだけになる）。検査「register of the wrong class in result」がそれを除きます：受理されれば、
  `result` の全ての命令で、asm の置き場所に入ったレジスタはその位置のクラスのもの。 -/

/-- 検査器が受理すれば、対象の機械は既知で、`result` の全ての命令のレジスタのクラスが正しい
    （一般命令は asm の表 `operandClasses` のとおり、move は自分のクラスの 2 つのレジスタの間）。 -/
theorem regalloc_classes (cert : RegallocCert) (hc : checkRegalloc cert = true) :
    ∃ a, archOf cert.target = some a ∧ ∀ y ∈ cert.result, instrClassOk a cert.target y = true := by
  have hall : ∀ q ∈ regallocChecks cert, q.2 = true := by
    unfold checkRegalloc at hc; simpa [List.all_eq_true] using hc
  cases ha : archOf cert.target with
  | none =>
    have := hall ("unknown target", false) (by simp [regallocChecks, metaChecks, ha])
    cases this
  | some a =>
    have h := hall ("register of the wrong class in result", cert.result.all (instrClassOk a cert.target))
      (by simp [regallocChecks, metaChecks, ha])
    exact ⟨a, rfl, by simpa [List.all_eq_true] using h⟩

/-- 健全性をまとめて：入口でレジスタの中身が同じなら、`result` は `instrs` と同じ観測列を出し
    （`regalloc_sound_regs`）、そのレジスタはどれもクラスが正しい（`regalloc_classes`）。 -/
theorem regalloc_sound_classes {V M : Type} [Inhabited V] (cert : RegallocCert)
    (hc : checkRegalloc cert = true) (sem : Sem V M) (fuel : Nat) (e e' : Temp → V) (m : M)
    (hentry : ∀ x, x < cert.physical → e' x = e x) :
    run sem cert.result fuel 0 e' m = run sem cert.instrs fuel 0 e m ∧
      ∃ a, archOf cert.target = some a ∧ ∀ y ∈ cert.result, instrClassOk a cert.target y = true :=
  ⟨regalloc_sound_regs cert hc sem fuel e e' m hentry, regalloc_classes cert hc⟩

/-! ## 再実体化：コピーは元の命令の値を運ぶ

  `regalloc_sound` は `result` が `instrs` を模倣することを言うが、`instrs` の中の再実体化のコピーが
  正しいこと（消した元の定義と同じ値を作ること）は言わない。検査器はそれを `rematChecks`
  （`Remat.lean`）で確かめる。受理されれば、`instrs` を入口の環境 `e0` から走らせたとき、
  一般命令がコピーを読む所では、読む値は元の命令を `e0` で実行した値（`rematValue`）になる。
  `regalloc_sound` により `result` の出来事の列は `instrs` のものと同じなので、割付後の
  プログラムについても同じことが言える（`remat_sound_result`）。 -/

/-- `run` の出す全ての一般命令の出来事で、コピーの temp から読んだ引数は、元の命令を入口の環境で
    実行した値（どのメモリでも同じ）。(a) の形の命令の値がメモリによらないこと（`RematPure`）が前提。 -/
theorem remat_sound {V M : Type} [Inhabited V] (cert : RegallocCert)
    (hc : checkRegalloc cert = true) (sem : Sem V M)
    (hpure : ∀ ra, rematArchOf cert.target = some ra → RematPure sem ra)
    (fuel : Nat) (e0 : Temp → V) (m0 : M) {a : String} {args : List V}
    (hev : Event.op a args ∈ run sem cert.instrs fuel 0 e0 m0) :
    ∃ (ds us : List Temp) (js : Option (List String)), (∃ q : Nat, cert.instrs[q]? = some (Instr.oper a ds us js)) ∧ args.length = us.length ∧
      ∀ r ∈ cert.remat, ∀ c ∈ r.copies, ∀ k : Nat, us[k]? = some c →
        ∀ m, args[k]? = some (rematValue sem r.orig e0 m) := by
  have hall : ∀ q ∈ regallocChecks cert, q.2 = true := by
    unfold checkRegalloc at hc; simpa [List.all_eq_true] using hc
  have hrm : (copyChecks cert.target cert.instrs cert.remat).all (·.2) = true := by
    rw [List.all_eq_true]; intro q hq; exact hall q (by simp [regallocChecks, rematChecks, hq])
  obtain ⟨q, e1, m1, ds, us, js, hreach, hq, rfl⟩ := run_reach sem cert.instrs e0 m0 fuel 0 e0 m0 .start a args hev
  refine ⟨ds, us, js, ⟨q, hq⟩, by simp, fun r hr c hcp k hk m => ?_⟩
  have hcu : c ∈ (Instr.oper a ds us js).uses := by simpa [Instr.uses] using List.mem_of_getElem? hk
  rw [List.getElem?_map, hk]
  simp only [Option.map_some']
  rw [copy_value hrm hpure hr hcp hreach hq hcu m]

/-- 同じことを割付後の命令列 `result` について（入口の前提は `regalloc_sound_regs` と同じ）。 -/
theorem remat_sound_result {V M : Type} [Inhabited V] (cert : RegallocCert)
    (hc : checkRegalloc cert = true) (sem : Sem V M)
    (hpure : ∀ ra, rematArchOf cert.target = some ra → RematPure sem ra)
    (fuel : Nat) (e e' : Temp → V) (m0 : M) (hentry : ∀ x, x < cert.physical → e' x = e x)
    {a : String} {args : List V} (hev : Event.op a args ∈ run sem cert.result fuel 0 e' m0) :
    ∃ (ds us : List Temp) (js : Option (List String)), (∃ q : Nat, cert.instrs[q]? = some (Instr.oper a ds us js)) ∧ args.length = us.length ∧
      ∀ r ∈ cert.remat, ∀ c ∈ r.copies, ∀ k : Nat, us[k]? = some c →
        ∀ m, args[k]? = some (rematValue sem r.orig e m) := by
  rw [regalloc_sound_regs cert hc sem fuel e e' m0 hentry] at hev
  exact remat_sound cert hc sem hpure fuel e m0 hev

/-! ## 再実体化：元の命令は `input` での定義で、作り直しは全て書かれている

  `remat_sound` は、コピーが証明書の書く元の命令の値を運ぶことを言う。証明書に `input`（割付けに
  渡された命令列）があれば、検査器は元の命令が `input` での作り直した temp の定義（move の鎖を
  たどって）であることと、`instrs` が `input` から作り直し（`remat` のコピーを入れ、`removed` の定義を
  除く）と spill のコードだけでできていることも確かめる。`remat_origin` は前者の意味：`input` を
  実行したとき、鎖の temp を読む所で読む値は、元の命令の値（コピーが運ぶ値と同じ）か、まだ定義して
  いない鎖の temp（仮想 temp）の入口の値。`remat_aligned` は後者を `Aligned` の形で言う。 -/

/-- `input` を実行した全ての一般命令の出来事で、作り直した temp の鎖の temp から読んだ引数は、
    元の命令を入口の環境で実行した値か、鎖の temp（仮想 temp）の入口の値。 -/
theorem remat_origin {V M : Type} [Inhabited V] (cert : RegallocCert)
    (hc : checkRegalloc cert = true) (sem : Sem V M)
    (hpure : ∀ ra, rematArchOf cert.target = some ra → RematPure sem ra)
    {q : Prog} (hq : cert.input = some q)
    (fuel : Nat) (e0 : Temp → V) (m0 : M) {a : String} {args : List V}
    (hev : Event.op a args ∈ run sem q fuel 0 e0 m0) :
    ∃ (ds us : List Temp) (js : Option (List String)), (∃ i : Nat, q[i]? = some (Instr.oper a ds us js)) ∧
      args.length = us.length ∧
      ∀ r ∈ cert.remat, r.temp ∈ rematChain q r.temp ∧
        ∀ x ∈ rematChain q r.temp, ∀ k : Nat, us[k]? = some x → ∀ m,
          args[k]? = some (rematValue sem r.orig e0 m) ∨
            ∃ z ∈ rematChain q r.temp, 32 ≤ z ∧ args[k]? = some (e0 z) := by
  have hall : ∀ c ∈ regallocChecks cert, c.2 = true := by
    unfold checkRegalloc at hc; simpa [List.all_eq_true] using hc
  have hrm : (rematChecks cert.target cert.instrs (some q) cert.removed cert.remat cert.physical).all (·.2) = true := by
    rw [List.all_eq_true]; intro c hc'; rw [← hq] at hc'; exact hall c (by simp [regallocChecks, hc'])
  obtain ⟨i, e1, m1, ds, us, js, hreach, hi, rfl⟩ := run_reach sem q e0 m0 fuel 0 e0 m0 .start a args hev
  refine ⟨ds, us, js, ⟨i, hi⟩, by simp, fun r hr => ?_⟩
  obtain ⟨hmem, hval⟩ := origin_value hrm hpure hr hreach
  refine ⟨hmem, fun x hx k hk m => ?_⟩
  rw [List.getElem?_map, hk]
  simp only [Option.map_some', Option.some.injEq]
  exact hval x hx m

/-- `instrs` は `input` から、`remat` のコピーと spill のコードを入れ、`removed` の temp だけを定義する
    命令を除き、定義を spill の新しい temp に、使用をそれか、その temp を鎖に持つコピーに付け替えて
    できている。 -/
theorem remat_aligned (cert : RegallocCert) (hc : checkRegalloc cert = true) {q : Prog}
    (hq : cert.input = some q) :
    ∃ ra, rematArchOf cert.target = some ra ∧ Aligned (mkEnv ra q cert.instrs cert.remat cert.removed) q cert.instrs := by
  have hall : ∀ c ∈ regallocChecks cert, c.2 = true := by
    unfold checkRegalloc at hc; simpa [List.all_eq_true] using hc
  have hrm : (rematChecks cert.target cert.instrs (some q) cert.removed cert.remat cert.physical).all (·.2) = true := by
    rw [List.all_eq_true]; intro c hc'; rw [← hq] at hc'; exact hall c (by simp [regallocChecks, hc'])
  exact aligned_of_checks hrm

/-! ## 速い実装

  上の検査は、証明しやすいように命令列も生存集合も色の表も `List` で持ち、`p[i]?`・`lo.getD i`・
  `labelPos`・`lookupD` で先頭からたどります。大きな手続きでは命令数の 2 乗になります。

  `regallocChecksF` は同じ式を、配列（O(1) の添字）・ラベルの HashMap・色の HashMap・
  命令ごとの live_out の HashSet で計算します。`regallocChecksF_eq` で仕様 `regallocChecks` と
  **等しい**ことを示し、`@[csimp]` でコンパイラに置き換えさせます。したがって `checkRegalloc` を
  呼ぶコード（`sable-check`、Lean だけのコンパイラ `sablec`）は速い版を実行し、上の定理は
  そのまま、実行される関数についての定理です。 -/

/-- `succs` と同じ。命令は配列、ラベルは HashMap で引く。 -/
def succsF (pa : Array Instr) (lm : Std.HashMap String Nat) (i : Nat) : List Nat :=
  match pa[i]? with
  | some (.oper _ _ _ (some ls)) => ls.filterMap fun l => lm[l]?
  | some _ => if i + 1 < pa.size then [i + 1] else []
  | none => []

/-- `liveIn` と同じ。命令と live_out は配列で引く。 -/
def liveInF (pa : Array Instr) (la : Array (List Temp)) (i : Nat) : List Temp :=
  match pa[i]? with
  | some ins => ins.uses ++ ((la[i]?).getD []).filter (fun x => !decide (x ∈ ins.defs))
  | none => []

/-- `checkLive` と同じ。命令 `i` の live_out を HashSet にしてから後継の live_in を調べる。 -/
def checkLiveF (pa : Array Instr) (la : Array (List Temp)) (lm : Std.HashMap String Nat) : Bool :=
  (List.range pa.size).all fun i =>
    let s := setOf ((la[i]?).getD [])
    (succsF pa lm i).all fun j => (liveInF pa la j).all fun x => s.contains x

/-- `checkInterf` と同じ。定義ごとに、その命令の live_out と比べる。 -/
def checkInterfF (c : Temp → Temp) (pa : Array Instr) (la : Array (List Temp)) : Bool :=
  (List.range pa.size).all fun i =>
    match pa[i]? with
    | some ins => interfOk c ins ((la[i]?).getD [])
    | none => true

/-- `colorOf` と同じ。表は HashMap で引く。 -/
def colorFast (n : Nat) (cm : Std.HashMap Nat Temp) (t : Temp) : Temp :=
  if t < n then t else (cm[t]?).getD t

/-- `regallocChecks` の速い実装（配列と HashMap）。`regallocChecksF_eq` で等しい。 -/
def regallocChecksF (c : RegallocCert) : List (String × Bool) :=
  let pa := c.instrs.toArray
  let la := c.liveOut.toArray
  let lm := labelMap c.instrs
  let cm := firstMap c.color
  [ ("live_out length differs from instrs", c.liveOut.length == c.instrs.length),
    ("undefined jump label",
      c.instrs.all fun ins => match ins with
        | .oper _ _ _ (some ls) => ls.all fun l => (lm[l]?).isSome
        | _ => true),
    ("live_out is not a post-fixpoint", checkLiveF pa la lm),
    ("interference violated", checkInterfF (colorFast c.physical cm) pa la),
    ("some virtual temp has no color",
      (allTemps c.instrs).all fun t => decide (t < c.physical) || (cm[t]?).isSome),
    ("color not in allocatable",
      c.color.all fun (t, r) => if t < c.physical then decide (r = t) else decide (r ∈ c.allocatable)),
    ("allocatable contains zero or a non-physical register",
      c.allocatable.all fun r => decide (0 < r ∧ r < c.physical)),
    ("result differs from colored program",
      decide (c.result = allocate (colorFast c.physical cm) c.instrs)) ]
    ++ metaChecks c ++ rematChecks c.target c.instrs c.input c.removed c.remat c.physical

/-- `checkRegalloc` の速い実装。`@[csimp]` でこちらが実行される。 -/
def checkRegallocF (c : RegallocCert) : Bool := (regallocChecksF c).all (·.2)

theorem lookupD_eq_findVal : ∀ (cm : List (Temp × Temp)) (t : Temp), lookupD cm t = findVal cm t
  | [], _ => rfl
  | (k, v) :: rest, t => by simp only [lookupD, findVal, lookupD_eq_findVal rest t]

theorem colorFast_eq (n : Nat) (cm : List (Temp × Temp)) : colorFast n (firstMap cm) = colorOf n cm := by
  funext t; simp [colorFast, colorOf, firstMap_get, lookupD_eq_findVal]

theorem succsF_eq (p : Prog) (i : Nat) : succsF p.toArray (labelMap p) i = succs p i := by
  unfold succsF succs
  simp only [List.getElem?_toArray, Array.size_toArray, labelMap_get]
  rfl

theorem liveInF_eq (p : Prog) (lo : List (List Temp)) (i : Nat) :
    liveInF p.toArray lo.toArray i = liveIn p lo i := by
  unfold liveInF liveIn liveOutAt
  simp only [List.getElem?_toArray, List.getD_eq_getElem?_getD]
  rfl

theorem checkLiveF_eq (p : Prog) (lo : List (List Temp)) :
    checkLiveF p.toArray lo.toArray (labelMap p) = checkLive p lo := by
  unfold checkLiveF checkLive
  simp only [Array.size_toArray, succsF_eq, liveInF_eq, setOf_contains, liveOutAt,
    List.getElem?_toArray, List.getD_eq_getElem?_getD]

theorem checkInterfF_eq (c : Temp → Temp) (p : Prog) (lo : List (List Temp)) :
    checkInterfF c p.toArray lo.toArray = checkInterf c p lo := by
  unfold checkInterfF checkInterf
  simp only [Array.size_toArray, liveOutAt, List.getElem?_toArray, List.getD_eq_getElem?_getD]

theorem regallocChecksF_eq (c : RegallocCert) : regallocChecksF c = regallocChecks c := by
  unfold regallocChecksF regallocChecks checkLabels
  simp only [colorFast_eq, checkLiveF_eq, checkInterfF_eq, labelMap_get, firstMap_get,
    lookupD_eq_findVal]
  rfl

@[csimp] theorem regallocChecks_eq_fast : @regallocChecks = @regallocChecksF := by
  funext c; exact (regallocChecksF_eq c).symm

@[csimp] theorem checkRegalloc_eq_fast : @checkRegalloc = @checkRegallocF := by
  funext c; simp [checkRegalloc, checkRegallocF, regallocChecksF_eq]

end Sable
