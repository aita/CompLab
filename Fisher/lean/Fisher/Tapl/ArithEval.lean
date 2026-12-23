/-
  TAPL 4 章：算術式の評価器。本：doc/tapl/04-arith-impl.md。

  規則を関数に写した `step`、それを繰り返す `evalSmall`、大ステップを写した `evalBig` が、
  3 章の関係とちょうど一致することを示す。
-/
import Fisher.Tapl.Arith

namespace Fisher.Arith

open Term

def isNumeric : Term → Bool
  | zero => true
  | succ t => isNumeric t
  | _ => false

theorem isNumeric_iff (t : Term) : isNumeric t = true ↔ NV t := by
  constructor
  · intro h
    induction t with
    | zero => exact .zero
    | succ t ih => exact .succ (ih h)
    | _ => simp [isNumeric] at h
  · intro h
    induction h with
    | zero => rfl
    | succ _ ih => exact ih

/-! ### 小ステップの評価器 -/

/-- 1 ステップ。TAPL の `eval1`。例外 `NoRuleApplies` のかわりに `none` を返す。 -/
def step : Term → Option Term
  | .ite a b c =>
    match a with
    | tru => some b
    | fls => some c
    | a => (step a).map (Term.ite · b c)
  | succ t => (step t).map succ
  | pred t =>
    match t with
    | zero => some zero
    | succ n => if isNumeric n then some n else (step (succ n)).map pred
    | t => (step t).map pred
  | iszero t =>
    match t with
    | zero => some tru
    | succ n => if isNumeric n then some fls else (step (succ n)).map iszero
    | t => (step t).map iszero
  | tru | fls | zero => none

theorem step_sound (t : Term) : ∀ {u}, step t = some u → Step t u := by
  induction t with
  | tru | fls | zero => intro u h; simp [step] at h
  | succ t ih =>
    intro u h
    simp only [step, Option.map_eq_some'] at h
    obtain ⟨t', h, rfl⟩ := h
    exact .succ (ih h)
  | ite a b c ih _ _ =>
    intro u h
    unfold step at h
    split at h
    · cases h; exact .iteTrue _ _
    · cases h; exact .iteFalse _ _
    · simp only [Option.map_eq_some'] at h
      obtain ⟨a', h, rfl⟩ := h
      exact .ite _ _ (ih h)
  | pred t ih =>
    intro u h
    unfold step at h
    split at h
    · cases h; exact .predZero
    · next n =>
      split at h
      · next hn => cases h; exact .predSucc ((isNumeric_iff _).1 hn)
      · simp only [Option.map_eq_some'] at h
        obtain ⟨t', h, rfl⟩ := h
        exact .pred (ih h)
    · simp only [Option.map_eq_some'] at h
      obtain ⟨t', h, rfl⟩ := h
      exact .pred (ih h)
  | iszero t ih =>
    intro u h
    unfold step at h
    split at h
    · cases h; exact .iszeroZero
    · next n =>
      split at h
      · next hn => cases h; exact .iszeroSucc ((isNumeric_iff n).1 hn)
      · simp only [Option.map_eq_some'] at h
        obtain ⟨t', h, rfl⟩ := h
        exact .iszero (ih h)
    · simp only [Option.map_eq_some'] at h
      obtain ⟨t', h, rfl⟩ := h
      exact .iszero (ih h)

/-- 進める項では、必ず何かを返す。 -/
theorem step_complete {t u : Term} (h : Step t u) : ∃ v, step t = some v := by
  induction h with
  | iteTrue | iteFalse | predZero | iszeroZero => exact ⟨_, rfl⟩
  | predSucc n => simp [step, (isNumeric_iff _).2 n]
  | iszeroSucc n => simp [step, (isNumeric_iff _).2 n]
  | succ _ ih => obtain ⟨v, h⟩ := ih; simp [step, h]
  | ite _ _ _ ih =>
    obtain ⟨v, h⟩ := ih
    unfold step
    split
    · exact ⟨_, rfl⟩
    · exact ⟨_, rfl⟩
    · exact ⟨_, by rw [h]; rfl⟩
  | pred _ ih =>
    obtain ⟨v, h⟩ := ih
    unfold step
    split
    · exact ⟨_, rfl⟩
    · split
      · exact ⟨_, rfl⟩
      · exact ⟨_, by rw [h]; rfl⟩
    · exact ⟨_, by rw [h]; rfl⟩
  | iszero _ ih =>
    obtain ⟨v, h⟩ := ih
    unfold step
    split
    · exact ⟨_, rfl⟩
    · split
      · exact ⟨_, rfl⟩
      · exact ⟨_, by rw [h]; rfl⟩
    · exact ⟨_, by rw [h]; rfl⟩

/-- 評価器の 1 歩は、1 ステップ評価の関係とちょうど同じ。 -/
theorem step_iff {t u : Term} : step t = some u ↔ Step t u := by
  constructor
  · exact step_sound t
  · intro h
    obtain ⟨v, k⟩ := step_complete h
    rw [k, h.deterministic (step_sound t k)]

theorem step_eq_none {t : Term} : step t = none ↔ Normal t := by
  constructor
  · intro h u s; rw [step_iff.2 s] at h; cases h
  · intro n
    cases h : step t with
    | none => rfl
    | some u => exact absurd (step_iff.1 h) (n u)

/-- 進めなくなるまで繰り返す。項が小さくなるので止まる。TAPL の `eval`。 -/
def evalSmall (t : Term) : Term :=
  match h : step t with
  | some u => evalSmall u
  | none => t
termination_by size t
decreasing_by exact (step_iff.1 h).size_lt

theorem evalSmall_spec (t : Term) : Steps t (evalSmall t) ∧ Normal (evalSmall t) := by
  unfold evalSmall
  split
  · next u h =>
    have := (step_iff.1 h).size_lt
    obtain ⟨k, n⟩ := evalSmall_spec u
    exact ⟨.head (step_iff.1 h) k, n⟩
  · next h => exact ⟨.refl t, step_eq_none.1 h⟩
termination_by size t

/-! ### 大ステップの評価器 -/

/-- 演習 4.2.2。項の構造についての再帰で書け、行き詰まりでは `none` を返す。 -/
def evalBig : Term → Option Term
  | tru => some tru
  | fls => some fls
  | zero => some zero
  | .ite a b c =>
    match evalBig a with
    | some tru => evalBig b
    | some fls => evalBig c
    | _ => none
  | succ t =>
    match evalBig t with
    | some n => if isNumeric n then some (succ n) else none
    | none => none
  | pred t =>
    match evalBig t with
    | some zero => some zero
    | some (succ n) => some n
    | _ => none
  | iszero t =>
    match evalBig t with
    | some zero => some tru
    | some (succ _) => some fls
    | _ => none

theorem Value.succ_nv {n : Term} (h : Value (succ n)) : NV n := by
  cases h with | nv h => cases h with | succ h => exact h

theorem evalBig_sound (t : Term) : ∀ {v}, evalBig t = some v → Big t v := by
  induction t with
  | tru => intro v h; cases h; exact .value .tru
  | fls => intro v h; cases h; exact .value .fls
  | zero => intro v h; cases h; exact .value (.nv .zero)
  | ite a b c iha ihb ihc =>
    intro v h
    simp only [evalBig] at h
    split at h
    · next e => exact .iteTrue (iha e) (ihb h)
    · next e => exact .iteFalse (iha e) (ihc h)
    · cases h
  | succ t ih =>
    intro v h
    simp only [evalBig] at h
    split at h
    · next n e =>
      split at h
      · next hn => cases h; exact .succ ((isNumeric_iff n).1 hn) (ih e)
      · cases h
    · cases h
  | pred t ih =>
    intro v h
    simp only [evalBig] at h
    split at h
    · next e => cases h; exact .predZero (ih e)
    · next e => cases h; exact .predSucc (ih e).result.succ_nv (ih e)
    · cases h
  | iszero t ih =>
    intro v h
    simp only [evalBig] at h
    split at h
    · next e => cases h; exact .iszeroZero (ih e)
    · next e => cases h; exact .iszeroSucc (ih e).result.succ_nv (ih e)
    · cases h

theorem evalBig_nv {n : Term} (h : NV n) : evalBig n = some n := by
  induction h with
  | zero => rfl
  | succ h ih => simp only [evalBig, ih, (isNumeric_iff _).2 h, if_true]

theorem evalBig_iff {t v : Term} : evalBig t = some v ↔ Big t v := by
  constructor
  · exact evalBig_sound t
  · intro h
    induction h with
    | value hv => cases hv with
      | tru => rfl
      | fls => rfl
      | nv hn => exact evalBig_nv hn
    | iteTrue _ _ ih ik => simp only [evalBig, ih, ik]
    | iteFalse _ _ ih ik => simp only [evalBig, ih, ik]
    | succ n _ ih => simp only [evalBig, ih, (isNumeric_iff _).2 n, if_true]
    | predZero _ ih => simp only [evalBig, ih]
    | predSucc _ _ ih => simp only [evalBig, ih]
    | iszeroZero _ ih => simp only [evalBig, ih]
    | iszeroSucc _ _ ih => simp only [evalBig, ih]

/-- 2 つの評価器は、値に着くときはいつも同じ値に着く。 -/
theorem evalBig_eq_evalSmall {t v : Term} :
    evalBig t = some v ↔ evalSmall t = v ∧ Value v := by
  rw [evalBig_iff, big_iff_steps]
  obtain ⟨k, n⟩ := evalSmall_spec t
  constructor
  · intro ⟨h, hv⟩; exact ⟨normal_unique k h n hv.normal, hv⟩
  · intro ⟨h, hv⟩; exact ⟨h ▸ k, hv⟩

end Fisher.Arith
