/-
  TAPL 演習 3.5.16：行き詰まりを、`wrong` という項への評価として書き直す。
  本：doc/tapl/03-arith.md §6。
-/
import Fisher.Tapl.Arith

namespace Fisher.Arith

/-- 実行時エラー `wrong` を足した項。 -/
inductive WTerm where
  | wrong
  | tru
  | fls
  | ite (a b c : WTerm)
  | zero
  | succ (t : WTerm)
  | pred (t : WTerm)
  | iszero (t : WTerm)

/-- もとの項は、`wrong` を含まない項としてそのまま入る。 -/
def Term.embed : Term → WTerm
  | .tru => .tru
  | .fls => .fls
  | .ite a b c => .ite a.embed b.embed c.embed
  | .zero => .zero
  | .succ t => .succ t.embed
  | .pred t => .pred t.embed
  | .iszero t => .iszero t.embed

open WTerm

inductive WNV : WTerm → Prop where
  | zero : WNV zero
  | succ {n : WTerm} : WNV n → WNV (succ n)

/-- 数が要るところに来てはいけないもの。 -/
inductive BadNat : WTerm → Prop where
  | wrong : BadNat wrong
  | tru : BadNat tru
  | fls : BadNat fls

/-- ブール値が要るところに来てはいけないもの。 -/
inductive BadBool : WTerm → Prop where
  | wrong : BadBool wrong
  | nv {n : WTerm} : WNV n → BadBool n

inductive WStep : WTerm → WTerm → Prop where
  | iteTrue (b c : WTerm) : WStep (ite tru b c) b
  | iteFalse (b c : WTerm) : WStep (ite fls b c) c
  | predZero : WStep (pred zero) zero
  | predSucc {n : WTerm} : WNV n → WStep (pred (succ n)) n
  | iszeroZero : WStep (iszero zero) tru
  | iszeroSucc {n : WTerm} : WNV n → WStep (iszero (succ n)) fls
  | ite {a a' : WTerm} (b c : WTerm) : WStep a a' → WStep (ite a b c) (ite a' b c)
  | succ {t t' : WTerm} : WStep t t' → WStep (succ t) (succ t')
  | pred {t t' : WTerm} : WStep t t' → WStep (pred t) (pred t')
  | iszero {t t' : WTerm} : WStep t t' → WStep (iszero t) (iszero t')
  | iteWrong {a : WTerm} (b c : WTerm) : BadBool a → WStep (ite a b c) wrong
  | succWrong {t : WTerm} : BadNat t → WStep (succ t) wrong
  | predWrong {t : WTerm} : BadNat t → WStep (pred t) wrong
  | iszeroWrong {t : WTerm} : BadNat t → WStep (iszero t) wrong

theorem BadNat.normal {t u : WTerm} (h : BadNat t) : ¬ WStep t u := by
  intro s; cases h <;> cases s

theorem WNV.not_bad {n : WTerm} (h : WNV n) : ¬ BadNat n := by
  intro b; cases h <;> cases b

theorem WNV.normal {n : WTerm} (h : WNV n) : ∀ {u}, ¬ WStep n u := by
  induction h with
  | zero => intro u s; cases s
  | succ n ih =>
    intro u s
    cases s with
    | succ s => exact ih s
    | succWrong b => exact n.not_bad b

theorem BadBool.normal {t u : WTerm} (h : BadBool t) : ¬ WStep t u := by
  cases h with
  | wrong => intro s; cases s
  | nv n => exact n.normal

/-- `wrong` を足しても決定的なままである。 -/
theorem WStep.deterministic {t u v : WTerm} (h : WStep t u) (k : WStep t v) : u = v := by
  induction h generalizing v with
  | iteTrue => cases k with
    | iteTrue => rfl
    | ite _ _ s => cases s
    | iteWrong _ _ b => cases b with | nv n => cases n
  | iteFalse => cases k with
    | iteFalse => rfl
    | ite _ _ s => cases s
    | iteWrong _ _ b => cases b with | nv n => cases n
  | predZero => cases k with
    | predZero => rfl
    | pred s => cases s
    | predWrong b => cases b
  | predSucc n => cases k with
    | predSucc => rfl
    | pred s => exact absurd s n.succ.normal
    | predWrong b => cases b
  | iszeroZero => cases k with
    | iszeroZero => rfl
    | iszero s => cases s
    | iszeroWrong b => cases b
  | iszeroSucc n => cases k with
    | iszeroSucc => rfl
    | iszero s => exact absurd s n.succ.normal
    | iszeroWrong b => cases b
  | ite _ _ s ih => cases k with
    | iteTrue => cases s
    | iteFalse => cases s
    | ite _ _ s' => rw [ih s']
    | iteWrong _ _ b => exact absurd s b.normal
  | succ s ih => cases k with
    | succ s' => rw [ih s']
    | succWrong b => exact absurd s b.normal
  | pred s ih => cases k with
    | predZero => cases s
    | predSucc n => exact absurd s n.succ.normal
    | pred s' => rw [ih s']
    | predWrong b => exact absurd s b.normal
  | iszero s ih => cases k with
    | iszeroZero => cases s
    | iszeroSucc n => exact absurd s n.succ.normal
    | iszero s' => rw [ih s']
    | iszeroWrong b => exact absurd s b.normal
  | iteWrong _ _ b => cases k with
    | iteTrue => cases b with | nv n => cases n
    | iteFalse => cases b with | nv n => cases n
    | ite _ _ s => exact absurd s b.normal
    | iteWrong => rfl
  | succWrong b => cases k with
    | succ s => exact absurd s b.normal
    | succWrong => rfl
  | predWrong b => cases k with
    | predZero => cases b
    | predSucc => cases b
    | pred s => exact absurd s b.normal
    | predWrong => rfl
  | iszeroWrong b => cases k with
    | iszeroZero => cases b
    | iszeroSucc => cases b
    | iszero s => exact absurd s b.normal
    | iszeroWrong => rfl

/-! ### 2 つの書き方の一致 -/

theorem NV.embed {n : Term} (h : NV n) : WNV n.embed := by
  induction h with
  | zero => exact .zero
  | succ _ ih => exact .succ ih

theorem Step.embed {t u : Term} (h : Step t u) : WStep t.embed u.embed := by
  induction h with
  | iteTrue => exact .iteTrue _ _
  | iteFalse => exact .iteFalse _ _
  | predZero => exact .predZero
  | predSucc n => exact .predSucc n.embed
  | iszeroZero => exact .iszeroZero
  | iszeroSucc n => exact .iszeroSucc n.embed
  | ite _ _ _ ih => exact .ite _ _ ih
  | succ _ ih => exact .succ ih
  | pred _ ih => exact .pred ih
  | iszero _ ih => exact .iszero ih

theorem Steps.embed {t u : Term} (h : Steps t u) : Star WStep t.embed u.embed :=
  Star.map (S := WStep) (f := Term.embed) (fun _ _ => Step.embed) h

/-- 進めない項は、値か、`wrong` に着くかのどちらかである。 -/
theorem Normal.value_or_wrong (t : Term) (h : Normal t) :
    Value t ∨ Star WStep t.embed wrong := by
  -- 部分項が wrong に着けば、それを囲む項も wrong に着く
  have lift {f : WTerm → WTerm} (cong : ∀ a b, WStep a b → WStep (f a) (f b))
      (bad : WStep (f wrong) wrong) {a : WTerm} (h : Star WStep a wrong) :
      Star WStep (f a) wrong :=
    (Star.map (S := WStep) cong h).trans (.one bad)
  induction t with
  | tru => exact .inl .tru
  | fls => exact .inl .fls
  | zero => exact .inl (.nv .zero)
  | ite a b c ih _ _ =>
    right
    rcases ih (fun u s => h _ (.ite b c s)) with v | w
    · cases v with
      | tru => exact absurd (.iteTrue b c) (h _)
      | fls => exact absurd (.iteFalse b c) (h _)
      | nv n => exact .one (.iteWrong _ _ (.nv n.embed))
    · exact lift (f := (WTerm.ite · b.embed c.embed)) (fun _ _ => .ite _ _)
        (.iteWrong _ _ .wrong) w
  | succ t ih =>
    rcases ih (fun u s => h _ (.succ s)) with v | w
    · cases v with
      | tru => exact .inr (.one (.succWrong .tru))
      | fls => exact .inr (.one (.succWrong .fls))
      | nv n => exact .inl (.nv n.succ)
    · exact .inr (lift (fun _ _ => .succ) (.succWrong .wrong) w)
  | pred t ih =>
    right
    rcases ih (fun u s => h _ (.pred s)) with v | w
    · cases v with
      | tru => exact .one (.predWrong .tru)
      | fls => exact .one (.predWrong .fls)
      | nv n => cases n with
        | zero => exact absurd .predZero (h _)
        | succ n => exact absurd (.predSucc n) (h _)
    · exact lift (fun _ _ => .pred) (.predWrong .wrong) w
  | iszero t ih =>
    right
    rcases ih (fun u s => h _ (.iszero s)) with v | w
    · cases v with
      | tru => exact .one (.iszeroWrong .tru)
      | fls => exact .one (.iszeroWrong .fls)
      | nv n => cases n with
        | zero => exact absurd .iszeroZero (h _)
        | succ n => exact absurd (.iszeroSucc n) (h _)
    · exact lift (fun _ _ => .iszero) (.iszeroWrong .wrong) w

/-- 値から wrong へは行けない。 -/
theorem Value.not_wrong {v : Term} (h : Value v) : ¬ Star WStep v.embed wrong := by
  intro s
  cases h with
  | tru => cases s with | head s _ => cases s
  | fls => cases s with | head s _ => cases s
  | nv n =>
    have hn := n.embed
    generalize v.embed = w at s hn
    cases s with
    | refl => cases hn
    | head s _ => exact hn.normal s

theorem wrong_of_steps {t u : WTerm} (h : Star WStep t u) (k : Star WStep t wrong) :
    Star WStep u wrong := by
  induction h with
  | refl => exact k
  | head s _ ih =>
    cases k with
    | refl => cases s
    | head s' k => cases s.deterministic s'; exact ih k

/-- 演習 3.5.16：評価が行き詰まることと、`wrong` に着くことは同じである。 -/
theorem stuck_iff_wrong (t : Term) :
    (∃ u, Steps t u ∧ Stuck u) ↔ Star WStep t.embed wrong := by
  constructor
  · intro ⟨u, h, n, nv⟩
    exact h.embed.trans ((Normal.value_or_wrong u n).resolve_left nv)
  · intro k
    obtain ⟨u, h, n⟩ := terminates t
    exact ⟨u, h, n, fun v => v.not_wrong (wrong_of_steps h.embed k)⟩

end Fisher.Arith
