/-
  Dse：死んだ store の除去（doc/05-scalar.md §9）。Python の `opt/dse.py`。

  教科書：メモリの場所の上の、後ろ向きのデータフロー問題（Muchnick §18.10、Cooper・Torczon §10.2）。
  場所と別名は `Loads` のもの（`memLoc`）。入口は `dse`。

  読む者を全てコンパイラが知っているメモリだけを見る：自分のフレームのスロットで、番地が load・store の
  基底にしか行かないもの（フレームポインタを入れ子の手続きに渡さない関数で）と、定数のオフセットの大域。
  各点で死んでいるバイト（どの道でも読まれる前に書かれる、または（自分のスロットは）ret まで読まれない）を
  合流で積を取って後ろ向きに解き、最大の不動点を求める。store はそのバイトを足し、load は読みうるバイトを
  除き（ポインタ越しなら大域の全て、オフセットが範囲の外なら全て）、呼出しは大域のバイトを除く。
  直後で書くバイトが全て死んでいる store を消す。バイトの集合は自然数のビットで持つ（Python の int と同じ）。
-/
import SableC.Opt.Loads

namespace SableC.Opt

open Std Loads

namespace Dse

/-- 場所を引く関数（`memLoc`）。 -/
abbrev Locator := Temp → Int → Nat → MemLoc

/-- `q` は、自分のスロット `o` の番地 `t` を番地としてだけ使うか：load か store の基底、または
    `memLoc` が `o` までたどるコピーか和の始まり。 -/
def passesOn (q : Quad) (t : Temp) (o : Obj) (slotOf : Temp → Option Obj) : Bool :=
  match q with
  | .load .. => true
  | .store _ _ src _ => src != .temp t
  | .copy d _ | .bin d .. => slotOf d == some o
  | _ => false

/-- 自分の load と store のほかには誰も届かない、f のフレームのスロット（`Loads` のもの）。f が
    フレームを渡すなら無い。 -/
def ownSlots (f : Fn) (loc : Locator) : HashSet Obj := Id.run do
  let quads := f.blockList.foldl (fun a x => a ++ x.body) #[]
  if quads.any (fun q => match q with | .frameAddr _ none _ => true | _ => false) then return {}
  let slotOf (t : Temp) : Option Obj :=
    match (loc t 0 8).obj with
    | .frame s b => if b == -1 then some (.frame s (-1)) else none
    | _ => none
  let slotIds : HashSet SlotId := f.slots.foldl (fun h sl => h.insert sl.id) {}
  let mut slots : HashSet Obj := {}
  for q in quads do
    if let .frameAddr d (some s) none := q then
      if slotIds.contains s then
        if let some o := slotOf d then slots := slots.insert o
  let mut escaped : HashSet Obj := {}
  for x in f.blockList do
    for p in x.phis do
      for t in phiUses p do
        if let some o := slotOf t then escaped := escaped.insert o
    for q in x.body do
      for t in uses q do
        if let some o := slotOf t then
          if !passesOn q t o slotOf then escaped := escaped.insert o
    for t in termUses x.term do
      if let some o := slotOf t then escaped := escaped.insert o
  return slots.fold (fun h o => if escaped.contains o then h else h.insert o) {}

/-- `w` は読む者を知っている場所か：自分のスロットか大域の、範囲の中のオフセット。 -/
def tracked (own : HashSet Obj) (w : MemLoc) : Bool :=
  inRange w.off && (own.contains w.obj || match w.obj with | .addr _ => true | _ => false)

/-- 追う store の書くバイトの番号（ビット k がバイト k）と、大域のバイト全て、自分のスロットのバイト全て。 -/
structure Bytes where
  index : HashMap (Obj × Int) Nat := {}
  globals : Nat := 0
  slots : Nat := 0

namespace Bytes

/-- store の場所のバイトに番号を振る。 -/
def ofStores (stores : Array MemLoc) (own : HashSet Obj) : Bytes := Id.run do
  let mut index : HashMap (Obj × Int) Nat := {}
  for w in stores do
    for k in [0:w.width] do
      let key := (w.obj, w.off + k)
      if !index.contains key then index := index.insert key index.size
  let mut globals := 0
  let mut slots := 0
  for ((o, _), i) in index.toList do
    if own.contains o then slots := slots ||| (1 <<< i) else globals := globals ||| (1 <<< i)
  return { index, globals, slots }

/-- 全てのバイト。 -/
def all (bs : Bytes) : Nat := bs.globals ||| bs.slots

/-- 場所 `w` のバイト。 -/
def of (bs : Bytes) (w : MemLoc) : Nat := Id.run do
  let mut out := 0
  for k in [0:w.width] do
    if let some i := bs.index[(w.obj, w.off + k)]? then out := out ||| (1 <<< i)
  return out

end Bytes

/-- `a` から `b` のビットを除いたもの。 -/
def clear (a b : Nat) : Nat := a - (a &&& b)

/-- `q` の直後で死んでいるバイトから、直前で死んでいるバイト。 -/
def transfer (loc : Locator) (own : HashSet Obj) (bs : Bytes) (q : Quad) (dead : Nat) : Nat :=
  match q with
  | .store b x _ w => let k := loc b x w; if tracked own k then dead ||| bs.of k else dead
  | .load _ b x w =>
    let k := loc b x w
    if !inRange k.off then 0
    else match k.obj with
      | .temp _ => clear dead bs.globals
      | _ => clear dead (bs.of k)
  | .call .. => clear dead bs.globals
  | _ => dead

/-- ブロック `b` の出口で死んでいるバイト：全ての後継の入口で死んでいるもの（ret では自分のスロットの全て）。 -/
def deadOut (f : Fn) (bs : Bytes) (deadIn : HashMap BlockId Nat) (b : BlockId) : Nat :=
  match (f.blk b).term with
  | .ret _ => bs.slots
  | t => (successors t).foldl (fun out s => out &&& deadIn.getD s 0) bs.all

/-- 各ブロックの入口で死んでいるバイト：最大の不動点。変わらなくなるまで後順に回る。 -/
def solve (f : Fn) (rpo : Array BlockId) (loc : Locator) (own : HashSet Obj) (bs : Bytes) :
    HashMap BlockId Nat := Id.run do
  let mut deadIn : HashMap BlockId Nat := rpo.foldl (fun m b => m.insert b bs.all) {}
  let mut changed := true
  -- 止まる：各ブロックの集合は減るだけで（転送は単調）、有限なので不動点に着く（Python と同じ while）
  while changed do
    changed := false
    for b in rpo.reverse do
      let dead := (f.blk b).body.foldr (transfer loc own bs) (deadOut f bs deadIn b)
      if dead != deadIn.getD b 0 then
        deadIn := deadIn.insert b dead
        changed := true
  return deadIn

end Dse

open Dse in
/-- 自分のスロットと大域への、死んだ store を除く（Python の `dse`）。 -/
def dse (f0 : Fn) : Fn × Bool := Id.run do
  let mut defsOf : HashMap Temp Quad := {}
  for x in f0.blockList do
    for q in x.body do
      for t in defs q do defsOf := defsOf.insert t q
  let loc := memLoc defsOf
  let own := ownSlots f0 loc
  let stores := f0.blockList.foldl (init := #[]) fun a x => x.body.foldl (init := a) fun a q =>
    match q with
    | .store b o _ w => let k := loc b o w; if tracked own k then a.push k else a
    | _ => a
  let bs := Bytes.ofStores stores own
  if bs.index.isEmpty then return (f0, false)
  let rpo := f0.reachable
  let deadIn := solve f0 rpo loc own bs
  let mut f := f0
  let mut changed := false
  for b in rpo do
    let x := f.blk b
    let mut dead := deadOut f0 bs deadIn b
    let mut kept : Array Quad := #[]
    for q in x.body.reverse do
      if let .store base off _ w := q then
        let k := loc base off w
        if tracked own k && (bs.of k &&& dead) == bs.of k then
          changed := true
          continue
      dead := transfer loc own bs q dead
      kept := kept.push q
    f := f.set { x with body := kept.reverse }
  return (f, changed)

end SableC.Opt
