/-
  de Bruijn 項と代入。本：doc/lambda/01-subst.md。

  証明に使うのは全部の変数を一度に置き換える `subst`（同時代入）。OCaml が実装しているのは
  TAPL 6 章の `shift` と 1 変数の代入なので、最後の `tapl_beta` で両者が同じ答えを出すことを示す。
-/
namespace Fisher.Lambda

/-- 型なしラムダ項。`var n` は、内側から数えて n 番目の `lam` を指す。 -/
inductive Term where
  | var (n : Nat)
  | lam (t : Term)
  | app (t u : Term)
  deriving Repr, DecidableEq

open Term

/-! ### 改名と代入 -/

/-- 改名を `lam` の下へ持ち込む。0 は新しい束縛なので動かさない。 -/
def liftRen (ξ : Nat → Nat) : Nat → Nat
  | 0 => 0
  | n + 1 => ξ n + 1

def rename (ξ : Nat → Nat) : Term → Term
  | var n => var (ξ n)
  | lam t => lam (rename (liftRen ξ) t)
  | app t u => app (rename ξ t) (rename ξ u)

/-- 代入を `lam` の下へ持ち込む。 -/
def up (σ : Nat → Term) : Nat → Term
  | 0 => var 0
  | n + 1 => rename Nat.succ (σ n)

def subst (σ : Nat → Term) : Term → Term
  | var n => σ n
  | lam t => lam (subst (up σ) t)
  | app t u => app (subst σ t) (subst σ u)

/-- 0 番に `s` を、残りに `σ` を割り当てる。 -/
def scons (s : Term) (σ : Nat → Term) : Nat → Term
  | 0 => s
  | n + 1 => σ n

/-- β簡約の右辺 `t[s]`。 -/
def inst (t s : Term) : Term := subst (scons s var) t

/-! ### 改名と代入の合成 -/

theorem liftRen_comp (ζ ξ : Nat → Nat) : liftRen (ζ ∘ ξ) = liftRen ζ ∘ liftRen ξ := by
  funext n; cases n <;> rfl

theorem rename_rename (t : Term) : ∀ (ζ ξ : Nat → Nat),
    rename ζ (rename ξ t) = rename (ζ ∘ ξ) t := by
  induction t with
  | var n => intros; rfl
  | lam t ih => intro ζ ξ; simp only [rename, ih, liftRen_comp]
  | app t u iht ihu => intro ζ ξ; simp only [rename, iht, ihu]

theorem up_comp_ren (σ : Nat → Term) (ξ : Nat → Nat) : up (σ ∘ ξ) = up σ ∘ liftRen ξ := by
  funext n; cases n <;> rfl

theorem subst_rename (t : Term) : ∀ (σ : Nat → Term) (ξ : Nat → Nat),
    subst σ (rename ξ t) = subst (σ ∘ ξ) t := by
  induction t with
  | var n => intros; rfl
  | lam t ih => intro σ ξ; simp only [rename, subst, ih, up_comp_ren]
  | app t u iht ihu => intro σ ξ; simp only [rename, subst, iht, ihu]

theorem up_ren_comp (ξ : Nat → Nat) (σ : Nat → Term) :
    up (rename ξ ∘ σ) = rename (liftRen ξ) ∘ up σ := by
  funext n
  cases n with
  | zero => rfl
  | succ n => simp only [up, Function.comp, rename_rename]; rfl

theorem rename_subst (t : Term) : ∀ (ξ : Nat → Nat) (σ : Nat → Term),
    rename ξ (subst σ t) = subst (rename ξ ∘ σ) t := by
  induction t with
  | var n => intros; rfl
  | lam t ih => intro ξ σ; simp only [rename, subst, ih, up_ren_comp]
  | app t u iht ihu => intro ξ σ; simp only [rename, subst, iht, ihu]

theorem up_comp (τ σ : Nat → Term) : up (subst τ ∘ σ) = subst (up τ) ∘ up σ := by
  funext n
  cases n with
  | zero => rfl
  | succ n => simp only [up, Function.comp, rename_subst, subst_rename]; rfl

/-- 代入の合成。代入補題はここから出る。 -/
theorem subst_subst (t : Term) : ∀ (τ σ : Nat → Term),
    subst τ (subst σ t) = subst (subst τ ∘ σ) t := by
  induction t with
  | var n => intros; rfl
  | lam t ih => intro τ σ; simp only [subst, ih, up_comp]
  | app t u iht ihu => intro τ σ; simp only [subst, iht, ihu]

theorem up_var : up var = var := by
  funext n; cases n <;> rfl

theorem subst_var (t : Term) : subst var t = t := by
  induction t with
  | var n => rfl
  | lam t ih => simp only [subst, up_var, ih]
  | app t u iht ihu => simp only [subst, iht, ihu]

/-! ### 代入補題 -/

/-- 代入は β の右辺と交換する。 -/
theorem subst_inst (σ : Nat → Term) (t s : Term) :
    subst σ (inst t s) = inst (subst (up σ) t) (subst σ s) := by
  simp only [inst, subst_subst]
  congr 1
  funext n
  cases n with
  | zero => rfl
  | succ n =>
    simp only [Function.comp, scons, up, subst, subst_rename]
    exact (subst_var (σ n)).symm

theorem rename_inst (ξ : Nat → Nat) (t s : Term) :
    rename ξ (inst t s) = inst (rename (liftRen ξ) t) (rename ξ s) := by
  simp only [inst, rename_subst, subst_rename]
  congr 1
  funext n; cases n <;> rfl

/-- 代入補題：`t[s][u] = t[u][s[u]]`（左の `[u]` は 1 段内側で行う）。 -/
theorem substitution_lemma (t s u : Term) :
    inst (inst t s) u = inst (subst (up (scons u var)) t) (inst s u) :=
  subst_inst (scons u var) t s

/-! ### TAPL 6 章の定義との一致 -/

/-- TAPL 定義 6.2.1：c 以上の変数に d を足す。 -/
def shift (d : Nat) : Nat → Term → Term
  | c, var k => if k < c then var k else var (k + d)
  | c, lam t => lam (shift d (c + 1) t)
  | c, app t u => app (shift d c t) (shift d c u)

/-- `shift` の d = -1 の場合。 -/
def unshift : Nat → Term → Term
  | c, var k => if k < c then var k else var (k - 1)
  | c, lam t => lam (unshift (c + 1) t)
  | c, app t u => app (unshift c t) (unshift c u)

/-- TAPL 定義 6.2.4：`[j ↦ s]t`。 -/
def substAt : Nat → Term → Term → Term
  | j, s, var k => if k = j then s else var k
  | j, s, lam t => lam (substAt (j + 1) (shift 1 0 s) t)
  | j, s, app t u => app (substAt j s t) (substAt j s u)

theorem shift_eq (t : Term) : ∀ c,
    shift 1 c t = rename (fun k => if k < c then k else k + 1) t := by
  induction t with
  | var k => intro c; simp only [shift, rename]; split <;> rfl
  | lam t ih =>
    intro c
    simp only [shift, rename, ih]
    congr 2; funext k
    cases k with
    | zero => simp [liftRen]
    | succ k => simp only [liftRen, Nat.add_lt_add_iff_right]; split <;> rfl
  | app t u iht ihu => intro c; simp only [shift, rename, iht, ihu]

theorem shift_zero (t : Term) : shift 1 0 t = rename Nat.succ t := by
  rw [shift_eq]; congr 1

theorem unshift_shift (t : Term) : ∀ c, unshift c (shift 1 c t) = t := by
  induction t with
  | var k =>
    intro c
    by_cases h : k < c
    · simp [shift, unshift, h]
    · have h' : ¬ k + 1 < c := by omega
      simp [shift, unshift, h, h']
  | lam t ih => intro c; simp only [shift, unshift, ih]
  | app t u iht ihu => intro c; simp only [shift, unshift, iht, ihu]

theorem shift_shift (s : Term) (j : Nat) :
    shift 1 0 (shift 1 j s) = shift 1 (j + 1) (shift 1 0 s) := by
  simp only [shift_eq, rename_rename]
  congr 1; funext k
  simp only [Function.comp, Nat.not_lt_zero, if_false, Nat.add_lt_add_iff_right]
  split <;> rfl

/-- j 番を `s` に置き換え、それより上を 1 つ詰める同時代入。 -/
def at_ (j : Nat) (s : Term) (k : Nat) : Term :=
  if k < j then var k else if k = j then s else var (k - 1)

theorem up_at (j : Nat) (s : Term) : up (at_ j s) = at_ (j + 1) (shift 1 0 s) := by
  funext k
  cases k with
  | zero => simp [up, at_]
  | succ k =>
    simp only [up, at_, Nat.add_lt_add_iff_right, Nat.add_right_cancel_iff, shift_zero]
    split
    · rfl
    · split
      · rfl
      · simp only [rename]; congr 1; omega

/-- `lam` の下では j が増えるので、任意の深さ j について示す。 -/
theorem unshift_substAt (t : Term) : ∀ j s,
    unshift j (substAt j (shift 1 j s) t) = subst (at_ j s) t := by
  induction t with
  | var k =>
    intro j s
    by_cases h : k = j
    · subst h; simp [substAt, at_, unshift_shift, Lambda.subst]
    · by_cases h' : k < j <;> simp [substAt, unshift, Lambda.subst, at_, h, h']
  | lam t ih => intro j s; simp only [substAt, unshift, Lambda.subst, shift_shift, ih, up_at]
  | app t u iht ihu => intro j s; simp only [substAt, unshift, Lambda.subst, iht, ihu]

/-- TAPL の β簡約 `↑⁻¹([0 ↦ ↑¹s]t)` は `t[s]` と同じ項である。 -/
theorem tapl_beta (t s : Term) : unshift 0 (substAt 0 (shift 1 0 s) t) = inst t s := by
  rw [unshift_substAt, inst]
  congr 1; funext k
  cases k <;> simp [at_, scons]

end Fisher.Lambda
