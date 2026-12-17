/-
  SSA：厳格 SSA の検査器。支配は Dom の検査器と定理を再利用する。
  本：doc/04-ssa.md §6、doc/11-lean.md §5。主な定理は `ssa_single_def`・`ssa_use_dominated`・`ssa_phi_dominated`。
-/
import SableProof.Dom

namespace Sable

structure SInstr where
  defs : List Temp
  uses : List Temp
  deriving Repr, Inhabited

structure Phi where
  dst : Temp
  args : List (Nat × Temp)   -- [前任, temp]
  deriving Repr

structure SBlock where
  id : Nat
  phis : List Phi
  body : List SInstr
  termUses : List Temp
  termSucc : List Nat
  deriving Repr

structure SSACert where
  entry : Nat
  params : List Temp
  blocks : List SBlock
  idom : List (Nat × Nat)
  deriving Repr

namespace SSACert

def toDom (c : SSACert) : DomCert :=
  { entry := c.entry, succ := c.blocks.map (fun b => (b.id, b.termSucc)), idom := c.idom }

end SSACert

open SSACert DomCert

def blockDefs (b : SBlock) : List Temp := b.phis.map (·.dst) ++ b.body.flatMap (·.defs)

/-- 全ての定義（パラメータは入口の定義）。 -/
def allDefs (c : SSACert) : List Temp := c.params ++ c.blocks.flatMap blockDefs

def findBlock : List SBlock → Nat → Option SBlock
  | [], _ => none
  | b :: bs, w => if b.id = w then some b else findBlock bs w

def definesIn (c : SSACert) (w : Nat) (u : Temp) : Bool :=
  match findBlock c.blocks w with
  | some b => decide (u ∈ blockDefs b)
  | none => false

/-- 厳格な支配者の候補：idom(v) から上の鎖。 -/
def strictAncs (c : SSACert) (v : Nat) : List Nat :=
  match c.toDom.idomOf v with
  | some w => c.toDom.chain w c.toDom.fuel
  | none => []

/-- ブロック内で位置 `i`（本体の添字。`body.length` は終端）より前の定義。φ を含む。 -/
def defsBefore (b : SBlock) (i : Nat) : List Temp :=
  b.phis.map (·.dst) ++ (b.body.take i).flatMap (·.defs)

/-- 位置 `i` の使用。`i = body.length` は終端。 -/
def usesAt (b : SBlock) (i : Nat) : List Temp :=
  match b.body[i]? with
  | some ins => ins.uses
  | none => if i = b.body.length then b.termUses else []

def availAt (c : SSACert) (b : SBlock) (i : Nat) (u : Temp) : Bool :=
  decide (u ∈ c.params) || decide (u ∈ defsBefore b i) ||
    (strictAncs c b.id).any (fun w => decide (w ≠ b.id) && definesIn c w u)

def availOut (c : SSACert) (p : Nat) (t : Temp) : Bool :=
  decide (t ∈ c.params) || (c.toDom.chain p c.toDom.fuel).any (fun w => definesIn c w t)

def ssaChecks (c : SSACert) : List (String × Bool) :=
  [ ("duplicate block id", decide ((c.blocks.map (·.id)).Nodup)),
    ("dominator tree rejected", checkDom c.toDom),
    ("some temp is defined more than once", decide (allDefs c).Nodup),
    ("use not dominated by its definition",
      c.blocks.all fun b => (List.range (b.body.length + 1)).all fun i =>
        (usesAt b i).all fun u => availAt c b i u),
    ("phi argument not available at the end of its predecessor",
      c.blocks.all fun b => b.phis.all fun φ => φ.args.all fun (p, t) =>
        decide (b.id ∈ c.toDom.succOf p) && availOut c p t),
    ("phi has duplicate predecessor",
      c.blocks.all fun b => b.phis.all fun φ => decide (φ.args.map (·.1)).Nodup) ]

def checkSSA (c : SSACert) : Bool := (ssaChecks c).all (·.2)

/-! 補題 -/

theorem findBlock_some {bs : List SBlock} {w : Nat} {b : SBlock} (h : findBlock bs w = some b) :
    b ∈ bs ∧ b.id = w := by
  induction bs with
  | nil => simp [findBlock] at h
  | cons b' bs ih =>
    simp only [findBlock] at h
    split at h
    · cases h; simp_all
    · have := ih h; exact ⟨List.mem_cons_of_mem _ this.1, this.2⟩

theorem definesIn_spec {c : SSACert} {w : Nat} {u : Temp} (h : definesIn c w u = true) :
    ∃ b' ∈ c.blocks, b'.id = w ∧ u ∈ blockDefs b' := by
  unfold definesIn at h
  split at h
  · rename_i b hb
    obtain ⟨h1, h2⟩ := findBlock_some hb
    exact ⟨b, h1, h2, by simpa using h⟩
  · cases h

theorem strictAncs_anc {c : SSACert} {v w : Nat} (h : w ∈ strictAncs c v) : Anc c.toDom w v := by
  unfold strictAncs at h
  split at h
  · rename_i w0 hw0; exact .step hw0 (chain_anc _ h)
  · cases h

theorem usesAt_range {b : SBlock} {i : Nat} {u : Temp} (h : u ∈ usesAt b i) :
    i < b.body.length + 1 := by
  unfold usesAt at h
  split at h
  · rename_i ins hi; have := (List.getElem?_eq_some_iff.1 hi).1; omega
  · split at h
    · omega
    · cases h

theorem ssa_checks_all {c : SSACert} (h : checkSSA c = true) : ∀ q ∈ ssaChecks c, q.2 = true := by
  unfold checkSSA at h; simpa [List.all_eq_true] using h

/-! 主定理 -/

/-- (1) 定義は一意：パラメータ・φ・本体の定義を並べた列に重複がない。 -/
theorem ssa_single_def {c : SSACert} (h : checkSSA c = true) : (allDefs c).Nodup := by
  have := ssa_checks_all h ("some temp is defined more than once", _) (by simp [ssaChecks]; rfl)
  simpa using this

/-- 支配木の検査も通っている。 -/
theorem ssa_dom {c : SSACert} (h : checkSSA c = true) : checkDom c.toDom = true :=
  ssa_checks_all h ("dominator tree rejected", checkDom c.toDom) (by unfold ssaChecks; simp)

/-- (2) 本体と終端の使用は、パラメータか、同じブロックのより前の定義（φ を含む）か、
    別のブロック `b'` の定義で、`b'` は（CFG の意味で）`b` を支配する。 -/
theorem ssa_use_dominated {c : SSACert} (h : checkSSA c = true) {b : SBlock} (hb : b ∈ c.blocks)
    {i : Nat} {u : Temp} (hu : u ∈ usesAt b i) :
    u ∈ c.params ∨ u ∈ defsBefore b i ∨
      ∃ b' ∈ c.blocks, u ∈ blockDefs b' ∧ b'.id ≠ b.id ∧ Dominates c.toDom b'.id b.id := by
  have hc := ssa_checks_all h ("use not dominated by its definition", _) (by simp [ssaChecks]; rfl)
  simp only [List.all_eq_true, List.mem_range] at hc
  have := hc b hb i (usesAt_range hu) u hu
  simp only [availAt, Bool.or_eq_true, decide_eq_true_eq, List.any_eq_true, Bool.and_eq_true] at this
  rcases this with (h1 | h1) | ⟨w, hw, hne, hdef⟩
  · exact Or.inl h1
  · exact Or.inr (Or.inl h1)
  · right; right
    obtain ⟨b', hb', hid, hu'⟩ := definesIn_spec hdef
    subst hid
    exact ⟨b', hb', hu', hne, dom_sound (ssa_dom h) (strictAncs_anc hw)⟩

/-- (3) φ の引数 `[p, t]`：`p` は CFG の前任で、`t` はパラメータか、`p` を支配するブロック（`p` 自身を含む）の定義。 -/
theorem ssa_phi_dominated {c : SSACert} (h : checkSSA c = true) {b : SBlock} (hb : b ∈ c.blocks)
    {φ : Phi} (hφ : φ ∈ b.phis) {p : Nat} {t : Temp} (ha : (p, t) ∈ φ.args) :
    b.id ∈ c.toDom.succOf p ∧
      (t ∈ c.params ∨ ∃ b' ∈ c.blocks, t ∈ blockDefs b' ∧ Dominates c.toDom b'.id p) := by
  have hc := ssa_checks_all h ("phi argument not available at the end of its predecessor", _)
    (by simp [ssaChecks]; rfl)
  simp only [List.all_eq_true] at hc
  have := hc b hb φ hφ (p, t) ha
  simp only [availOut, Bool.and_eq_true, Bool.or_eq_true, decide_eq_true_eq,
    List.any_eq_true] at this
  obtain ⟨hs, h2⟩ := this
  refine ⟨hs, ?_⟩
  rcases h2 with h2 | ⟨w, hw, hdef⟩
  · exact Or.inl h2
  · right
    obtain ⟨b', hb', hid, ht⟩ := definesIn_spec hdef
    subst hid
    exact ⟨b', hb', ht, dom_sound (ssa_dom h) (chain_anc _ hw)⟩

/-- (4) φ の前任は重複しない。 -/
theorem ssa_phi_preds_nodup {c : SSACert} (h : checkSSA c = true) {b : SBlock} (hb : b ∈ c.blocks)
    {φ : Phi} (hφ : φ ∈ b.phis) : (φ.args.map (·.1)).Nodup := by
  have hc := ssa_checks_all h ("phi has duplicate predecessor", _) (by simp [ssaChecks]; rfl)
  simp only [List.all_eq_true, decide_eq_true_eq] at hc
  exact hc b hb φ hφ

end Sable
