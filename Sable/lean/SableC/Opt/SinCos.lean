/-
  SinCos：同じ値の Sin と Cos を 1 つの呼出しにする（doc/23-real.md §6）。Python の `opt/sincos.py`。

  SysReal の `SinCos(x, c)` は x を 1 度だけ π/2 の倍数で減らし、`Sin(x)` を返して `Cos(x)` を c に置く。
  中身は Sin と Cos を並べて書いたものなので、2 つの呼出しと同じビットになる。-O で展開の前に、
  1 つのブロックの中の `s := SysReal$Sin(x)` と後の `c := SysReal$Cos(x)`（逆の順でも）で、
  間（前の呼出しの結果も含む）に x への代入がなく、後の結果が間で読み書きされないものを、
  前の呼出しの場所で

      a := frameaddr slot sincos;  s := SysReal$SinCos(x, a);  c := load8 [a]

  にし、後の呼出しを消す。スロットは手続きに 1 つ。
-/
import SableC.Opt.Fn

namespace SableC.Opt

open Std

namespace SinCos

def SIN : String := "SysReal$Sin"
def COS : String := "SysReal$Cos"
def SINCOS : String := "SysReal$SinCos"

/-- Sin と Cos の、相手。 -/
def other (fn : String) : Option String :=
  if fn == SIN then some COS else if fn == COS then some SIN else none

/-- 引数 1 つで結果のある Sin・Cos の呼出し：（手続き、引数、結果）。 -/
def trig : Quad → Option (String × Operand × Temp)
  | .call (some d) fn [x] _ => if (other fn).isSome then some (fn, x, d) else none
  | _ => none

/-- 呼出しの結果（他は none）。 -/
def callDst : Quad → Option Temp
  | .call d .. => d
  | _ => none

/-- `body[i..j-1]` が temp d を読みも書きもしないか。 -/
def freeBetween (body : Array Quad) (i j : Nat) (d : Temp) : Bool :=
  (List.range (j - i)).all fun k => let q := body[i + k]!; !(uses q).contains d && !(defs q).contains d

/-- ブロックの組を、フレームのスロット `slot` で書き換える。書き換えた数も返す。 -/
def pairBlock (f0 : Fn) (b : BlockId) (slot : SlotId) : Fn × Nat := Id.run do
  let mut f := f0
  let mut body := (f.blk b).body
  let mut n := 0
  -- （手続き、引数）→ まだ組になっていない前の呼出しの位置
  let mut open_ : Array ((String × Operand) × Nat) := #[]
  let mut j := 0
  -- 1 周ごとに body.size - j が 1 減る（組にすると body は 1 つ伸び、j は 2 進む）
  for _ in [0:2 * body.size + 2] do
    if j ≥ body.size then break
    let q := body[j]!
    let mut paired := false
    if let some (fn, x, d) := trig q then
      let key := ((other fn).getD "", x)
      if let some (_, i) := open_.find? (·.1 == key) then
        if freeBetween body i j d then
          let some (ffn, _, fd) := trig body[i]! | pure ()
          let (s, c) := if ffn == SIN then (fd, d) else (d, fd)
          let (a, f') := f.newTemp
          f := f'
          let without := (body.extract 0 j) ++ (body.extract (j + 1) body.size)
          body := (without.extract 0 i) ++ #[.frameAddr a (some slot) none, .call (some s) SINCOS [x, .temp a] none,
            .load c a 0 8] ++ (without.extract (i + 1) without.size)
          -- 消した呼出しは d を定義した：d を引数とする呼出しは、もう組にできない
          open_ := open_.filterMap fun (k, v) =>
            if k == key || k.2 == .temp d then none else some (k, if v > i then v + 2 else v)
          n := n + 1
          j := j + 2
          paired := true
    if !paired then
      for t in defs q do
        open_ := open_.filter fun ((_, x), v) => x != .temp t && callDst body[v]! != some t
      if let some (fn, x, d) := trig q then
        if x != .temp d && !(open_.any (·.1 == (fn, x))) then open_ := open_.push ((fn, x), j)
      j := j + 1
  f := f.modify b fun y => { y with body }
  return (f, n)

end SinCos

/-- 全ての手続きの Sin と Cos を組にする（Python の `sincos_module`）。新しい組のある手続きには
    スロット `sincos` を足し、`fsig` に `SysReal$SinCos` がなければ足す。 -/
def sincosModule (fns : Array Fn) (fsig : HashMap String FSig) : Array Fn × HashMap String FSig := Id.run do
  let mut slot : SlotId := fns.foldl (fun a f => f.slots.foldl (fun a s => max a (s.id + 1)) a) 0
  let mut out : Array Fn := #[]
  let mut fsig := fsig
  for f0 in fns do
    let mut f := f0
    let mut n := 0
    for b in f0.order do
      let (f', k) := SinCos.pairBlock f b slot
      f := f'
      n := n + k
    if n > 0 then
      f := { f with slots := f.slots.push { id := slot, size := 8, align := 8, name := "sincos" } }
      if !fsig.contains SinCos.SINCOS then fsig := fsig.insert SinCos.SINCOS ([true, false], true)
      slot := slot + 1
    out := out.push f
  return (out, fsig)

end SableC.Opt
