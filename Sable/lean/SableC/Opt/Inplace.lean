/-
  Inplace：メモリの文字列と集合をその場で更新する（21 章 §6、F）。Python の `opt/inplace.py`。
  下降は文字列や大きな集合の値をフレームの一時領域に作ってから写すが、-O では、末尾再帰と展開の前に、
  ブロックの中のその形を書き換える：文字の追加（append）、集合演算の直接の書き込み（direct）、
  構成子の直接の組み立て（build）、要素の追加・削除（add）、そして 1 要素の set_range・set_in と
  小さな memzero（local）。
-/
import SableC.Opt.Fn

namespace SableC.Opt

open Std

namespace Inplace

/-- 番地の置き場所：静的データのラベルか、このフレームのスロット。 -/
inductive Place where
  | addr (sym : String)
  | slot (s : SlotId)
  deriving BEq

/-- 値の手に入れ方（Python の `available`）：そのオペランドか、写す定義（Addr か FrameAddr）。 -/
inductive Avail where
  | opnd (o : Operand)
  | quad (q : Quad)
  deriving Inhabited

private structure St where
  f : Fn
  nuses : HashMap Temp Int := {}
  ndefs : HashMap Temp Int := {}
  count : Nat := 0
  resume : Nat := 0

private abbrev PM := ReaderT (HashMap SlotId Nat × HashSet String) (StateM St)

private def countQ (q : Quad) (by_ : Int) : PM Unit := modify fun s =>
  { s with nuses := (uses q).foldl (fun m u => m.insert u (m.getD u 0 + by_)) s.nuses,
           ndefs := (defs q).foldl (fun m d => m.insert d (m.getD d 0 + by_)) s.ndefs }

private def countT (t : Term) (by_ : Int) : PM Unit := modify fun s =>
  { s with nuses := (termUses t).foldl (fun m u => m.insert u (m.getD u 0 + by_)) s.nuses }

private def addCounts (qs : Array Quad) : PM Unit := qs.forM (countQ · 1)
private def dropCounts (qs : Array Quad) : PM Unit := qs.forM (countQ · (-1))

private def tmp : PM Temp := modifyGet fun s => let (t, f) := s.f.newTemp; (t, { s with f })

private def nuses (t : Temp) : PM Int := return (← get).nuses.getD t 0

private def countIn (l : List Temp) (t : Temp) : Nat := l.foldl (fun n x => if x == t then n + 1 else n) 0

/-- `body[j]` より前で `t` を使う命令の位置（順に）。関数全体の使用を全て見つけたら止まる。 -/
private def sitesBefore (body : Array Quad) (t : Temp) (j : Nat) : PM (Array Nat) := do
  let mut left : Int := (← nuses t) - countIn (uses body[j]!) t
  let mut out := #[]
  let mut i := j
  -- 止まる：数が 1 周ごとに減る（増える）
  while i > 0 && left > 0 do
    i := i - 1
    let n := countIn (uses body[i]!) t
    if n > 0 then
      out := out.push i
      left := left - n
  return out.reverse

private def defBefore (body : Array Quad) (t : Temp) (i : Nat) : Option (Nat × Quad) := Id.run do
  let mut k := i
  -- 止まる：数が 1 周ごとに減る（増える）
  while k > 0 do
    k := k - 1
    if (defs body[k]!).contains t then return some (k, body[k]!)
  return none

private def definedIn (body : Array Quad) (t : Temp) (i j : Nat) : Bool :=
  (body.extract i j).any fun q => (defs q).contains t

private def place (body : Array Quad) (t : Temp) (i : Nat) : Option Place :=
  match defBefore body t i with
  | some (_, .addr _ s) => some (.addr s)
  | some (_, .frameAddr _ (some s) none) => some (.slot s)
  | _ => none

private def samePlace (body : Array Quad) (a : Operand) (i : Nat) (b : Operand) (j : Nat) : Bool :=
  match a, b with
  | .temp a, .temp b =>
    if a == b && !definedIn body a i j then true
    else match place body a i, place body b j with
      | some pa, some pb => pa == pb
      | _, _ => false
  | _, _ => false

/-- 下降の一時領域 `t`（`body[i]` で使う）のスロット：このブロックの自分の FrameAddr で作った、
    名前 `name`・大きさ `size` の、ほかの何も名指さないスロット。 -/
private def priv (body : Array Quad) (t : Operand) (i : Nat) (name : String) (size : Nat) : PM (Option SlotId) := do
  let .temp t := t | return none
  if (← get).ndefs.getD t 0 != 1 then return none
  let some (_, .frameAddr _ (some s) none) := defBefore body t i | return none
  if (← read).1.getD s 0 != 1 then return none
  let some sl := (← get).f.slots.find? (·.id == s) | return none
  if sl.name != name || sl.size != size then return none
  return some s

private def available (body : Array Quad) (t : Operand) (i j : Nat) : Option Avail :=
  match t with
  | .imm _ => some (.opnd t)
  | .temp x =>
    if !definedIn body x i j then some (.opnd t)
    else match defBefore body x j with
      | some (_, q@(.addr ..)) => some (.quad q)
      | some (_, q@(.frameAddr _ _ none)) => some (.quad q)
      | _ => none

private def materialise : Avail → PM (Array Quad × Temp)
  | .opnd (.temp t) => return (#[], t)
  | .opnd (.imm _) => return (#[], 0)
  | .quad (.addr _ s) => do let n ← tmp; return (#[.addr n s], n)
  | .quad (.frameAddr _ s _) => do let n ← tmp; return (#[.frameAddr n s none], n)
  | .quad _ => return (#[], 0)

private def isImm : Option Avail → Bool
  | some (.opnd (.imm _)) => true
  | _ => false

private def quiet (body : Array Quad) (i j : Nat) (dest : Option Place) (allow : Option Operand := none) : Bool := Id.run do
  for k in [i:j] do
    match body[k]! with
    | .call _ fn args _ =>
      if fn == "__rt_set_range" && allow.isSome && args.head? == allow then continue
      return false
    | .store .. => return false
    | .load _ b _ _ =>
      match dest, place body b k with
      | some d, some p => if p == d then return false
      | _, _ => return false
    | _ => pure ()
  return true

private def byte (body : Array Quad) (x : Operand) (i : Nat) : Bool :=
  match x with
  | .imm v => 0 ≤ v && v ≤ 255
  | .temp t =>
    match defBefore body t i with
    | some (_, .load _ _ _ w) => w == 1
    | some (_, .bin _ .and _ (.imm c)) => 0 ≤ c && c ≤ 255
    | _ => false

/-- 集合 `s` の要素 `x` のバイト：（命令、番地、バイト、x and 7、x <u 256）。 -/
private def bit (s : Temp) (x : Operand) (byte : Bool) : PM (Array Quad × Temp × Temp × Temp × Operand) := do
  if byte then
    let hi ← tmp; let p ← tmp; let b ← tmp; let lo ← tmp
    return (#[.bin hi .shr x (.imm 3), .bin p .add (.temp s) (.temp hi), .load b p 0 1, .bin lo .and x (.imm 7)],
            p, b, lo, .imm 1)
  let inr ← tmp; let hi ← tmp; let idx ← tmp; let p ← tmp; let b ← tmp; let lo ← tmp
  return (#[.bin inr .ltu x (.imm 256), .bin hi .shr x (.imm 3), .bin idx .and (.temp hi) (.imm 31),
            .bin p .add (.temp s) (.temp idx), .load b p 0 1, .bin lo .and x (.imm 7)], p, b, lo, .temp inr)

private def setBit (s : Temp) (x : Operand) (on : Bool) (byte : Bool) : PM (Array Quad) := do
  let (qs, p, b, lo, inr) ← bit s x byte
  let m ← tmp
  let nb ← tmp
  let mut qs := qs.push (.bin m .shl inr (.temp lo))
  if on then qs := qs.push (.bin nb .or (.temp b) (.temp m))
  else
    let nm ← tmp
    qs := qs ++ #[.bin nm .xor (.temp m) (.imm (-1)), .bin nb .and (.temp b) (.temp nm)]
  return qs.push (.store p 0 (.temp nb) 1)

private def knownAligned (body : Array Quad) (t : Operand) (i : Nat) : PM Bool := do
  let .temp t := t | return false
  match place body t i with
  | some (.addr s) => return (← read).2.contains s
  | some (.slot s) => return match (← get).f.slots.find? (·.id == s) with
    | some sl => sl.align ≥ 8
    | none => false
  | none => return false

private def replace (body : Array Quad) (j : Nat) (qs : Array Quad) : PM (Array Quad) := do
  dropCounts #[body[j]!]
  addCounts qs
  return body.extract 0 j ++ qs ++ body.extract (j + 1) body.size

/-- 実行時の呼出し 1 つを、その場の命令に。（新しい本体、置いた命令の数）。 -/
private def local_ (body : Array Quad) (j : Nat) : PM (Option (Array Quad × Nat)) := do
  let .call dst fn args _ := body[j]! | return none
  match fn, args with
  | "__rt_set_range", [.temp s, a1, a2] =>
    if a1 != a2 then return none
    let qs ← setBit s a1 true (byte body a1 j)
    return some (← replace body j qs, qs.size)
  | "__rt_set_in", [a0, .temp s] =>
    let some d := dst | return none
    let (qs, _, b, lo, inr) ← bit s a0 (byte body a0 j)
    let v ← tmp
    let qs := qs ++ #[.bin v .shr (.temp b) (.temp lo), .bin d .and (.temp v) inr]
    return some (← replace body j qs, qs.size)
  | "__rt_memzero", [a0, .imm n] =>
    if 0 < n && n ≤ 32 && n % 8 == 0 && (← knownAligned body a0 j) then
      let .temp t := a0 | return none
      let qs := (List.range (n.toNat / 8)).toArray.map fun (o : Nat) => Quad.store t (8 * (o : Int)) (.imm 0) 8
      return some (← replace body j qs, qs.size)
    return none
  | _, _ => return none

private def setOps : List String := ["__rt_set_union", "__rt_set_inter", "__rt_set_diff"]

private def direct (body : Array Quad) (j : Nat) : PM (Option (Array Quad)) := do
  let q := body[j]!
  let .call _ _ [dst, r, _] _ := q | return none
  let .temp rt := r | return none
  if (← priv body r j "set" 32).isNone || (← nuses rt) != 2 then return none
  let before ← sitesBefore body rt j
  let some k := before.back? | return none
  let op := body[k]!
  let .call odst ofn oargs olink := op | return none
  if !setOps.contains ofn || oargs.head? != some r then return none
  if !quiet body (k + 1) j none then return none
  let how := available body dst k j
  if how.isNone || isImm how then return none
  let (pend, b) ← materialise how.get!
  dropCounts #[op, q]
  let op' := Quad.call odst ofn (.temp b :: oargs.drop 1) olink
  addCounts (#[op'] ++ pend)
  let body := body.set! k op'
  let body := body.eraseIdx! j
  let body := body.extract 0 k ++ pend ++ body.extract k body.size
  modify fun s => { s with resume := k }
  return some body

private def build (body : Array Quad) (j : Nat) : PM (Option (Array Quad)) := do
  let q := body[j]!
  let .call _ _ [dst, r, _] _ := q | return none
  let .temp rt := r | return none
  if (← priv body r j "set" 32).isNone then return none
  let sites ← sitesBefore body rt j
  if sites.isEmpty || (1 + sites.size : Int) != (← nuses rt) then return none
  let i0 := sites[0]!
  let .call _ "__rt_memzero" [z0, .imm 32] _ := body[i0]! | return none
  if z0 != r then return none
  for i in sites.extract 1 sites.size do
    let .call _ "__rt_set_range" (x0 :: rest) _ := body[i]! | return none
    if x0 != r || rest.contains r then return none
  let how := available body dst i0 j
  let .temp _ := dst | return none
  if how.isNone || isImm how then return none
  if !quiet body (i0 + 1) j (match dst with | .temp d => place body d j | _ => none) (some r) then return none
  let (pend, b) ← materialise how.get!
  let mut body := body
  for i in sites.extract 1 sites.size do
    let x := body[i]!
    dropCounts #[x]
    let x' := match x with
      | .call d fn (_ :: rest) l => Quad.call d fn (.temp b :: rest) l
      | x => x
    body := body.set! i x'
    addCounts #[x']
  dropCounts #[q]
  body := body.eraseIdx! j
  body ← replace body i0 (pend ++ #[0, 8, 16, 24].map fun o => Quad.store b o (.imm 0) 8)
  modify fun s => { s with resume := i0 }
  return some body

private def add (body : Array Quad) (j : Nat) : PM (Option (Array Quad)) := do
  let q := body[j]!
  let .call _ qfn [dst, a, t] _ := q | return none
  let .temp tt := t | return none
  if (← priv body t j "set" 32).isNone then return none
  if !samePlace body a j dst j then return none
  let .temp _ := a | return none
  let sites ← sitesBefore body tt j
  if sites.size < 2 || (1 + sites.size : Int) != (← nuses tt) then return none
  let .call _ "__rt_memzero" [z0, .imm 32] _ := body[sites[0]!]! | return none
  if z0 != t then return none
  for i in sites.extract 1 sites.size do
    let .call _ "__rt_set_range" xs _ := body[i]! | return none
    let x0 := xs.head?
    if x0 != some t || (xs.drop 1).contains t then return none
    if qfn == "__rt_set_diff" && xs[1]? != xs[2]? then return none
  let s1 := sites[1]!
  let how := available body a s1 j
  if how.isNone || isImm how then return none
  if !quiet body s1 j (match a with | .temp x => place body x j | _ => none) (some t) then return none
  let (pend, b) ← materialise how.get!
  let on := qfn == "__rt_set_union"
  let i0 := sites[0]!
  let ranges := sites.extract 1 sites.size
  dropCounts #[body[i0]!, q]
  addCounts pend
  let mut out : Array Quad := #[]
  for i in [i0 + 1:j] do
    let x := body[i]!
    if i == s1 then out := out ++ pend
    if ranges.contains i then
      dropCounts #[x]
      let new ← if on then
          pure #[match x with
            | .call d fn (_ :: rest) l => Quad.call d fn (.temp b :: rest) l
            | x => x]
        else
          let a1 := match x with | .call _ _ (_ :: a1 :: _) _ => a1 | _ => .imm 0
          setBit b a1 false (byte body a1 i)
      addCounts new
      out := out ++ new
      continue
    out := out.push x
  modify fun s => { s with resume := i0 }
  return some (body.extract 0 i0 ++ out ++ body.extract (j + 1) body.size)

/-- 文字の追加：`str_concat(R, A, D); str_assign(B, max, R)`。ブロックを分け、後ろのブロックを返す。 -/
private def append (bid : BlockId) (j : Nat) : PM (Option BlockId) := do
  let blk := (← get).f.blk bid
  let body := blk.body
  let q := body[j]!
  let .call _ _ [dst, mx, r] _ := q | return none
  let .imm _ := mx | return none
  let .temp dt := dst | return none
  if (← priv body r j "concat" 256).isNone then return none
  let .temp rt := r | return none
  if (← nuses rt) != 2 then return none
  let some k := (List.range j).reverse.find? fun i => match body[i]! with | .call .. => true | _ => false
    | return none
  let .call _ "__rt_str_concat" [c0, a, d] _ := body[k]! | return none
  if c0 != r then return none
  if (← priv body d k "char" 2).isNone then return none
  let .temp dd := d | return none
  if (← nuses dd) != 3 then return none
  let stores := (← sitesBefore body dd k).filter fun i => match body[i]! with
    | .store b .. => b == dd | _ => false
  if stores.size != 2 then return none
  let .store _ o0 src0 _ := body[stores[0]!]! | return none
  let .store _ o1 c _ := body[stores[1]!]! | return none
  if !(o0 == 0 && src0 == .imm 1 && o1 == 1) then return none
  if let .temp ct := c then
    if definedIn body ct stores[1]! j then return none
  if !samePlace body a k dst j || !quiet body (k + 1) j none then return none
  let (app, f1) := (← get).f.newBlock
  let (full, f2) := f1.newBlock
  let (after, f3) := f2.newBlock
  modify fun s => { s with f := f3 }
  let n ← tmp
  let p ← tmp
  let n1 ← tmp
  let gone := #[k, stores[0]!, stores[1]!]
  dropCounts (gone.map (body[·]!) |>.push q)
  let keep := ((body.extract 0 j).zipWithIndex.filter fun (_, i) => !gone.contains i).map (·.1)
  let ld := Quad.load n dt 0 1
  let br := Term.branch .geu (.temp n) mx full app
  let appBody := #[.bin p .add dst (.temp n), .store p 1 c 1, .bin n1 .add (.temp n) (.imm 1),
                   .store dt 0 (.temp n1) 1]
  let fullBody := #[Quad.store dt 0 mx 1]
  let f := (← get).f
  let f := f.set { id := after, body := body.extract (j + 1) body.size, term := blk.term }
  let f := f.set { blk with body := keep.push ld, term := br }
  let f := f.set { id := app, body := appBody, term := .jump after }
  let f := f.set { id := full, body := fullBody, term := .jump after }
  modify fun s => { s with f }
  addCounts #[ld]
  countT br 1
  addCounts appBody
  countT (.jump after) 1
  addCounts fullBody
  countT (.jump after) 1
  return some after

/-- 1 ブロックの書き換え。分けたときは後ろのブロック（そこから続ける）。 -/
private def block (bid : BlockId) : PM (Option BlockId) := do
  let mut j := 0
  let n0 := ((← get).f.blk bid).body.size
  -- 書き換えるたびに呼出しが 1 つ減るので止まる（燃料は命令の数の倍で足りる）
  let fuelBound := (n0 + 4) * (n0 + 4)
  for fuelStep in [0:fuelBound + 1] do
    if fuelStep == fuelBound then return fuelOut "Inplace.block"
    let body := ((← get).f.blk bid).body
    if j ≥ body.size then break
    let .call _ fn args _ := body[j]! | j := j + 1; continue
    let mut r : Option (Array Quad) := none
    if fn == "__rt_str_assign" then
      if let some after ← append bid j then
        modify fun s => { s with count := s.count + 1 }
        return some after
    else if fn == "__rt_memcpy" && args[2]? == some (.imm 32) then
      r ← direct body j
      if r.isNone then r ← build body j
    else if fn == "__rt_set_union" || fn == "__rt_set_diff" then
      r ← add body j
    match r with
    | some nb =>
      modify fun s => { s with count := s.count + 1, f := s.f.modify bid fun y => { y with body := nb } }
      j := (← get).resume
    | none => j := j + 1
  j := 0
  let n1 := ((← get).f.blk bid).body.size
  let fuelBound := 16 * n1 + 16
  for fuelStep in [0:fuelBound + 1] do
    if fuelStep == fuelBound then return fuelOut "Inplace.block"
    let body := ((← get).f.blk bid).body
    if j ≥ body.size then break
    match ← local_ body j with
    | some (nb, n) =>
      modify fun s => { s with count := s.count + 1, f := s.f.modify bid fun y => { y with body := nb } }
      j := j + n
    | none => j := j + 1
  return none

/-- 1 つの手続きの書き換え。（手続き、書き換えの数）。 -/
def rewrite (refs : HashMap SlotId Nat) (aligned : HashSet String) (f : Fn) : Fn × Nat := Id.run do
  let init : St := { f }
  let go : PM Unit := do
    for x in f.blockList do
      for p in x.phis do modify fun s => { s with nuses := (phiUses p).foldl (fun m u => m.insert u (m.getD u 0 + 1)) s.nuses }
      addCounts x.body
      countT x.term 1
    let mut work := f.order.toList
    -- 分けるたびに後ろのブロックを先頭に戻す（Python の `while work:`）。止まるのは、ブロックを 1 つ
    -- 済ませるたびに work が 1 つ減り、戻すのは分けたときだけで、分けるたびに文字の追加が 1 つ減るから
    repeat
      match work with
      | [] => break
      | b :: rest =>
        match ← block b with
        | some nxt => work := nxt :: rest
        | none => work := rest
  let ((), s) := (go.run (refs, aligned)).run init
  return (s.f, s.count)

end Inplace

/-- in-place の書き換えをモジュール全体に（-O で、展開の前）。Python の `inplace_module`。
    手続きの名前ごとの書き換えの数も返す（`--stats` の inplace）。 -/
def inplaceModule (fns0 : Array Fn) (data : Array Data) : Array Fn × HashMap String Nat := Id.run do
  let mut refs : HashMap SlotId Nat := {}
  for f in fns0 do
    for x in f.blockList do
      for q in x.body do
        if let .frameAddr _ (some s) _ := q then refs := refs.insert s (refs.getD s 0 + 1)
  let aligned : HashSet String := data.foldl (fun s d => if d.align ≥ 8 then s.insert d.label else s) {}
  let mut fns := #[]
  let mut counts := #[]
  for f in fns0 do
    let (f', n) := Inplace.rewrite refs aligned f
    fns := fns.push f'
    counts := counts.push n
  for i in [0:fns.size] do
    if counts[i]! == 0 then continue
    let f := fns[i]!
    let live := usedTemps f
    fns := fns.set! i (f.order.foldl (init := f) fun f b => f.modify b fun y => { y with body := y.body.filter fun q =>
      match q with
      | .frameAddr d .. => live.contains d
      | _ => true })
  let mut used : HashSet SlotId := {}
  for f in fns do
    for x in f.blockList do
      for q in x.body do
        if let .frameAddr _ (some s) _ := q then used := used.insert s
  for i in [0:fns.size] do
    if counts[i]! == 0 then continue
    fns := fns.modify i fun f => { f with slots := f.slots.filter (used.contains ·.id) }
  return (fns, (fns.zip counts).foldl (fun m (f, n) => m.insert f.name n) {})

end SableC.Opt
