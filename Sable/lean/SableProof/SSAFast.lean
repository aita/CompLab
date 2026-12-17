/-
  SSAFast：厳格 SSA の検査の速い版 `checkSSAF` と、それが受理すれば仕様 `checkSSA` も受理すること。
  本：doc/11-lean.md §5、§8.1。主な定理は `checkSSAF_sound`。

  仕様の `ssaChecks` は、使用ごとに `defsBefore`（ブロックの先頭からその位置までの定義を作り直す）と
  `strictAncs`（idom を連想リストで引きながら木を登る）を計算し、重複の検査は `List.Nodup` を
  `decide` します。どれも大きな関数では 2 乗になります。速い版では
  * 重複の検査は HashSet で 1 回なめる（`nodupFast`）、
  * ブロックの本体は前から 1 回なめ、それまでの定義を HashSet に足していく（`blockUsesOk`）、
  * 別のブロックの定義は「temp → それを定義するブロック」の表で 1 つ候補を引き、
    そのブロックが本当にその temp を定義し、本当に厳格な祖先であることを確かめる
    （祖先の集合はブロックごとに 1 回だけ作る）、
  * idom・後継・ブロックの定義は HashMap で引く。
  候補を 1 つしか見ないので、速い版と仕様は一般には等しくありません（同じ temp を 2 つのブロックが
  定義していると、速い版だけが拒否することがある。ただしそのときは仕様の「定義は一意」の検査も
  落ちます）。示すのは `checkSSAF c = true → checkSSA c = true` で、SSA の定理はこれを通して
  速い版に当てはまります（`ssa_single_def_fast` など）。
-/
import SableProof.SSA
import SableProof.Fast

namespace Sable

open Std

/-! ## ブロックの本体を前から 1 回なめる -/

/-- 本体を前から見て、各使用が「その時点までの定義（`s`。φ を含む）」にあるか `ok` を満たすこと。
    最後に終端の使用も同じように見る。 -/
def blockUsesOk (ok : Temp → Bool) : HashSet Nat → List SInstr → List Temp → Bool
  | s, [], term => term.all fun u => s.contains u || ok u
  | s, ins :: rest, term =>
    ins.uses.all (fun u => s.contains u || ok u) && blockUsesOk ok (setOfGo s ins.defs) rest term

/-- `usesAt` の本体と終端を分けた形。 -/
def usesAtL (body : List SInstr) (term : List Temp) (i : Nat) : List Temp :=
  match body[i]? with
  | some ins => ins.uses
  | none => if i = body.length then term else []

theorem blockUsesOk_spec (ok : Temp → Bool) : ∀ (body : List SInstr) (term : List Temp)
    (s : HashSet Nat) (pre : List Temp), (∀ x, s.contains x = decide (x ∈ pre)) →
    blockUsesOk ok s body term = true →
    ∀ i u, u ∈ usesAtL body term i → u ∈ pre ++ (body.take i).flatMap (·.defs) ∨ ok u = true
  | [], term, s, pre, hs, h, i, u, hu => by
    simp only [blockUsesOk, List.all_eq_true, Bool.or_eq_true] at h
    simp only [usesAtL, List.getElem?_nil, List.length_nil] at hu
    split at hu
    · rcases h u hu with h1 | h1
      · left; rw [hs] at h1; simpa using h1
      · right; exact h1
    · cases hu
  | ins :: rest, term, s, pre, hs, h, i, u, hu => by
    simp only [blockUsesOk, Bool.and_eq_true, List.all_eq_true, Bool.or_eq_true] at h
    obtain ⟨h1, h2⟩ := h
    cases i with
    | zero =>
      simp only [usesAtL, List.getElem?_cons_zero] at hu
      rcases h1 u hu with h | h
      · left; rw [hs] at h; simpa using h
      · right; exact h
    | succ k =>
      have hs' : ∀ x, (setOfGo s ins.defs).contains x = decide (x ∈ pre ++ ins.defs) := by
        intro x; rw [setOfGo_contains, hs]; simp [List.mem_append]
      have hu' : u ∈ usesAtL rest term k := by
        simpa [usesAtL] using hu
      rcases blockUsesOk_spec ok rest term _ _ hs' h2 k u hu' with h | h
      · left; simpa [List.take_succ_cons, List.flatMap_cons, List.append_assoc] using h
      · right; exact h

/-! ## 表 -/

/-- ブロック番号 → そのブロックの定義の集合（最初の同じ番号のブロック。`findBlock` と同じ）。 -/
def blockDefsMap (c : SSACert) : HashMap Nat (HashSet Nat) :=
  firstMap (c.blocks.map fun b => (b.id, setOf (blockDefs b)))

/-- `definesIn` と同じ。 -/
def definesF (bm : HashMap Nat (HashSet Nat)) (w : Nat) (u : Temp) : Bool :=
  match bm[w]? with
  | some s => s.contains u
  | none => false

theorem findVal_map_findBlock {β : Type} (f : SBlock → β) :
    ∀ (bs : List SBlock) (w : Nat), findVal (bs.map fun b => (b.id, f b)) w = (findBlock bs w).map f
  | [], _ => rfl
  | b :: bs, w => by
    simp only [List.map_cons, findVal, findBlock]
    split <;> simp [findVal_map_findBlock f bs w]

theorem definesF_eq (c : SSACert) (w : Nat) (u : Temp) :
    definesF (blockDefsMap c) w u = definesIn c w u := by
  unfold definesF blockDefsMap definesIn
  rw [firstMap_get, findVal_map_findBlock]
  cases findBlock c.blocks w <;> simp [setOf_contains]

/-! ## 速い検査 -/

def ssaChecksF (c : SSACert) : List (String × Bool) :=
  let d := c.toDom
  let im := firstMap d.idom
  let sm := firstMap d.succ
  let fuel := d.fuel
  let bm := blockDefsMap c
  let ps := setOf c.params
  -- temp → それを定義するブロック（候補）
  let defBlk : HashMap Nat Nat :=
    firstMap (c.blocks.flatMap fun b => (blockDefs b).map fun t => (t, b.id))
  [ ("duplicate block id", nodupFast (c.blocks.map (·.id))),
    ("dominator tree rejected", checkDom d),
    ("some temp is defined more than once", nodupFast (allDefs c)),
    ("use not dominated by its definition",
      c.blocks.all fun b =>
        let anc := setOf (match im[b.id]? with
          | some w => chainWith (fun v => im[v]?) w fuel
          | none => [])
        let ok : Temp → Bool := fun u => ps.contains u ||
          (match defBlk[u]? with
           | some w => decide (w ≠ b.id) && anc.contains w && definesF bm w u
           | none => false)
        blockUsesOk ok (setOf (b.phis.map (·.dst))) b.body b.termUses),
    ("phi argument not available at the end of its predecessor",
      c.blocks.all fun b => b.phis.all fun φ => φ.args.all fun (p, t) =>
        decide (b.id ∈ (sm[p]?).getD []) &&
          (ps.contains t || (chainWith (fun v => im[v]?) p fuel).any fun w => definesF bm w t)),
    ("phi has duplicate predecessor",
      c.blocks.all fun b => b.phis.all fun φ => decide (φ.args.map (·.1)).Nodup) ]

def checkSSAF (c : SSACert) : Bool := (ssaChecksF c).all (·.2)

/-- 速い版が受理すれば、仕様の検査器も受理する。 -/
theorem checkSSAF_sound {c : SSACert} (h : checkSSAF c = true) : checkSSA c = true := by
  have him : ∀ v, (firstMap c.toDom.idom)[v]? = c.toDom.idomOf v := idomF_eq c.toDom
  have hch : ∀ v n, chainWith (fun v => (firstMap c.toDom.idom)[v]?) v n = c.toDom.chain v n := by
    intro v n
    have : (fun v => (firstMap c.toDom.idom)[v]?) = c.toDom.idomOf := funext him
    rw [this, chainWith_eq]
  unfold checkSSAF ssaChecksF at h
  unfold checkSSA ssaChecks
  simp only [List.all_cons, List.all_nil, Bool.and_true, Bool.and_eq_true] at h ⊢
  obtain ⟨h1, h2, h3, h4, h5, h6⟩ := h
  refine ⟨?_, h2, ?_, ?_, ?_, h6⟩
  · simpa using nodupFast_spec h1
  · simpa using nodupFast_spec h3
  · -- 使用
    simp only [List.all_eq_true] at h4 ⊢
    intro b hb i _ u hu
    have hb4 := h4 b hb
    have := blockUsesOk_spec _ b.body b.termUses _ (b.phis.map (·.dst)) (setOf_contains _) hb4 i u hu
    simp only [availAt, Bool.or_eq_true, decide_eq_true_eq]
    rcases this with hpre | hok
    · exact Or.inl (Or.inr hpre)
    · simp only [Bool.or_eq_true, setOf_contains, decide_eq_true_eq] at hok
      rcases hok with hp | hw
      · exact Or.inl (Or.inl hp)
      · right
        split at hw
        · rename_i w _
          simp only [Bool.and_eq_true, decide_eq_true_eq, setOf_contains] at hw
          obtain ⟨⟨hne, hanc⟩, hdef⟩ := hw
          rw [definesF_eq] at hdef
          apply List.any_eq_true.2
          refine ⟨w, ?_, by simp [hne, hdef]⟩
          unfold strictAncs
          rw [him] at hanc
          split at hanc
          · rename_i w0 hw0
            rw [hch] at hanc; simpa [hw0] using hanc
          · cases hanc
        · cases hw
  · -- φ
    simp only [List.all_eq_true] at h5 ⊢
    intro b hb φ hφ a ha
    have := h5 b hb φ hφ a ha
    simp only [succF_eq, hch, definesF_eq, setOf_contains] at this
    simpa [availOut] using this

/-! ## SSA の定理を速い版に -/

theorem ssa_single_def_fast {c : SSACert} (h : checkSSAF c = true) : (allDefs c).Nodup :=
  ssa_single_def (checkSSAF_sound h)

theorem ssa_use_dominated_fast {c : SSACert} (h : checkSSAF c = true) {b : SBlock}
    (hb : b ∈ c.blocks) {i : Nat} {u : Temp} (hu : u ∈ usesAt b i) :
    u ∈ c.params ∨ u ∈ defsBefore b i ∨
      ∃ b' ∈ c.blocks, u ∈ blockDefs b' ∧ b'.id ≠ b.id ∧ Dominates c.toDom b'.id b.id :=
  ssa_use_dominated (checkSSAF_sound h) hb hu

theorem ssa_phi_dominated_fast {c : SSACert} (h : checkSSAF c = true) {b : SBlock}
    (hb : b ∈ c.blocks) {φ : Phi} (hφ : φ ∈ b.phis) {p : Nat} {t : Temp} (ha : (p, t) ∈ φ.args) :
    b.id ∈ c.toDom.succOf p ∧
      (t ∈ c.params ∨ ∃ b' ∈ c.blocks, t ∈ blockDefs b' ∧ Dominates c.toDom b'.id p) :=
  ssa_phi_dominated (checkSSAF_sound h) hb hφ ha

theorem ssa_phi_preds_nodup_fast {c : SSACert} (h : checkSSAF c = true) {b : SBlock}
    (hb : b ∈ c.blocks) {φ : Phi} (hφ : φ ∈ b.phis) : (φ.args.map (·.1)).Nodup :=
  ssa_phi_preds_nodup (checkSSAF_sound h) hb hφ

end Sable
