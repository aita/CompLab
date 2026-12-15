/-
  Source：ソース中の位置と診断（Python の `sable/source.py`）。
  前半の各段はエラーを `Diag` の並びで返す。表示は「行:桁: メッセージ」。
-/
namespace SableC

/-- ソース中の位置（1 から数える行と桁）。 -/
structure Pos where
  line : Nat
  col : Nat
  deriving Repr, BEq, Inhabited

instance : ToString Pos := ⟨fun p => s!"{p.line}:{p.col}"⟩

/-- 位置の前後（行、次に桁）。 -/
def Pos.lt (a b : Pos) : Bool := a.line < b.line || (a.line == b.line && a.col < b.col)

/-- 一つの診断：位置とメッセージ。 -/
structure Diag where
  pos : Pos
  msg : String
  deriving Repr, BEq, Inhabited

/-- `行:桁: メッセージ`（Python の `CompileError` の一行）。 -/
instance : ToString Diag := ⟨fun d => s!"{d.pos}: {d.msg}"⟩

/-- 前半（構文解析・意味解析・下降）の誤り：位置つきの診断の並び。 -/
abbrev FrontError := List Diag

/-- 診断の並びを Python の `CompileError` と同じ形の文字列にする（一行に一つ）。 -/
def showDiags (ds : List Diag) : String :=
  "\n".intercalate (ds.map toString)

/-- 位置（行、桁）で安定に並べる（Python の `sorted` と同じく安定）。 -/
def sortDiags (ds : List Diag) : List Diag :=
  -- 挿入ソート：等しいものは元の順序を保つ
  let rec ins (x : Diag) : List Diag → List Diag
    | [] => [x]
    | y :: ys => if x.pos.lt y.pos then x :: y :: ys else y :: ins x ys
  ds.foldl (fun acc d => ins d acc) []

end SableC
