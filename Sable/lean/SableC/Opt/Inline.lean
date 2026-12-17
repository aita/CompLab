/-
  Inline：SSA の前に -O が消す呼出し（21 章 §5・§8）。Python の `opt/inline.py`。
  （advanced：-O だけ。末尾呼出しの除去と手続きの展開、Appel 15.4 と 15.6。）
  末尾再帰をループにし、このモジュールの小さな手続き（入れ子の手続きも）を呼出し元に展開する。
  ほかの手続きを呼ぶものも展開するが、呼出しグラフの閉路の上のもの（再帰するもの）は展開しない。
-/
import SableC.Opt.Fn

namespace SableC.Opt

open Std

namespace Inline

/-- 展開する手続きの大きさの上限。 -/
def SMALL : Nat := 32
/-- 1 か所からしか呼ばれない入れ子の手続きの上限。 -/
def ONCE : Nat := 128
/-- 呼出し元の大きさの上限。 -/
def BIG : Nat := 1000
/-- 展開の回数の上限。 -/
def ROUNDS : Nat := 4

/-- 命令の数（終端を含む）。 -/
def size (f : Fn) : Nat := f.order.foldl (fun n b => n + (f.blk b).body.size + 1) 0

/-- `t` を定義する本体の命令の数。 -/
def ndefs (g : Fn) (t : Temp) : Nat :=
  g.order.foldl (fun n b => (g.blk b).body.foldl (fun n q => if (defs q).contains t then n + 1 else n) n) 0

/-- ブロックにある、自分自身への末尾呼出しの位置。 -/
def tailTarget (f : Fn) (blk : OBlock) : Option Nat := Id.run do
  let mut ret := blk.term
  if let .jump t := ret then
    let e := f.blk t
    if !e.body.isEmpty || !e.phis.isEmpty then return none
    ret := e.term
  let .ret v0 := ret | return none
  let mut v := v0
  let mut k : Int := blk.body.size - 1
  if k ≥ 0 then
    if let .copy d s := blk.body[k.toNat]! then
      if v != some (.temp d) then return none
      v := some s
      k := k - 1
  if k < 0 then return none
  let .call dst fn _ link := blk.body[k.toNat]! | return none
  if fn != f.name || link != f.link.map Operand.temp then return none
  if dst.isNone != v.isNone then return none
  if let some d := dst then
    if v != some (.temp d) then return none
  return some k.toNat

/-- 自分自身への末尾呼出しをジャンプに。ジャンプにした数も返す（`--stats` の tail）。 -/
def tailrec (f0 : Fn) : Fn × Nat := Id.run do
  if !f0.slots.isEmpty || f0.blockList.any (·.body.any fun q => match q with | .frameAddr _ _ none => true | _ => false) then
    return (f0, 0)
  let sites := f0.order.filterMap fun b => (tailTarget f0 (f0.blk b)).map (b, ·)
  if sites.isEmpty then return (f0, 0)
  let mut f := f0
  let entry := f.blk f.entry
  let (start, f') := f.newBlock
  f := f'.set { id := start, body := entry.body, term := entry.term }
  f := f.set { entry with body := #[], term := .jump start }
  for (b, k) in sites do
    let bb := if b == f.entry then start else b
    let blk := f.blk bb
    let .call _ _ args _ := blk.body[k]! | continue
    let mut fresh := #[]
    for _ in args do
      let (t, f') := f.newTemp
      f := f'
      fresh := fresh.push t
    let cs := (fresh.toList.zip args).map (fun (t, a) => Quad.copy t a) ++
      (f.params.zip fresh.toList).map (fun (p, t) => Quad.copy p (.temp t))
    f := f.set { blk with body := blk.body.extract 0 k ++ cs.toArray, term := .jump start }
  return (f.tidy, sites.size)

/-- 各手続きを呼ぶ命令の数。 -/
def callSites (fns : Array Fn) : HashMap String Nat :=
  fns.foldl (init := {}) fun m f => f.blockList.foldl (init := m) fun m x => x.body.foldl (init := m) fun m q =>
    match q with
    | .call _ fn _ _ => m.insert fn (m.getD fn 0 + 1)
    | _ => m

/-- 静的リンクを、スロットの `FrameAddr` の基底にしか使わないか。 -/
def linkOnlyAsBase (g : Fn) : Bool := Id.run do
  let some l := g.link | return true
  for x in g.blockList do
    for q in x.body do
      if (uses q).contains l then
        match q with
        | .frameAddr _ (some _) _ => pure ()
        | _ => return false
      if (defs q).contains l then return false
    if (termUses x.term).contains l then return false
  return !g.params.contains l

/-- `g` が呼ぶ手続き。 -/
def callees (g : Fn) : Array String :=
  g.blockList.foldl (init := #[]) fun acc x => x.body.foldl (init := acc) fun acc q =>
    match q with
    | .call _ fn _ _ => if acc.contains fn then acc else acc.push fn
    | _ => acc

/-- 自分を（直接か、このモジュールのほかの手続きを通して）呼びうる手続き：呼出しグラフの閉路の上にあるもの。 -/
def recursive (fns : Array Fn) : HashSet String := Id.run do
  let calls : HashMap String (Array String) := fns.foldl (init := {}) fun m g => m.insert g.name (callees g)
  let mut out : HashSet String := {}
  for g in fns do
    let mut seen : HashSet String := {}
    let mut todo := calls.getD g.name #[]
    -- どの名前も 1 度しか積まないので、`calls` の辺の数だけ回れば尽きる
    for _ in [0:(fns.foldl (fun n f => n + (calls.getD f.name #[]).size) 0) + 1] do
      let some h := todo.back? | break
      todo := todo.pop
      if h == g.name then
        out := out.insert g.name
        break
      if seen.contains h || !calls.contains h then continue
      seen := seen.insert h
      todo := todo ++ calls.getD h #[]
  return out

/-- 展開してよい `g` の命令の数の上限：1 か所からしか呼ばれない入れ子の手続きは `ONCE`、ほかは `SMALL`。 -/
def bound (g : Fn) (sites : HashMap String Nat) : Nat :=
  if g.link.isSome && sites.getD g.name 0 == 1 then ONCE else SMALL

/-- 展開できる手続き（名前から `fns` の添字と `bound` へ）。呼出しを含んでもよいが、再帰するものは除く。 -/
def inlinable (fns : Array Fn) (exports : Array String) (main : String) : HashMap String (Nat × Nat) := Id.run do
  let sites := callSites fns
  let cycles := recursive fns
  let mut out := {}
  for i in [0:fns.size] do
    let g := fns[i]!
    let limit := bound g sites
    if exports.contains g.name || g.name == main || !g.slots.isEmpty || size g > limit then continue
    if cycles.contains g.name then continue
    if g.blockList.any (·.body.any fun q => match q with
        | .frameAddr _ _ none => true | _ => false) then continue
    if g.link.isSome && !linkOnlyAsBase g then continue
    if g.link.isNone && g.blockList.any (·.body.any fun q => match q with | .frameAddr .. => true | _ => false) then
      continue
    out := out.insert g.name (i, limit)
  return out

/-- 呼出し `blk.body[k]` の静的リンク `link` が、`f` 自身のフレームポインタか。 -/
def ownFrame (f : Fn) (blk : OBlock) (k : Nat) (link : Operand) : Bool := Id.run do
  let .temp l := link | return false
  let d := (blk.body.extract 0 k).reverse.find? fun q => (defs q).contains l
  let some (.frameAddr _ none none) := d | return false
  return ndefs f l == 1

/-- `f` の入口が静的リンクを書くスロット（ほかに書くものがなく、読むのは 8 バイトのオフセット 0 だけ）。 -/
def linkSlot (fns : Array Fn) (f : Fn) : Option SlotId := Id.run do
  let some link := f.link | return none
  let entry := f.blk f.entry
  let mut found : Option SlotId := none
  for q in entry.body do
    if let .store b 0 (.temp src) 8 := q then
      if src == link then
        let d := entry.body.find? fun x => match x with | .frameAddr d _ _ => d == b | _ => false
        if let some (.frameAddr _ (some s) none) := d then
          found := some s
          break
  let some slot := found | return none
  let mut stores := 0
  for g in fns do
    let mut addrs : HashSet Temp := {}
    for x in g.blockList do
      for q in x.body do
        if let .frameAddr d (some s) _ := q then
          if s == slot then addrs := addrs.insert d
    for x in g.blockList do
      for q in x.body do
        match q with
        | .store b o s w =>
          if addrs.contains b then
            stores := stores + 1
            if s != .temp link || g.name != f.name || o != 0 || w != 8 then return none
          else if (uses q).any addrs.contains then return none
        | .load _ b o w =>
          if addrs.contains b then
            if o != 0 || w != 8 then return none
          else if (uses q).any addrs.contains then return none
        | _ => if (uses q).any addrs.contains then return none
      if (termUses x.term).any addrs.contains then return none
  return if stores == 1 then some slot else none

private abbrev RenM := StateM (Fn × HashMap Temp Temp)

private def temp : Operand → RenM Operand
  | .imm v => pure (.imm v)
  | .temp t => do
    let (f, m) ← get
    match m[t]? with
    | some n => pure (.temp n)
    | none =>
      let (n, f) := f.newTemp
      set (f, m.insert t n)
      pure (.temp n)

private def tempT (t : Temp) : RenM Temp := do
  match ← temp (.temp t) with
  | .temp n => pure n
  | .imm _ => pure t

/-- 呼出し `f.blk b |>.body[k]` を `g` の写しで置き換える。呼出しの後のブロックを返す。 -/
def inlineCall (f0 : Fn) (b : BlockId) (k : Nat) (g : Fn) (lslot : Option SlotId) : Fn × BlockId := Id.run do
  let blk := f0.blk b
  let .call cdst _ cargs _ := blk.body[k]! | return (f0, b)
  let (after, f) := f0.newBlock
  let f := f.set { id := after, body := blk.body.extract (k + 1) blk.body.size, term := blk.term }
  let mut parent : HashSet Temp := {}
  if let some gl := g.link then
    for x in g.blockList do
      for q in x.body do
        if let .frameAddr d s (some base) := q then
          if base == gl && s == lslot && lslot.isSome then parent := parent.insert d
  let mut f := f
  let mut bmap : HashMap BlockId BlockId := {}
  for gb in g.order do
    let (nb, f') := f.newBlock
    f := f'
    bmap := bmap.insert gb nb
  let mut temps : HashMap Temp Temp := {}
  for gb in g.order do
    let x := g.blk gb
    let mut body : Array Quad := #[]
    for q in x.body do
      if let (some gl, .frameAddr d s (some base)) := (g.link, q) then
        if base == gl then
          if parent.contains d then continue
          let (dn, (f', t')) := (tempT d).run (f, temps)
          f := f'; temps := t'
          body := body.push (.frameAddr dn s none)
          continue
      if let .load d base _ _ := q then
        if parent.contains base then
          let fl := f.link.getD 0
          if !temps.contains d && ndefs g d == 1 then temps := temps.insert d fl
          else
            let (dn, (f', t')) := (tempT d).run (f, temps)
            f := f'; temps := t'
            body := body.push (.copy dn (.temp fl))
          continue
      let act : RenM Quad := do
        let c ← mapOperandsM temp q
        match c with
        | .bin .. | .copy .. | .load .. | .addr .. | .frameAddr .. | .call (some _) .. =>
          match def? c with
          | some d => return setDst c (← tempT d)
          | none => return c
        | c => return c
      let (c, (f', t')) := act.run (f, temps)
      f := f'; temps := t'
      body := body.push c
    let actT : RenM (Array Quad × Term) := do
      match x.term with
      | .ret v =>
        match cdst, v with
        | some d, some v => return (#[.copy d (← temp v)], .jump after)
        | _, _ => return (#[], .jump after)
      | .jump t => return (#[], .jump (bmap.getD t t))
      | .branch r a c th el =>
        let a ← temp a
        let c ← temp c
        return (#[], .branch r a c (bmap.getD th th) (bmap.getD el el))
    let ((extra, term), (f', t')) := actT.run (f, temps)
    f := f'; temps := t'
    f := f.set { id := bmap[gb]!, body := body ++ extra, term }
  let (params, (f', _)) := (g.params.mapM fun p => temp (.temp p)).run (f, temps)
  f := f'
  let cs := (params.zip cargs).filterMap fun (p, a) => match p with
    | .temp p => some (Quad.copy p a)
    | .imm _ => none
  let blk := f.blk b
  f := f.set { blk with body := blk.body.extract 0 k ++ cs.toArray, term := .jump (bmap.getD g.entry g.entry) }
  return (f, after)

/-- 書かれるだけのスロット（どの展開した手続きももう読まないリンクのスロットなど）を、その store ごと消す。 -/
def dropWrittenOnly (fns : Array Fn) (fi : Nat) : Fn × Nat := Id.run do
  let f0 := fns[fi]!
  -- スロット → それを指す FrameAddr（どの手続きにあるか、基底があるか、定義先）
  let mut named : HashMap SlotId (Array (Nat × Bool × Temp)) := {}
  for gi in [0:fns.size] do
    for x in fns[gi]!.blockList do
      for q in x.body do
        if let .frameAddr d (some s) base := q then
          named := named.insert s ((named.getD s #[]).push (gi, base.isSome, d))
  let mut f := f0
  let mut gone := 0
  for sl in (f0.slots.map (·.id)).qsort (· < ·) do
    let fas := named.getD sl #[]
    if fas.any fun (gi, based, _) => gi != fi || based then continue
    let mine : HashSet Temp := fas.foldl (fun s (_, _, d) => s.insert d) {}
    let mut ok := true
    for x in f.blockList do
      for q in x.body do
        if !(uses q).any mine.contains then continue
        match q with
        | .store b _ s _ => if !(mine.contains b && !(match s with | .temp t => mine.contains t | _ => false)) then ok := false
        | _ => ok := false
      if (termUses x.term).any mine.contains then ok := false
    if !ok || mine.toList.any (ndefs f · != 1) then continue
    for b in f.order do
      f := f.modify b fun y => { y with body := y.body.filter fun q => match q with
        | .store b .. => !mine.contains b
        | .frameAddr d .. => !mine.contains d
        | _ => true }
    f := { f with slots := f.slots.filter (·.id != sl) }
    gone := gone + 1
  return (f, gone)

end Inline

open Inline in
/-- 全ての手続きの末尾再帰。Python の `tailrec_module`。名前ごとの末尾呼出しの数も返す。 -/
def tailrecModule (fns0 : Array Fn) : Array Fn × HashMap String Nat :=
  let tails := fns0.map tailrec
  (tails.map (·.1), tails.foldl (fun m (f, n) => m.insert f.name n) {})

open Inline in
/-- 末尾再帰（`tails` があればもう済んでいる）、そして展開（-O で、昇格の前）。Python の
    `inline_module`。残った手続きの名前ごとに（ジャンプにした末尾呼出し, 展開した呼出し）も返す
    （`--stats` の tail と inlined）。 -/
def inlineModule (fns0 : Array Fn) (exports : Array String) (main : String)
    (tails : Option (HashMap String Nat) := none) :
    Array Fn × HashMap String (Nat × Nat) := Id.run do
  let (fns1, tailCount) := match tails with
    | some t => (fns0, t)
    | none => tailrecModule fns0
  let mut fns := fns1
  let mut inlined : HashMap String Nat := {}
  for _ in [0:ROUNDS] do
    let small := inlinable fns exports main
    let mut changed := false
    for i in [0:fns.size] do
      if size fns[i]! ≥ BIG then continue
      for b in fns[i]!.order do
        let mut blk := b
        let mut k := 0
        -- 展開するたびに後のブロックの頭から見直す（Python の `while k < len(blk.body)`）。止まるのは、
        -- 展開しなければ k が進み、展開すれば関数が大きくなって `BIG` で展開をやめるから
        repeat
          let f := fns[i]!
          let x := f.blk blk
          if k ≥ x.body.size then break
          let q := x.body[k]!
          let mut done := false
          if let .call _ fn _ link := q then
            if let some (gi, limit) := small[fn]? then
              let g := fns[gi]!
              if fn != f.name && size f < BIG && size g ≤ limit && link.isNone == g.link.isNone &&
                  (match link with | none => true | some l => ownFrame f x k l) then
                let (f', after) := inlineCall f blk k g (linkSlot fns f)
                fns := fns.set! i f'
                inlined := inlined.insert f.name (inlined.getD f.name 0 + 1)
                changed := true
                blk := after
                k := 0
                done := true
          if !done then k := k + 1
      if inlined.getD fns[i]!.name 0 > 0 then
        let f := fns[i]!
        let used := usedTemps f
        let f := f.order.foldl (init := f) fun f b => f.modify b fun y => { y with body := y.body.filter fun q =>
          match q with
          | .frameAddr d none none => used.contains d
          | _ => true }
        fns := fns.set! i f.tidy
    if !changed then break
    -- どの呼出しも名指さなくなった入れ子の手続きは、その中に入れ子になった手続きごと消える
    -- （P.A.B は P.A のフレームでしか動かず、P.A のスロットを指す）。親には書かれるだけのスロットが残りうる
    let sites := callSites fns
    let roots := (fns.filter fun g => g.link.isSome && !exports.contains g.name && sites.getD g.name 0 == 0).map
      (·.name ++ ".")
    let isDead (g : Fn) : Bool := roots.any fun r => g.name ++ "." == r || g.name.startsWith r
    if !roots.isEmpty then
      fns := fns.filter fun g => !isDead g
      for i in [0:fns.size] do
        let (f, n) := dropWrittenOnly fns i
        if n > 0 then fns := fns.set! i f.tidy
  return (fns, fns.foldl (fun m f => m.insert f.name (tailCount.getD f.name 0, inlined.getD f.name 0)) {})

end SableC.Opt
