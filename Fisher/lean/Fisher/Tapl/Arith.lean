/-
  TAPL 3 章：型無し算術式。本：doc/tapl/03-arith.md。

  小ステップ意味論の決定性（定理 3.5.4）、正規形の一意性（3.5.11）、停止性（3.5.12）と、
  大ステップ意味論との一致（演習 3.5.17）。
-/
import Fisher.Star

namespace Fisher.Arith

inductive Term where
  | tru
  | fls
  | ite (a b c : Term)
  | zero
  | succ (t : Term)
  | pred (t : Term)
  | iszero (t : Term)
  deriving Repr, DecidableEq

open Term

/-! ### 値と 1 ステップ評価 -/

/-- 数値：0 に succ をいくつかつけたもの。 -/
inductive NV : Term → Prop where
  | zero : NV zero
  | succ {n : Term} : NV n → NV (succ n)

inductive Value : Term → Prop where
  | tru : Value tru
  | fls : Value fls
  | nv {n : Term} : NV n → Value n

/-- 図 3-1 と 3-2。上の行が計算規則、`ite`・`succ`・`pred`・`iszero` が合同規則。 -/
inductive Step : Term → Term → Prop where
  | iteTrue (b c : Term) : Step (ite tru b c) b
  | iteFalse (b c : Term) : Step (ite fls b c) c
  | predZero : Step (pred zero) zero
  | predSucc {n : Term} : NV n → Step (pred (succ n)) n
  | iszeroZero : Step (iszero zero) tru
  | iszeroSucc {n : Term} : NV n → Step (iszero (succ n)) fls
  | ite {a a' : Term} (b c : Term) : Step a a' → Step (ite a b c) (ite a' b c)
  | succ {t t' : Term} : Step t t' → Step (succ t) (succ t')
  | pred {t t' : Term} : Step t t' → Step (pred t) (pred t')
  | iszero {t t' : Term} : Step t t' → Step (iszero t) (iszero t')

abbrev Steps := Star Step

def Normal (t : Term) : Prop := ∀ u, ¬ Step t u

/-- 行き詰まり：値でないのに、進めない。 -/
def Stuck (t : Term) : Prop := Normal t ∧ ¬ Value t

theorem NV.normal {n : Term} (h : NV n) : Normal n := by
  induction h with
  | zero => intro u s; cases s
  | succ _ ih => intro u s; cases s with | succ s => exact ih _ s

/-- 定理 3.5.7：値は正規形である。 -/
theorem Value.normal {v : Term} (h : Value v) : Normal v := by
  cases h with
  | tru => intro u s; cases s
  | fls => intro u s; cases s
  | nv h => exact h.normal

/-- 逆は成り立たない（ブール式だけなら定理 3.5.8 で成り立っていた）。 -/
theorem succ_true_stuck : Stuck (succ tru) := by
  constructor
  · intro u s; cases s with | succ s => cases s
  · intro v; cases v with | nv h => cases h with | succ h => cases h

/-! ### 決定性 -/

/-- 定理 3.5.4：1 ステップ評価の行き先は高々 1 つ。 -/
theorem Step.deterministic {t u v : Term} (h : Step t u) (k : Step t v) : u = v := by
  induction h generalizing v with
  | iteTrue => cases k with
    | iteTrue => rfl
    | ite _ _ s => cases s
  | iteFalse => cases k with
    | iteFalse => rfl
    | ite _ _ s => cases s
  | predZero => cases k with
    | predZero => rfl
    | pred s => cases s
  | predSucc n => cases k with
    | predSucc => rfl
    | pred s => exact absurd s (n.succ.normal _)
  | iszeroZero => cases k with
    | iszeroZero => rfl
    | iszero s => cases s
  | iszeroSucc n => cases k with
    | iszeroSucc => rfl
    | iszero s => exact absurd s (n.succ.normal _)
  | ite _ _ s ih => cases k with
    | iteTrue => cases s
    | iteFalse => cases s
    | ite _ _ s' => rw [ih s']
  | succ _ ih => cases k with
    | succ s' => rw [ih s']
  | pred s ih => cases k with
    | predZero => cases s
    | predSucc n => exact absurd s (n.succ.normal _)
    | pred s' => rw [ih s']
  | iszero s ih => cases k with
    | iszeroZero => cases s
    | iszeroSucc n => exact absurd s (n.succ.normal _)
    | iszero s' => rw [ih s']

/-- 定理 3.5.11：正規形は高々 1 つ。決定的なので、合流性を経ずに言える。 -/
theorem normal_unique {t u v : Term} (h : Steps t u) (k : Steps t v)
    (nu : Normal u) (nv : Normal v) : u = v := by
  induction h with
  | refl => cases k with
    | refl => rfl
    | head s _ => exact absurd s (nu _)
  | head s _ ih => cases k with
    | refl => exact absurd s (nv _)
    | head s' k => cases s.deterministic s'; exact ih k nu

/-! ### 停止性 -/

/-- 定義 3.3.2。 -/
def size : Term → Nat
  | tru | fls | zero => 1
  | .ite a b c => size a + size b + size c + 1
  | succ t | pred t | iszero t => size t + 1

def depth : Term → Nat
  | tru | fls | zero => 1
  | .ite a b c => max (depth a) (max (depth b) (depth c)) + 1
  | succ t | pred t | iszero t => depth t + 1

/-- 構造的帰納法の見本。 -/
theorem depth_le_size (t : Term) : depth t ≤ size t := by
  induction t with
  | tru | fls | zero => simp only [depth, size]; omega
  | ite a b c iha ihb ihc => simp only [depth, size]; omega
  | succ t ih | pred t ih | iszero t ih => simp only [depth, size]; omega

/-- どの規則も項を小さくする。 -/
theorem Step.size_lt {t u : Term} (h : Step t u) : size u < size t := by
  induction h <;> simp only [size] <;> omega

/-- 定理 3.5.12：どの項の評価も正規形に着く。 -/
theorem terminates (t : Term) : ∃ u, Steps t u ∧ Normal u := by
  by_cases h : ∃ u, Step t u
  · obtain ⟨u, s⟩ := h
    have := s.size_lt
    obtain ⟨v, k, n⟩ := terminates u
    exact ⟨v, .head s k, n⟩
  · exact ⟨t, .refl t, fun u s => h ⟨u, s⟩⟩
termination_by size t

/-! ### 大ステップ意味論 -/

/-- 演習 3.5.17。`Big t v` は「t は値 v に評価される」。 -/
inductive Big : Term → Term → Prop where
  | value {v : Term} : Value v → Big v v
  | iteTrue {a b c v : Term} : Big a tru → Big b v → Big (ite a b c) v
  | iteFalse {a b c v : Term} : Big a fls → Big c v → Big (ite a b c) v
  | succ {t n : Term} : NV n → Big t n → Big (succ t) (succ n)
  | predZero {t : Term} : Big t zero → Big (pred t) zero
  | predSucc {t n : Term} : NV n → Big t (succ n) → Big (pred t) n
  | iszeroZero {t : Term} : Big t zero → Big (iszero t) tru
  | iszeroSucc {t n : Term} : NV n → Big t (succ n) → Big (iszero t) fls

theorem Big.result {t v : Term} (h : Big t v) : Value v := by
  induction h with
  | value h => exact h
  | iteTrue _ _ _ ih => exact ih
  | iteFalse _ _ _ ih => exact ih
  | succ n _ _ => exact .nv n.succ
  | predZero _ _ => exact .nv .zero
  | predSucc n _ _ => exact .nv n
  | iszeroZero _ _ => exact .tru
  | iszeroSucc _ _ _ => exact .fls

theorem Steps.ite {a a' : Term} (b c : Term) (h : Steps a a') :
    Steps (ite a b c) (ite a' b c) :=
  Star.map (S := Step) (f := (Term.ite · b c)) (fun _ _ => Step.ite b c) h

theorem Steps.succ {t t' : Term} (h : Steps t t') : Steps (succ t) (succ t') :=
  Star.map (S := Step) (f := Term.succ) (fun _ _ => Step.succ) h

theorem Steps.pred {t t' : Term} (h : Steps t t') : Steps (pred t) (pred t') :=
  Star.map (S := Step) (f := Term.pred) (fun _ _ => Step.pred) h

theorem Steps.iszero {t t' : Term} (h : Steps t t') : Steps (iszero t) (iszero t') :=
  Star.map (S := Step) (f := Term.iszero) (fun _ _ => Step.iszero) h

/-- 大ステップの導出は、小ステップの列に開ける。 -/
theorem Big.steps {t v : Term} (h : Big t v) : Steps t v := by
  induction h with
  | value _ => exact .refl _
  | iteTrue _ _ ih ik => exact (Steps.ite _ _ ih).trans (.head (.iteTrue _ _) ik)
  | iteFalse _ _ ih ik => exact (Steps.ite _ _ ih).trans (.head (.iteFalse _ _) ik)
  | succ _ _ ih => exact Steps.succ ih
  | predZero _ ih => exact (Steps.pred ih).trans (.one .predZero)
  | predSucc n _ ih => exact (Steps.pred ih).trans (.one (.predSucc n))
  | iszeroZero _ ih => exact (Steps.iszero ih).trans (.one .iszeroZero)
  | iszeroSucc n _ ih => exact (Steps.iszero ih).trans (.one (.iszeroSucc n))

theorem Big.nv_eq {n v : Term} (h : NV n) (k : Big n v) : v = n :=
  (normal_unique (.refl n) k.steps h.normal k.result.normal).symm

/-- 大ステップの導出は、前に小ステップを 1 つ足しても作れる。 -/
theorem Step.big {t u : Term} (h : Step t u) : ∀ {v}, Big u v → Big t v := by
  induction h with
  | iteTrue => intro v k; exact .iteTrue (.value .tru) k
  | iteFalse => intro v k; exact .iteFalse (.value .fls) k
  | predZero => intro v k; cases k.nv_eq .zero; exact .predZero k
  | predSucc n => intro v k; cases k.nv_eq n; exact .predSucc n (.value (.nv n.succ))
  | iszeroZero =>
    intro v k; cases k with
    | value _ => exact .iszeroZero (.value (.nv .zero))
  | iszeroSucc n =>
    intro v k; cases k with
    | value _ => exact .iszeroSucc n (.value (.nv n.succ))
  | ite b c _ ih =>
    intro v k; cases k with
    | value h => cases h with | nv h => cases h
    | iteTrue h k => exact .iteTrue (ih h) k
    | iteFalse h k => exact .iteFalse (ih h) k
  | succ _ ih =>
    intro v k; cases k with
    | value h => cases h with
      | nv h => cases h with
        | succ n => exact .succ n (ih (.value (.nv n)))
    | succ n h => exact .succ n (ih h)
  | pred _ ih =>
    intro v k; cases k with
    | value h => cases h with | nv h => cases h
    | predZero h => exact .predZero (ih h)
    | predSucc n h => exact .predSucc n (ih h)
  | iszero _ ih =>
    intro v k; cases k with
    | value h => cases h with | nv h => cases h
    | iszeroZero h => exact .iszeroZero (ih h)
    | iszeroSucc n h => exact .iszeroSucc n (ih h)

/-- 演習 3.5.17：2 つの意味論は一致する。 -/
theorem big_iff_steps {t v : Term} : Big t v ↔ Steps t v ∧ Value v := by
  constructor
  · intro h; exact ⟨h.steps, h.result⟩
  · intro ⟨h, hv⟩
    induction h with
    | refl => exact .value hv
    | head s _ ih => exact s.big (ih hv)

end Fisher.Arith
