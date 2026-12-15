/-
  Remat：再実体化（-O、doc/08-regalloc.md §12）の検査と、その健全性。

  割付けは、spill した temp のうち定数・記号の番地・フレームの番地を持つものに枠を与えず、
  元の定義を消して、使う命令ごとにその直前で同じ命令をもう一度実行する（コピー）。
  彩色の検査（`Coloring`）は最後の回の命令列 `instrs` しか見ないので、コピーが元の命令と
  同じ値を作ることは、ここで別に確かめる。証明書の `remat` は、作り直した temp ごとに
  元の命令（`def`）と、`instrs` に残っているコピーの temp の並び。検査：

  (a) 元の命令は `jumps` のない `oper` で、定義は 1 つ、使用は空か fp だけ、asm は対象の機械の
      「作り直せる形」の表（`rematArchOf`、データ）のどれかに合う（書き換わるメモリを読まない。
      実数の定数をリテラルプール（`.rodata`、どの命令も書かない）から読む形だけはメモリを読む）。
  (b) コピーの temp を定義する命令は全て、元の命令と定義先だけが違う `oper`。
  (c) コピーの temp を使う命令はちょうど 1 つで、全ての定義より後ろにあり、最初の定義の次から
      その使用までにラベルがない（よそから飛び込めない）。作り直した temp そのものは `instrs` に
      現れない（全ての使用が置き換わっている）。
  (d) 元の命令の使用（fp）を定義する命令が `instrs` にない（フレームの番地を作り直す間に fp が変わらない）。

  定理 `copy_value`：受理されれば、`instrs` を入口の環境 `e0` から実行して到達するどの状態でも、
  コピーを使う命令の時点でコピーの値は「元の命令を `e0` で実行した値」に等しい。
  ただし (a) の形の命令の値はメモリによらない（`RematPure`）ことを仮定する（表が正しいことは信用する）。
-/
import SableProof.Liveness

namespace Sable

/-! ## 作り直せる形の表 -/

/-- asm の形の一片。`int` は省略可能な `-` と 1 つ以上の数字、`sym` は 1 つ以上の名前の文字、
    `optInt s` は「`s` と `int`」があってもなくてもよい。 -/
inductive Piece where
  | lit (s : String)
  | int
  | sym
  | optInt (s : String)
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

/-- フレームのスロット（証明書の `slot`）を asm の一部にする：`{off}` の値はスロットで決まるので、
    スロットの違う 2 つの命令は違う命令である（検査 (b) がコピーと元を比べるとき、スロットも比べる）。
    `Cert.lean` の読み込みと、Lean だけのコンパイラの証明書（`SableC.Assem.Instr.toMach`）が使う。 -/
def slotAsm (asm : String) : Option Nat → String
  | none => asm
  | some n => asm ++ " @slot " ++ toString n

def slotLit (s : String) : Piece := .lit (s ++ " @slot ")

/-- Python の `sable/target/*.py` の `remat_ops`・`frame_ops` と、命令選択が作る asm の形。
    実数の定数（doc/22-real.md §5）は、RISC-V では予約した t6 を通して作り、AArch64 と x86-64 では
    読み出し専用のリテラルプールから読む（x16 も割り付けない）。 -/
def rematArchOf : String → Option RematArch
  | "riscv64" => some
      { fp := 8,
        plain := [{ first := [.lit "li `d0, ", .int] }, { first := [.lit "la `d0, ", .sym] },
                  { first := [.lit "li t6, ", .int, .lit "\n    fmv.d.x `d0, t6"] }],
        frame := [{ first := [.lit "addi `d0, `s0, ", .int] },
                  { first := [slotLit "addi `d0, `s0, {off}", .int] }] }
  | "aarch64" => some
      { fp := 30,
        plain := [{ first := [.lit "mov `d0, #", .int] },
                  { first := [.lit "movz `d0, #", .int, .optInt ", lsl #"],
                    more := [.lit "\n    movk `d0, #", .int, .optInt ", lsl #"] },
                  { first := [.lit "movn `d0, #", .int, .optInt ", lsl #"],
                    more := [.lit "\n    movk `d0, #", .int, .optInt ", lsl #"] },
                  { first := [.lit "adrp `d0, ", .sym, .lit "\n    add `d0, `d0, :lo12:", .sym] },
                  { first := [.lit "adrp x16, ", .sym, .lit "\n    ldr `d0, [x16, :lo12:", .sym, .lit "]"] }],
        frame := [{ first := [.lit "add `d0, `s0, #", .int] },
                  { first := [slotLit "add `d0, `s0, {off}", .int] }] }
  | "x86_64" => some
      { fp := 6,
        plain := [{ first := [.lit "xor `d0.d, `d0.d"] }, { first := [.lit "mov `d0, ", .int] },
                  { first := [.lit "mov `d0.d, ", .int] }, { first := [.lit "movabs `d0, ", .int] },
                  { first := [.lit "lea `d0, [rip + ", .sym, .lit "]"] },
                  { first := [.lit "xorpd `d0, `d0"] },
                  { first := [.lit "movsd `d0, qword ptr [rip + ", .sym, .lit "]"] }],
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

def matchPiece : Piece → List Char → Option (List Char)
  | .lit s, cs => matchLit s cs
  | .int, cs => matchInt cs
  | .sym, cs =>
    let n := (cs.takeWhile isSymChar).length
    if n = 0 then none else some (cs.drop n)
  | .optInt s, cs => match matchLit s cs with
    | some r => matchInt r
    | none => some cs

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

/-- 再実体化の検査（名前つき）。`remat` が空なら何も検査しない。 -/
def rematChecks (target : String) (p : Prog) (rs : List RematEntry) : List (String × Bool) :=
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
    (hc : (rematChecks target p rs).all (·.2) = true)
    (hpure : ∀ ra, rematArchOf target = some ra → RematPure sem ra)
    {r : RematEntry} (hr : r ∈ rs) {c : Temp} (hcp : c ∈ r.copies)
    {pc : Nat} {e : Temp → V} {m : M} (hreach : Reach sem p e0 m0 pc e m)
    {ins : Instr} (hins : p[pc]? = some ins) (hu : c ∈ ins.uses) (m' : M) :
    e c = rematValue sem r.orig e0 m' := by
  cases rs with
  | nil => cases hr
  | cons r0 rs0 =>
    cases ha : rematArchOf target with
    | none => simp [rematChecks, ha] at hc
    | some ra =>
      have heq : rematChecks target p (r0 :: rs0) = rematChecksWith ra p (r0 :: rs0) := by
        simp only [rematChecks, ha]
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

end Copy

end Sable
