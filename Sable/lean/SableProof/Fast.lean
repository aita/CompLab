/-
  Fast：検査器を速く実行するための道具。
  本：doc/11-lean.md §8.1（速い実装）。

  検査器の仕様（定理が述べている関数）は、証明しやすいように集合も表も `List` で持ち、
  `findVal`・`labelPos`・`p[i]?` のように先頭からたどる関数で引きます。大きな証明書では
  これが命令数の 2 乗になります。

  ここでは、同じ答えを返す速い版を作るための部品を用意します。
  * `firstMap`：連想リストを `Std.HashMap` に（最初の一致が勝つ。`findVal` と同じ答え）
  * `labelMap`：ラベル → 最初の位置（`labelPos` と同じ答え）
  * `setOf`：リストを `Std.HashSet` に（`contains` は `∈` と同じ答え）
  * `nodupFast`：HashSet で重複を探す（受理すれば `List.Nodup`）
  * `chainWith`：`DomCert.chain` の、親を引く関数を差し替えた版
  そして支配木の検査の速い版 `domChecksF` と、それが仕様 `domChecks` と**等しい**ことの証明。
  等しいので `@[csimp]` で、`checkDom` を呼ぶコードは速い版にコンパイルされます。
-/
import Std.Data.HashMap
import Std.Data.HashSet
import SableProof.Dom

namespace Sable

open Std

/-! ## 連想リスト → HashMap -/

def firstMapGo {β : Type} (m : HashMap Nat β) : List (Nat × β) → HashMap Nat β
  | [] => m
  | (k, v) :: rest => firstMapGo (if m.contains k then m else m.insert k v) rest

/-- 連想リストを HashMap に。同じ鍵が複数あれば最初のものが勝つ（`findVal` と同じ）。 -/
def firstMap {β : Type} (l : List (Nat × β)) : HashMap Nat β := firstMapGo ∅ l

theorem firstMapGo_get {β : Type} : ∀ (m : HashMap Nat β) (l : List (Nat × β)) (t : Nat),
    (firstMapGo m l)[t]? = (m[t]?).or (findVal l t)
  | m, [], t => by simp only [firstMapGo, findVal]; cases m[t]? <;> rfl
  | m, (k, v) :: rest, t => by
    simp only [firstMapGo, findVal]
    rw [firstMapGo_get]
    by_cases hc : m.contains k = true
    · simp only [hc, if_true]
      by_cases hk : k = t
      · subst hk
        rw [HashMap.contains_eq_isSome_getElem?] at hc
        obtain ⟨x, hx⟩ := Option.isSome_iff_exists.1 hc
        simp [hx]
      · simp [hk]
    · have hc' : m.contains k = false := by simpa using hc
      simp only [hc', Bool.false_eq_true, if_false]
      rw [HashMap.getElem?_insert]
      by_cases hk : k = t
      · subst hk
        have : m[k]? = none := HashMap.getElem?_eq_none_of_contains_eq_false (by simpa using hc)
        simp [this]
      · simp [hk]

theorem firstMap_get {β : Type} (l : List (Nat × β)) (t : Nat) : (firstMap l)[t]? = findVal l t := by
  simp [firstMap, firstMapGo_get]

/-! ## ラベル → 位置 -/

def labelMapGo (m : HashMap String Nat) (k : Nat) : Prog → HashMap String Nat
  | [] => m
  | .label l :: p => labelMapGo (if m.contains l then m else m.insert l k) (k + 1) p
  | _ :: p => labelMapGo m (k + 1) p

/-- ラベルから、それを定義する最初の命令の位置への表（`labelPos` と同じ答え）。 -/
def labelMap (p : Prog) : HashMap String Nat := labelMapGo ∅ 0 p

theorem labelMapGo_get : ∀ (m : HashMap String Nat) (k : Nat) (p : Prog) (l : String),
    (labelMapGo m k p)[l]? = (m[l]?).or ((labelPos p l).map (· + k))
  | m, k, [], l => by simp only [labelMapGo, labelPos]; cases m[l]? <;> rfl
  | m, k, .label l' :: p, l => by
    simp only [labelMapGo, labelPos]
    rw [labelMapGo_get]
    have hmap : (labelPos p l).map (· + (k + 1)) = ((labelPos p l).map (· + 1)).map (· + k) := by
      cases labelPos p l <;> simp; omega
    rw [hmap]
    by_cases hc : m.contains l' = true
    · simp only [hc, if_true]
      by_cases hk : l' = l
      · subst hk
        rw [HashMap.contains_eq_isSome_getElem?] at hc
        obtain ⟨x, hx⟩ := Option.isSome_iff_exists.1 hc
        simp [hx]
      · simp [hk]
    · have hc' : m.contains l' = false := by simpa using hc
      simp only [hc', Bool.false_eq_true, if_false]
      rw [HashMap.getElem?_insert]
      by_cases hk : l' = l
      · subst hk
        have : m[l']? = none := HashMap.getElem?_eq_none_of_contains_eq_false (by simpa using hc)
        simp [this]
      · simp [hk]
  | m, k, .oper a ds us js :: p, l => by
    simp only [labelMapGo, labelPos]
    rw [labelMapGo_get]
    have hmap : (labelPos p l).map (· + (k + 1)) = ((labelPos p l).map (· + 1)).map (· + k) := by
      cases labelPos p l <;> simp; omega
    rw [hmap]
  | m, k, .move a d s :: p, l => by
    simp only [labelMapGo, labelPos]
    rw [labelMapGo_get]
    have hmap : (labelPos p l).map (· + (k + 1)) = ((labelPos p l).map (· + 1)).map (· + k) := by
      cases labelPos p l <;> simp; omega
    rw [hmap]

theorem labelMap_get (p : Prog) (l : String) : (labelMap p)[l]? = labelPos p l := by
  simp [labelMap, labelMapGo_get]

/-! ## リスト → HashSet -/

def setOfGo (s : HashSet Nat) : List Nat → HashSet Nat
  | [] => s
  | x :: xs => setOfGo (s.insert x) xs

/-- リストの要素の集合。 -/
def setOf (l : List Nat) : HashSet Nat := setOfGo ∅ l

theorem setOfGo_contains : ∀ (s : HashSet Nat) (l : List Nat) (x : Nat),
    (setOfGo s l).contains x = (s.contains x || decide (x ∈ l))
  | s, [], x => by simp [setOfGo]
  | s, y :: ys, x => by
    simp only [setOfGo]
    rw [setOfGo_contains, HashSet.contains_insert]
    by_cases h : y = x
    · subst h; simp
    · have h' : (y == x) = false := by simp [h]
      simp [h', Ne.symm h]

theorem setOf_contains (l : List Nat) (x : Nat) : (setOf l).contains x = decide (x ∈ l) := by
  simp [setOf, setOfGo_contains]

/-! ## 重複の検査 -/

def nodupGo (s : HashSet Nat) : List Nat → Bool
  | [] => true
  | x :: xs => !s.contains x && nodupGo (s.insert x) xs

/-- 重複がないこと（HashSet で 1 回なめる）。 -/
def nodupFast (l : List Nat) : Bool := nodupGo ∅ l

theorem nodupGo_spec : ∀ (s : HashSet Nat) (l : List Nat), nodupGo s l = true →
    l.Nodup ∧ ∀ x ∈ l, s.contains x = false
  | _, [], _ => ⟨List.nodup_nil, by simp⟩
  | s, x :: xs, h => by
    simp only [nodupGo, Bool.and_eq_true, Bool.not_eq_true'] at h
    obtain ⟨hx0, h⟩ := h
    obtain ⟨hx, h⟩ := nodupGo_spec _ xs h
    have hx' : ∀ y ∈ xs, x ≠ y ∧ s.contains y = false := by
      intro y hy
      have := h y hy
      rw [HashSet.contains_insert] at this
      simp only [Bool.or_eq_false_iff, beq_eq_false_iff_ne] at this
      exact this
    refine ⟨List.nodup_cons.2 ⟨fun hm => (hx' x hm).1 rfl, hx⟩, ?_⟩
    intro y hy
    rcases List.mem_cons.1 hy with rfl | hy
    · exact hx0
    · exact (hx' y hy).2

theorem nodupFast_spec {l : List Nat} (h : nodupFast l = true) : l.Nodup :=
  (nodupGo_spec _ l h).1

/-! ## 支配木の検査の速い版 -/

/-- `DomCert.chain` と同じ。ただし親は `f` で引く。 -/
def chainWith (f : Nat → Option Nat) (v : Nat) : Nat → List Nat
  | 0 => [v]
  | n + 1 => v :: (match f v with
      | some w => chainWith f w n
      | none => [])

theorem chainWith_eq (d : DomCert) : ∀ (v n : Nat), chainWith d.idomOf v n = d.chain v n
  | v, 0 => rfl
  | v, n + 1 => by
    simp only [chainWith, DomCert.chain]
    cases d.idomOf v <;> simp [chainWith_eq]

/-- 支配木の検査（`domChecks` と同じ式。表は HashMap で引く）。 -/
def domChecksF (d : DomCert) : List (String × Bool) :=
  let im := firstMap d.idom
  let sm := firstMap d.succ
  let idomF : Nat → Option Nat := fun v => im[v]?
  let succF : Nat → List Nat := fun u => (sm[u]?).getD []
  let fuel := d.fuel
  [ ("entry has an idom", (idomF d.entry).isNone),
    ("some block's idom chain does not reach entry",
      d.blocks.all fun v => decide (d.entry ∈ chainWith idomF v fuel)),
    ("edge (u,v) where idom(v) is not an ancestor of u",
      d.blocks.all fun u => (succF u).all fun v =>
        decide (v = d.entry) ||
          (match idomF v with
           | some w => decide (w ∈ chainWith idomF u fuel)
           | none => false)) ]

theorem idomF_eq (d : DomCert) (v : Nat) : (firstMap d.idom)[v]? = d.idomOf v := by
  simp [firstMap_get, DomCert.idomOf]

theorem succF_eq (d : DomCert) (u : Nat) : ((firstMap d.succ)[u]?).getD [] = d.succOf u := by
  simp [firstMap_get, DomCert.succOf]

theorem domChecksF_eq (d : DomCert) : domChecksF d = domChecks d := by
  unfold domChecksF domChecks
  simp only [idomF_eq, succF_eq]
  have : (fun v => d.idomOf v) = d.idomOf := rfl
  simp only [this, chainWith_eq]
  rfl

/-- `checkDom` の速い実装。`@[csimp]` でこちらが実行される。 -/
def checkDomF (d : DomCert) : Bool := (domChecksF d).all (·.2)

@[csimp] theorem domChecks_eq_fast : @domChecks = @domChecksF := by
  funext d; exact (domChecksF_eq d).symm

@[csimp] theorem checkDom_eq_fast : @checkDom = @checkDomF := by
  funext d; simp [checkDom, checkDomF, domChecksF_eq]

end Sable
