/-
  Loads：冗長な読み出しの除去（読み出しの値番号付け、doc/21-backopt.md §10、H）。Python の `opt/loads.py`。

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

namespace Loads

/-- load・store の場所（Python の `loadvn` の `loc`）：基底を、コピーと定数の足し引きで遡った錨と
    オフセットに。錨が `addr G.x` か `frameAddr slot s` で定まるなら、大域・スロットという「もの」。 -/
def memLoc (defsOf : HashMap Temp Quad) (base0 : Temp) (off0 : Int) (width : Nat) : MemLoc := Id.run do
  let mut base := base0
  let mut off := off0
  -- 定義の鎖を遡る：定義の数の分で足りる
  let bound := defsOf.size + 1
  for step in [0:bound + 1] do
    if step == bound then return fuelOut "Loads.loc"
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

/-- 各ブロックの store が書く場所（呼出しがあれば `none`：何でも書きうる）。 -/
private def storeEffects (f : Fn) (rpo : Array BlockId) (loc : Temp → Int → Nat → MemLoc) :
    HashMap BlockId (Option (Array MemLoc)) := Id.run do
  let mut effects : HashMap BlockId (Option (Array MemLoc)) := {}
  for b in rpo do
    let mut eff : Option (Array MemLoc) := some #[]
    for q in (f.blk b).body do
      match q with
      | .call .. => eff := none; break
      | .store base off _ w => eff := eff.map (·.push (loc base off w))
      | _ => pure ()
    effects := effects.insert b eff
  return effects

/-- ブロック `y` の入口の表：直接支配者 `x` の出口の表から、`x` から `y` への道の上で書かれうる
    場所を忘れたもの。道の上に呼出しがあるか、道が多すぎれば空の表。 -/
private def entryTable (d : DomInfo) (effects : HashMap BlockId (Option (Array MemLoc)))
    (exitTables : HashMap BlockId Table) (y : BlockId) : Table := Id.run do
  if y == d.entry then return {}
  let x := d.idom.getD y y
  let some reg := region d.preds x y | return {}
  let mut table := exitTables.getD x {}
  for r in reg do
    match effects.getD r none with
    | none => return {}
    | some eff =>
      for w in eff do table := table.forget w
      if table.vals.isEmpty then break
  return table

/-- 1 ブロックの値番号付け：表にある場所の load をコピーにし、store は書いた値を表に入れる。
    返すのは新しい本体、出口の表、変えたか。 -/
private def numberBlock (blk : OBlock) (table0 : Table) (loc : Temp → Int → Nat → MemLoc) :
    Array Quad × Table × Bool := Id.run do
  let mut table := table0
  let mut changed := false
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
  return (body, table, changed)

end Loads

open Loads in
/-- 冗長な load をコピーに置き換える（Python の `loadvn`）：支配木を前順にたどり、各ブロックで
    入口の表（`entryTable`）から値番号を付ける（`numberBlock`）。 -/
def loadvn (f0 : Fn) : Fn × Bool := Id.run do
  let d := dominators f0
  let mut defsOf : HashMap Temp Quad := {}
  for x in f0.blockList do
    for q in x.body do
      for t in defs q do defsOf := defsOf.insert t q
  let loc := memLoc defsOf
  let effects := storeEffects f0 d.rpo loc
  let mut f := f0
  let mut exitTables : HashMap BlockId Table := {}
  let mut changed := false
  for y in d.preorder do
    let blk := f.blk y
    let (body, table, ch) := numberBlock blk (entryTable d effects exitTables y) loc
    f := f.set { blk with body }
    exitTables := exitTables.insert y table
    changed := changed || ch
  return (f, changed)

/-- 書くだけで読まないフレームのスロットへの store を除く（Python の `loads.deadslots`）。
    `loadvn` が局所のレコードの読み出しを書いた値のコピーにすると、残るのは store だけになる。
    スロットの `FrameAddr` がこの関数の中で全て基底なしで、その temp が store の基底にしか使われない
    （store される値、引数、比較、コピーにならない）なら除く。関数が自分のフレームポインタ（スロットなしの
    `FrameAddr`）を静的リンクとして渡すときだけ他の手続きがスロットに届くので、そのときは何も除かない。
    スロット自身はフレームに残す：入れ子の手続きは（このフレームでは呼ばれなくても）その名前を使う。 -/
def deadslots (f0 : Fn) : Fn × Bool := Id.run do
  let mut named : HashMap SlotId (Array Temp) := {}
  for x in f0.blockList do
    for q in x.body do
      match q with
      | .frameAddr _ none _ => return (f0, false)
      | .frameAddr d (some s) none => named := named.insert s ((named.getD s #[]).push d)
      | _ => pure ()
  if named.isEmpty then return (f0, false)
  let mut owner : HashMap Temp SlotId := {}
  for (s, ts) in named.toList do
    for t in ts do owner := owner.insert t s
  let mut bad : HashSet SlotId := {}
  for x in f0.blockList do
    for p in x.phis do
      for t in p.dst :: phiUses p do
        if let some s := owner[t]? then bad := bad.insert s
    for q in x.body do
      match q with
      | .frameAddr _ (some _) none => pure ()
      | _ =>
        let ok := match q with
          | .store _ _ src _ => match src with | .temp t => !owner.contains t | _ => true
          | _ => false
        for t in (if ok then [] else uses q) ++ defs q do
          if let some s := owner[t]? then bad := bad.insert s
    for t in termUses x.term do
      if let some s := owner[t]? then bad := bad.insert s
  let slotIds : HashSet SlotId := f0.slots.foldl (fun h sl => h.insert sl.id) {}
  let dead : HashSet SlotId := named.fold (fun h s _ => if !bad.contains s && slotIds.contains s then h.insert s else h) {}
  if dead.isEmpty then return (f0, false)
  let gone : HashSet Temp := dead.fold (fun h s => (named.getD s #[]).foldl (·.insert ·) h) {}
  let mut f := f0
  for b in f.order do
    f := f.modify b fun y => { y with body := y.body.filter fun q => match q with
      | .store b .. => !gone.contains b
      | .frameAddr d .. => !gone.contains d
      | _ => true }
  return (f, true)

end SableC.Opt
