/-
  Mach：割付の前後で共通に使う、抽象的な命令意味論。
  本：doc/11-lean.md §2。

  プログラムは命令の列で、命令はラベル・一般命令（oper）・move の 3 種類。
  状態は pc・環境（temp → 値）・抽象的なメモリ。
  move 以外の命令の意味は「アセンブリ文字列・メモリ・使用値の列」だけで決まる任意の決定的な関数
  `Sem` として与える（新しいメモリ、定義値の列、後継の選択）。
-/
namespace Sable

abbrev Temp := Nat

inductive Instr where
  | label (l : String)
  | oper (asm : String) (defs uses : List Temp) (jumps : Option (List String))
  | move (asm : String) (dst src : Temp)
  deriving DecidableEq, Repr, Inhabited

namespace Instr

def defs : Instr → List Temp
  | label _ => []
  | oper _ d _ _ => d
  | move _ d _ => [d]

def uses : Instr → List Temp
  | label _ => []
  | oper _ _ u _ => u
  | move _ _ s => [s]

end Instr

abbrev Prog := List Instr

/-- ラベル `l` を定義する最初の命令の位置。 -/
def labelPos : Prog → String → Option Nat
  | [], _ => none
  | .label l' :: p, l => if l' = l then some 0 else (labelPos p l).map (· + 1)
  | _ :: p, l => (labelPos p l).map (· + 1)

/-- move 以外の命令の意味。`sem asm mem args = (mem', defVals, choice)`。
    `choice` は `jumps` のリストの添字（`jumps = null` の命令では無視される）。 -/
abbrev Sem (V M : Type) := String → M → List V → M × List V × Nat

/-- 観測できる出来事：move 以外の命令の実行（アセンブリ文字列と使用値）と、停止（最終メモリ）。 -/
inductive Event (V M : Type) where
  | op (asm : String) (args : List V)
  | halt (m : M)
  deriving Repr

def upd {V : Type} (e : Temp → V) (x : Temp) (v : V) : Temp → V :=
  fun t => if t = x then v else e t

/-- 定義値の書込み。同じ temp が複数回あれば最初のものが勝つ。値が足りなければ `default`。 -/
def assign {V : Type} [Inhabited V] (e : Temp → V) : List Temp → List V → Temp → V
  | [], _, t => e t
  | d :: ds, vs, t => if t = d then vs.headD default else assign e ds vs.tail t

/-- ラベルと move を順に実行し、次の一般命令（またはプログラムの末尾）で止まる。 -/
def skip {V : Type} (p : Prog) (pc : Nat) (e : Temp → V) : Nat × (Temp → V) :=
  match h : p[pc]? with
  | some (.label _) => skip p (pc + 1) e
  | some (.move _ d s) => skip p (pc + 1) (upd e d (e s))
  | _ => (pc, e)
termination_by p.length - pc
decreasing_by
  all_goals (have := (List.getElem?_eq_some_iff.1 h).1; omega)

/-- 燃料付きの実行。燃料は実行する一般命令の個数。 -/
def run {V M : Type} [Inhabited V] (sem : Sem V M) (p : Prog) :
    Nat → Nat → (Temp → V) → M → List (Event V M)
  | 0, _, _, _ => []
  | n + 1, pc, e, m =>
    match skip p pc e with
    | (q, e1) =>
      match p[q]? with
      | some (.oper a ds us js) =>
        let args := us.map e1
        match sem a m args with
        | (m', vals, k) =>
          let e2 := assign e1 ds vals
          match js with
          | none => .op a args :: run sem p n (q + 1) e2 m'
          | some ls =>
            match ls[k]?.bind (labelPos p) with
            | some j => .op a args :: run sem p n j e2 m'
            | none => [.op a args, .halt m']
      | _ => [.halt m]

/-! skip の展開補題 -/

theorem skip_label {V : Type} {p : Prog} {pc : Nat} {e : Temp → V} {l : String}
    (h : p[pc]? = some (.label l)) : skip p pc e = skip p (pc + 1) e := by
  rw [skip]; split <;> simp_all

theorem skip_move {V : Type} {p : Prog} {pc : Nat} {e : Temp → V} {a : String} {d s : Temp}
    (h : p[pc]? = some (.move a d s)) : skip p pc e = skip p (pc + 1) (upd e d (e s)) := by
  rw [skip]; split <;> simp_all

theorem skip_oper {V : Type} {p : Prog} {pc : Nat} {e : Temp → V} {a ds us js}
    (h : p[pc]? = some (.oper a ds us js)) : skip p pc e = (pc, e) := by
  rw [skip]; split <;> simp_all

theorem skip_none {V : Type} {p : Prog} {pc : Nat} {e : Temp → V}
    (h : p[pc]? = none) : skip p pc e = (pc, e) := by
  rw [skip]; split <;> simp_all

/-- skip は一般命令か末尾で止まる。 -/
theorem skip_stops {V : Type} (p : Prog) (pc : Nat) (e : Temp → V) :
    (p[(skip p pc e).1]? = none) ∨
      ∃ a ds us js, p[(skip p pc e).1]? = some (.oper a ds us js) := by
  match h : p[pc]? with
  | none => rw [skip_none h]; simp [h]
  | some (.oper a ds us js) => rw [skip_oper h]; exact Or.inr ⟨a, ds, us, js, h⟩
  | some (.label l) => rw [skip_label h]; exact skip_stops p (pc + 1) e
  | some (.move a d s) => rw [skip_move h]; exact skip_stops p (pc + 1) _
termination_by p.length - pc
decreasing_by
  all_goals (have := (List.getElem?_eq_some_iff.1 h).1; omega)

end Sable
