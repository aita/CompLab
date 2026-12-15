/-
  Loads：冗長な load の除去（メモリの値番号づけ、doc/21-backopt.md §10、H）。Python の `opt/loads.py`。

  場所は（錨、オフセット、幅）。錨は基底をコピーと定数の足し引きで遡った temp で、
  それが `addr G.x` か `frameaddr slot s` で定まるなら大域・スロットという「もの」になる。
  ブロックは支配木の前順に見て、直接支配者の出口の表から、その間の領域の store が
  書きうる場所（呼出しがあれば全て）を忘れて始める。
-/
import SableC.Opt.Dom

namespace SableC.Opt

open Std

/-- 場所の「もの」：大域、フレームのスロット（基底のフレームポインタ、今のフレームは -1）、知らない temp。 -/
inductive Obj where
  | addr (sym : String)
  | frame (slot : SlotId) (base : Int)
  | temp (t : Temp)
  deriving BEq, Hashable, Inhabited

/-- 場所：もの、オフセット、幅。 -/
structure MemLoc where
  obj : Obj
  off : Int
  width : Nat
  deriving BEq, Hashable, Inhabited

namespace Loads

/-- 領域の上限（越えたら空の表で始める）。 -/
def REGION_MAX : Nat := 256
/-- 錨からのオフセットの上限。 -/
def OFFSET_MAX : Int := 2 ^ 31

private def inRange (x : Int) : Bool := -OFFSET_MAX < x && x < OFFSET_MAX

/-- 二つの場所が重なりうるか。 -/
def mayAlias (a b : MemLoc) : Bool :=
  if !(inRange a.off && inRange b.off) then true          -- 番地ほども大きいオフセット：何でも
  else if a.obj == b.obj then a.off < b.off + b.width && b.off < a.off + a.width
  else match a.obj, b.obj with
    | .temp _, _ | _, .temp _ => true
    | .frame _ x, .frame _ y => x != y   -- 二つのスロット：同じフレームなら離れている
    | _, _ => false                       -- 二つの大域、大域とスロット

private def forget (table : HashMap MemLoc Operand) (w : MemLoc) : HashMap MemLoc Operand :=
  table.filter fun k _ => !mayAlias k w

/-- y に x を通らずに届くブロック（y 自身は閉路を通るときだけ）。多すぎれば none。 -/
def region (preds : HashMap BlockId (Array BlockId)) (x y : BlockId) : Option (HashSet BlockId) := Id.run do
  let mut seen : HashSet BlockId := {}
  let mut work := (preds.getD y #[]).filter (· != x)
  while h : work.size > 0 do
    let b := work[work.size - 1]
    work := work.pop
    if seen.contains b then continue
    seen := seen.insert b
    if seen.size > REGION_MAX then return none
    work := work ++ (preds.getD b #[]).filter fun p => p != x && !seen.contains p
  return some seen

end Loads

open Loads in
/-- 冗長な load をコピーに置き換える（Python の `loadvn`）。 -/
def loadvn (f0 : Fn) : Fn × Bool := Id.run do
  let d := dominators f0
  let mut defsOf : HashMap Temp Quad := {}
  for x in f0.blockList do
    for q in x.body do
      for t in defs q do defsOf := defsOf.insert t q
  let fuel := defsOf.size + 1
  let loc (base0 : Temp) (off0 : Int) (width : Nat) : MemLoc := Id.run do
    let mut base := base0
    let mut off := off0
    for _ in [0:fuel] do
      match defsOf[base]? with
      | some (.copy _ (.temp s)) => base := s
      | some (.bin _ op (.temp a) (.imm v)) =>
        if op == .add || op == .sub then
          let c := if op == .add then v else -v
          if !(inRange c && inRange (off + c)) then break
          base := a
          off := off + c
        else break
      | _ => break
    let obj := match defsOf[base]? with
      | some (.addr _ sym) => Obj.addr sym
      | some (.frameAddr _ (some s) b) => Obj.frame s (match b with | some b => (b : Int) | none => -1)
      | _ => Obj.temp base
    return { obj, off, width }
  -- effects[b]：b の store が書く場所。呼出しがあれば none
  let mut effects : HashMap BlockId (Option (Array MemLoc)) := {}
  for b in d.rpo do
    let mut eff : Option (Array MemLoc) := some #[]
    for q in (f0.blk b).body do
      match q with
      | .call .. => eff := none; break
      | .store base off _ w => eff := eff.map (·.push (loc base off w))
      | _ => pure ()
    effects := effects.insert b eff
  let mut f := f0
  let mut exitTables : HashMap BlockId (HashMap MemLoc Operand) := {}
  let mut changed := false
  for y in d.preorder do
    let mut table : HashMap MemLoc Operand := {}
    if y != d.entry then
      let x := d.idom.getD y y
      if let some reg := region d.preds x y then
        table := exitTables.getD x {}
        for r in reg do
          match effects.getD r none with
          | none => table := {}; break
          | some eff =>
            for w in eff do table := forget table w
            if table.isEmpty then break
    let blk := f.blk y
    let mut body : Array Quad := #[]
    for q in blk.body do
      match q with
      | .load dst base off w =>
        let k := loc base off w
        match table[k]? with
        | some v =>
          body := body.push (.copy dst v)
          changed := true
          continue
        | none => table := table.insert k (.temp dst)
      | .store base off src w =>
        let k := loc base off w
        table := forget table k
        if w == 8 then table := table.insert k src
        else if let .imm v := src then table := table.insert k (.imm (v % 256))
      | .call .. => table := {}
      | _ => pure ()
      body := body.push q
    f := f.set { blk with body }
    exitTables := exitTables.insert y table
  return (f, changed)

end SableC.Opt
