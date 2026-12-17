/-
  Liveness：後継の計算と、生存集合が後不動点であることの検査。
  本：doc/11-lean.md §3（Appel 10.1 の方程式の後不動点）。
  後継は証明書からではなく、検査器が命令列から自分で作る。
-/
import SableProof.Mach

namespace Sable

/-- 命令 `i` の後継。`jumps` を持つ一般命令はラベルの位置、それ以外は次の命令（末尾を越えない）。 -/
def succs (p : Prog) (i : Nat) : List Nat :=
  match p[i]? with
  | some (.oper _ _ _ (some ls)) => ls.filterMap (labelPos p)
  | some _ => if i + 1 < p.length then [i + 1] else []
  | none => []

def liveOutAt (lo : List (List Temp)) (i : Nat) : List Temp := lo.getD i []

/-- `live_in(i) = uses(i) ∪ (live_out(i) − defs(i))`。範囲外は空。 -/
def liveIn (p : Prog) (lo : List (List Temp)) (i : Nat) : List Temp :=
  match p[i]? with
  | some ins => ins.uses ++ (liveOutAt lo i).filter (fun x => !decide (x ∈ ins.defs))
  | none => []

/-- 後不動点の検査：全ての後継 `j` について `live_in(j) ⊆ live_out(i)`。 -/
def checkLive (p : Prog) (lo : List (List Temp)) : Bool :=
  (List.range p.length).all fun i =>
    (succs p i).all fun j => (liveIn p lo j).all fun x => decide (x ∈ liveOutAt lo i)

/-- ジャンプ先のラベルが全て定義されていること（意味論上は不要だが、証明書の健全性として見る）。 -/
def checkLabels (p : Prog) : Bool :=
  p.all fun ins => match ins with
    | .oper _ _ _ (some ls) => ls.all fun l => (labelPos p l).isSome
    | _ => true

/-! 補題 -/

theorem checkLive_spec {p : Prog} {lo : List (List Temp)} (h : checkLive p lo = true)
    {i j : Nat} (hi : i < p.length) (hj : j ∈ succs p i) {x : Temp} (hx : x ∈ liveIn p lo j) :
    x ∈ liveOutAt lo i := by
  unfold checkLive at h
  simp only [List.all_eq_true, List.mem_range, decide_eq_true_eq] at h
  exact h i hi j hj x hx

theorem liveIn_uses {p : Prog} {lo} {i : Nat} {ins : Instr} (h : p[i]? = some ins)
    {x : Temp} (hx : x ∈ ins.uses) : x ∈ liveIn p lo i := by
  simp [liveIn, h, hx]

theorem liveIn_out {p : Prog} {lo} {i : Nat} {ins : Instr} (h : p[i]? = some ins)
    {x : Temp} (hx : x ∈ liveOutAt lo i) (hd : x ∉ ins.defs) : x ∈ liveIn p lo i := by
  simp [liveIn, h, hx, hd]

theorem liveIn_none {p : Prog} {lo} {i : Nat} (h : p[i]? = none) : liveIn p lo i = [] := by
  simp [liveIn, h]

/-- 落下の後継：`i+1` は後継か、プログラムの外（そこでは live_in は空）。 -/
theorem succ_next {p : Prog} {i : Nat} {ins : Instr} (h : p[i]? = some ins)
    (hk : ∀ a ds us ls, ins ≠ .oper a ds us (some ls)) :
    i + 1 ∈ succs p i ∨ p[i + 1]? = none := by
  by_cases hlt : i + 1 < p.length
  · left
    unfold succs
    rw [h]
    split
    · rename_i a ds us ls heq
      cases heq; exact absurd rfl (hk _ _ _ _)
    · simp [hlt]
    · simp_all
  · right; simp; omega

theorem succ_jump {p : Prog} {i : Nat} {a ds us ls} (h : p[i]? = some (.oper a ds us (some ls)))
    {l : String} (hl : l ∈ ls) {j : Nat} (hj : labelPos p l = some j) : j ∈ succs p i := by
  unfold succs; rw [h]
  simp only [List.mem_filterMap]
  exact ⟨l, hl, hj⟩

end Sable
