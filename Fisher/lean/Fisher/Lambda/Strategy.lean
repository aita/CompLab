/-
  評価戦略。本：doc/lambda/02-confluence.md §5。

  最左最外の戦略を関数として書き、本当に β簡約であることと、止まったところが正規形であることを示す。
  戦略の違いが結果でなく停止性に出ることは、`K I Ω` で確かめる。
-/
import Fisher.Lambda.Confluence

namespace Fisher.Lambda

open Term

/-- 正規順序（最左最外）の 1 歩。 -/
def normalStep : Term → Option Term
  | var _ => none
  | lam t => (normalStep t).map lam
  | app (lam t) u => some (inst t u)
  | app (var n) u => (normalStep u).map (app (var n))
  | app (app t s) u =>
    match normalStep (app t s) with
    | some t' => some (app t' u)
    | none => (normalStep u).map (app (app t s))

theorem normalStep_sound (t : Term) : ∀ {u}, normalStep t = some u → Step t u := by
  induction t with
  | var n => intro u h; simp [normalStep] at h
  | lam t ih =>
    intro u h
    simp only [normalStep, Option.map_eq_some'] at h
    obtain ⟨t', h, rfl⟩ := h
    exact .lam (ih h)
  | app t s iht ihs =>
    intro u h
    cases t with
    | var n =>
      simp only [normalStep, Option.map_eq_some'] at h
      obtain ⟨s', h, rfl⟩ := h
      exact .appR _ (ihs h)
    | lam t =>
      simp only [normalStep, Option.some.injEq] at h
      subst h; exact .beta t s
    | app a b =>
      simp only [normalStep] at h
      split at h
      · next t' ht => cases h; exact .appL _ (iht ht)
      · simp only [Option.map_eq_some'] at h
        obtain ⟨s', h, rfl⟩ := h
        exact .appR _ (ihs h)

theorem normalStep_none (t : Term) : normalStep t = none → Normal t := by
  induction t with
  | var n => intro _ u s; cases s
  | lam t ih =>
    intro h u s
    simp only [normalStep, Option.map_eq_none'] at h
    cases s with
    | lam s => exact ih h _ s
  | app t s iht ihs =>
    intro h u r
    cases t with
    | var n =>
      simp only [normalStep, Option.map_eq_none'] at h
      cases r with
      | appL _ r => cases r
      | appR _ r => exact ihs h _ r
    | lam t => simp [normalStep] at h
    | app a b =>
      simp only [normalStep] at h
      split at h
      · cases h
      · next ht =>
        simp only [Option.map_eq_none'] at h
        cases r with
        | appL _ r => exact iht ht _ r
        | appR _ r => exact ihs h _ r

/-- 正規順序で高々 n 歩進める。 -/
def normalize : Nat → Term → Term
  | 0, t => t
  | n + 1, t =>
    match normalStep t with
    | some u => normalize n u
    | none => t

theorem normalize_steps : ∀ (n : Nat) (t : Term), Steps t (normalize n t)
  | 0, t => .refl t
  | n + 1, t => by
    simp only [normalize]
    split
    · next u h => exact .head (normalStep_sound t h) (normalize_steps n u)
    · exact .refl t

/-- `normalize` が正規形に着いたなら、ほかのどの戦略で着く正規形もそれと同じ。 -/
theorem normalize_unique {n : Nat} {t v : Term} (h : normalStep (normalize n t) = none)
    (hv : Steps t v) (nv : Normal v) : v = normalize n t :=
  normal_unique hv (normalize_steps n t) nv (normalStep_none _ h)

/-! ### 停止は戦略による -/

def I : Term := lam (var 0)
def K : Term := lam (lam (var 1))
def ω : Term := lam (app (var 0) (var 0))
def Ω : Term := app ω ω

/-- Ω は自分自身にしか簡約されない。 -/
theorem omega_step {u : Term} (h : Step Ω u) : u = Ω := by
  cases h with
  | beta => rfl
  | appL _ h =>
    cases h with
    | lam h => cases h with
      | appL _ h => cases h
      | appR _ h => cases h
  | appR _ h =>
    cases h with
    | lam h => cases h with
      | appL _ h => cases h
      | appR _ h => cases h

theorem omega_steps {u : Term} (h : Steps Ω u) : u = Ω := by
  generalize ht : Ω = t at h
  induction h with
  | refl => rfl
  | head r _ ih => subst ht; have := omega_step r; subst this; exact ih rfl

/-- だから Ω に正規形はない。 -/
theorem omega_no_normal {u : Term} (h : Steps Ω u) : ¬ Normal u := by
  rw [omega_steps h]; intro n; exact n Ω (.beta _ _)

/-- `K I Ω` は、正規順序なら 2 歩で `I` に着く。 -/
theorem kio_normal : normalize 2 (app (app K I) Ω) = I ∧ normalStep I = none := by decide

/-- 同じ項が、引数の Ω を選び続ければいつまでも自分に戻る。 -/
theorem kio_loop : Step (app (app K I) Ω) (app (app K I) Ω) := .appR _ (.beta _ _)

end Fisher.Lambda
