/-
  PCopy：並列コピーの逐次化。
  本：doc/04-ssa.md §8、doc/11-lean.md §6。主な定理は `pcopy_sound` と `sequentialize_correct`。
  (a) Python が出した逐次化を記号実行で確かめる検査器と、その健全性。
  (b) Lean 自身の逐次化アルゴリズムと、その正しさ（水準 A）。
-/
import SableProof.Dom

namespace Sable

/-- `(dst, src)`。 -/
abbrev Move := Temp × Temp

/-- 並列代入の意味：dst ならその src の（代入前の）値、そうでなければ元の値。 -/
def parSem {V : Type} (P : List Move) (e : Temp → V) (t : Temp) : V :=
  match findVal P t with
  | some s => e s
  | none => e t

/-- 逐次の mv の意味。 -/
def seqSem {V : Type} : List Move → (Temp → V) → (Temp → V)
  | [], e => e
  | (d, s) :: rest, e => seqSem rest (upd e d (e s))

structure PCopyCert where
  parallel : List Move
  fresh : Temp
  seq : List Move
  deriving Repr

/-- 記号実行：各 temp が最初のどの temp の値を持つか。 -/
def symExec (seq : List Move) : Temp → Temp := seqSem seq id

def pcopyChecks (c : PCopyCert) : List (String × Bool) :=
  [ ("parallel copy has duplicate destinations", decide (c.parallel.map (·.1)).Nodup),
    ("sequentialization differs from the parallel copy",
      (c.parallel.map (·.1) ++ c.seq.map (·.1)).all fun t =>
        decide (t = c.fresh) || decide (symExec c.seq t = parSem c.parallel id t)) ]

def checkPCopy (c : PCopyCert) : Bool := (pcopyChecks c).all (·.2)

/-! ### (a) 検査器の健全性 -/

theorem seqSem_comp {V : Type} (e : Temp → V) :
    ∀ (seq : List Move) (σ : Temp → Temp), seqSem seq (e ∘ σ) = e ∘ seqSem seq σ
  | [], _ => rfl
  | (d, s) :: rest, σ => by
    simp only [seqSem]
    have : upd (e ∘ σ) d ((e ∘ σ) s) = e ∘ upd σ d (σ s) := by
      funext t; simp only [upd, Function.comp]; split <;> rfl
    rw [this, seqSem_comp e rest]

theorem seqSem_symExec {V : Type} (seq : List Move) (e : Temp → V) (t : Temp) :
    seqSem seq e t = e (symExec seq t) := by
  have := seqSem_comp e seq id
  exact congrFun this t

theorem seqSem_not_dst {V : Type} : ∀ (seq : List Move) (e : Temp → V) (t : Temp),
    t ∉ seq.map (·.1) → seqSem seq e t = e t
  | [], _, _, _ => rfl
  | (d, s) :: rest, e, t, h => by
    simp only [List.map_cons, List.mem_cons, not_or] at h
    simp only [seqSem]
    rw [seqSem_not_dst rest _ t h.2]
    simp [upd, h.1]

theorem findVal_none_of_not_mem {β : Type} : ∀ {l : List (Nat × β)} {t : Nat},
    t ∉ l.map (·.1) → findVal l t = none
  | [], _, _ => rfl
  | (k, v) :: rest, t, h => by
    simp only [List.map_cons, List.mem_cons, not_or] at h
    simp only [findVal]
    rw [if_neg (Ne.symm h.1)]
    exact findVal_none_of_not_mem h.2

theorem parSem_id {V : Type} (P : List Move) (e : Temp → V) (t : Temp) :
    parSem P e t = e (parSem P id t) := by
  unfold parSem; cases findVal P t <;> rfl

/-- 検査器が受理すれば、`fresh` 以外の全ての temp で、逐次実行の結果は並列代入の結果に等しい。 -/
theorem pcopy_sound {V : Type} {c : PCopyCert} (h : checkPCopy c = true) (e : Temp → V)
    (t : Temp) (ht : t ≠ c.fresh) : seqSem c.seq e t = parSem c.parallel e t := by
  have hall : ∀ q ∈ pcopyChecks c, q.2 = true := by
    unfold checkPCopy at h; simpa [List.all_eq_true] using h
  have hc := hall ("sequentialization differs from the parallel copy",
    (c.parallel.map (·.1) ++ c.seq.map (·.1)).all fun t =>
        decide (t = c.fresh) || decide (symExec c.seq t = parSem c.parallel id t))
    (by simp only [pcopyChecks]; simp)
  simp only [List.all_eq_true, Bool.or_eq_true, decide_eq_true_eq] at hc
  rw [seqSem_symExec, parSem_id]
  by_cases hm : t ∈ c.parallel.map (·.1) ++ c.seq.map (·.1)
  · rcases hc t hm with h1 | h1
    · exact absurd h1 ht
    · rw [h1]
  · simp only [List.mem_append, not_or] at hm
    unfold symExec
    rw [seqSem_not_dst _ _ _ hm.2]
    unfold parSem
    rw [findVal_none_of_not_mem hm.1]

/-! ### (b) 逐次化アルゴリズム

  未処理の並列コピー `P` について：
  * dst が `P` のどの src でもない move があれば、それを出して `P` から除く。
  * なければ（全て循環）、先頭の move の dst `d` を `fresh` に退避し、`P` の src の `d` を `fresh` に替える。
-/

def isSrc (P : List Move) (t : Temp) : Bool := P.any fun m => decide (m.2 = t)

def renameSrc (P : List Move) (d f : Temp) : List Move :=
  P.map fun m => (m.1, if m.2 = d then f else m.2)

def seqz (fresh : Temp) : Nat → List Move → List Move
  | 0, _ => []
  | _ + 1, [] => []
  | n + 1, P@(m0 :: _) =>
    match P.find? (fun m => !isSrc P m.1) with
    | some m => m :: seqz fresh n (P.erase m)
    | none => (fresh, m0.1) :: seqz fresh n (renameSrc P m0.1 fresh)

def sequentialize (fresh : Temp) (P : List Move) : List Move :=
  seqz fresh (2 * P.length + 1) P

/-! 補題 -/

theorem nodup_length_le {α : Type} [DecidableEq α] :
    ∀ {l1 l2 : List α}, l1.Nodup → (∀ x ∈ l1, x ∈ l2) → l1.length ≤ l2.length
  | [], _, _, _ => by simp
  | a :: l1, l2, hn, hs => by
    rw [List.nodup_cons] at hn
    have ha : a ∈ l2 := hs a (by simp)
    have hsub : ∀ x ∈ l1, x ∈ l2.erase a := by
      intro x hx
      have hxa : x ≠ a := fun h => hn.1 (h ▸ hx)
      exact (List.mem_erase_of_ne hxa).2 (hs x (by simp [hx]))
    have := nodup_length_le hn.2 hsub
    rw [List.length_erase_of_mem ha] at this
    have : 0 < l2.length := List.length_pos_of_mem ha
    simp only [List.length_cons]; omega

theorem isSrc_iff {P : List Move} {t : Temp} : isSrc P t = true ↔ t ∈ P.map (·.2) := by
  simp only [isSrc, List.any_eq_true, decide_eq_true_eq, List.mem_map]

/-- 鳩の巣：全ての dst が src なら、`fresh`（dst でない）は src ではない。 -/
theorem stuck_fresh_not_src {P : List Move} {fresh : Temp} (hd : (P.map (·.1)).Nodup)
    (hf : fresh ∉ P.map (·.1)) (hstuck : ∀ m ∈ P, isSrc P m.1 = true) : isSrc P fresh = false := by
  cases h : isSrc P fresh with
  | false => rfl
  | true =>
    exfalso
    have hn : (fresh :: P.map (·.1)).Nodup := List.nodup_cons.2 ⟨hf, hd⟩
    have hs : ∀ x ∈ fresh :: P.map (·.1), x ∈ P.map (·.2) := by
      intro x hx
      simp only [List.mem_cons] at hx
      rcases hx with hx | hx
      · subst hx; exact isSrc_iff.1 h
      · obtain ⟨m, hm, rfl⟩ := List.mem_map.1 hx
        exact isSrc_iff.1 (hstuck m hm)
    have := nodup_length_le hn hs
    simp at this; omega

theorem findVal_of_mem_nodup : ∀ {P : List Move} {d s : Temp}, (P.map (·.1)).Nodup →
    (d, s) ∈ P → findVal P d = some s
  | [], _, _, _, h => by cases h
  | (k, v) :: rest, d, s, hn, h => by
    simp only [List.map_cons, List.nodup_cons] at hn
    simp only [findVal]
    rcases List.mem_cons.1 h with h | h
    · cases h; simp
    · have hk : k ≠ d := fun hk => hn.1 (hk ▸ List.mem_map_of_mem (·.1) h)
      rw [if_neg hk]
      exact findVal_of_mem_nodup hn.2 h

theorem findVal_erase : ∀ {P : List Move} {m : Move}, (P.map (·.1)).Nodup → m ∈ P →
    ∀ t, findVal (P.erase m) t = if t = m.1 then none else findVal P t
  | [], _, _, h, _ => by cases h
  | m' :: rest, m, hn, hm, t => by
    simp only [List.map_cons, List.nodup_cons] at hn
    by_cases heq : m' = m
    · subst heq
      simp only [List.erase_cons_head, findVal]
      by_cases ht : t = m'.1
      · subst ht; simp only [if_true]
        exact findVal_none_of_not_mem hn.1
      · simp only [ht, if_false]
        obtain ⟨k, v⟩ := m'
        simp only at ht ⊢
        rw [if_neg (Ne.symm ht)]
    · have hm' : m ∈ rest := by
        rcases List.mem_cons.1 hm with h | h
        · exact absurd h.symm heq
        · exact h
      rw [List.erase_cons_tail (by simpa using heq)]
      obtain ⟨k, v⟩ := m'
      simp only [findVal]
      have ih := findVal_erase hn.2 hm' t
      have hkm : k ≠ m.1 := by
        intro hk
        apply hn.1
        rw [hk]; exact List.mem_map_of_mem (·.1) hm'
      by_cases hkt : k = t
      · subst hkt; simp [hkm]
      · rw [if_neg hkt, ih]
        by_cases ht : t = m.1 <;> simp [ht, hkt]

theorem findVal_some_src {P : List Move} {t s : Temp} (h : findVal P t = some s) :
    s ∈ P.map (·.2) :=
  List.mem_map.2 ⟨(t, s), findVal_some_mem h, rfl⟩

theorem findVal_rename : ∀ (P : List Move) (d f t : Temp),
    findVal (renameSrc P d f) t = (findVal P t).map (fun s => if s = d then f else s)
  | [], _, _, _ => rfl
  | (k, v) :: rest, d, f, t => by
    simp only [renameSrc, List.map_cons, findVal]
    split
    · simp
    · exact findVal_rename rest d f t

/-- 1 つ出す段の正しさ。 -/
theorem emit_step {V : Type} {P : List Move} {m : Move} (hn : (P.map (·.1)).Nodup) (hm : m ∈ P)
    (hns : isSrc P m.1 = false) (e : Temp → V) (t : Temp) :
    parSem (P.erase m) (upd e m.1 (e m.2)) t = parSem P e t := by
  obtain ⟨d, s⟩ := m
  unfold parSem
  rw [findVal_erase hn hm t]
  by_cases ht : t = d
  · subst ht
    rw [findVal_of_mem_nodup hn hm]
    simp [upd]
  · simp only [ht, if_false]
    cases hf : findVal P t with
    | none => simp [upd, ht]
    | some s' =>
      have hs' : s' ≠ d := by
        intro h; subst h
        have := isSrc_iff.2 (findVal_some_src hf)
        simp at hns; rw [hns] at this; cases this
      simp [upd, hs']

/-- 循環を切る段の正しさ。 -/
theorem break_step {V : Type} {P : List Move} {d fresh : Temp} (hfs : isSrc P fresh = false)
    (e : Temp → V) (t : Temp) (ht : t ≠ fresh) :
    parSem (renameSrc P d fresh) (upd e fresh (e d)) t = parSem P e t := by
  unfold parSem
  rw [findVal_rename]
  cases hf : findVal P t with
  | none => simp [upd, ht]
  | some s =>
    simp only [Option.map_some']
    by_cases hsd : s = d
    · simp [hsd, upd]
    · have hsf : s ≠ fresh := by
        intro h; subst h
        have := isSrc_iff.2 (findVal_some_src hf)
        rw [hfs] at this; cases this
      simp [hsd, upd, hsf]

def measure (fresh : Temp) (P : List Move) : Nat :=
  2 * P.length + (if isSrc P fresh then 0 else 1)

theorem seqz_correct {V : Type} (fresh : Temp) :
    ∀ (n : Nat) (P : List Move), measure fresh P ≤ n → (P.map (·.1)).Nodup →
      fresh ∉ P.map (·.1) → ∀ (e : Temp → V) (t : Temp), t ≠ fresh →
        seqSem (seqz fresh n P) e t = parSem P e t := by
  intro n
  induction n with
  | zero =>
    intro P hm _ _ e t _
    cases P with
    | nil => rfl
    | cons m P => simp [measure] at hm; omega
  | succ n ih =>
    intro P hm hn hf e t ht
    match P with
    | [] => rfl
    | m0 :: P' =>
      simp only [seqz]
      split
      · rename_i m hfind
        have hmem := List.mem_of_find?_eq_some hfind
        have hns : isSrc (m0 :: P') m.1 = false := by simpa using List.find?_some hfind
        simp only [seqSem]
        have hsub : ((m0 :: P').erase m).Sublist (m0 :: P') := List.erase_sublist _ _
        have hn' := hn.sublist (hsub.map (·.1))
        rw [ih]
        · exact emit_step hn hmem hns e t
        · have hl := List.length_erase_of_mem hmem
          simp only [measure] at hm ⊢
          simp only [List.length_cons] at hl hm
          split at hm <;> split <;> omega
        · exact hn'
        · intro hc; exact hf ((hsub.map (·.1)).subset hc)
        · exact ht
      · rename_i hfind
        have hstuck : ∀ m ∈ m0 :: P', isSrc (m0 :: P') m.1 = true := by
          intro m hm'
          have := List.find?_eq_none.1 hfind m hm'
          simpa using this
        have hfs := stuck_fresh_not_src hn hf hstuck
        simp only [seqSem]
        have hfst : (renameSrc (m0 :: P') m0.1 fresh).map (·.1) = (m0 :: P').map (·.1) := by
          simp [renameSrc, Function.comp_def]
        rw [ih]
        · exact break_step hfs e t ht
        · -- d = m0.1 は src なので、置換後は fresh が src になる
          have hd := hstuck m0 (by simp)
          have hfs' : isSrc (renameSrc (m0 :: P') m0.1 fresh) fresh = true := by
            rw [isSrc_iff] at hd ⊢
            obtain ⟨m', hm', hm'2⟩ := List.mem_map.1 hd
            simp only [renameSrc, List.map_map, List.mem_map, Function.comp_def]
            exact ⟨m', hm', by simp [hm'2]⟩
          simp only [measure, hfs', hfs] at hm ⊢
          simp [renameSrc] at hm ⊢
          omega
        · rw [hfst]; exact hn
        · rw [hfst]; exact hf
        · exact ht

/-- 逐次化の正しさ：dst が互いに異なり、`fresh` が dst でなければ、
    `fresh` 以外の全ての temp で、逐次実行の結果は並列代入の結果に等しい。 -/
theorem sequentialize_correct {V : Type} (fresh : Temp) (P : List Move)
    (hn : (P.map (·.1)).Nodup) (hf : fresh ∉ P.map (·.1)) (e : Temp → V) (t : Temp)
    (ht : t ≠ fresh) : seqSem (sequentialize fresh P) e t = parSem P e t := by
  apply seqz_correct fresh _ P _ hn hf e t ht
  simp only [measure]; split <;> omega

end Sable
