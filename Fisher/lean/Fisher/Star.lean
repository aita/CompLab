/-
  1 歩の関係から、0 歩以上の関係を作る。どの言語でも使う。
-/
namespace Fisher

/-- 反射推移閉包。 -/
inductive Star {α : Type} (R : α → α → Prop) : α → α → Prop where
  | refl (t : α) : Star R t t
  | head {t u v : α} : R t u → Star R u v → Star R t v

theorem Star.one {α : Type} {R : α → α → Prop} {t u : α} (h : R t u) : Star R t u := .head h (.refl u)

theorem Star.trans {α : Type} {R : α → α → Prop} {t u v : α} (h : Star R t u) (k : Star R u v) : Star R t v := by
  induction h with
  | refl => exact k
  | head r _ ih => exact .head r (ih k)

theorem Star.map {α β : Type} {R : α → α → Prop} {S : β → β → Prop} {f : α → β}
    (hf : ∀ a b, R a b → S (f a) (f b))
    {t u : α} (h : Star R t u) : Star S (f t) (f u) := by
  induction h with
  | refl => exact .refl _
  | head r _ ih => exact .head (hf _ _ r) ih

end Fisher
