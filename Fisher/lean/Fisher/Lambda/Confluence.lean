/-
  β簡約と合流性（Church–Rosser）。本：doc/lambda/02-confluence.md。

  Tait と Martin-Löf の並行簡約に、高橋の完全展開 `develop` を合わせた証明。
-/
import Fisher.Lambda.Subst

namespace Fisher.Lambda

open Term

/-! ### 簡約 -/

/-- 1 歩の β簡約。どこの基も選べる。 -/
inductive Step : Term → Term → Prop where
  | beta (t s : Term) : Step (app (lam t) s) (inst t s)
  | lam {t t' : Term} : Step t t' → Step (lam t) (lam t')
  | appL {t t' : Term} (u : Term) : Step t t' → Step (app t u) (app t' u)
  | appR (t : Term) {u u' : Term} : Step u u' → Step (app t u) (app t u')

/-- 反射推移閉包。 -/
inductive Star (R : Term → Term → Prop) : Term → Term → Prop where
  | refl (t : Term) : Star R t t
  | head {t u v : Term} : R t u → Star R u v → Star R t v

abbrev Steps := Star Step

theorem Star.one {R} {t u : Term} (h : R t u) : Star R t u := .head h (.refl u)

theorem Star.trans {R} {t u v : Term} (h : Star R t u) (k : Star R u v) : Star R t v := by
  induction h with
  | refl => exact k
  | head r _ ih => exact .head r (ih k)

theorem Star.map {R S} {f : Term → Term} (hf : ∀ a b, R a b → S (f a) (f b))
    {t u : Term} (h : Star R t u) : Star S (f t) (f u) := by
  induction h with
  | refl => exact .refl _
  | head r _ ih => exact .head (hf _ _ r) ih

theorem Steps.lam {t t' : Term} (h : Steps t t') : Steps (lam t) (lam t') :=
  Star.map (S := Step) (f := Term.lam) (fun _ _ => Step.lam) h

theorem Steps.app {t t' u u' : Term} (h : Steps t t') (k : Steps u u') :
    Steps (app t u) (app t' u') :=
  (Star.map (S := Step) (f := (Term.app · u)) (fun _ _ => Step.appL u) h).trans
    (Star.map (S := Step) (f := Term.app t') (fun _ _ => Step.appR t') k)

/-! ### 並行簡約 -/

/-- いま見えている基を、好きなだけ同時に潰す。 -/
inductive Par : Term → Term → Prop where
  | var (n : Nat) : Par (var n) (var n)
  | lam {t t' : Term} : Par t t' → Par (lam t) (lam t')
  | app {t t' u u' : Term} : Par t t' → Par u u' → Par (app t u) (app t' u')
  | beta {t t' s s' : Term} : Par t t' → Par s s' → Par (app (lam t) s) (inst t' s')

theorem Par.refl : ∀ t : Term, Par t t
  | .var n => .var n
  | .lam t => .lam (Par.refl t)
  | .app t u => .app (Par.refl t) (Par.refl u)

theorem Step.par {t u : Term} (h : Step t u) : Par t u := by
  induction h with
  | beta t s => exact .beta (.refl t) (.refl s)
  | lam _ ih => exact .lam ih
  | appL u _ ih => exact .app ih (.refl u)
  | appR t _ ih => exact .app (.refl t) ih

theorem Par.steps {t u : Term} (h : Par t u) : Steps t u := by
  induction h with
  | var n => exact .refl _
  | lam _ ih => exact ih.lam
  | app _ _ ih ik => exact ih.app ik
  | beta _ _ ih ik => exact (ih.lam.app ik).trans (.one (.beta _ _))

theorem Par.rename {t t' : Term} (h : Par t t') : ∀ ξ, Par (rename ξ t) (rename ξ t') := by
  induction h with
  | var n => intro ξ; exact .var _
  | lam _ ih => intro ξ; exact .lam (ih _)
  | app _ _ ih ik => intro ξ; exact .app (ih _) (ik _)
  | beta _ _ ih ik => intro ξ; rw [rename_inst]; exact .beta (ih _) (ik _)

theorem Par.up {σ τ : Nat → Term} (h : ∀ n, Par (σ n) (τ n)) : ∀ n, Par (up σ n) (up τ n)
  | 0 => .var 0
  | n + 1 => (h n).rename _

/-- 並行簡約は代入と両立する。証明の要。 -/
theorem Par.subst {t t' : Term} (h : Par t t') : ∀ {σ τ : Nat → Term},
    (∀ n, Par (σ n) (τ n)) → Par (subst σ t) (subst τ t') := by
  induction h with
  | var n => intro σ τ hs; exact hs n
  | lam _ ih => intro σ τ hs; exact .lam (ih (Par.up hs))
  | app _ _ ih ik => intro σ τ hs; exact .app (ih hs) (ik hs)
  | beta _ _ ih ik => intro σ τ hs; rw [subst_inst]; exact .beta (ih (Par.up hs)) (ik hs)

theorem Par.inst {t t' s s' : Term} (h : Par t t') (k : Par s s') :
    Par (inst t s) (inst t' s') :=
  h.subst fun n => match n with
    | 0 => k
    | n + 1 => .var n

/-! ### 完全展開と合流性 -/

/-- 完全展開：いま見えている基を全部潰す。 -/
def develop : Term → Term
  | var n => var n
  | lam t => lam (develop t)
  | app (lam t) u => inst (develop t) (develop u)
  | app (var n) u => app (var n) (develop u)
  | app (app t s) u => app (develop (app t s)) (develop u)

/-- どう並行簡約しても、あと 1 回の並行簡約で完全展開に追いつく。 -/
theorem Par.triangle {t u : Term} (h : Par t u) : Par u (develop t) := by
  induction h with
  | var n => exact .var n
  | lam _ ih => exact .lam ih
  | @app t t' u u' h _ ih ik =>
    cases t with
    | var n => exact .app ih ik
    | app a b => exact .app ih ik
    | lam b =>
      cases h with
      | lam h' =>
        cases ih with
        | lam ih' => exact .beta ih' ik
  | beta _ _ ih ik => exact ih.inst ik

theorem Par.diamond {t u v : Term} (h : Par t u) (k : Par t v) : ∃ w, Par u w ∧ Par v w :=
  ⟨develop t, h.triangle, k.triangle⟩

theorem Par.strip {t u v : Term} (h : Par t u) (k : Star Par t v) :
    ∃ w, Star Par u w ∧ Par v w := by
  induction k generalizing u with
  | refl => exact ⟨u, .refl u, h⟩
  | head r _ ih =>
    obtain ⟨w, hu, hr⟩ := h.diamond r
    obtain ⟨x, hx, hv⟩ := ih hr
    exact ⟨x, .head hu hx, hv⟩

theorem Par.confluent {t u v : Term} (h : Star Par t u) (k : Star Par t v) :
    ∃ w, Star Par u w ∧ Star Par v w := by
  induction h generalizing v with
  | refl => exact ⟨v, k, .refl v⟩
  | head r _ ih =>
    obtain ⟨w, hw, hv⟩ := r.strip k
    obtain ⟨x, hx, hy⟩ := ih hw
    exact ⟨x, hx, .head hv hy⟩

theorem steps_iff_par {t u : Term} : Steps t u ↔ Star Par t u := by
  constructor
  · intro h; exact Star.map (S := Par) (f := id) (fun _ _ => Step.par) h
  · intro h
    induction h with
    | refl => exact .refl _
    | head r _ ih => exact r.steps.trans ih

/-- 合流性：同じ項から分かれた 2 つの簡約列は、必ず合流できる。 -/
theorem confluence {t u v : Term} (h : Steps t u) (k : Steps t v) :
    ∃ w, Steps u w ∧ Steps v w := by
  obtain ⟨w, hu, hv⟩ := Par.confluent (steps_iff_par.1 h) (steps_iff_par.1 k)
  exact ⟨w, steps_iff_par.2 hu, steps_iff_par.2 hv⟩

/-! ### 帰結 -/

/-- β同値：β簡約を含む最小の同値関係。 -/
inductive Conv : Term → Term → Prop where
  | step {t u : Term} : Step t u → Conv t u
  | refl (t : Term) : Conv t t
  | symm {t u : Term} : Conv t u → Conv u t
  | trans {t u v : Term} : Conv t u → Conv u v → Conv t v

/-- Church–Rosser の定理：β同値な項は共通の簡約先を持つ。 -/
theorem church_rosser {t u : Term} (h : Conv t u) : ∃ w, Steps t w ∧ Steps u w := by
  induction h with
  | step h => exact ⟨_, .one h, .refl _⟩
  | refl t => exact ⟨t, .refl t, .refl t⟩
  | symm _ ih => obtain ⟨w, h, k⟩ := ih; exact ⟨w, k, h⟩
  | trans _ _ ih ik =>
    obtain ⟨w, ht, hu⟩ := ih
    obtain ⟨x, hu', hv⟩ := ik
    obtain ⟨y, hw, hx⟩ := confluence hu hu'
    exact ⟨y, ht.trans hw, hv.trans hx⟩

/-- β正規形。 -/
def Normal (t : Term) : Prop := ∀ u, ¬ Step t u

theorem Normal.steps_eq {t u : Term} (n : Normal t) (h : Steps t u) : u = t := by
  cases h with
  | refl => rfl
  | head r _ => exact absurd r (n _)

/-- 正規形は、あるとすればただ 1 つ。 -/
theorem normal_unique {t u v : Term} (hu : Steps t u) (hv : Steps t v)
    (nu : Normal u) (nv : Normal v) : u = v := by
  obtain ⟨w, h, k⟩ := confluence hu hv
  rw [← nu.steps_eq h, ← nv.steps_eq k]

/-- 正規形があるなら、どこまで簡約を進めたあとでもそこへ行ける。 -/
theorem steps_normal {t u v : Term} (hu : Steps t u) (hv : Steps t v) (nv : Normal v) :
    Steps u v := by
  obtain ⟨w, h, k⟩ := confluence hu hv
  rwa [nv.steps_eq k] at h

/-- β同値は自明ではない：異なる 2 つの変数は等しくならない。 -/
theorem conv_consistent : ¬ Conv (var 0) (var 1) := by
  intro h
  obtain ⟨w, h0, h1⟩ := church_rosser h
  have nv : ∀ n, Normal (var n) := fun n u s => nomatch s
  have := ((nv 0).steps_eq h0).symm.trans ((nv 1).steps_eq h1)
  exact absurd this (by decide)

end Fisher.Lambda
