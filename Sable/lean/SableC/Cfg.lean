/-
  Cfg：制御フローグラフの整形（到達不能ブロックの除去、ジャンプの短絡）と配置。Python の `sable/cfg.py`（-O0 で使う部分）。
  本：doc/03-quad.md §12（tidy）、doc/07-select.md §7（ブロックの並べ方）。
  ブロックは `Function.blocks` の配列の順に扱う（Python の dict の挿入順に当たる）。
-/
import SableC.Quad
import Std.Data.HashMap
import Std.Data.HashSet

namespace SableC.Cfg

open Std

/-- 終端命令の後継（同じ行き先は一つ）。 -/
def successors : Term → List BlockId
  | .branch _ _ _ a b => if a != b then [a, b] else [a]
  | .jump a => [a]
  | .ret _ => []

/-- ブロック ID からブロックへ。 -/
def blockMap (f : Function) : HashMap BlockId Block :=
  f.blocks.foldl (fun m b => m.insert b.id b) {}

/-- 入口から到達できるブロック（逆後順）。 -/
def reachable (f : Function) : Except BackError (Array BlockId) := do
  let bm := blockMap f
  let mut seen : HashSet BlockId := HashSet.empty.insert f.entry
  let mut post : Array BlockId := #[]
  let mut stack : Array (BlockId × Nat) := #[(f.entry, 0)]
  while stack.size > 0 do
    let (b, k) := stack.back!
    stack := stack.pop
    let some blk := bm[b]? | throw (.missingBlock f.name b)
    let succ := successors blk.term
    if k < succ.length then
      stack := stack.push (b, k + 1)
      let s := succ[k]!
      if !seen.contains s then
        seen := seen.insert s
        stack := stack.push (s, 0)
    else
      post := post.push b
  return post.reverse

/-- 入口から到達できないブロックを除く（残りの順序はそのまま）。 -/
def removeUnreachable (f : Function) : Except BackError Function := do
  let keep : HashSet BlockId := (← reachable f).foldl (·.insert ·) {}
  return { f with blocks := f.blocks.filter (keep.contains ·.id) }

/-- 本体が空で `jump B` だけのブロックを飛ばす（入口は除く。φ は -O0 には無い）。 -/
def threadJumps (f : Function) : Except BackError Function := do
  let mut bm := blockMap f
  let final (bm : HashMap BlockId Block) (b0 : BlockId) : Except BackError BlockId := do
    let mut seen : HashSet BlockId := {}
    let mut b := b0
    -- 鎖は高々ブロック数の長さ
    for _ in [0:f.blocks.size + 1] do
      let some blk := bm[b]? | throw (.missingBlock f.name b)
      match blk.term with
      | .jump nxt =>
        if b == f.entry || !blk.body.isEmpty || seen.contains b then return b
        seen := seen.insert b
        b := nxt
      | _ => return b
    return b
  for b0 in f.blocks do
    let blk := bm[b0.id]!
    match blk.term with
    | .jump t =>
      let t' ← final bm t
      bm := bm.insert blk.id { blk with term := .jump t' }
    | .branch r a c th el =>
      let th' ← final bm th
      let el' ← final bm el
      let term := if th' == el' then Term.jump th' else Term.branch r a c th' el'
      bm := bm.insert blk.id { blk with term := term }
    | .ret _ => pure ()
  return { f with blocks := f.blocks.map fun b => bm[b.id]! }

/-- -O0 の整形：ジャンプの短絡、到達不能ブロックの除去。 -/
def tidy (f : Function) : Except BackError Function := do
  removeUnreachable (← threadJumps f)

/-- なるべく多くのジャンプが落下になる順。貪欲なトレース：置いたブロックから、
    まだ置いていない好みの後継（分岐の else、ジャンプの先）へ続ける。 -/
def layout (f : Function) : Except BackError (Array BlockId) := do
  let bm := blockMap f
  let mut order : Array BlockId := #[]
  let mut placed : HashSet BlockId := {}
  for start in (← reachable f) do
    let mut b := start
    for _ in [0:f.blocks.size + 1] do
      if placed.contains b then break
      order := order.push b
      placed := placed.insert b
      match bm[b]!.term with
      | .branch _ _ _ _ e => b := e
      | .jump t => b := t
      | .ret _ => break
  return order

end SableC.Cfg
