/-
  Loads：冗長な load の除去（メモリの値番号づけ、doc/21-backopt.md §10、H）。Python の `opt/loads.py`。

  場所は（錨、オフセット、幅）。錨は基底をコピーと定数の足し引きで遡った temp で、
  それが `addr G.x` か `frameaddr slot s` で定まるなら大域・スロットという「もの」になる。
  ブロックは支配木の前順に見て、直接支配者の出口の表から、その間の領域の store が
  書きうる場所（呼出しがあれば全て）を忘れて始める。表（`Table`）はもの・オフセットで索引を引くので、
  n 個の store のブロックは O(n^2) でなく O(n)。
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

/-- 他のもの w への store に対して、まとめて消えるか全く消えないかのもの：知らない temp 全部、
  大域全部、基底の同じフレームのスロット。 -/
inductive Group where
  | temp
  | addr
  | frame (base : Int)
  deriving BEq, Hashable, Inhabited

private def groupOf : Obj → Group
  | .temp _ => .temp
  | .addr _ => .addr
  | .frame _ b => .frame b

/-- load の表：場所 → そこの値。`forget w` が消すものと w 自身のものの 15 個のオフセットだけを
  見られるよう、もの・オフセットで索引を引く（Python の `_Table`）。 -/
structure Table where
  vals : HashMap MemLoc Operand := {}
  /-- もの → オフセット → そこの場所（幅 1 と 8） -/
  objs : HashMap Obj (HashMap Int (Array MemLoc)) := {}
  groups : HashMap Group (HashSet Obj) := {}
  /-- ±OFFSET_MAX の外のオフセット：何とでも重なりうる -/
  wild : Array MemLoc := #[]
  deriving Inhabited

namespace Table

def put (t : Table) (k : MemLoc) (v : Operand) : Table :=
  if t.vals.contains k then { t with vals := t.vals.insert k v }
  else if !inRange k.off then { t with vals := t.vals.insert k v, wild := t.wild.push k }
  else
    let offs := t.objs.getD k.obj {}
    let objs := t.objs.insert k.obj (offs.insert k.off ((offs.getD k.off #[]).push k))
    let g := groupOf k.obj
    { vals := t.vals.insert k v, objs, groups := t.groups.insert g ((t.groups.getD g {}).insert k.obj),
      wild := t.wild }

private def dropObj (t : Table) (o : Obj) : Table :=
  let vals := (t.objs.getD o {}).fold (init := t.vals) fun vals _ ks => ks.foldl (·.erase ·) vals
  { t with vals, objs := t.objs.erase o }

/-- `mayAlias k w` の場所 k を全て消す。 -/
def forget (t0 : Table) (w : MemLoc) : Table := Id.run do
  let mut t := { t0 with vals := t0.wild.foldl (·.erase ·) t0.vals, wild := #[] }
  if !inRange w.off then return {}
  let gw := groupOf w.obj
  -- 知らない temp は何でもありうる。別のフレームのスロットは今のフレームのものかもしれない
  let drop (g : Group) : Bool := match gw, g with
    | .temp, _ | _, .temp => true
    | .frame a, .frame b => a != b
    | _, _ => false
  for (g, os) in t.groups.toList do
    if drop g then
      let mut left : HashSet Obj := {}
      for o in os do
        if o == w.obj then left := left.insert o
        else t := dropObj t o
      t := { t with groups := if left.isEmpty then t.groups.erase g else t.groups.insert g left }
  match t.objs[w.obj]? with
  | none => return t
  | some offs0 =>
    -- 同じもの：[x, x + 幅) と [w.off, w.off + w.width) が重なる。幅は 1 か 8
    let mut offs := offs0
    let mut vals := t.vals
    for i in [0:w.width + 7] do
      let x := w.off - 7 + i
      if let some ks := offs[x]? then
        let (gone, kept) := ks.partition fun k => mayAlias k w
        vals := gone.foldl (·.erase ·) vals
        offs := if kept.isEmpty then offs.erase x else offs.insert x kept
    if offs.isEmpty then
      let os := (t.groups.getD gw {}).erase w.obj
      return { t with vals, objs := t.objs.erase w.obj,
                      groups := if os.isEmpty then t.groups.erase gw else t.groups.insert gw os }
    return { t with vals, objs := t.objs.insert w.obj offs }

end Table

/-- y に x を通らずに届くブロック（y 自身は閉路を通るときだけ）。多すぎれば none。 -/
def region (preds : HashMap BlockId (Array BlockId)) (x y : BlockId) : Option (HashSet BlockId) := Id.run do
  let mut seen : HashSet BlockId := {}
  let mut work := (preds.getD y #[]).filter (· != x)
  -- 止まる：作業リスト。各要素は印を付けてから積むので、積むのは要素の数（の 2 倍）まで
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
    let fuelBound := fuel
    for fuelStep in [0:fuelBound + 1] do
      if fuelStep == fuelBound then return fuelOut "Loads.loc"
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
  let mut exitTables : HashMap BlockId Table := {}
  let mut changed := false
  for y in d.preorder do
    let mut table : Table := {}
    if y != d.entry then
      let x := d.idom.getD y y
      if let some reg := region d.preds x y then
        table := exitTables.getD x {}
        for r in reg do
          match effects.getD r none with
          | none => table := {}; break
          | some eff =>
            for w in eff do table := table.forget w
            if table.vals.isEmpty then break
    let blk := f.blk y
    let mut body : Array Quad := #[]
    for q in blk.body do
      match q with
      | .load dst base off w =>
        let k := loc base off w
        match table.vals[k]? with
        | some v =>
          body := body.push (.copy dst v)
          changed := true
          continue
        | none => table := table.put k (.temp dst)
      | .store base off src w =>
        let k := loc base off w
        table := table.forget k
        if w == 8 then table := table.put k src
        else if let .imm v := src then table := table.put k (.imm (v % 256))
      | .call .. => table := {}
      | _ => pure ()
      body := body.push q
    f := f.set { blk with body }
    exitTables := exitTables.insert y table
  return (f, changed)

end SableC.Opt
