/-
  ProbeSet：CPython の `set` を、負でない整数だけについて、反復の順序まで同じに写したもの。
  Python の最適化パスには、`set` を反復した順が出力に届くところがある（支配辺境の φ の置き場、
  ループの本体のブロック）。CPython の `set` は開番地法のハッシュ表で、整数のハッシュは値そのもの
  なので、表の中の並びは挿入の履歴と表の大きさだけで決まる。ここでは `Objects/setobject.c`
  （3.13）の `set_add_entry`・`set_insert_clean`・`set_table_resize`・`set_merge` を写す。
  要素を消す操作は持たない（消すと表に dummy が残り、順序の規則が変わる。最適化パスで順序が
  効く集合は、要素を足すだけである）。OCaml 版の `Probe_set` と同じもの。
-/
import SableC.Opt.Fuel

namespace SableC.Opt

/-- CPython の `set`（負でない整数だけ）。`table` の `-1` は空き。 -/
structure ProbeSet where
  table : Array Int := Array.mkArray 8 (-1)
  mask : Nat := 7
  fill : Nat := 0
  used : Nat := 0
  deriving Inhabited

namespace ProbeSet

private def linearProbes : Nat := 9

/-- `k` の探索列で、空きか `k` のある最初の位置。CPython と同じく、各位置から 9 個ずつ線形に見て、
    次の位置は `i * 5 + 1 + perturb`。表には必ず空きがあるので止まる（燃料は表の大きさで十分）。 -/
private def probe (table : Array Int) (mask : Nat) (k : Nat) : Nat := Id.run do
  let mut i := k &&& mask
  let mut perturb := k
  let fuelBound := table.size + 64
  for fuelStep in [0:fuelBound + 1] do
    if fuelStep == fuelBound then return fuelOut "ProbeSet.probe"
    let probes := if i + linearProbes ≤ mask then linearProbes else 0
    for e in [i:i + probes + 1] do
      let x := table[e]!
      if x == -1 || x == (k : Int) then return e
    perturb := perturb >>> 5
    i := (i * 5 + 1 + perturb) &&& mask
  return 0

/-- 要素の数。 -/
def size (s : ProbeSet) : Nat := s.used

/-- 空か。 -/
def isEmpty (s : ProbeSet) : Bool := s.used == 0

/-- `k ∈ s`。 -/
def contains (s : ProbeSet) (k : Nat) : Bool := s.table[probe s.table s.mask k]! == (k : Int)

private def insertClean (table : Array Int) (mask : Nat) (k : Nat) : Array Int :=
  table.set! (probe table mask k) k

/-- `set_table_resize`：`minused` より大きい最小の 2 のべき（8 以上）の表に、古い表の順に入れ直す。 -/
private def resize (s : ProbeSet) (minused : Nat) : ProbeSet := Id.run do
  let mut n := 8
  -- 止まる：数が 1 周ごとに減る（増える）
  while n ≤ minused do n := n * 2
  let mask := n - 1
  let mut table := Array.mkArray n (-1)
  for k in s.table do
    if k != -1 then table := insertClean table mask k.toNat
  return { table, mask, fill := s.used, used := s.used }

/-- `s.add(k)`。 -/
def insert (s : ProbeSet) (k : Nat) : ProbeSet :=
  let e := probe s.table s.mask k
  if s.table[e]! == (k : Int) then s
  else
    let s := { s with table := s.table.set! e k, fill := s.fill + 1, used := s.used + 1 }
    if s.fill * 5 < s.mask * 3 then s
    else resize s (if s.used > 50000 then s.used * 2 else s.used * 4)

/-- 表の順に並べた要素（Python の `list(s)`、`for x in s`）。 -/
def toArray (s : ProbeSet) : Array Nat :=
  s.table.foldl (fun a k => if k != -1 then a.push k.toNat else a) #[]

/-- `set(l)`：先頭から順に足す。 -/
def ofList (l : List Nat) : ProbeSet := l.foldl insert {}

/-- `set(a)`：先頭から順に足す。 -/
def ofArray (l : Array Nat) : ProbeSet := l.foldl insert {}

/-- `so |= other`（`set_merge`）。 -/
def merge (so other : ProbeSet) : ProbeSet := Id.run do
  if other.used == 0 then return so
  let mut so := so
  if (so.fill + other.used) * 5 ≥ so.mask * 3 then so := resize so ((so.used + other.used) * 2)
  if so.fill == 0 && so.mask == other.mask && other.fill == other.used then
    return { so with table := other.table, fill := other.fill, used := other.used }
  if so.fill == 0 then
    let mut table := so.table
    for k in other.table do
      if k != -1 then table := insertClean table so.mask k.toNat
    return { so with table, fill := other.used, used := other.used }
  for k in other.table do
    if k != -1 then so := so.insert k.toNat
  return so

/-- `s.copy()`。 -/
def copy (s : ProbeSet) : ProbeSet := merge {} s

/-- `a | b`。 -/
def union (a b : ProbeSet) : ProbeSet := merge (copy a) b

instance : Membership Nat ProbeSet where
  mem s k := s.contains k = true

instance (k : Nat) (s : ProbeSet) : Decidable (k ∈ s) :=
  inferInstanceAs (Decidable (s.contains k = true))

end ProbeSet
end SableC.Opt
