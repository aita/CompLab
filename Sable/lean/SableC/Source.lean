/-
  Source：ソース中の位置と診断（Python の `sable/source.py`）。
  前半の各段はエラーを `Diag` の並びで返す。表示は「行:桁: メッセージ」。
-/
namespace SableC

structure Pos where
  line : Nat
  col : Nat
  deriving Repr, BEq, Inhabited

instance : ToString Pos := ⟨fun p => s!"{p.line}:{p.col}"⟩

/-- 一つの診断：位置とメッセージ。 -/
abbrev Diag := Pos × String

/-- 診断の並びを Python の `CompileError` と同じ形の文字列にする（一行に一つ）。 -/
def showDiags (ds : List Diag) : String :=
  "\n".intercalate (ds.map fun (p, m) => s!"{p}: {m}")

/-- 位置（行、桁）で安定に並べる（Python の `sorted` と同じく安定）。 -/
def sortDiags (ds : List Diag) : List Diag :=
  let before (a b : Diag) : Bool := a.1.line < b.1.line || (a.1.line == b.1.line && a.1.col < b.1.col)
  -- 挿入ソート：等しいものは元の順序を保つ
  let rec ins (x : Diag) : List Diag → List Diag
    | [] => [x]
    | y :: ys => if before x y then x :: y :: ys else y :: ins x ys
  ds.foldl (fun acc d => ins d acc) []

end SableC
