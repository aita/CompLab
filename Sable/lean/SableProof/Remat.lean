/-
  Remat：再実体化（-O、doc/08-regalloc.md §12）の検査と、その健全性。

  割付けは、spill した temp のうち定数・記号の番地・フレームの番地を持つものに枠を与えず、
  元の定義を消して、使う命令ごとにその直前で同じ命令をもう一度実行する（コピー）。
  彩色の検査（`Coloring`）は最後の回の命令列 `instrs` しか見ないので、コピーが元の命令と
  同じ値を作ることは、ここで別に確かめる。証明書の `remat` は、作り直した temp ごとに
  元の命令（`def`）と、`instrs` に残っているコピーの temp の並び。検査：

  (a) 元の命令は `jumps` のない `oper` で、定義は 1 つ、使用は空か fp だけ、asm は対象の機械の
      「作り直せる形」の表（`rematArchOf`、データ）のどれかに合う（書き換わるメモリを読まない。
      実数の定数をリテラルプール（`.rodata`、どの命令も書かない）から読む形だけはメモリを読むが、
      その番地はプールのラベル `__sable_real_…` に限る）。
  (b) コピーの temp を定義する命令は全て、元の命令と定義先だけが違う `oper`。
  (c) コピーの temp を使う命令はちょうど 1 つで、全ての定義より後ろにあり、最初の定義の次から
      その使用までにラベルがない（よそから飛び込めない）。作り直した temp そのものは `instrs` に
      現れない（全ての使用が置き換わっている）。
  (d) 元の命令の使用（fp）を定義する命令が `instrs` にない（フレームの番地を作り直す間に fp が変わらない）。

  証明書に `input`（割付けに渡された命令列）があれば、`removed` と合わせて (e)〜(h) も確かめる（下の
  「割付けに渡された命令列（`input`）との対応」の節）。

  定理 `copy_value`：受理されれば、`instrs` を入口の環境 `e0` から実行して到達するどの状態でも、
  コピーを使う命令の時点でコピーの値は「元の命令を `e0` で実行した値」に等しい。
  ただし (a) の形の命令の値はメモリによらない（`RematPure`）ことを仮定する（表が正しいことは信用する）。
-/
import SableProof.Liveness
import Std.Data.HashMap
import Std.Data.HashSet

namespace Sable

/-! ## 作り直せる形の表 -/

/-- asm の形の一片。`int` は省略可能な `-` と 1 つ以上の数字、`sym` は 1 つ以上の名前の文字、
    `optInt s` は「`s` と `int`」があってもなくてもよい。`pool` はリテラルプールのラベル
    （`__sable_real_` と、値のビットの 16 桁の 16 進数。`sable/target/common.py` の `literal`）、
    `samePool s` はプールのラベル、`s`、もう一度同じラベル（AArch64 の `adrp` と `:lo12:`）。
    プールの形の記号をプールのラベルに限るので、書き換わるメモリ（大域変数）を読む命令は通らない。 -/
inductive Piece where
  | lit (s : String)
  | int
  | sym
  | optInt (s : String)
  | pool
  | samePool (s : String)
  deriving Repr, DecidableEq

/-- asm の形：`first` に合い、残りは `more` の 0 回以上の繰返し（`more = []` なら残りなし）。 -/
structure Shape where
  first : List Piece
  more : List Piece := []
  deriving Repr

/-- 対象の機械ごとの再実体化の表：fp の temp、何も読まない形、fp だけを読む形。
    フレームのスロットは asm の後ろの ` @slot N`（証明書の `slot`、`Cert.lean`）。 -/
structure RematArch where
  fp : Temp
  plain : List Shape
  frame : List Shape
  /-- スピルの load と store の asm（スロットの前まで。Python の `Target.spill_load`・`spill_store`）。
      検査 (h) が「入れたスピルのコード」と認めるのはこれらの形だけ（実数のスロットには浮動小数点の load・store。doc/23-real.md §5）。 -/
  spillLoads : List String := []
  spillStores : List String := []

/-- フレームのスロット（証明書の `slot`）を asm の一部にする：`{off}` の値はスロットで決まるので、
    スロットの違う 2 つの命令は違う命令である（検査 (b) がコピーと元を比べるとき、スロットも比べる）。
    `Cert.lean` の読み込みと、Lean だけのコンパイラの証明書（`SableC.Assem.Instr.toMach`）が使う。 -/
def slotAsm (asm : String) : Option Nat → String
  | none => asm
  | some n => asm ++ " @slot " ++ toString n

def slotLit (s : String) : Piece := .lit (s ++ " @slot ")

/-- Python の `sable/target/*.py` の `remat_ops`・`frame_ops` と、命令選択が作る asm の形。
    実数の定数（doc/23-real.md §5）は、RISC-V では予約した t6 を通して作り、AArch64 と x86-64 では
    読み出し専用のリテラルプールから読む（x16 も割り付けない）。 -/
def rematArchOf : String → Option RematArch
  | "riscv64" => some
      { fp := 8, spillLoads := ["ld `d0, {off}(`s0)", "fld `d0, {off}(`s0)"],
        spillStores := ["sd `s0, {off}(`s1)", "fsd `s0, {off}(`s1)"],
        plain := [{ first := [.lit "li `d0, ", .int] }, { first := [.lit "la `d0, ", .sym] },
                  { first := [.lit "li t6, ", .int, .lit "\n    fmv.d.x `d0, t6"] },
                  { first := [.lit "la t6, ", .pool, .lit "\n    fld `d0, 0(t6)"] }],
        frame := [{ first := [.lit "addi `d0, `s0, ", .int] },
                  { first := [slotLit "addi `d0, `s0, {off}", .int] }] }
  | "aarch64" => some
      { fp := 30, spillLoads := ["ldr `d0, [`s0, {off}]"], spillStores := ["str `s0, [`s1, {off}]"],
        plain := [{ first := [.lit "mov `d0, #", .int] },
                  { first := [.lit "movz `d0, #", .int, .optInt ", lsl #"],
                    more := [.lit "\n    movk `d0, #", .int, .optInt ", lsl #"] },
                  { first := [.lit "movn `d0, #", .int, .optInt ", lsl #"],
                    more := [.lit "\n    movk `d0, #", .int, .optInt ", lsl #"] },
                  { first := [.lit "adrp `d0, ", .sym, .lit "\n    add `d0, `d0, :lo12:", .sym] },
                  { first := [.lit "adrp x16, ", .samePool "\n    ldr `d0, [x16, :lo12:", .lit "]"] }],
        frame := [{ first := [.lit "add `d0, `s0, #", .int] },
                  { first := [slotLit "add `d0, `s0, {off}", .int] }] }
  | "x86_64" => some
      { fp := 6,
        spillLoads := ["mov `d0, qword ptr [`s0{off}]", "movsd `d0, qword ptr [`s0{off}]"],
        spillStores := ["mov qword ptr [`s1{off}], `s0", "movsd qword ptr [`s1{off}], `s0"],
        plain := [{ first := [.lit "xor `d0.d, `d0.d"] }, { first := [.lit "mov `d0, ", .int] },
                  { first := [.lit "mov `d0.d, ", .int] }, { first := [.lit "movabs `d0, ", .int] },
                  { first := [.lit "lea `d0, [rip + ", .sym, .lit "]"] },
                  { first := [.lit "xorpd `d0, `d0"] },
                  { first := [.lit "movsd `d0, qword ptr [rip + ", .pool, .lit "]"] }],
        frame := [{ first := [.lit "lea `d0, [`s0]"] },
                  { first := [slotLit "lea `d0, [`s0{off}]", .int] }] }
  | _ => none

/-- 記号の名前の文字（ASCII の英数字と `_` `.` `$`）。 -/
def isSymChar (ch : Char) : Bool := ch.isAlphanum || ch == '_' || ch == '.' || ch == '$'

def matchInt (cs : List Char) : Option (List Char) :=
  let ds := match cs with
    | '-' :: r => r
    | r => r
  let n := (ds.takeWhile Char.isDigit).length
  if n = 0 then none else some (ds.drop n)

def matchLit (s : String) (cs : List Char) : Option (List Char) :=
  if s.toList.isPrefixOf cs then some (cs.drop s.toList.length) else none

/-- リテラルプールのラベルの接頭辞（`sable/target/common.py` の `POOL`）。 -/
def poolPrefix : String := "__sable_real_"

/-- 16 進数の数字（小文字。ラベルは値のビットを `016x` で書く）。 -/
def isLowerHex (ch : Char) : Bool := ch.isDigit || ('a' ≤ ch && ch ≤ 'f')

/-- プールのラベル 1 つ：接頭辞と 16 桁の 16 進数。その後ろに名前の文字が続けばラベルではない。 -/
def matchPool (cs : List Char) : Option (List Char) :=
  match matchLit poolPrefix cs with
  | some r =>
    if (r.take 16).length = 16 && (r.take 16).all isLowerHex && !((r.drop 16).head?.any isSymChar)
    then some (r.drop 16) else none
  | none => none

def matchPiece : Piece → List Char → Option (List Char)
  | .lit s, cs => matchLit s cs
  | .int, cs => matchInt cs
  | .sym, cs =>
    let n := (cs.takeWhile isSymChar).length
    if n = 0 then none else some (cs.drop n)
  | .optInt s, cs => match matchLit s cs with
    | some r => matchInt r
    | none => some cs
  | .pool, cs => matchPool cs
  | .samePool s, cs => match matchPool cs with
    | some r => (matchLit s r).bind (matchLit (String.mk (cs.take (cs.length - r.length))))
    | none => none

def matchPieces : List Piece → List Char → Option (List Char)
  | [], cs => some cs
  | p :: ps, cs => (matchPiece p cs).bind (matchPieces ps)

/-- 残り `cs` が `more` の繰返しか（毎回 1 文字以上進む。`n` は燃料）。 -/
def matchMore (more : List Piece) : Nat → List Char → Bool
  | _, [] => true
  | 0, _ :: _ => false
  | n + 1, cs => match matchPieces more cs with
    | some r => decide (r.length < cs.length) && matchMore more n r
    | none => false

def Shape.ok (s : Shape) (asm : String) : Bool :=
  match matchPieces s.first asm.toList with
  | some r => matchMore s.more r.length r
  | none => false

/-- (a) の形：使用が空なら `plain` のどれか、fp だけなら `frame` のどれか。 -/
def rematOk (ra : RematArch) (asm : String) : List Temp → Bool
  | [] => ra.plain.any (·.ok asm)
  | [u] => decide (u = ra.fp) && ra.frame.any (·.ok asm)
  | _ => false

/-! ## 証明書の `remat` と検査 -/

/-- 作り直した temp 1 つ：その temp、元の命令、`instrs` に残っているコピーの temp。 -/
structure RematEntry where
  temp : Temp
  orig : Instr
  copies : List Temp
  deriving Repr

/-- `f` を満たす命令の位置（`k` から数える）。 -/
def positionsGo (f : Instr → Bool) : Nat → Prog → List Nat
  | _, [] => []
  | k, i :: p => (if f i then [k] else []) ++ positionsGo f (k + 1) p

def positions (f : Instr → Bool) (p : Prog) : List Nat := positionsGo f 0 p

def Instr.isLabel : Instr → Bool
  | .label _ => true
  | _ => false

/-- (a)：元の命令が作り直せる形。 -/
def origOk (ra : RematArch) : Instr → Bool
  | .oper a [_] us none => rematOk ra a us
  | _ => false

/-- (b)(c)：コピー `c` の定義は全て元の命令（定義先だけ `c`）で、使用はその後ろにちょうど 1 つ、
    最初の定義の次から使用までにラベルがない。 -/
def copyOk (p : Prog) (orig : Instr) (c : Temp) : Bool :=
  match orig with
  | .oper a [_] us none =>
    match positions (fun i => decide (c ∈ i.defs)) p, positions (fun i => decide (c ∈ i.uses)) p with
    | pd :: ds, [pu] =>
      (pd :: ds).all (fun q => decide (q < pu) && decide (p[q]? = some (.oper a [c] us none))) &&
        ((p.drop (pd + 1)).take (pu - pd)).all (fun i => !i.isLabel)
    | _, _ => false
  | _ => false

/-- 再実体化の検査（名前つき）の本体。 -/
def rematChecksWith (ra : RematArch) (p : Prog) (rs : List RematEntry) : List (String × Bool) :=
    [ ("rematerialised instruction is not a pure shape of the target",
        rs.all fun r => origOk ra r.orig),
      ("copy differs from its original, or is not used once right after it",
        rs.all fun r => r.copies.all (copyOk p r.orig)),
      ("rematerialised temp still occurs",
        rs.all fun r => p.all fun i => !decide (r.temp ∈ i.defs ++ i.uses)),
      ("operand of a rematerialised instruction is redefined",
        rs.all fun r => r.orig.uses.all fun x => p.all fun i => !decide (x ∈ i.defs)) ]

/-- コピーの検査（名前つき）。`remat` が空なら何も検査しない。 -/
def copyChecks (target : String) (p : Prog) (rs : List RematEntry) : List (String × Bool) :=
  match rs, rematArchOf target with
  | [], _ => []
  | _ :: _, none => [("rematerialisation on an unknown target", false)]
  | _ :: _, some ra => rematChecksWith ra p rs

/-! ## 到達できる状態

  `run`（`Mach`）が通る状態を帰納的に定める：ラベルと move は次へ、一般命令は `sem` の値を書いて
  次か飛び先へ。`run_reach` で、`run` の出す出来事は全てここから出ることを示す。 -/

section Reach

variable {V M : Type} [Inhabited V]

inductive Reach (sem : Sem V M) (p : Prog) (e0 : Temp → V) (m0 : M) : Nat → (Temp → V) → M → Prop
  | start : Reach sem p e0 m0 0 e0 m0
  | label {pc e m l} : Reach sem p e0 m0 pc e m → p[pc]? = some (.label l) → Reach sem p e0 m0 (pc + 1) e m
  | move {pc e m a d s} : Reach sem p e0 m0 pc e m → p[pc]? = some (.move a d s) →
      Reach sem p e0 m0 (pc + 1) (upd e d (e s)) m
  | next {pc e m a ds us} : Reach sem p e0 m0 pc e m → p[pc]? = some (.oper a ds us none) →
      Reach sem p e0 m0 (pc + 1) (assign e ds (sem a m (us.map e)).2.1) (sem a m (us.map e)).1
  | jump {pc e m a ds us ls j} : Reach sem p e0 m0 pc e m → p[pc]? = some (.oper a ds us (some ls)) →
      (ls[(sem a m (us.map e)).2.2]?).bind (labelPos p) = some j →
      Reach sem p e0 m0 j (assign e ds (sem a m (us.map e)).2.1) (sem a m (us.map e)).1

theorem skip_reach {sem : Sem V M} {p : Prog} {e0 : Temp → V} {m0 : M} (pc : Nat) (e : Temp → V) (m : M)
    (h : Reach sem p e0 m0 pc e m) : Reach sem p e0 m0 (skip p pc e).1 (skip p pc e).2 m := by
  match hp : p[pc]? with
  | none => rw [skip_none hp]; exact h
  | some (.oper a ds us js) => rw [skip_oper hp]; exact h
  | some (.label l) => rw [skip_label hp]; exact skip_reach (pc + 1) e m (.label h hp)
  | some (.move a d s) => rw [skip_move hp]; exact skip_reach (pc + 1) _ m (.move h hp)
termination_by p.length - pc
decreasing_by
  all_goals (have := (List.getElem?_eq_some_iff.1 hp).1; omega)

/-- `run` の出す一般命令の出来事は、到達できる状態でその命令を実行したもの。 -/
theorem run_reach (sem : Sem V M) (p : Prog) (e0 : Temp → V) (m0 : M) :
    ∀ (n pc : Nat) (e : Temp → V) (m : M), Reach sem p e0 m0 pc e m →
      ∀ a args, Event.op a args ∈ run sem p n pc e m →
        ∃ q e1 m1 ds us js, Reach sem p e0 m0 q e1 m1 ∧ p[q]? = some (.oper a ds us js) ∧
          args = us.map e1 := by
  intro n
  induction n with
  | zero => intros; simp [run] at *
  | succ n ih =>
    intro pc e m hr a args hmem
    have hs := skip_reach pc e m hr
    rw [run] at hmem
    generalize skip p pc e = s at hs hmem
    obtain ⟨q, e1⟩ := s
    simp only at hs hmem
    cases hq : p[q]? with
    | none => simp [hq] at hmem
    | some ins =>
      cases ins with
      | label l => simp [hq] at hmem
      | move a' d s => simp [hq] at hmem
      | oper a' ds us js =>
        rw [hq] at hmem
        simp only at hmem
        have hsem : sem a' m (us.map e1) =
            ((sem a' m (us.map e1)).1, (sem a' m (us.map e1)).2.1, (sem a' m (us.map e1)).2.2) := rfl
        rw [hsem] at hmem
        simp only at hmem
        cases js with
        | none =>
          simp only [List.mem_cons] at hmem
          rcases hmem with h | h
          · simp only [Event.op.injEq] at h; obtain ⟨rfl, rfl⟩ := h; exact ⟨q, e1, m, ds, us, none, hs, hq, rfl⟩
          · exact ih _ _ _ (.next hs hq) a args h
        | some ls =>
          simp only at hmem
          cases hj : (ls[(sem a' m (us.map e1)).2.2]?).bind (labelPos p) with
          | none =>
            rw [hj] at hmem
            rcases List.mem_cons.1 hmem with h | h
            · simp only [Event.op.injEq] at h; obtain ⟨rfl, rfl⟩ := h
              exact ⟨q, e1, m, ds, us, some ls, hs, hq, rfl⟩
            · simp at h
          | some j =>
            rw [hj] at hmem
            simp only [List.mem_cons] at hmem
            rcases hmem with h | h
            · simp only [Event.op.injEq] at h; obtain ⟨rfl, rfl⟩ := h; exact ⟨q, e1, m, ds, us, some ls, hs, hq, rfl⟩
            · exact ih _ _ _ (.jump hs hq hj) a args h

end Reach

/-! ## 補題 -/

theorem labelPos_label : ∀ {p : Prog} {l : String} {j : Nat}, labelPos p l = some j → p[j]? = some (.label l)
  | [], _, _, h => by simp [labelPos] at h
  | .label l' :: p, l, j, h => by
    simp only [labelPos] at h
    split at h
    · cases h; subst_vars; simp
    · obtain ⟨j', hj', rfl⟩ := Option.map_eq_some'.1 h
      simpa using labelPos_label hj'
  | .oper _ _ _ _ :: p, l, j, h => by
    simp only [labelPos] at h
    obtain ⟨j', hj', rfl⟩ := Option.map_eq_some'.1 h
    simpa using labelPos_label hj'
  | .move _ _ _ :: p, l, j, h => by
    simp only [labelPos] at h
    obtain ⟨j', hj', rfl⟩ := Option.map_eq_some'.1 h
    simpa using labelPos_label hj'

theorem mem_positionsGo {f : Instr → Bool} : ∀ {p : Prog} {k q : Nat} {ins : Instr},
    p[q]? = some ins → f ins = true → q + k ∈ positionsGo f k p
  | [], _, _, _, h, _ => by simp at h
  | i :: p, k, 0, ins, h, hf => by
    simp only [List.getElem?_cons_zero, Option.some.injEq] at h
    subst h; simp [positionsGo, hf]
  | i :: p, k, q + 1, ins, h, hf => by
    simp only [List.getElem?_cons_succ] at h
    have := mem_positionsGo (k := k + 1) h hf
    simp only [positionsGo, List.mem_append]
    right; rw [show q + 1 + k = q + (k + 1) by omega]; exact this

theorem mem_positions {f : Instr → Bool} {p : Prog} {q : Nat} {ins : Instr}
    (h : p[q]? = some ins) (hf : f ins = true) : q ∈ positions f p := by
  simpa using mem_positionsGo (k := 0) h hf

theorem positionsGo_ge {f : Instr → Bool} : ∀ {p : Prog} {k q : Nat}, q ∈ positionsGo f k p → k ≤ q
  | [], _, _, h => by simp [positionsGo] at h
  | i :: p, k, q, h => by
    simp only [positionsGo, List.mem_append] at h
    rcases h with h | h
    · split at h <;> simp at h; omega
    · have := positionsGo_ge h; omega

theorem assign_not_mem {V : Type} [Inhabited V] (e : Temp → V) (x : Temp) :
    ∀ (ds : List Temp) (vs : List V), x ∉ ds → assign e ds vs x = e x
  | [], _, _ => rfl
  | d :: ds, vs, h => by
    simp only [List.mem_cons, not_or] at h
    simp only [assign, h.1, if_false]
    exact assign_not_mem e x ds vs.tail h.2

/-! ## コピーの値 -/

/-- (a) の形の命令の値はメモリによらない（`sem` についての仮定。表が正しいことを信用する）。
    リテラルプールから読む形では、`M` を書き換わりうるメモリと読んで成り立つ（プールは `.rodata`）。 -/
def RematPure {V M : Type} (sem : Sem V M) (ra : RematArch) : Prop :=
  ∀ a us, rematOk ra a us = true → ∀ (m1 m2 : M) vs, (sem a m1 vs).2.1 = (sem a m2 vs).2.1

/-- 元の命令を、入口の環境 `e0` とメモリ `m` で実行したときの値。 -/
def rematValue {V M : Type} [Inhabited V] (sem : Sem V M) (orig : Instr) (e0 : Temp → V) (m : M) : V :=
  match orig with
  | .oper a _ us _ => ((sem a m (us.map e0)).2.1).headD default
  | _ => default

section Copy

variable {V M : Type} [Inhabited V] {sem : Sem V M} {p : Prog} {e0 : Temp → V} {m0 : M}

/-- 1 つのコピーについての不変条件：元の命令の使用は入口の値のまま、最初の定義 `pd` の後から
    使用 `pu` までは、コピーの値が元の命令の値。 -/
theorem copy_inv {a : String} {us : List Temp} {c pd pu : Nat}
    (hdef : ∀ (q : Nat) (ins : Instr), p[q]? = some ins → c ∈ ins.defs → ins = .oper a [c] us none)
    (hpd : p[pd]? = some (.oper a [c] us none))
    (hlab : ∀ q l, pd < q → q ≤ pu → p[q]? ≠ some (.label l))
    (hfix : ∀ x ∈ us, ∀ (q : Nat) (ins : Instr), p[q]? = some ins → x ∉ ins.defs)
    (hpure : ∀ (m1 m2 : M) vs, (sem a m1 vs).2.1 = (sem a m2 vs).2.1)
    {pc : Nat} {e : Temp → V} {m : M} (hr : Reach sem p e0 m0 pc e m) :
    (∀ x ∈ us, e x = e0 x) ∧
      (pd < pc → pc ≤ pu → ∀ m', e c = ((sem a m' (us.map e0)).2.1).headD default) := by
  induction hr with
  | start => exact ⟨fun _ _ => rfl, fun h => absurd h (Nat.not_lt_zero _)⟩
  | @label pc e m l _ hp ih =>
    refine ⟨ih.1, fun h1 h2 m' => ?_⟩
    have hne : pc ≠ pd := by intro h; subst h; rw [hpd] at hp; cases hp
    exact ih.2 (by omega) (by omega) m'
  | @move pc e m a' d s _ hp ih =>
    have hd : c ≠ d := by
      intro h; subst h
      have := hdef pc _ hp (by simp [Instr.defs]); cases this
    refine ⟨fun x hx => ?_, fun h1 h2 m' => ?_⟩
    · have : x ≠ d := fun h => hfix x hx pc _ hp (by simp [Instr.defs, h])
      simp [upd, this, ih.1 x hx]
    · have hne : pc ≠ pd := by intro h; subst h; rw [hpd] at hp; cases hp
      simp only [upd, hd, if_false]
      exact ih.2 (by omega) (by omega) m'
  | @next pc e m a' ds us' _ hp ih =>
    refine ⟨fun x hx => ?_, fun h1 h2 m' => ?_⟩
    · rw [assign_not_mem _ _ _ _ (fun h => hfix x hx pc _ hp (by simpa [Instr.defs] using h))]
      exact ih.1 x hx
    · by_cases hc : c ∈ ds
      · have heq := hdef pc _ hp (by simpa [Instr.defs] using hc)
        cases heq
        have hargs : us.map e = us.map e0 := List.map_congr_left (fun x hx => ih.1 x hx)
        simp only [assign, if_true, hargs]
        rw [hpure m m']
      · rw [assign_not_mem _ _ _ _ hc]
        have hne : pc ≠ pd := by
          intro h; subst h; rw [hpd] at hp; cases hp; exact hc (by simp)
        exact ih.2 (by omega) (by omega) m'
  | @jump pc e m a' ds us' ls j _ hp hj ih =>
    refine ⟨fun x hx => ?_, fun h1 h2 _ => ?_⟩
    · rw [assign_not_mem _ _ _ _ (fun h => hfix x hx pc _ hp (by simpa [Instr.defs] using h))]
      exact ih.1 x hx
    · obtain ⟨l, _, hl⟩ := Option.bind_eq_some.1 hj
      exact absurd (labelPos_label hl) (hlab j l h1 h2)

/-- 検査 (b)(c) から、不変条件の前提を取り出す。 -/
theorem copyOk_spec {orig : Instr} {c : Temp} (h : copyOk p orig c = true) :
    ∃ a d us pd pu, orig = .oper a [d] us none ∧
      (∀ (q : Nat) (ins : Instr), p[q]? = some ins → c ∈ ins.defs → ins = .oper a [c] us none) ∧
      p[pd]? = some (.oper a [c] us none) ∧
      (∀ q l, pd < q → q ≤ pu → p[q]? ≠ some (.label l)) ∧
      (∀ (q : Nat) (ins : Instr), p[q]? = some ins → c ∈ ins.uses → q = pu) ∧ pd < pu := by
  unfold copyOk at h
  match orig, h with
  | .oper a [d] us none, h =>
    simp only at h
    split at h
    · rename_i pd ds pu hds hus
      simp only [Bool.and_eq_true, List.all_eq_true, decide_eq_true_eq, Bool.not_eq_true'] at h
      obtain ⟨hall, hlab⟩ := h
      have hpd := hall pd (by simp)
      refine ⟨a, d, us, pd, pu, rfl, ?_, hpd.2, ?_, ?_, hpd.1⟩
      · intro q ins hq hc
        have hm := mem_positions (f := fun i => decide (c ∈ i.defs)) hq (by simpa using hc)
        rw [hds] at hm
        have := (hall q hm).2
        rw [hq] at this; cases this; rfl
      · intro q l h1 h2 hq
        have hi : q - (pd + 1) < pu - pd := by omega
        have hget : ((p.drop (pd + 1)).take (pu - pd))[q - (pd + 1)]? = some (.label l) := by
          rw [List.getElem?_take_of_lt hi, List.getElem?_drop, show pd + 1 + (q - (pd + 1)) = q by omega, hq]
        have := hlab _ (List.mem_of_getElem? hget)
        simp [Instr.isLabel] at this
      · intro q ins hq hc
        have hm := mem_positions (f := fun i => decide (c ∈ i.uses)) hq (by simpa using hc)
        rw [hus] at hm; simpa using hm
    · cases h
  | .oper _ [] _ _, h => cases h
  | .oper _ (_ :: _ :: _) _ _, h => cases h
  | .oper _ [_] _ (some _), h => cases h
  | .label _, h => cases h
  | .move _ _ _, h => cases h

/-- 検査が通れば：到達できる状態で、コピー `c` を使う命令の時点の `c` の値は、元の命令を入口の
    環境で実行した値（どのメモリででも同じ）。 -/
theorem copy_value {target : String} {rs : List RematEntry}
    (hc : (copyChecks target p rs).all (·.2) = true)
    (hpure : ∀ ra, rematArchOf target = some ra → RematPure sem ra)
    {r : RematEntry} (hr : r ∈ rs) {c : Temp} (hcp : c ∈ r.copies)
    {pc : Nat} {e : Temp → V} {m : M} (hreach : Reach sem p e0 m0 pc e m)
    {ins : Instr} (hins : p[pc]? = some ins) (hu : c ∈ ins.uses) (m' : M) :
    e c = rematValue sem r.orig e0 m' := by
  cases rs with
  | nil => cases hr
  | cons r0 rs0 =>
    cases ha : rematArchOf target with
    | none => simp [copyChecks, ha] at hc
    | some ra =>
      have heq : copyChecks target p (r0 :: rs0) = rematChecksWith ra p (r0 :: rs0) := by
        simp only [copyChecks, ha]
      rw [heq] at hc
      generalize r0 :: rs0 = rs at hc hr
      simp only [rematChecksWith, List.all_cons, List.all_nil, Bool.and_true, Bool.and_eq_true] at hc
      obtain ⟨hA, hB, _, hD⟩ := hc
      rw [List.all_eq_true] at hA hB hD
      obtain ⟨a, d, us, pd, pu, horig, hdef, hpd, hlab, huse, hlt⟩ := copyOk_spec ((List.all_eq_true.1 (hB r hr)) c hcp)
      have hok : rematOk ra a us = true := by have := hA r hr; rw [horig] at this; exact this
      have hfix : ∀ x ∈ us, ∀ (q : Nat) (ins : Instr), p[q]? = some ins → x ∉ ins.defs := by
        intro x hx q ins hq hxd
        have := (List.all_eq_true.1 ((List.all_eq_true.1 (hD r hr)) x (by rw [horig]; simpa [Instr.uses] using hx))) ins (List.mem_of_getElem? hq)
        simp [hxd] at this
      have hq := huse pc ins hins hu
      subst hq
      have := (copy_inv hdef hpd hlab hfix (hpure ra ha a us hok) hreach).2 hlt (Nat.le_refl _) m'
      rw [horig]; exact this

/-- 検査 (a) が通れば、どの `remat` の元の命令も表の形（`copyChecks` から取り出す）。 -/
theorem copyChecks_orig {target : String} {rs : List RematEntry}
    (hc : (copyChecks target p rs).all (·.2) = true) {r : RematEntry} (hr : r ∈ rs) :
    ∃ ra, rematArchOf target = some ra ∧ origOk ra r.orig = true := by
  cases rs with
  | nil => cases hr
  | cons r0 rs0 =>
    cases ha : rematArchOf target with
    | none => simp [copyChecks, ha] at hc
    | some ra =>
      have heq : copyChecks target p (r0 :: rs0) = rematChecksWith ra p (r0 :: rs0) := by
        simp only [copyChecks, ha]
      rw [heq] at hc
      generalize r0 :: rs0 = rs at hc hr
      simp only [rematChecksWith, List.all_cons, List.all_nil, Bool.and_true, Bool.and_eq_true] at hc
      exact ⟨ra, rfl, List.all_eq_true.1 hc.1 r hr⟩

end Copy

/-! ## 割付けに渡された命令列（`input`）との対応

  コピーの検査だけでは、元の命令が「作り直した temp を実際に定義していた命令」であることも、
  作り直しが全て `remat` に書かれていることも分からない。証明書の `input`（割付けに渡された命令列、
  命令選択の出力）と `removed`（定義を消した temp）があれば、次も確かめる。

  (e) 作り直した temp の鎖（`rematChain`：その temp と、鎖の temp を定義する move の元を繰り返し
      足したもの）の temp を `input` で定義する命令は、鎖の中からの move か、元の命令（定義先だけ違う）
      だけ。作り直した temp そのものと、鎖のどれかを元の命令で定義する命令が `input` にある。鎖の temp は
      全て仮想 temp（引数レジスタなど、入口で値を持つ物理レジスタからの move は鎖に入れない）。
  (f) 元の命令の使用（fp）を `input` も定義しない。コピーの temp は `input` に現れない。
  (g) `removed` の temp はどれかの鎖の temp で、`instrs` に現れない。
  (h) `instrs` は `input` から次のことだけでできる（`alignGo`、`Aligned`）：定義が `removed` の temp
      1 つだけの命令を除く、コピー（`remat` のコピーを定義する命令）と spill のコード（`input` が名指さない
      スロットへの、機械のスピルの load か store の形の命令で、新しい仮想 temp だけを読み書きする）を入れる、残す命令の定義を spill のコードが読み書きする新しい temp に、使用をそれか、
      使用の temp を鎖に持つ `remat` のコピーに付け替える。

  定理 `origin_value`：受理されれば、`input` を入口の環境 `e0` から実行して到達するどの状態でも、
  鎖の temp の値は、元の命令を `e0` で実行した値か、鎖のどれかの temp の入口の値。 -/

/-- 鎖を 1 回広げる：鎖の temp を定義する move の元を足す（Python の `remat_chain` の 1 周）。 -/
def chainStep (q : Prog) (cs : List Temp) : List Temp :=
  q.foldl (fun cs i => match i with
    | .move _ d s => if d ∈ cs ∧ s ∉ cs then cs ++ [s] else cs
    | _ => cs) cs

def chainGo (q : Prog) : Nat → List Temp → List Temp
  | 0, cs => cs
  | n + 1, cs =>
    let cs' := chainStep q cs
    if cs'.length = cs.length then cs else chainGo q n cs'

/-- 作り直した temp `t` の、`input` での鎖。 -/
def rematChain (q : Prog) (t : Temp) : List Temp := chainGo q (q.length + 1) [t]

/-- (e) の本体：鎖 `cs` の temp を定義する命令は、鎖の中からの move か、`oper a [_] us none`。 -/
def chainClosed (q : Prog) (cs : List Temp) (a : String) (us : List Temp) : Bool :=
  q.all fun i => match i with
    | .label _ => true
    | .move _ d s => !decide (d ∈ cs) || decide (s ∈ cs)
    | .oper a' ds us' js => !(ds.any fun d => decide (d ∈ cs)) ||
        (decide (a' = a) && decide (us' = us) && ds.length == 1 && js.isNone)

/-- (e)：`r` の元の命令が、`input` での `r.temp` の定義（move の鎖をたどって）。 -/
def originOk (q : Prog) (r : RematEntry) : Bool :=
  match r.orig with
  | .oper a [_] us none =>
    let cs := rematChain q r.temp
    decide (r.temp ∈ cs) && chainClosed q cs a us && q.any (fun i => decide (r.temp ∈ i.defs)) &&
      (q.any fun i => match i with
        | .oper _ ds _ _ => ds.any fun d => decide (d ∈ cs)
        | _ => false) &&
      cs.all fun z => decide (32 ≤ z)
  | _ => false

/-- asm の後ろのスロット（` @slot N` の `N`。`slotAsm`）。 -/
def slotOfAsm (a : String) : Option String :=
  match a.splitOn " @slot " with
  | [_, n] => some n
  | _ => none

/-- (h) で見るもの：`input` の temp か、`input` の命令が名指すスロットか、コピーなら作り直した
    temp の鎖、定義を消した temp か、spill のコード（`input` が名指さないスロットの命令）に現れる temp か。 -/
structure AlignEnv where
  inInput : Temp → Bool
  inputSlot : String → Bool
  owner : Temp → Option (List Temp)
  removed : Temp → Bool
  spilled : Temp → Bool
  /-- fp と、スピルの load・store の asm（`RematArch`）。 -/
  fp : Temp
  spillLoads : List String
  spillStores : List String

namespace AlignEnv

variable (env : AlignEnv)

/-- `input` になく、コピーでもない仮想 temp。 -/
def newTemp (t : Temp) : Bool := decide (32 ≤ t) && !env.inInput t && (env.owner t).isNone

/-- asm が `tmpl` に `input` の名指さないスロットを付けたものか。 -/
def spillAsm (tmpls : List String) (a : String) : Bool :=
  match slotOfAsm a with
  | some n => tmpls.any (fun tmpl => decide (a = tmpl ++ " @slot " ++ n)) && !env.inputSlot n
  | none => false

/-- スピルのコード：`input` の名指さないスロットへの、機械のスピルの load（fp から新しい temp へ）か
    store（新しい temp を fp からへ）。`jumps` はなく、ほかの temp を読み書きしない。 -/
def spillCode : Instr → Bool
  | .oper a [d] [b] none => env.spillAsm env.spillLoads a && decide (b = env.fp) && env.newTemp d
  | .oper a [] [u, b] none => env.spillAsm env.spillStores a && decide (b = env.fp) && env.newTemp u
  | _ => false

/-- spill で作った新しい temp（`input` になく、コピーでもなく、スピルのコードが読み書きする仮想 temp）。 -/
def fresh (t : Temp) : Bool := env.newTemp t && env.spilled t

/-- 入れた命令：コピーの定義か、スピルのコード。 -/
def putIn (j : Instr) : Bool :=
  env.spillCode j || match j with
    | .oper _ ds _ _ => ds.any fun d => (env.owner d).isSome
    | _ => false

/-- 除いてよい命令：定義が `removed` の temp 1 つだけ。 -/
def removable : Instr → Bool
  | .label _ => false
  | i => match i.defs with
    | [d] => env.removed d
    | _ => false

def defOk (d e : Temp) : Bool := decide (d = e) || env.fresh e

def useOk (u v : Temp) : Bool :=
  decide (u = v) || env.fresh v || match env.owner v with
    | some cs => decide (u ∈ cs)
    | none => false

/-- 残した命令：同じ命令で、定義と使用だけ付け替えてよい。 -/
def same : Instr → Instr → Bool
  | .label l, .label l' => decide (l = l')
  | .move a d s, .move a' d' s' => decide (a = a') && env.defOk d d' && env.useOk s s'
  | .oper a ds us js, .oper a' ds' us' js' =>
    decide (a = a') && decide (js = js') && ds.length == ds'.length && us.length == us'.length &&
      (ds.zip ds').all (fun (d, e) => env.defOk d e) && (us.zip us').all (fun (u, v) => env.useOk u v)
  | _, _ => false

end AlignEnv

/-- (h)：`instrs`（`p`）を先頭から読み、入れた命令は飛ばし、除いてよい `input`（`q`）の命令は除き、
    残りは `same` で 1 つずつ対応させる。 -/
def alignGo (env : AlignEnv) (q p : Prog) : Bool :=
  match p with
  | j :: p' =>
    if env.putIn j then alignGo env q p' else
      match q with
      | [] => false
      | i :: q' => if env.removable i then alignGo env q' (j :: p') else env.same i j && alignGo env q' p'
  | [] =>
    match q with
    | [] => true
    | i :: q' => env.removable i && alignGo env q' []
termination_by q.length + p.length

/-- (h) の意味：`instrs` が `input` から、入れる・除く・付け替えるだけでできていること。 -/
inductive Aligned (env : AlignEnv) : Prog → Prog → Prop
  | nil : Aligned env [] []
  | putIn {q j p} : env.putIn j = true → Aligned env q p → Aligned env q (j :: p)
  | remove {i q p} : env.removable i = true → Aligned env q p → Aligned env (i :: q) p
  | keep {i q j p} : env.same i j = true → Aligned env q p → Aligned env (i :: q) (j :: p)

theorem alignGo_sound (env : AlignEnv) : ∀ (q p : Prog), alignGo env q p = true → Aligned env q p
  | q, j :: p, h => by
    rw [alignGo.eq_def] at h
    simp only at h
    by_cases hj : env.putIn j = true
    · rw [if_pos hj] at h
      exact .putIn hj (alignGo_sound env q p h)
    · rw [if_neg hj] at h
      cases q with
      | nil => simp at h
      | cons i q' =>
        simp only at h
        by_cases hi : env.removable i = true
        · rw [if_pos hi] at h
          exact .remove hi (alignGo_sound env q' (j :: p) h)
        · rw [if_neg hi, Bool.and_eq_true] at h
          exact .keep h.1 (alignGo_sound env q' p h.2)
  | [], [], _ => .nil
  | i :: q', [], h => by
    rw [alignGo.eq_def] at h
    simp only [Bool.and_eq_true] at h
    exact .remove h.1 (alignGo_sound env q' [] h.2)
termination_by q p => q.length + p.length

/-- 機械の表 `ra`、`input`（`q`）、`instrs`（`p`）、`remat`、`removed` から (h) で見るものを作る
    （HashSet と HashMap で引く）。 -/
def mkEnv (ra : RematArch) (q p : Prog) (rs : List RematEntry) (removed : List Temp) : AlignEnv :=
  let qt : Std.HashSet Temp := q.foldl (fun s i => (i.defs ++ i.uses).foldl (·.insert ·) s) {}
  let qs : Std.HashSet String := q.foldl (fun s i => match i with
    | .oper a _ _ _ => match slotOfAsm a with
      | some n => s.insert n
      | none => s
    | _ => s) {}
  let own : Std.HashMap Temp (List Temp) := rs.foldl (fun m r =>
    let cs := rematChain q r.temp
    r.copies.foldl (fun m c => if m.contains c then m else m.insert c cs) m) {}
  let rm : Std.HashSet Temp := removed.foldl (·.insert ·) {}
  let base : AlignEnv :=
    { inInput := qt.contains
      inputSlot := qs.contains
      owner := fun t => own[t]?
      removed := rm.contains
      spilled := fun _ => false
      fp := ra.fp
      spillLoads := ra.spillLoads
      spillStores := ra.spillStores }
  let sp : Std.HashSet Temp := p.foldl (fun s i =>
    if base.spillCode i then ((i.defs ++ i.uses).filter (32 ≤ ·)).foldl (·.insert ·) s else s) {}
  { base with spilled := sp.contains }

/-- `input` に対する検査 (e)〜(h)（名前つき）。 -/
def inputChecks (ra : RematArch) (p q : Prog) (rs : List RematEntry) (removed : List Temp) :
    List (String × Bool) :=
  let env := mkEnv ra q p rs removed
  let pt : Std.HashSet Temp := p.foldl (fun s i => (i.defs ++ i.uses).foldl (·.insert ·) s) {}
  [ ("rematerialised temp is not defined in input by its original", rs.all (originOk q)),
    ("operand of a rematerialised instruction is redefined in input",
      rs.all fun r => r.orig.uses.all fun x => q.all fun i => !decide (x ∈ i.defs)),
    ("copy is a temp of input", rs.all fun r => r.copies.all fun c => !env.inInput c),
    ("removed temp is not in the chain of a rematerialised temp",
      removed.all fun t => rs.any fun r => decide (t ∈ rematChain q r.temp)),
    ("removed temp still occurs", removed.all fun t => !pt.contains t),
    ("instrs is not input with rematerialisation and spill code", alignGo env q p) ]

/-- 再実体化の検査（名前つき）：コピー (a)〜(d) と、`input` があれば (e)〜(h)。`input` がないのは
    素朴な割付けの証明書だけで、そこには作り直しも仮想 temp もない（IRC の証明書から `input` を
    `remat`・`removed` ごと落としても、仮想 temp が残るので拒否される）。 -/
def rematChecks (target : String) (p : Prog) (input : Option Prog) (removed : List Temp)
    (rs : List RematEntry) (physical : Nat := 32) : List (String × Bool) :=
  copyChecks target p rs ++ match input with
    | none => [("rematerialisation without input", rs.isEmpty && removed.isEmpty),
               ("certificate without input names a virtual temp",
                 p.all fun i => (i.defs ++ i.uses).all fun t => decide (t < physical))]
    | some q => match rematArchOf target with
      | none => [("rematerialisation on an unknown target", false)]
      | some ra => inputChecks ra p q rs removed

/-! ## 鎖の値 -/

section Origin

variable {V M : Type} [Inhabited V] {sem : Sem V M} {q : Prog} {e0 : Temp → V} {m0 : M}

theorem chainClosed_move {cs : List Temp} {a : String} {us : List Temp}
    (h : chainClosed q cs a us = true) {pc : Nat} {a' : String} {d s : Temp}
    (hp : q[pc]? = some (.move a' d s)) (hd : d ∈ cs) : s ∈ cs := by
  have := (List.all_eq_true.1 h) _ (List.mem_of_getElem? hp)
  simpa [hd] using this

theorem chainClosed_oper {cs : List Temp} {a : String} {us : List Temp}
    (h : chainClosed q cs a us = true) {pc : Nat} {a' : String} {ds us' : List Temp}
    {js : Option (List String)} (hp : q[pc]? = some (.oper a' ds us' js)) {d : Temp}
    (hd : d ∈ ds) (hdc : d ∈ cs) : a' = a ∧ us' = us ∧ ds = [d] ∧ js = none := by
  have := (List.all_eq_true.1 h) _ (List.mem_of_getElem? hp)
  have hany : (ds.any fun d => decide (d ∈ cs)) = true := List.any_eq_true.2 ⟨d, hd, by simpa using hdc⟩
  simp only [hany, Bool.not_true, Bool.false_or, Bool.and_eq_true, decide_eq_true_eq, beq_iff_eq,
    Option.isNone_iff_eq_none] at this
  obtain ⟨⟨⟨h1, h2⟩, h3⟩, h4⟩ := this
  refine ⟨h1, h2, ?_, h4⟩
  match ds, h3, hd with
  | [x], _, hd => simp at hd; rw [hd]

/-- 鎖の不変条件：元の命令の使用は入口の値のまま、鎖の temp の値は元の命令の値か、鎖の入口の値。 -/
theorem origin_inv {cs : List Temp} {a : String} {us : List Temp}
    (hcl : chainClosed q cs a us = true)
    (hfix : ∀ x ∈ us, ∀ (pc : Nat) (ins : Instr), q[pc]? = some ins → x ∉ ins.defs)
    (hpure : ∀ (m1 m2 : M) vs, (sem a m1 vs).2.1 = (sem a m2 vs).2.1)
    {pc : Nat} {e : Temp → V} {m : M} (hr : Reach sem q e0 m0 pc e m) :
    (∀ x ∈ us, e x = e0 x) ∧ ∀ x ∈ cs, ∀ m' : M,
      e x = ((sem a m' (us.map e0)).2.1).headD default ∨ ∃ z ∈ cs, e x = e0 z := by
  induction hr with
  | start => exact ⟨fun _ _ => rfl, fun x hx _ => Or.inr ⟨x, hx, rfl⟩⟩
  | label _ _ ih => exact ih
  | @move pc e m a' d s _ hp ih =>
    refine ⟨fun x hx => ?_, fun x hx m' => ?_⟩
    · have : x ≠ d := fun h => hfix x hx pc _ hp (by simp [Instr.defs, h])
      simp [upd, this, ih.1 x hx]
    · by_cases hxd : x = d
      · subst hxd
        simp only [upd, if_true]
        exact ih.2 s (chainClosed_move hcl hp hx) m'
      · simp only [upd, hxd, if_false]
        exact ih.2 x hx m'
  | @next pc e m a' ds us' _ hp ih =>
    refine ⟨fun x hx => ?_, fun x hx m' => ?_⟩
    · rw [assign_not_mem _ _ _ _ (fun h => hfix x hx pc _ hp (by simpa [Instr.defs] using h))]
      exact ih.1 x hx
    · by_cases hxd : x ∈ ds
      · obtain ⟨h1, h2, h3, -⟩ := chainClosed_oper hcl hp hxd hx
        subst h3
        left
        have hargs : us.map e = us.map e0 := List.map_congr_left (fun y hy => ih.1 y hy)
        simp only [assign, if_true]
        rw [h1, h2, hargs, hpure m m']
      · rw [assign_not_mem _ _ _ _ hxd]
        exact ih.2 x hx m'
  | @jump pc e m a' ds us' ls j _ hp _ ih =>
    refine ⟨fun x hx => ?_, fun x hx m' => ?_⟩
    · rw [assign_not_mem _ _ _ _ (fun h => hfix x hx pc _ hp (by simpa [Instr.defs] using h))]
      exact ih.1 x hx
    · by_cases hxd : x ∈ ds
      · obtain ⟨_, _, _, h⟩ := chainClosed_oper hcl hp hxd hx
        cases h
      · rw [assign_not_mem _ _ _ _ hxd]
        exact ih.2 x hx m'

theorem originOk_spec {r : RematEntry} (h : originOk q r = true) :
    ∃ a d us, r.orig = .oper a [d] us none ∧ r.temp ∈ rematChain q r.temp ∧
      chainClosed q (rematChain q r.temp) a us = true ∧ ∀ z ∈ rematChain q r.temp, 32 ≤ z := by
  unfold originOk at h
  split at h
  · rename_i a d us horig
    simp only [Bool.and_eq_true, decide_eq_true_eq, List.all_eq_true] at h
    exact ⟨a, d, us, horig, h.1.1.1.1, h.1.1.1.2, h.2⟩
  · cases h

/-- 検査が通れば：`input` を入口の環境 `e0` から実行して到達するどの状態でも、作り直した temp の
    鎖の temp の値は、元の命令を `e0` で実行した値（どのメモリででも同じ）か、鎖のどれかの temp の
    入口の値。鎖の temp は全て仮想 temp なので、後者は「まだどこでも定義していない仮想 temp」の値で、
    引数レジスタなど入口で意味のある値ではない。 -/
theorem origin_value {target : String} {p : Prog} {removed : List Temp} {rs : List RematEntry} {physical : Nat}
    (hc : (rematChecks target p (some q) removed rs physical).all (·.2) = true)
    (hpure : ∀ ra, rematArchOf target = some ra → RematPure sem ra)
    {r : RematEntry} (hr : r ∈ rs) {pc : Nat} {e : Temp → V} {m : M}
    (hreach : Reach sem q e0 m0 pc e m) :
    r.temp ∈ rematChain q r.temp ∧ ∀ x ∈ rematChain q r.temp, ∀ m' : M,
      e x = rematValue sem r.orig e0 m' ∨ ∃ z ∈ rematChain q r.temp, 32 ≤ z ∧ e x = e0 z := by
  simp only [rematChecks, List.all_append, Bool.and_eq_true] at hc
  obtain ⟨hcp, hin⟩ := hc
  obtain ⟨ra, ha, hok⟩ := copyChecks_orig hcp hr
  simp only [ha, inputChecks, List.all_cons, List.all_nil, Bool.and_true, Bool.and_eq_true] at hin
  obtain ⟨hE, hF, -⟩ := hin
  obtain ⟨a, d, us, horig, hmem, hcl, hvirt⟩ := originOk_spec (List.all_eq_true.1 hE r hr)
  rw [horig] at hok
  have hfix : ∀ x ∈ us, ∀ (pc : Nat) (ins : Instr), q[pc]? = some ins → x ∉ ins.defs := by
    intro x hx pc ins hq hxd
    have := (List.all_eq_true.1 ((List.all_eq_true.1 (List.all_eq_true.1 hF r hr)) x
      (by rw [horig]; simpa [Instr.uses] using hx))) ins (List.mem_of_getElem? hq)
    simp [hxd] at this
  refine ⟨hmem, fun x hx m' => ?_⟩
  rw [horig]
  rcases (origin_inv hcl hfix (hpure ra ha a us hok) hreach).2 x hx m' with h | ⟨z, hz, h⟩
  · exact Or.inl h
  · exact Or.inr ⟨z, hz, hvirt z hz, h⟩

end Origin

/-- 検査が通れば、`instrs` は `input` から (h) の書き換えだけでできている。 -/
theorem aligned_of_checks {target : String} {p q : Prog} {removed : List Temp} {rs : List RematEntry} {physical : Nat}
    (hc : (rematChecks target p (some q) removed rs physical).all (·.2) = true) :
    ∃ ra, rematArchOf target = some ra ∧ Aligned (mkEnv ra q p rs removed) q p := by
  simp only [rematChecks, List.all_append, Bool.and_eq_true] at hc
  cases ha : rematArchOf target with
  | none => simp [ha] at hc
  | some ra =>
    simp only [ha, inputChecks, List.all_cons, List.all_nil, Bool.and_true, Bool.and_eq_true] at hc
    exact ⟨ra, rfl, alignGo_sound _ q p hc.2.2.2.2.2.2⟩

end Sable

