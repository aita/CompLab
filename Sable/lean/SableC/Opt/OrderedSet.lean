/-
  OrderedSet：負でない整数の集合で、要素を足した順に反復するもの（doc/17-sablec.md §9）。
  -O のパスには、集合を反復する順が出力に届くところがある（支配辺境から φ を置く順、ループの本体の
  ブロックを回る順）。`Std.HashSet` の反復の順は表の作りで決まるので、ここでは足した順を配列に持ち、
  出力が実行ごとに、また Lean の版ごとに変わらないようにする。
  （Python の参照実装は CPython の `set` を使い、その順は表の作りで決まる。sablec はその順を写さない。）
  要素を消す操作は要らない（-O のパスで順序が効く集合は、要素を足すだけである）。
-/
import Std.Data.HashSet

namespace SableC.Opt

/-- 足した順に反復する、負でない整数の集合。 -/
structure OrderedSet where
  /-- 要素（足した順、重複なし）。 -/
  items : Array Nat := #[]
  /-- 属するかを O(1) で引くための表。 -/
  members : Std.HashSet Nat := {}
  deriving Inhabited

namespace OrderedSet

/-- 要素の数。 -/
def size (s : OrderedSet) : Nat := s.items.size

/-- 空か。 -/
def isEmpty (s : OrderedSet) : Bool := s.items.isEmpty

/-- `k ∈ s`。 -/
def contains (s : OrderedSet) (k : Nat) : Bool := s.members.contains k

/-- `k` を足す（あれば何もしない）。 -/
def insert (s : OrderedSet) (k : Nat) : OrderedSet :=
  if s.contains k then s else { items := s.items.push k, members := s.members.insert k }

/-- 足した順に並べた要素。 -/
def toArray (s : OrderedSet) : Array Nat := s.items

/-- 先頭から順に足した集合。 -/
def ofList (l : List Nat) : OrderedSet := l.foldl insert {}

/-- 先頭から順に足した集合。 -/
def ofArray (l : Array Nat) : OrderedSet := l.foldl insert {}

/-- 和：`a` の要素の後に、`b` の要素で `a` にないものを順に。 -/
def union (a b : OrderedSet) : OrderedSet := b.items.foldl insert a

end OrderedSet
end SableC.Opt
