/-
  Promote：入れ子の手続きと共有する変数（フレームのスロット）のレジスタ昇格。Python の `opt/promote.py`
  （doc/19-promote.md。advanced：-O だけ）。入口は `Promotion.make`（モジュール全体の事実）と
  `Promotion.rewrite` = `rewriteOwn`（自分のフレーム）→ `rewriteOuter`（外のフレーム）。SSA を作る前に、昇格できるスロットに temp を与え、メモリとの同期は、そのスロットに
  触れうる呼出しのまわりだけに置く。
-/
import SableC.Opt.Ssa

namespace SableC.Opt

open Std

/-- 書き換えの途中の命令：ふつうの命令と、置くかどうかを後で決める同期。 -/
inductive PItem where
  | q (q : Quad)
  /-- `store [s] := v`（呼出しの前、ループに入るところ）。 -/
  | save (slot : SlotId) (needed : Bool := true)
  /-- 呼出しの後の `v := load [s]`。 -/
  | reload (slot : SlotId)
  /-- 入れ子の手続きで、v が値を持たないかもしれないところの `v := load [s]`。 -/
  | fill (slot : SlotId) (needed : Bool := true)
  /-- s を書きうる呼出しの後：v はもう値を持たない。 -/
  | kill (slot : SlotId)
  deriving Inhabited

/-- モジュール全体の事実（Python の `Promotion.__init__`）。どの関数も変える前に 1 度だけ求める。 -/
structure Promotion where
  funcs : HashSet String
  owner : HashMap SlotId String
  size : HashMap SlotId Nat
  foreign : HashSet SlotId
  promotable : HashSet SlotId
  stable : HashSet SlotId
  mayR : HashMap String (HashSet SlotId)
  mayW : HashMap String (HashSet SlotId)

private def countDefs (f : Fn) (extra : List Temp) : HashMap Temp Nat := Id.run do
  let mut n : HashMap Temp Nat := {}
  for t in extra do n := n.insert t (n.getD t 0 + 1)
  for x in f.blockList do
    for p in x.phis do n := n.insert p.dst (n.getD p.dst 0 + 1)
    for q in x.body do
      for t in defs q do n := n.insert t (n.getD t 0 + 1)
  return n

private def union (a b : HashSet SlotId) : HashSet SlotId := b.fold (·.insert ·) a
private def inter (a b : HashSet SlotId) : HashSet SlotId := a.fold (fun s x => if b.contains x then s.insert x else s) {}

namespace Promotion

/-- 昇格できるスロットと、各手続きがそれに何をしうるか。 -/
def make (fns : Array Fn) : Promotion := Id.run do
  let funcs : HashSet String := fns.foldl (·.insert ·.name) {}
  let mut owner : HashMap SlotId String := {}
  let mut size : HashMap SlotId Nat := {}
  for f in fns do
    for sl in f.slots do
      owner := owner.insert sl.id f.name
      size := size.insert sl.id sl.size
  let mut bad : HashSet SlotId := {}
  for (s, z) in size.toList do
    if z != 1 && z != 8 then bad := bad.insert s
  let mut foreign : HashSet SlotId := {}
  let mut directR : HashMap String (HashSet SlotId) := {}
  let mut directW : HashMap String (HashSet SlotId) := {}
  for f in fns do
    let nd := countDefs f (f.params ++ f.link.toList)
    let mut addr : HashMap Temp (SlotId × Bool) := {}
    for x in f.blockList do
      for q in x.body do
        if let .frameAddr d (some s) base := q then
          if !owner.contains s || base.isNone != (owner[s]! == f.name) || nd.getD d 0 != 1 then bad := bad.insert s
          addr := addr.insert d (s, base.isSome)
          if base.isSome then foreign := foreign.insert s
    let mut rd : HashSet SlotId := directR.getD f.name {}
    let mut wr : HashSet SlotId := directW.getD f.name {}
    for x in f.blockList do
      for q in x.body do
        match q with
        | .load _ t off w =>
          if let some (s, based) := addr[t]? then
            if off != 0 || some w != size[s]? then bad := bad.insert s
            if based then rd := rd.insert s
        | .store t off src w =>
          if let some (s, based) := addr[t]? then
            if off != 0 || some w != size[s]? then bad := bad.insert s
            if based then wr := wr.insert s
          if let .temp st := src then
            if let some (s, _) := addr[st]? then bad := bad.insert s
        | _ =>
          for t in uses q do
            if let some (s, _) := addr[t]? then bad := bad.insert s
      for t in termUses x.term do
        if let some (s, _) := addr[t]? then bad := bad.insert s
    directR := directR.insert f.name rd
    directW := directW.insert f.name wr
  let promotable : HashSet SlotId := owner.fold (fun s k _ => if bad.contains k then s else s.insert k) {}
  let written := directW.fold (fun s _ w => union s w) {}
  let stable : HashSet SlotId := promotable.fold (fun s k => if written.contains k then s else s.insert k) {}
  let mut mayR : HashMap String (HashSet SlotId) := directR.fold (fun m n r => m.insert n (inter r promotable)) {}
  let mut mayW : HashMap String (HashSet SlotId) := directW.fold (fun m n w => m.insert n (inter w promotable)) {}
  let mut changed := true
  -- 止まる：集合は増えるだけで、有限（ブロック・temp・スロット）なので不動点に着く（Python と同じ while）
  while changed do
    changed := false
    for f in fns do
      let mut r := mayR.getD f.name {}
      let mut w := mayW.getD f.name {}
      for x in f.blockList do
        for q in x.body do
          if let .call _ fn _ _ := q then
            if funcs.contains fn then
              let nr := union r (mayR.getD fn {})
              let nw := union w (mayW.getD fn {})
              if nr.size != r.size || nw.size != w.size then
                r := nr
                w := nw
                changed := true
      mayR := mayR.insert f.name r
      mayW := mayW.insert f.name w
  return { funcs, owner, size, foreign, promotable, stable, mayR, mayW }

/-- 手続き `fn` が読みうる・書きうるスロット。 -/
def touches (p : Promotion) (fn : String) : HashSet SlotId × HashSet SlotId :=
  (p.mayR.getD fn {}, p.mayW.getD fn {})

private def width (p : Promotion) (s : SlotId) : Nat := if p.size.getD s 8 == 1 then 1 else 8

/-- `store [s] := src` の代わりの `v := src`：1 バイトのスロットは切り詰める。 -/
def assign (p : Promotion) (v : Temp) (s : SlotId) (src : Operand) (inRange : HashMap Temp Bool) : Quad :=
  if p.size.getD s 8 == 1 then
    match src with
    | .imm x => .copy v (.imm (x % 256))
    | .temp t => if inRange.getD t false then .copy v src else .bin v .and src (.imm 255)
  else .copy v src

end Promotion

/-- どの定義も 0..255 の値を残す temp。 -/
def inRangeMap (f : Fn) : HashMap Temp Bool := Id.run do
  let byte : Quad → Bool
    | .load _ _ _ 1 => true
    | .bin _ op a b =>
      if op.isRel then true
      else if op == .and then [a, b].any fun x => match x with | .imm v => 0 ≤ v && v ≤ 255 | _ => false
      else false
    | .copy _ (.imm x) => 0 ≤ x && x ≤ 255
    | _ => false
  let mut m : HashMap Temp Bool := {}
  for t in f.params ++ f.link.toList do m := m.insert t false
  for x in f.blockList do
    for q in x.body do
      for t in defs q do m := m.insert t (m.getD t true && byte q)
  return m

/-- 「v が変わった」の may 解析で、メモリが既に v を持つところの save を要らないとする。 -/
def decideSaves (items : HashMap BlockId (Array PItem)) (order : Array BlockId)
    (preds : HashMap BlockId (Array BlockId)) (vslot : HashMap Temp SlotId) : HashMap BlockId (Array PItem) := Id.run do
  let dirty (its : Array PItem) (state : HashSet SlotId) : HashSet SlotId × Array PItem := Id.run do
    let mut st := state
    let mut out := #[]
    for it in its do
      match it with
      | .save s _ =>
        out := out.push (.save s (st.contains s))
        st := st.erase s
      | .q q =>
        for t in defs q do
          if let some s := vslot[t]? then st := st.insert s
        out := out.push it
      | _ => out := out.push it
    return (st, out)
  let mut outD : HashMap BlockId (HashSet SlotId) := order.foldl (fun m b => m.insert b {}) {}
  let mut inD : HashMap BlockId (HashSet SlotId) := {}
  let mut changed := true
  -- 止まる：集合は増えるだけで、有限（ブロック・temp・スロット）なので不動点に着く（Python と同じ while）
  while changed do
    changed := false
    for b in order do
      let sd := (preds.getD b #[]).foldl (fun s p => union s (outD.getD p {})) {}
      inD := inD.insert b sd
      let new := (dirty (items.getD b #[]) sd).1
      let old := outD.getD b {}
      if !hsEq new old then
        outD := outD.insert b new
        changed := true
  let mut items := items
  for b in order do
    items := items.insert b (dirty (items.getD b #[]) (inD.getD b {})).2
  return items

/-- 後退辺 b → h（逆後順で h が先）のループ：h と、h を通らずに b に至るブロック。 -/
private def loopOf (preds : HashMap BlockId (Array BlockId)) (h b : BlockId) : HashSet BlockId := Id.run do
  let mut loop : HashSet BlockId := HashSet.empty.insert h |>.insert b
  let mut stack := if b != h then #[b] else #[]
  -- 止まる：作業リスト。各要素は印を付けてから積むので、積むのは要素の数（の 2 倍）まで
  while hs : stack.size > 0 do
    let x := stack[stack.size - 1]
    stack := stack.pop
    for p in preds.getD x #[] do
      if !loop.contains p then
        loop := loop.insert p
        stack := stack.push p
  return loop

private def predsIn (f : Fn) : HashMap BlockId (Array BlockId) :=
  f.preds.fold (fun m b ps => m.insert b (ps.filter f.has)) {}


namespace Promotion

/-- 昇格するスロットごとに新しい temp（`v`）を作る。 -/
private def newTemps (f0 : Fn) (slots : Array SlotId) : Fn × HashMap SlotId Temp := Id.run do
  let mut f := f0
  let mut v : HashMap SlotId Temp := {}
  for s in slots do
    let (t, f') := f.newTemp
    f := f'
    v := v.insert s t
  return (f, v)

/-- 後退辺 b → h（逆後順で h が先）ごとに、そのループと、ループに外から入る前任。 -/
private def backEdgeLoops (f : Fn) (order : Array BlockId) (preds : HashMap BlockId (Array BlockId)) :
    Array (BlockId × HashSet BlockId) := Id.run do
  let num : HashMap BlockId Nat := order.zipWithIndex.foldl (fun m (b, i) => m.insert b i) {}
  let mut out := #[]
  for b in order do
    for h in successors (f.blk b).term do
      if num.getD h 0 > num.getD b 0 then continue
      out := out.push (h, loopOf preds h b)
  return out

/-- ブロックの末尾に、スロットごとの同期を（スロットの番号の順に）足す。`order` はブロックの順。 -/
private def appendSyncs (items : HashMap BlockId (Array PItem)) (order : Array BlockId)
    (add : HashMap BlockId (HashSet SlotId)) (mk : SlotId → PItem) : HashMap BlockId (Array PItem) :=
  order.foldl (init := items) fun items pb =>
    let ss := (add.getD pb {}).toArray.qsort (· < ·)
    items.insert pb ((items.getD pb #[]) ++ ss.map mk)

/-- どの道でも読む前に代入している候補のスロット（must 解析。Python の `_assigned_before_read`）。
    返すのは、そうでない（メモリに残す）スロットと、各ブロックの出口で必ず代入済みのスロット。 -/
private def assignedBeforeRead (p : Promotion) (f : Fn) (cand : Array SlotId) (own : HashMap Temp SlotId)
    (order : Array BlockId) (preds : HashMap BlockId (Array BlockId)) :
    HashSet SlotId × HashMap BlockId (HashSet SlotId) := Id.run do
  let full : HashSet SlotId := cand.foldl (·.insert ·) {}
  let assignSt (b : BlockId) (state : HashSet SlotId) (dropOn : Bool) (drop : HashSet SlotId) :
      HashSet SlotId × HashSet SlotId := Id.run do
    let mut st := state
    let mut drop := drop
    for q in (f.blk b).body do
      match q with
      | .store t .. => if let some s := own[t]? then st := st.insert s
      | .load _ t .. =>
        if dropOn then if let some s := own[t]? then if !st.contains s then drop := drop.insert s
      | .call _ fn _ _ =>
        if dropOn then
          for s in (p.touches fn).1.toList do
            if full.contains s && !st.contains s then drop := drop.insert s
      | _ => pure ()
    return (st, drop)
  let mut outA : HashMap BlockId (HashSet SlotId) := order.foldl (fun m b => m.insert b full) {}
  let mut inA : HashMap BlockId (HashSet SlotId) := {}
  let mut changed := true
  -- 止まる：集合は減るだけで、有限（スロット）なので不動点に着く（Python と同じ while）
  while changed do
    changed := false
    for b in order do
      let sa := (preds.getD b #[]).foldl (fun s q => inter s (outA.getD q {})) (if b == f.entry then {} else full)
      inA := inA.insert b sa
      let new := (assignSt b sa false {}).1
      if !hsEq new (outA.getD b {}) then
        outA := outA.insert b new
        changed := true
  let mut dropped : HashSet SlotId := {}
  for b in order do dropped := (assignSt b (inA.getD b {}) true dropped).2
  return (dropped, outA)

/-- 自分のフレームの書き換えの途中の命令：スロットの読み書きを v の写しに、呼出しのまわりに同期を。
    返すのは命令と、ブロックごとに代入したスロット。 -/
private def ownItems (p : Promotion) (f : Fn) (slots : Array SlotId) (v : HashMap SlotId Temp)
    (addr : HashMap Temp SlotId) : HashMap BlockId (Array PItem) × HashMap BlockId (HashSet SlotId) := Id.run do
  let inRange := inRangeMap f
  let mut items : HashMap BlockId (Array PItem) := {}
  let mut writes : HashMap BlockId (HashSet SlotId) := {}
  for x in f.blockList do
    let mut its : Array PItem := #[]
    let mut wr : HashSet SlotId := {}
    for q in x.body do
      match q with
      | .frameAddr d .. => if addr.contains d then continue else its := its.push (.q q)
      | .load d t .. =>
        if let some s := addr[t]? then its := its.push (.q (.copy d (.temp v[s]!)))
        else its := its.push (.q q)
      | .store t _ src _ =>
        if let some s := addr[t]? then
          wr := wr.insert s
          its := its.push (.q (p.assign v[s]! s src inRange))
        else its := its.push (.q q)
      | .call _ fn _ _ =>
        let (r, w) := p.touches fn
        for s in slots do if r.contains s || w.contains s then its := its.push (.save s)
        its := its.push (.q q)
        for s in slots do if w.contains s then its := its.push (.reload s)
      | _ => its := its.push (.q q)
    items := items.insert x.id its
    writes := writes.insert x.id wr
  return (items, writes)

/-- 代入せずに呼ぶループに入るところの store：ループの中で save し、どこでも代入しないスロットは、
    ループの外の前任（そこで代入済みのもの）で 1 度書く。 -/
private def ownLoopEntrySaves (f : Fn) (order : Array BlockId) (preds : HashMap BlockId (Array BlockId))
    (slots : Array SlotId) (items : HashMap BlockId (Array PItem)) (writes : HashMap BlockId (HashSet SlotId))
    (outA : HashMap BlockId (HashSet SlotId)) : HashMap BlockId (Array PItem) := Id.run do
  let mut entrySaves : HashMap BlockId (HashSet SlotId) := {}
  let mut esOrder : Array BlockId := #[]
  for (h, loop) in backEdgeLoops f order preds do
    for s in slots do
      let saved := loop.toList.any fun x => (items.getD x #[]).any fun it => match it with
        | .save s' _ => s' == s | _ => false
      let assigned := loop.toList.any fun x => (writes.getD x {}).contains s
      if saved && !assigned then
        for pb in preds.getD h #[] do
          if !loop.contains pb && (outA.getD pb {}).contains s then
            if !entrySaves.contains pb then esOrder := esOrder.push pb
            entrySaves := entrySaves.insert pb ((entrySaves.getD pb {}).insert s)
  return appendSyncs items esOrder entrySaves PItem.save

/-- `f` 自身のフレームの昇格できるスロットを昇格する（Python の `rewrite_own`、doc/19-promote.md §4）：
    読む前に必ず代入するスロットに temp を与え、呼出しのまわりに save と reload を置き、要らない
    save を外し（`decideSaves`）、v を入口で 0 にする。 -/
def rewriteOwn (p : Promotion) (f0 : Fn) : Fn × Nat := Id.run do
  let cand := (f0.slots.filter (p.promotable.contains ·.id)).map (·.id) |>.qsort (· < ·)
  if cand.isEmpty then return (f0, 0)
  let f := f0.removeUnreachable.1
  let order := f.reachable
  let preds := predsIn f
  let mut own : HashMap Temp SlotId := {}
  for x in f.blockList do
    for q in x.body do
      if let .frameAddr d (some s) none := q then
        if cand.contains s then own := own.insert d s
  let (dropped, outA) := p.assignedBeforeRead f cand own order preds
  let slots := cand.filter (!dropped.contains ·)
  if slots.isEmpty then return (f, 0)

  let promoted : HashSet SlotId := slots.foldl (·.insert ·) {}
  let (f, v) := newTemps f slots
  let vslot : HashMap Temp SlotId := v.fold (fun m s t => m.insert t s) {}
  let addr : HashMap Temp SlotId := own.fold (fun m t s => if promoted.contains s then m.insert t s else m) {}
  let (items, writes) := p.ownItems f slots v addr
  let items := ownLoopEntrySaves f order preds slots items writes outA
  let items := decideSaves items order preds vslot

  -- 同期を命令に
  let mut f := f
  let mut named : HashSet SlotId := {}
  for b in f.order do
    let mut body := #[]
    for it in items.getD b #[] do
      match it with
      | .save s needed =>
        if needed then
          let (a, f') := f.newTemp
          f := f'
          body := body ++ #[.frameAddr a (some s) none, .store a 0 (.temp v[s]!) (p.width s)]
          named := named.insert s
      | .reload s =>
        let (a, f') := f.newTemp
        f := f'
        body := body ++ #[.frameAddr a (some s) none, .load v[s]! a 0 (p.width s)]
        named := named.insert s
      | .fill .. | .kill _ => pure ()
      | .q q => body := body.push q
    f := f.modify b fun y => { y with body }
  f := ensureEntryHasNoPreds f
  f := f.modify f.entry fun y => { y with body := slots.map (fun s => Quad.copy v[s]! (.imm 0)) ++ y.body }
  f := { f with slots := f.slots.filter fun sl => !(promoted.contains sl.id && !named.contains sl.id && !p.foreign.contains sl.id) }
  return (f, slots.size)

/-- 各基底の temp が指すフレーム：静的リンクからたどるリンクのスロットの列（リンク自身は `#[]`）。
    Python の `_frame_keys`。返すのは表と、鍵を見つけた順。 -/
private def frameKeys (p : Promotion) (f : Fn) (link : Temp) (nd : HashMap Temp Nat) :
    HashMap Temp (Array SlotId) × Array Temp := Id.run do
  let mut fa : HashMap Temp (Option SlotId × Option Temp) := {}
  let mut bases : HashSet Temp := {}
  for x in f.blockList do
    for q in x.body do
      match q with
      | .frameAddr d s (some b) =>
        bases := bases.insert b
        if nd.getD d 0 == 1 then fa := fa.insert d (s, some b)
      | .call _ _ _ (some (.temp l)) => bases := bases.insert l
      | _ => pure ()
  let mut key : HashMap Temp (Array SlotId) := HashMap.empty.insert link #[]
  let mut keyOrder : Array Temp := #[link]
  let mut changed := true
  -- 止まる：鍵の表は増えるだけで、有限（temp）なので不動点に着く（Python と同じ while）
  while changed do
    changed := false
    for x in f.blockList do
      for q in x.body do
        if let .load d t 0 8 := q then
          if bases.contains d && !key.contains d && nd.getD d 0 == 1 then
            if let some (some sl, some ab) := fa[t]? then
              if p.stable.contains sl then
                if let some k := key[ab]? then
                  key := key.insert d (k.push sl)
                  keyOrder := keyOrder.push d
                  changed := true
  return (key, keyOrder)

/-- 外のフレームの昇格するスロット（番号の順）と、その各々のフレームの鍵：昇格でき、外の手続きの
    もので、いつも同じフレームの鍵で指され、リンクの鎖の途中に使わないもの。 -/
private def outerSlots (p : Promotion) (f : Fn) (key : HashMap Temp (Array SlotId)) (steps : HashSet SlotId) :
    Array SlotId × HashMap SlotId (Array SlotId) := Id.run do
  let mut wh : HashMap SlotId (Array SlotId) := {}
  let mut mixed : HashSet SlotId := {}
  for x in f.blockList do
    for q in x.body do
      if let .frameAddr _ (some s) (some b) := q then
        if p.promotable.contains s && p.owner.get? s != some f.name then
          match key[b]? with
          | none => mixed := mixed.insert s
          | some k =>
            match wh[s]? with
            | some k' => if k' != k then mixed := mixed.insert s
            | none => wh := wh.insert s k
  let slots := (wh.toArray.filterMap fun (s, _) => if mixed.contains s || steps.contains s then none else some s).qsort (· < ·)
  return (slots, wh)

/-- 鍵の列の辞書式の順。 -/
private def lexLt (a b : Array SlotId) : Bool := Id.run do
  for i in [0:min a.size b.size] do
    if a[i]! != b[i]! then return a[i]! < b[i]!
  return a.size < b.size

/-- 静的リンクの鎖を入口で 1 度だけたどる命令と、鍵ごとのフレームの temp。要るのは、鎖と昇格する
    スロットのフレームの鍵の、全ての頭（短いものから）。 -/
private def hoistChains (f0 : Fn) (link : Temp) (keys : Array (Array SlotId)) :
    Fn × Array Quad × HashMap (List SlotId) Temp := Id.run do
  let mut f := f0
  let mut need : Array (Array SlotId) := #[]
  for k in keys do
    for i in [1:k.size + 1] do
      let pre := k.extract 0 i
      if !need.contains pre then need := need.push pre
  let needSorted := need.qsort fun a b => a.size < b.size || (a.size == b.size && lexLt a b)
  let mut frame : HashMap (List SlotId) Temp := HashMap.empty.insert [] link
  let mut hoist : Array Quad := #[]
  for k in needSorted do
    let (a, f1) := f.newTemp
    let (h, f2) := f1.newTemp
    f := f2
    hoist := hoist ++ #[.frameAddr a (some k.back!) (some frame[k.pop.toList]!), .load h a 0 8]
    frame := frame.insert k.toList h
  return (f, hoist, frame)

/-- 外のフレームの書き換えの途中の命令：スロットの読みは fill と v の写しに、書きは v への代入に、
    鎖の load はフレームの temp の写しに、呼出しのまわりに save と kill を、返るところに save を。 -/
private def outerItems (p : Promotion) (f : Fn) (slots : Array SlotId) (v : HashMap SlotId Temp)
    (addr : HashMap Temp SlotId) (chainOf : HashMap Temp (Array SlotId)) (frame : HashMap (List SlotId) Temp) :
    HashMap BlockId (Array PItem) := Id.run do
  let inRange := inRangeMap f
  let mut items : HashMap BlockId (Array PItem) := {}
  let mut written : HashSet SlotId := {}
  for x in f.blockList do
    let mut its : Array PItem := #[]
    for q in x.body do
      match q with
      | .frameAddr d .. => if addr.contains d then continue else its := its.push (.q q)
      | .load d t .. =>
        if let some s := addr[t]? then its := its ++ #[.fill s, .q (.copy d (.temp v[s]!))]
        else if let some k := chainOf[d]? then its := its.push (.q (.copy d (.temp frame[k.toList]!)))
        else its := its.push (.q q)
      | .store t _ src _ =>
        if let some s := addr[t]? then
          written := written.insert s
          its := its.push (.q (p.assign v[s]! s src inRange))
        else its := its.push (.q q)
      | .call _ fn _ _ =>
        let (r, w) := p.touches fn
        for s in slots do if r.contains s || w.contains s then its := its.push (.save s)
        its := its.push (.q q)
        for s in slots do if w.contains s then its := its.push (.kill s)
      | _ => its := its.push (.q q)
    items := items.insert x.id its
  for x in f.blockList do
    if let .ret _ := x.term then
      items := items.insert x.id ((items.getD x.id #[]) ++ (slots.filter written.contains).map (PItem.save ·))
  return items

/-- 呼出しで書かれないループに入るところの load：ループの中で v を使い、どこも kill しないスロットは、
    ループの外の前任で 1 度読む。 -/
private def outerLoopEntryFills (f : Fn) (order : Array BlockId) (preds : HashMap BlockId (Array BlockId))
    (slots : Array SlotId) (v : HashMap SlotId Temp) (items : HashMap BlockId (Array PItem)) :
    HashMap BlockId (Array PItem) := Id.run do
  let mut entryFills : HashMap BlockId (HashSet SlotId) := {}
  let mut efOrder : Array BlockId := #[]
  for (h, loop) in backEdgeLoops f order preds do
    for s in slots do
      let used := loop.toList.any fun x => (items.getD x #[]).any fun it => match it with
        | .fill s' _ => s' == s
        | .q q => (defs q).contains v[s]!
        | _ => false
      let killed := loop.toList.any fun x => (items.getD x #[]).any fun it => match it with
        | .kill s' => s' == s | _ => false
      if used && !killed then
        for pb in preds.getD h #[] do
          if !loop.contains pb then
            if !entryFills.contains pb then efOrder := efOrder.push pb
            entryFills := entryFills.insert pb ((entryFills.getD pb {}).insert s)
  return appendSyncs items efOrder entryFills PItem.fill

/-- v が値を持つところ（must 解析）：持たないところの fill だけを残す。そして、辺の上で v が値を
    持たなくなるところでは、メモリが持たなければならないので save を足す。 -/
private def validFills (f : Fn) (order : Array BlockId) (preds : HashMap BlockId (Array BlockId))
    (slots : Array SlotId) (vslot : HashMap Temp SlotId) (items0 : HashMap BlockId (Array PItem)) :
    HashMap BlockId (Array PItem) := Id.run do
  let full : HashSet SlotId := slots.foldl (·.insert ·) {}
  let valid (its : Array PItem) (state : HashSet SlotId) : HashSet SlotId × Array PItem := Id.run do
    let mut st := state
    let mut out := #[]
    for it in its do
      match it with
      | .fill s _ =>
        out := out.push (.fill s (!st.contains s))
        st := st.insert s
      | .kill s => out := out.push it; st := st.erase s
      | .q q =>
        for t in defs q do
          if let some s := vslot[t]? then st := st.insert s
        out := out.push it
      | _ => out := out.push it
    return (st, out)
  let mut items := items0
  let mut outV : HashMap BlockId (HashSet SlotId) := order.foldl (fun m b => m.insert b full) {}
  let mut inV : HashMap BlockId (HashSet SlotId) := {}
  let mut changed := true
  -- 止まる：集合は減るだけで、有限（スロット）なので不動点に着く（Python と同じ while）
  while changed do
    changed := false
    for b in order do
      let sv := (preds.getD b #[]).foldl (fun s q => inter s (outV.getD q {})) (if b == f.entry then {} else full)
      inV := inV.insert b sv
      let new := (valid (items.getD b #[]) sv).1
      if !hsEq new (outV.getD b {}) then
        outV := outV.insert b new
        changed := true
  for b in order do
    items := items.insert b (valid (items.getD b #[]) (inV.getD b {})).2
  for b in order do
    let mut lost : HashSet SlotId := {}
    for h in successors (f.blk b).term do
      let ih := inV.getD h {}
      for s in (outV.getD b {}).toList do
        if !ih.contains s then lost := lost.insert s
    let ls := lost.toArray.qsort (· < ·)
    items := items.insert b ((items.getD b #[]) ++ ls.map (PItem.save ·))
  return items

/-- 入れ子の手続き `f` で、外の手続きの昇格できるスロットを昇格し、静的リンクの鎖を入口で 1 度だけ
    求める（Python の `rewrite_outer`、doc/19-promote.md §4）：
    `frameKeys` → `outerSlots` → `hoistChains` → `outerItems` → `outerLoopEntryFills` → `validFills`
    → `decideSaves` → 同期を命令に。 -/
def rewriteOuter (p : Promotion) (f0 : Fn) : Fn × Nat := Id.run do
  let some link := f0.link | return (f0, 0)
  let nd := countDefs f0 (f0.params ++ [link])
  if nd.getD link 0 != 1 then return (f0, 0)
  let (key, keyOrder) := p.frameKeys f0 link nd
  let chains : Array (Temp × Array SlotId) := keyOrder.filterMap fun t => let k := key[t]!; if k.isEmpty then none else some (t, k)
  let chainOf : HashMap Temp (Array SlotId) := chains.foldl (fun m (t, k) => m.insert t k) {}
  let steps : HashSet SlotId := chains.foldl (fun s (_, k) => k.foldl (·.insert ·) s) {}
  let (slots, wh) := p.outerSlots f0 key steps
  if slots.isEmpty && chains.isEmpty then return (f0, 0)

  let f := ensureEntryHasNoPreds f0.removeUnreachable.1
  let order := f.reachable
  let preds := predsIn f
  let promoted : HashSet SlotId := slots.foldl (·.insert ·) {}
  let (f, v) := newTemps f slots
  let vslot : HashMap Temp SlotId := v.fold (fun m s t => m.insert t s) {}
  let (f, hoist, frame) := hoistChains f link (chains.map (·.2) ++ slots.map (wh[·]!))
  let base : HashMap SlotId Temp := slots.foldl (fun m s => m.insert s frame[(wh[s]!).toList]!) {}
  let mut addr : HashMap Temp SlotId := {}
  for x in f.blockList do
    for q in x.body do
      if let .frameAddr d (some s) (some _) := q then
        if promoted.contains s then addr := addr.insert d s
  let items := p.outerItems f slots v addr chainOf frame
  let items := outerLoopEntryFills f order preds slots v items
  let items := validFills f order preds slots vslot items
  let items := decideSaves items order preds vslot

  -- 同期を命令に
  let mut f := f
  for b in f.order do
    let mut body := #[]
    for it in items.getD b #[] do
      match it with
      | .save s needed =>
        if needed then
          let (a, f') := f.newTemp
          f := f'
          body := body ++ #[.frameAddr a (some s) (some base[s]!), .store a 0 (.temp v[s]!) (p.width s)]
      | .fill s needed =>
        if needed then
          let (a, f') := f.newTemp
          f := f'
          body := body ++ #[.frameAddr a (some s) (some base[s]!), .load v[s]! a 0 (p.width s)]
      | .kill _ | .reload _ => pure ()
      | .q q => body := body.push q
    f := f.modify b fun y => { y with body }
  f := f.modify f.entry fun y => { y with body := hoist ++ y.body }
  return (f, slots.size)

/-- 昇格（自分のフレームと、外のフレーム）。 -/
def rewrite (p : Promotion) (f : Fn) : Fn :=
  (p.rewriteOuter (p.rewriteOwn f).1).1

end Promotion

end SableC.Opt
