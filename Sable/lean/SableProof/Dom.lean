/-
  Dom：支配木の検査器と、その健全性（木の祖先は CFG の意味での支配者）。
  本：doc/11-lean.md §4。主な定理は `dom_sound`。
-/
import SableProof.Mach

namespace Sable

/-- 連想リストの最初の一致。 -/
def findVal {β : Type} : List (Nat × β) → Nat → Option β
  | [], _ => none
  | (k, v) :: rest, t => if k = t then some v else findVal rest t

/-- 支配木の証明書：入口、各ブロックの後継、各ブロックの直接支配者。 -/
structure DomCert where
  entry : Nat
  succ : List (Nat × List Nat)
  idom : List (Nat × Nat)
  deriving Repr

namespace DomCert

/-- ブロック `u` の後継。 -/
def succOf (d : DomCert) (u : Nat) : List Nat := (findVal d.succ u).getD []
/-- ブロック `v` の直接支配者。 -/
def idomOf (d : DomCert) (v : Nat) : Option Nat := findVal d.idom v
/-- 全てのブロック。 -/
def blocks (d : DomCert) : List Nat := d.succ.map (·.1)

/-- `v` から idom を（燃料の分だけ）辿った列。`v` 自身を含む。 -/
def chain (d : DomCert) (v : Nat) : Nat → List Nat
  | 0 => [v]
  | n + 1 => v :: (match d.idomOf v with
      | some w => d.chain w n
      | none => [])

/-- idom を辿る燃料（木の高さの上限）。 -/
def fuel (d : DomCert) : Nat := d.idom.length + 1

end DomCert

open DomCert

/-- CFG の道。`l` は逆順（先頭が現在地、末尾が入口）。 -/
inductive Path (d : DomCert) : List Nat → Nat → Prop where
  | start : Path d [d.entry] d.entry
  | edge {l : List Nat} {u v : Nat} : Path d l u → v ∈ d.succOf u → Path d (v :: l) v

/-- 木の上の祖先（自分自身を含む）。 -/
inductive Anc (d : DomCert) : Nat → Nat → Prop where
  | refl (a : Nat) : Anc d a a
  | step {a v w : Nat} : d.idomOf v = some w → Anc d a w → Anc d a v

/-- `a` は `v` を支配する：入口から `v` への全ての道が `a` を通る。 -/
def Dominates (d : DomCert) (a v : Nat) : Prop := ∀ l, Path d l v → a ∈ l

/-- 支配木の検査の一覧（名前と結果）。 -/
def domChecks (d : DomCert) : List (String × Bool) :=
  [ ("entry has an idom", (d.idomOf d.entry).isNone),
    ("some block's idom chain does not reach entry",
      d.blocks.all fun v => decide (d.entry ∈ d.chain v d.fuel)),
    ("edge (u,v) where idom(v) is not an ancestor of u",
      d.blocks.all fun u => (d.succOf u).all fun v =>
        decide (v = d.entry) ||
          (match d.idomOf v with
           | some w => decide (w ∈ d.chain u d.fuel)
           | none => false)) ]

/-- 支配木の検査器：`domChecks` が全て通るか。定理 `dom_sound` の前提。 -/
def checkDom (d : DomCert) : Bool := (domChecks d).all (·.2)

/-! 補題 -/

theorem chain_anc {d : DomCert} : ∀ (n : Nat) {v a : Nat}, a ∈ d.chain v n → Anc d a v
  | 0, v, a, h => by simp [DomCert.chain] at h; subst h; exact .refl _
  | n + 1, v, a, h => by
    simp only [DomCert.chain, List.mem_cons] at h
    rcases h with h | h
    · subst h; exact .refl _
    · cases hw : d.idomOf v with
      | none => rw [hw] at h; cases h
      | some w => rw [hw] at h; exact .step hw (chain_anc n h)

theorem anc_trans {d : DomCert} {a w u : Nat} (h1 : Anc d a w) (h2 : Anc d w u) : Anc d a u := by
  induction h2 with
  | refl => exact h1
  | step hv _ ih => exact .step hv ih

theorem findVal_some_mem {β : Type} : ∀ {l : List (Nat × β)} {k : Nat} {v : β},
    findVal l k = some v → (k, v) ∈ l
  | [], _, _, h => by simp [findVal] at h
  | (k', v') :: rest, k, v, h => by
    simp only [findVal] at h
    split at h
    · cases h; subst_vars; simp
    · exact List.mem_cons_of_mem _ (findVal_some_mem h)

theorem mem_blocks_of_succ {d : DomCert} {u v : Nat} (h : v ∈ d.succOf u) : u ∈ d.blocks := by
  unfold DomCert.succOf at h
  cases hf : findVal d.succ u with
  | none => rw [hf] at h; cases h
  | some vs =>
    have := findVal_some_mem hf
    simp only [DomCert.blocks, List.mem_map]
    exact ⟨_, this, rfl⟩

/-! 主定理 -/

/-- 支配木の検査器が受理すれば、木の祖先（自分自身を含む）は支配者である。 -/
theorem dom_sound {d : DomCert} (hc : checkDom d = true) {a v : Nat} (ha : Anc d a v) :
    Dominates d a v := by
  have hall : ∀ q ∈ domChecks d, q.2 = true := by
    unfold checkDom at hc; simpa [List.all_eq_true] using hc
  have hroot : d.idomOf d.entry = none := by
    have := hall ("entry has an idom", _) (by simp [domChecks]; rfl)
    simpa using this
  have hedge := hall ("edge (u,v) where idom(v) is not an ancestor of u", _)
    (by simp [domChecks]; rfl)
  simp only [List.all_eq_true, Bool.or_eq_true, decide_eq_true_eq] at hedge
  intro l hp
  induction hp generalizing a with
  | start =>
    cases ha with
    | refl => simp
    | step hv _ => rw [hroot] at hv; cases hv
  | @edge l u v hp hv ih =>
    cases ha with
    | refl => simp
    | step hw haw =>
      apply List.mem_cons_of_mem
      apply ih
      rcases hedge u (mem_blocks_of_succ hv) v hv with h | h
      · subst h; rw [hroot] at hw; cases hw
      · rw [hw] at h
        simp only [decide_eq_true_eq] at h
        exact anc_trans haw (chain_anc _ h)

end Sable
