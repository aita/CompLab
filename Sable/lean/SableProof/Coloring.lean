/-
  Coloring：干渉の検査、彩色の検査、割付後の命令列の再構成、そして模倣の定理。
-/
import SableProof.Liveness

namespace Sable

/-! ## 定義 -/

def lookupD : List (Temp × Temp) → Temp → Option Temp
  | [], _ => none
  | (k, v) :: rest, t => if k = t then some v else lookupD rest t

/-- 色。0..31 は自分自身、それ以外は表から（表になければ自分自身。検査 (3) が表にあることを保証する）。 -/
def colorOf (cm : List (Temp × Temp)) (t : Temp) : Temp :=
  if t < 32 then t else (lookupD cm t).getD t

/-- 1 命令に色を塗る。src と dst の色が同じ move は消える（`none`）。 -/
def colorInstr (c : Temp → Temp) : Instr → Option Instr
  | .label l => some (.label l)
  | .oper a ds us js => some (.oper a (ds.map c) (us.map c) js)
  | .move a d s => if c d = c s then none else some (.move a (c d) (c s))

/-- 割付後の命令列：色を代入し、恒等 move を除く。 -/
def allocate (c : Temp → Temp) (p : Prog) : Prog := p.filterMap (colorInstr c)

def isMoveSrc : Instr → Temp → Bool
  | .move _ _ s, x => decide (x = s)
  | _, _ => false

/-- 命令 1 つの干渉の検査：`d ∈ defs`, `x ∈ live_out`, `x ≠ d`, move の src でなければ色が違う。 -/
def interfOk (c : Temp → Temp) (ins : Instr) (out : List Temp) : Bool :=
  ins.defs.all fun d => out.all fun x =>
    decide (x = d) || isMoveSrc ins x || decide (c d ≠ c x)

def checkInterf (c : Temp → Temp) (p : Prog) (lo : List (List Temp)) : Bool :=
  (List.range p.length).all fun i =>
    match p[i]? with
    | some ins => interfOk c ins (liveOutAt lo i)
    | none => true

def allTemps (p : Prog) : List Temp := p.flatMap fun ins => ins.defs ++ ins.uses

structure RegallocCert where
  allocatable : List Temp
  instrs : Prog
  liveOut : List (List Temp)
  color : List (Temp × Temp)
  result : Prog
  deriving Repr

/-- 検査の一覧（名前つき）。`checkRegalloc` はこれらの論理積。 -/
def regallocChecks (c : RegallocCert) : List (String × Bool) :=
  [ ("live_out length differs from instrs", c.liveOut.length == c.instrs.length),
    ("undefined jump label", checkLabels c.instrs),
    ("live_out is not a post-fixpoint", checkLive c.instrs c.liveOut),
    ("interference violated", checkInterf (colorOf c.color) c.instrs c.liveOut),
    ("some virtual temp has no color",
      (allTemps c.instrs).all fun t => decide (t < 32) || (lookupD c.color t).isSome),
    ("color not in allocatable",
      c.color.all fun (t, r) => if t < 32 then decide (r = t) else decide (r ∈ c.allocatable)),
    ("allocatable contains zero or a non-physical register",
      c.allocatable.all fun r => decide (0 < r ∧ r < 32)),
    ("result differs from colored program", decide (c.result = allocate (colorOf c.color) c.instrs)) ]

def checkRegalloc (c : RegallocCert) : Bool := (regallocChecks c).all (·.2)

/-! ## 位置の対応 -/

/-- 元の位置 `i` に対応する割付後の位置。 -/
def pos (c : Temp → Temp) (p : Prog) (i : Nat) : Nat := ((p.take i).filterMap (colorInstr c)).length

theorem getElem?_pos_some {c : Temp → Temp} {p : Prog} {i : Nat} {ins y : Instr}
    (h : p[i]? = some ins) (hy : colorInstr c ins = some y) :
    (allocate c p)[pos c p i]? = some y := by
  obtain ⟨hi, hget⟩ := List.getElem?_eq_some_iff.1 h
  have hd : p.drop i = ins :: p.drop (i + 1) := by rw [List.drop_eq_getElem_cons hi, hget]
  have key : p.filterMap (colorInstr c) =
      (p.take i).filterMap (colorInstr c) ++ y :: (p.drop (i + 1)).filterMap (colorInstr c) := by
    conv => lhs; rw [← List.take_append_drop i p]
    rw [List.filterMap_append, hd, List.filterMap_cons, hy]
  unfold allocate pos
  rw [key, List.getElem?_append_right (Nat.le_refl _)]
  simp

theorem getElem?_pos_none {c : Temp → Temp} {p : Prog} {i : Nat} (h : p[i]? = none) :
    (allocate c p)[pos c p i]? = none := by
  have hi : p.length ≤ i := by simpa using h
  unfold allocate pos
  rw [List.take_of_length_le hi]
  simp

theorem pos_succ {c : Temp → Temp} {p : Prog} {i : Nat} {ins : Instr} (h : p[i]? = some ins) :
    pos c p (i + 1) = pos c p i + (match colorInstr c ins with | some _ => 1 | none => 0) := by
  unfold pos
  rw [List.take_succ, h, List.filterMap_append]
  simp only [Option.toList, List.filterMap_cons, List.filterMap_nil, List.length_append]
  cases colorInstr c ins <;> simp

theorem pos_zero {c : Temp → Temp} {p : Prog} : pos c p 0 = 0 := by simp [pos]

theorem pos_cons_succ {c : Temp → Temp} {a : Instr} {p : Prog} {j : Nat} :
    pos c (a :: p) (j + 1) = (match colorInstr c a with | some _ => 1 | none => 0) + pos c p j := by
  unfold pos
  rw [List.take_succ_cons, List.filterMap_cons]
  split <;> simp_all <;> omega

theorem labelPos_allocate (c : Temp → Temp) (p : Prog) (l : String) :
    labelPos (allocate c p) l = (labelPos p l).map (pos c p) := by
  induction p with
  | nil => simp [allocate, labelPos]
  | cons a p ih =>
    have hmap : ∀ o : Option Nat, Option.map (pos c (a :: p)) (Option.map (· + 1) o) =
        Option.map (fun j => (match colorInstr c a with | some _ => 1 | none => 0) + pos c p j) o := by
      intro o; cases o <;> simp [pos_cons_succ]
    unfold allocate at *
    rw [List.filterMap_cons]
    cases a with
    | label l' =>
      simp only [colorInstr, labelPos]
      by_cases hl : l' = l
      · simp [hl, pos_zero]
      · simp only [hl, if_false, ih, hmap, colorInstr]
        cases labelPos p l <;> simp; omega
    | oper a ds us js =>
      simp only [colorInstr, labelPos, ih, hmap]
      cases labelPos p l <;> simp; omega
    | move a d s =>
      simp only [colorInstr, labelPos]
      by_cases hc : c d = c s
      · simp only [hc, if_true, ih, hmap, colorInstr]
        cases labelPos p l <;> simp
      · simp only [hc, if_false, labelPos, ih, hmap, colorInstr]
        cases labelPos p l <;> simp; omega

/-! ## 検査から取り出す事実 -/

theorem checkInterf_spec {c : Temp → Temp} {p : Prog} {lo} (h : checkInterf c p lo = true)
    {i : Nat} {ins : Instr} (hp : p[i]? = some ins) {d x : Temp} (hd : d ∈ ins.defs)
    (hx : x ∈ liveOutAt lo i) (hne : x ≠ d) (hm : isMoveSrc ins x = false) : c d ≠ c x := by
  have hi : i < p.length := (List.getElem?_eq_some_iff.1 hp).1
  unfold checkInterf at h
  simp only [List.all_eq_true, List.mem_range] at h
  have := h i hi
  rw [hp] at this
  simp only [interfOk, List.all_eq_true, Bool.or_eq_true, decide_eq_true_eq] at this
  rcases this d hd x hx with (h1 | h1) | h1
  · exact absurd h1 hne
  · rw [hm] at h1; exact absurd h1 (by decide)
  · exact h1

/-! ## 模倣 -/

/-- 不変条件：`live_in(i)` の全ての temp について、割付後の環境の色の値が元の値に等しい。 -/
def Agree {V : Type} (p : Prog) (lo : List (List Temp)) (c : Temp → Temp) (i : Nat)
    (e e' : Temp → V) : Prop :=
  ∀ x ∈ liveIn p lo i, e' (c x) = e x

section Sim

variable {V M : Type} {c : Temp → Temp} {p : Prog} {lo : List (List Temp)}

theorem live_flow (hl : checkLive p lo = true) {i j : Nat} {ins : Instr} (h : p[i]? = some ins)
    (hj : j ∈ succs p i ∨ p[j]? = none) {x : Temp} (hx : x ∈ liveIn p lo j) :
    x ∈ liveOutAt lo i := by
  rcases hj with hj | hj
  · exact checkLive_spec hl (List.getElem?_eq_some_iff.1 h).1 hj hx
  · rw [liveIn_none hj] at hx; cases hx

theorem agree_label (hl : checkLive p lo = true) {i : Nat} {l : String}
    (h : p[i]? = some (.label l)) {e e' : Temp → V} (hag : Agree p lo c i e e') :
    Agree p lo c (i + 1) e e' := by
  intro x hx
  have hout := live_flow hl h (succ_next h (by intros; simp)) hx
  exact hag x (liveIn_out h hout (by simp [Instr.defs]))

theorem agree_move (hl : checkLive p lo = true) (hi : checkInterf c p lo = true) {i : Nat}
    {a : String} {d s : Temp} (h : p[i]? = some (.move a d s)) {e e' : Temp → V}
    (hag : Agree p lo c i e e') :
    Agree p lo c (i + 1) (upd e d (e s))
      (if c d = c s then e' else upd e' (c d) (e' (c s))) := by
  intro x hx
  have hout := live_flow hl h (succ_next h (by intros; simp)) hx
  have hs : e' (c s) = e s := hag s (liveIn_uses h (by simp [Instr.uses]))
  by_cases hxd : x = d
  · subst hxd
    by_cases hc : c x = c s
    · simp [upd, hc, hs]
    · simp [upd, hc, hs]
  · have hx' : e' (c x) = e x := hag x (liveIn_out h hout (by simp [Instr.defs, hxd]))
    by_cases hc : c d = c s
    · simp [upd, hc, hxd, hx']
    · simp only [hc, if_false, upd, hxd]
      by_cases hcx : c x = c d
      · -- 干渉の検査：x は move の src でなければならない
        have hms : isMoveSrc (.move a d s) x = true := by
          cases hm : isMoveSrc (.move a d s) x
          · exact absurd hcx.symm (checkInterf_spec hi h (by simp [Instr.defs]) hout hxd hm)
          · rfl
        have hxs : x = s := by simpa [isMoveSrc] using hms
        subst hxs; rw [← hcx]; simpa using hs
      · simp [hcx, hx']

theorem assign_color [Inhabited V] (e e' : Temp → V) (x : Temp) :
    ∀ (ds : List Temp) (vs : List V), (x ∉ ds → e' (c x) = e x) →
      (∀ d ∈ ds, c d = c x → d = x) →
      assign e' (ds.map c) vs (c x) = assign e ds vs x
  | [], vs, h1, _ => by simp [assign]; exact h1 (by simp)
  | d :: ds, vs, h1, h2 => by
    simp only [List.map_cons, assign]
    by_cases hxd : x = d
    · subst hxd; simp
    · have hc : c x ≠ c d := fun h => hxd (h2 d (by simp) h.symm).symm
      simp only [hc, hxd, if_false]
      exact assign_color e e' x ds vs.tail (fun hn => h1 (by simp [hxd, hn]))
        (fun d' hd' => h2 d' (by simp [hd']))

theorem agree_oper [Inhabited V] (hl : checkLive p lo = true) (hi : checkInterf c p lo = true)
    {i j : Nat} {a ds us js} (h : p[i]? = some (.oper a ds us js)) (hj : j ∈ succs p i ∨ p[j]? = none)
    {e e' : Temp → V} (hag : Agree p lo c i e e') (vs : List V) :
    Agree p lo c j (assign e ds vs) (assign e' (ds.map c) vs) := by
  intro x hx
  have hout := live_flow hl h hj hx
  apply assign_color
  · intro hn; exact hag x (liveIn_out h hout (by simpa [Instr.defs] using hn))
  · intro d hd hcd
    apply Classical.byContradiction
    intro hne
    exact checkInterf_spec hi h (by simpa [Instr.defs] using hd) hout (Ne.symm hne)
      (by simp [isMoveSrc]) hcd

theorem skip_sim (hl : checkLive p lo = true) (hi : checkInterf c p lo = true)
    (pc : Nat) (e e' : Temp → V) (hag : Agree p lo c pc e e') :
    (skip (allocate c p) (pos c p pc) e').1 = pos c p (skip p pc e).1 ∧
      Agree p lo c (skip p pc e).1 (skip p pc e).2 (skip (allocate c p) (pos c p pc) e').2 := by
  match h : p[pc]? with
  | none =>
    rw [skip_none h, skip_none (getElem?_pos_none h)]
    exact ⟨rfl, hag⟩
  | some (.oper a ds us js) =>
    rw [skip_oper h, skip_oper (getElem?_pos_some h rfl)]
    exact ⟨rfl, hag⟩
  | some (.label l) =>
    rw [skip_label h, skip_label (getElem?_pos_some h rfl)]
    have hp : pos c p (pc + 1) = pos c p pc + 1 := by rw [pos_succ h]; simp [colorInstr]
    rw [← hp]
    exact skip_sim hl hi (pc + 1) e e' (agree_label hl h hag)
  | some (.move a d s) =>
    rw [skip_move h]
    have hag' := agree_move hl hi h hag
    by_cases hc : c d = c s
    · have hp : pos c p (pc + 1) = pos c p pc := by rw [pos_succ h]; simp [colorInstr, hc]
      simp only [hc, if_true] at hag'
      rw [← hp]
      exact skip_sim hl hi (pc + 1) _ e' hag'
    · have hy : colorInstr c (.move a d s) = some (.move a (c d) (c s)) := by simp [colorInstr, hc]
      rw [skip_move (getElem?_pos_some h hy)]
      have hp : pos c p (pc + 1) = pos c p pc + 1 := by rw [pos_succ h, hy]
      simp only [hc, if_false] at hag'
      rw [← hp]
      exact skip_sim hl hi (pc + 1) _ _ hag'
termination_by p.length - pc
decreasing_by
  all_goals (have := (List.getElem?_eq_some_iff.1 h).1; omega)

theorem run_sim [Inhabited V] (hl : checkLive p lo = true) (hi : checkInterf c p lo = true)
    (sem : Sem V M) :
    ∀ (n pc : Nat) (e e' : Temp → V) (m : M), Agree p lo c pc e e' →
      run sem (allocate c p) n (pos c p pc) e' m = run sem p n pc e m := by
  intro n
  induction n with
  | zero => intros; simp [run]
  | succ n ih =>
    intro pc e e' m hag
    rw [run, run]
    obtain ⟨h1, h2⟩ := skip_sim hl hi pc e e' hag
    have hs := skip_stops p pc e
    generalize skip p pc e = s at h1 h2 hs
    generalize skip (allocate c p) (pos c p pc) e' = s' at h1 h2
    obtain ⟨q, e1⟩ := s
    obtain ⟨q', e1'⟩ := s'
    simp only at h1 h2 hs
    subst h1
    dsimp only
    rcases hs with hn | ⟨a, ds, us, js, ho⟩
    · simp only [hn, getElem?_pos_none hn]
    · rw [ho, getElem?_pos_some ho rfl]
      have hargs : (us.map c).map e1' = us.map e1 := by
        rw [List.map_map]
        apply List.map_congr_left
        intro u hu
        exact h2 u (liveIn_uses ho (by simpa [Instr.uses] using hu))
      simp only [hargs]
      generalize sem a m (List.map e1 us) = r
      obtain ⟨m', vals, k⟩ := r
      cases js with
      | none =>
        simp only
        have hp : pos c p (q + 1) = pos c p q + 1 := by rw [pos_succ ho]; simp [colorInstr]
        rw [← hp, ih]
        exact agree_oper hl hi ho (succ_next ho (by intros; simp)) h2 vals
      | some ls =>
        simp only
        have hb : ls[k]?.bind (labelPos (allocate c p)) = (ls[k]?.bind (labelPos p)).map (pos c p) := by
          cases ls[k]? <;> simp [labelPos_allocate]
        rw [hb]
        cases hj : ls[k]?.bind (labelPos p) with
        | none => simp
        | some j =>
          simp only [Option.map_some']
          rw [ih]
          apply agree_oper hl hi ho _ h2 vals
          left
          obtain ⟨l, hl1, hl2⟩ := Option.bind_eq_some.1 hj
          exact succ_jump ho (List.mem_of_getElem? hl1) hl2

end Sim

/-! ## 主定理 -/

/-- 割付の検査器が受理すれば、入口の live_in が色を通して一致している任意の環境から、
    割付後の命令列 `result` は元の命令列と同じ観測列（move 以外の命令とその使用値、停止時のメモリ）を出す。
    燃料（実行する一般命令の数）は任意。 -/
theorem regalloc_sound {V M : Type} [Inhabited V] (cert : RegallocCert)
    (hc : checkRegalloc cert = true) (sem : Sem V M) (fuel : Nat) (e e' : Temp → V) (m : M)
    (hentry : ∀ x ∈ liveIn cert.instrs cert.liveOut 0, e' (colorOf cert.color x) = e x) :
    run sem cert.result fuel 0 e' m = run sem cert.instrs fuel 0 e m := by
  have hall : ∀ q ∈ regallocChecks cert, q.2 = true := by
    unfold checkRegalloc at hc; simpa [List.all_eq_true] using hc
  have hl : checkLive cert.instrs cert.liveOut = true :=
    hall ("live_out is not a post-fixpoint", checkLive cert.instrs cert.liveOut) (by simp [regallocChecks])
  have hi : checkInterf (colorOf cert.color) cert.instrs cert.liveOut = true :=
    hall ("interference violated", checkInterf (colorOf cert.color) cert.instrs cert.liveOut) (by simp [regallocChecks])
  have hr : cert.result = allocate (colorOf cert.color) cert.instrs := by
    have := hall ("result differs from colored program", decide (cert.result = allocate (colorOf cert.color) cert.instrs))
      (by simp [regallocChecks])
    simpa using this
  rw [hr]
  have := run_sim (V := V) (M := M) hl hi sem fuel 0 e e' m hentry
  rwa [pos_zero] at this

/-! ## 割付後は物理レジスタだけ -/

theorem lookupD_mem : ∀ {cm : List (Temp × Temp)} {t r : Temp}, lookupD cm t = some r → (t, r) ∈ cm
  | [], _, _, h => by simp [lookupD] at h
  | (k, v) :: rest, t, r, h => by
    simp only [lookupD] at h
    split at h
    · cases h; subst_vars; simp
    · exact List.mem_cons_of_mem _ (lookupD_mem h)

theorem colorInstr_temps {c : Temp → Temp} {ins y : Instr} (h : colorInstr c ins = some y) :
    ∀ t ∈ y.defs ++ y.uses, ∃ u ∈ ins.defs ++ ins.uses, t = c u := by
  intro t ht
  cases ins with
  | label l => simp [colorInstr] at h; subst h; simp [Instr.defs, Instr.uses] at ht
  | oper a ds us js =>
    simp [colorInstr] at h; subst h
    simp only [Instr.defs, Instr.uses, List.mem_append, List.mem_map] at ht ⊢
    rcases ht with ⟨u, hu, rfl⟩ | ⟨u, hu, rfl⟩
    · exact ⟨u, Or.inl hu, rfl⟩
    · exact ⟨u, Or.inr hu, rfl⟩
  | move a d s =>
    simp only [colorInstr] at h
    split at h
    · cases h
    · cases h
      simp only [Instr.defs, Instr.uses, List.mem_append, List.mem_singleton] at ht ⊢
      rcases ht with rfl | rfl
      · exact ⟨d, Or.inl rfl, rfl⟩
      · exact ⟨s, Or.inr rfl, rfl⟩

/-- 検査器が受理すれば、`result` に現れる temp は全て物理レジスタ（0..31）で、
    仮想 temp に由来するものは `allocatable` の要素（x0 ではない）。 -/
theorem regalloc_physical (cert : RegallocCert) (hc : checkRegalloc cert = true) :
    ∀ y ∈ cert.result, ∀ t ∈ y.defs ++ y.uses,
      ∃ u ∈ allTemps cert.instrs, t = colorOf cert.color u ∧ t < 32 ∧
        (32 ≤ u → t ∈ cert.allocatable ∧ 0 < t) := by
  have hall : ∀ q ∈ regallocChecks cert, q.2 = true := by
    unfold checkRegalloc at hc; simpa [List.all_eq_true] using hc
  have hr : cert.result = allocate (colorOf cert.color) cert.instrs := by
    have := hall ("result differs from colored program",
      decide (cert.result = allocate (colorOf cert.color) cert.instrs)) (by simp [regallocChecks])
    simpa using this
  have hcol := hall ("some virtual temp has no color", _) (by simp [regallocChecks]; rfl)
  have hal := hall ("color not in allocatable", _) (by simp [regallocChecks]; rfl)
  have hphys := hall ("allocatable contains zero or a non-physical register", _)
    (by simp [regallocChecks]; rfl)
  simp only [List.all_eq_true, Bool.or_eq_true, decide_eq_true_eq] at hcol hal hphys
  intro y hy t ht
  rw [hr] at hy
  obtain ⟨ins, hins, hy⟩ := List.mem_filterMap.1 hy
  obtain ⟨u, hu, rfl⟩ := colorInstr_temps hy t ht
  have hu' : u ∈ allTemps cert.instrs := List.mem_flatMap.2 ⟨ins, hins, hu⟩
  refine ⟨u, hu', rfl, ?_⟩
  by_cases h32 : u < 32
  · have : colorOf cert.color u = u := by simp [colorOf, h32]
    rw [this]; exact ⟨h32, fun h => (Nat.lt_irrefl _ (Nat.lt_of_lt_of_le h32 h)).elim⟩
  · rcases hcol u hu' with h | h
    · exact absurd h h32
    · obtain ⟨r, hrr⟩ := Option.isSome_iff_exists.1 h
      have hm := hal _ (lookupD_mem hrr)
      simp only [h32, if_false, decide_eq_true_eq] at hm
      have hp := hphys r hm
      simp only [Bool.and_eq_true, decide_eq_true_eq] at hp
      simp only [colorOf, h32, if_false, hrr, Option.getD_some]
      exact ⟨hp.2, fun _ => ⟨hm, hp.1⟩⟩

end Sable
