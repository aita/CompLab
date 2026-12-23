/-
  Reassoc：整数の和と積の組み替え（doc/26-gvn.md §1）。Python の `opt/reassoc.py`。

  Briggs・Cooper（PLDI 1994）、Cooper・Torczon『Engineering a Compiler』§8.4 の、順位による組み替え。
  整数の `+ - *` は 64 ビットで折り返し、罠を起こさないので、和と積はどの順に計算しても同じビットになる。
  木（内側の節は 1 度だけ、同じ族の演算に、同じブロックで使われる `+ -` か `*`）を葉に平らにし、
  鎖に組み直す：足して引く temp は消し、残りの葉は順位（逆後順の番号）の順に、定数は 1 つに畳んで
  いちばん低い順位の葉の後に（全ての葉が同じ順位なら最後に）。ループの外で計算した値は順位が低いので先に来て、その部分和は LICM が外に出せる値になる。
  すでにその形の木はそのまま（変えたと言わない）。
-/
import SableC.Opt.Scalar

namespace SableC.Opt

open Std

namespace Reassoc

/-- 組み替える演算の族：和（葉に符号）と積。 -/
inductive Family where
  | sum
  | product
  deriving BEq

/-- 演算の族（組み替えるものなら）。 -/
def family : Op → Option Family
  | .add | .sub => some .sum
  | .mul => some .product
  | _ => none

/-- `+ - *` の命令と、そのブロック。 -/
structure Node where
  blk : BlockId
  dst : Temp
  op : Op
  a : Operand
  b : Operand
  deriving Inhabited

/-- 鎖の 1 つの輪：演算、左（`none` は前の輪の結果）、右。 -/
abbrev Link := Op × Option Operand × Operand

/-- 木の組み直し方：鎖か、計算の残らない 1 つの値。 -/
inductive Plan where
  | chain (links : Array Link)
  | value (o : Operand)

/-- 関数について知ること：各 temp の順位と使われる回数、木の節になりうる定義、節が使う temp の使用者。 -/
structure Trees where
  rank : HashMap Temp Nat := {}
  uses : HashMap Temp Nat := {}
  defs : HashMap Temp Node := {}
  users : HashMap Temp Node := {}

def nodeOf (b : BlockId) : Quad → Option Node
  | .bin dst op a c => some { blk := b, dst, op, a, b := c }
  | _ => none

namespace Trees

/-- o が、このブロックのこの族の木の内側の節なら、その定義。 -/
def inner (tr : Trees) (o : Operand) (blk : BlockId) (fam : Option Family) : Option Node :=
  match o with
  | .temp t =>
    if tr.uses.getD t 0 != 1 then none
    else match tr.defs[t]? with
      | some n => if n.blk == blk && family n.op == fam then some n else none
      | none => none
  | .imm _ => none

/-- n が木の内側の節か（組み直すのは木の根）。 -/
def isInner (tr : Trees) (n : Node) : Bool :=
  tr.uses.getD n.dst 0 == 1 &&
    match tr.users[n.dst]? with
    | some u => u.blk == n.blk && family u.op == family n.op
    | none => false

/-- n の木の葉と符号（積は常に 1）。`fuel` は節の数（木の深さの上限）。 -/
def leaves (tr : Trees) : Nat → Node → Int → Array (Int × Operand) → Array (Int × Operand)
  | 0, _, _, _ => fuelOut "Reassoc.leaves"
  | fuel + 1, n, sign, out =>
    let sb := if n.op == .sub then -sign else sign
    [(n.a, sign), (n.b, sb)].foldl (init := out) fun out (o, s) =>
      match tr.inner o n.blk (family n.op) with
      | some d => tr.leaves fuel d s out
      | none => out.push (s, o)

/-- n の木の内側の節を gone に足す。 -/
def nodes (tr : Trees) : Nat → Node → HashSet Temp → HashSet Temp
  | 0, _, _ => fuelOut "Reassoc.nodes"
  | fuel + 1, n, gone =>
    [n.a, n.b].foldl (init := gone) fun gone o =>
      match tr.inner o n.blk (family n.op) with
      | some d => tr.nodes fuel d (gone.insert d.dst)
      | none => gone

/-- n の木の今の形が鎖（左が常に前の輪）なら、その輪。 -/
def chain (tr : Trees) : Nat → Node → Option (Array Link)
  | 0, _ => fuelOut "Reassoc.chain"
  | fuel + 1, n =>
    if (tr.inner n.b n.blk (family n.op)).isSome then none
    else match tr.inner n.a n.blk (family n.op) with
      | none => some #[(n.op, some n.a, n.b)]
      | some d => (tr.chain fuel d).map (·.push (n.op, none, n.b))

/-- 順位の順（同じなら temp の番号の順）。 -/
def before (tr : Trees) (x y : Temp) : Bool :=
  let rx := tr.rank.getD x 0
  let ry := tr.rank.getD y 0
  rx < ry || (rx == ry && x < y)

end Trees

private def minInt : Int := -(2 ^ 63)

/-- 前の結果に演算と値をかける輪（負の定数は引く）。 -/
def linkOf (first : Option Operand) : Op × Operand → Link
  | (.add, .imm v) => if v < 0 && v != minInt then (.sub, first, .imm (-v)) else (.add, first, .imm v)
  | (op, o) => (op, first, o)

/-- 最初の項の値から始め、残りの項の演算と値を順にかける。かけるものがなければその値。 -/
def chainOf (terms : Array (Op × Operand)) : Plan :=
  let first := terms[0]!.2
  let rest := terms.extract 1 terms.size
  if rest.isEmpty then .value first
  else .chain (#[linkOf (some first) rest[0]!] ++ (rest.extract 1 rest.size).map (linkOf none))

/-- オペランドの順位（定数は 0）。 -/
def Trees.rankOf (tr : Trees) : Operand → Nat
  | .temp t => tr.rank.getD t 0
  | .imm _ => 0

/-- 定数 c（単位元でなければ）を、いちばん低い順位の項の後に。全てが同じ順位なら最後に。 -/
def withConstant (tr : Trees) (terms : Array (Op × Operand)) (op : Op) (c unit : Int) : Array (Op × Operand) :=
  if c == unit then terms
  else
    let low := if terms.isEmpty then 0 else tr.rankOf terms[0]!.2
    let lows := terms.filter fun (_, o) => tr.rankOf o == low
    let highs := terms.filter fun (_, o) => tr.rankOf o != low
    if highs.isEmpty then terms.push (op, .imm c) else lows.push (op, .imm c) ++ highs

/-- 積：定数を 1 つに畳み、temp を順位の順に。 -/
def product (tr : Trees) (leaves : Array (Int × Operand)) : Plan :=
  let c := leaves.foldl (init := (1 : Int)) fun c (_, o) => match o with
    | .imm v => wrap (c * v)
    | .temp _ => c
  let temps := (leaves.filterMap fun (_, o) => match o with | .temp t => some t | .imm _ => none).qsort tr.before
  if c == 0 then .value (.imm 0)
  else chainOf (withConstant tr (temps.map fun t => (Op.mul, Operand.temp t)) .mul c 1)

/-- 和：定数を 1 つに畳み、temp は差し引きの回数だけ順位の順に。足す項（定数も）が先頭、なければ 0 から。 -/
def sum (tr : Trees) (leaves : Array (Int × Operand)) : Plan := Id.run do
  let mut c : Int := 0
  let mut net : HashMap Temp Int := {}
  for (s, o) in leaves do
    match o with
    | .imm v => c := wrap (c + s * v)
    | .temp t => net := net.insert t (net.getD t 0 + s)
  let ts := (net.toArray.map (·.1)).qsort tr.before
  let mut terms : Array (Op × Operand) := #[]
  for t in ts do
    let n := net.getD t 0
    for _ in [0:n.natAbs] do terms := terms.push (if n > 0 then .add else .sub, .temp t)
  let all := withConstant tr terms .add c 0
  match all.findIdx? (·.1 == .add) with
  | none => return chainOf (#[(.add, .imm 0)] ++ all)
  | some i => return chainOf (#[all[i]!] ++ all.extract 0 i ++ all.extract (i + 1) all.size)

/-- 鎖の命令（最後の輪が dst を定める）。 -/
def emit (f0 : Fn) (dst : Temp) : Plan → Array Quad × Fn
  | .value o => (#[.copy dst o], f0)
  | .chain links => Id.run do
    let mut f := f0
    let mut out := #[]
    let mut prev : Operand := .imm 0
    for i in [0:links.size] do
      let (op, a, b) := links[i]!
      let (t, f') := if i + 1 == links.size then (dst, f) else f.newTemp
      f := f'
      out := out.push (.bin t op (a.getD prev) b)
      prev := .temp t
    return (out, f)

/-- 順位、使用の回数、木の節。 -/
def survey (f : Fn) (rpo : Array BlockId) : Trees := Id.run do
  let mut tr : Trees := {}
  for t in f.params ++ f.link.toList do tr := { tr with rank := tr.rank.insert t 1 }
  for i in [0:rpo.size] do
    let b := rpo[i]!
    let x := f.blk b
    for p in x.phis do tr := { tr with rank := tr.rank.insert p.dst (i + 1) }
    for q in x.body do
      let r := match q with
        | .load .. | .call .. => i + 1
        | _ => (uses q).foldl (fun r t => max r (tr.rank.getD t 0)) 0
      for t in defs q do tr := { tr with rank := tr.rank.insert t r }
      if let some n := nodeOf b q then
        if (family n.op).isSome then
          tr := { tr with defs := tr.defs.insert n.dst n,
                          users := (uses q).foldl (fun u t => u.insert t n) tr.users }
  for x in f.blockList do
    let mut ts : Array Temp := #[]
    for p in x.phis do ts := ts ++ phiUses p
    for q in x.body do ts := ts ++ uses q
    for t in ts ++ termUses x.term do tr := { tr with uses := tr.uses.insert t (tr.uses.getD t 0 + 1) }
  return tr

/-- n の木を計算するもの：葉を順位の順に、定数をいちばん低い順位の後に。 -/
def plan (tr : Trees) (fuel : Nat) (n : Node) : Plan :=
  let ls := tr.leaves fuel n 1 #[]
  if n.op == .mul then product tr ls else sum tr ls

/-- 組み直しが今の形と同じか。 -/
def same : Plan → Option (Array Link) → Bool
  | .chain l, some l' => l == l'
  | _, _ => false

/-- q の木を組み直すなら、その根と組み直し方（q が木の根でないか、木がすでに順位の順なら none）。 -/
def rebuild (tr : Trees) (fuel : Nat) (b : BlockId) (q : Quad) : Option (Node × Plan) :=
  match nodeOf b q with
  | none => none
  | some n =>
    if (family n.op).isNone || tr.isInner n then none
    else
      let p := plan tr fuel n
      if same p (tr.chain fuel n) then none else some (n, p)

end Reassoc

open Reassoc in
/-- 順位の順でない `+ - *` の木を組み直す（Briggs・Cooper 1994）。何か変えたか。 -/
def reassoc (f0 : Fn) : Fn × Bool := Id.run do
  let rpo := (dominators f0).rpo
  let tr := survey f0 rpo
  let fuel := tr.defs.size + 1
  let mut f := f0
  let mut changed := false
  for b in rpo do
    let x := f.blk b
    let mut body : Array Quad := #[]
    let mut gone : HashSet Temp := {}
    for q in x.body do
      match rebuild tr fuel b q with
      | none => body := body.push q
      | some (n, p) =>
        gone := tr.nodes fuel n gone
        let (qs, f') := emit f n.dst p
        f := f'
        body := body ++ qs
        changed := true
    let gone' := gone
    let kept := body.filter fun q => match q with
      | .bin d .. => !gone'.contains d
      | _ => true
    f := f.set { x with body := kept }
  return (f, changed)

end SableC.Opt
