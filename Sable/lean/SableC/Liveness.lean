/-
  Liveness：機械命令の上の生存解析。Python の `sable/liveness.py`。
  本：doc/08-regalloc.md §1（Appel 10.1 の後ろ向きのデータフロー方程式）。

  流れグラフは命令ごとに 1 節点。後継は `jumps = none` なら次の命令、さもなくば並んだラベル
  （条件分岐は落下先のラベルも持つので、検査器も同じ形で作り直せる）。
  方程式を後ろ向きに不動点まで解く：
    in[n]  = use[n] ∪ (out[n] − def[n])
    out[n] = ∪ { in[s] | s ∈ succ[n] }
  集合は整列した配列で持つ（等しさの比較が安い）。
-/
import SableC.Assem
import Std.Data.HashMap

namespace SableC.Liveness

open Assem Std

/-! 整列した配列による集合 -/

def sortDedup (xs : Array Nat) : Array Nat := Id.run do
  let ys := xs.qsort (· < ·)
  let mut out : Array Nat := #[]
  for y in ys do
    if out.back? != some y then out := out.push y
  return out

/-- 整列した配列の和（併合）。 -/
def union (a b : Array Nat) : Array Nat := Id.run do
  let mut out : Array Nat := Array.mkEmpty (a.size + b.size)
  let mut i := 0
  let mut j := 0
  while i < a.size || j < b.size do
    if j ≥ b.size then
      out := out.push a[i]!; i := i + 1
    else if i ≥ a.size then
      out := out.push b[j]!; j := j + 1
    else
      let x := a[i]!
      let y := b[j]!
      if x < y then out := out.push x; i := i + 1
      else if y < x then out := out.push y; j := j + 1
      else out := out.push x; i := i + 1; j := j + 1
  return out

/-- a − b（b は整列済み） -/
def diff (a b : Array Nat) : Array Nat :=
  if b.isEmpty then a else a.filter fun x => !b.binSearchContains x (· < ·)

/-- 命令ごとの後継の添字。 -/
def successors (code : Array Instr) : Array (List Nat) := Id.run do
  let mut whereL : HashMap String Nat := {}
  for k in [0:code.size] do
    if let .label _ l := code[k]! then
      whereL := whereL.insert l k    -- Python の dict と同じく後のものが勝つ（ラベルは一意）
  let mut succ : Array (List Nat) := Array.mkEmpty code.size
  for k in [0:code.size] do
    match code[k]! with
    | .oper _ _ _ (some js) _ => succ := succ.push (js.filterMap (whereL[·]?))
    | _ => succ := succ.push (if k + 1 < code.size then [k + 1] else [])
  return succ

/-- 各命令の live-out（整列済み）。 -/
def liveness (code : Array Instr) : Array (Array Nat) := Id.run do
  let succ := successors code
  let use := code.map fun i => sortDedup i.uses.toArray
  let dfn := code.map fun i => sortDedup i.defs.toArray
  let n := code.size
  let mut liveIn : Array (Array Nat) := Array.mkArray n #[]
  let mut liveOut : Array (Array Nat) := Array.mkArray n #[]
  let mut changed := true
  while changed do                 -- 後ろ向きの順で数回で収束する
    changed := false
    for r in [0:n] do
      let k := n - 1 - r
      let mut out : Array Nat := #[]
      for s in succ[k]! do
        out := union out liveIn[s]!
      let inn := union use[k]! (diff out dfn[k]!)
      if out != liveOut[k]! || inn != liveIn[k]! then
        liveOut := liveOut.set! k out
        liveIn := liveIn.set! k inn
        changed := true
  return liveOut

end SableC.Liveness
