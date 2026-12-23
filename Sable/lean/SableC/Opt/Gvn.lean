/-
  Gvn：楽観的な大域値番号付け（doc/26-gvn.md §2）。Python の `opt/gvn.py`。

  Simpson の RPO 算法（Simpson 1996、Briggs・Cooper・Simpson 1997 §4）。Alpern・Wegman・Zadeck
  （POPL 1988）の合同を見つける。
    番号付け：各 temp の値番号は代表の temp か定数。まだ番号のない temp は ⊤。逆後順にブロックを
      回り、定義ごとに（演算、被演算子の番号）の鍵を表で引く（表は 1 周ごとに空にする）。番号の
      ある引数が全て同じ番号の φ はその番号。何も変わらなくなるまで繰り返す。
    除去：支配木に沿って、支配する定義が同じ番号を持つ定義をその写しに（`dvnt` と同じ有効範囲付きの表）。
-/
import SableC.Opt.Scalar

namespace SableC.Opt

open Std

namespace Gvn

/-- 鍵の中の値番号：temp が定数より先（Python の `(0, t)` と `(1, v)`）。 -/
inductive KV where
  | t (t : Temp)
  | i (v : Int)
  deriving BEq, Hashable, Inhabited

/-- Python のタプルの順。 -/
def KV.lt : KV → KV → Bool
  | .t a, .t b => a < b
  | .t _, .i _ => true
  | .i _, .t _ => false
  | .i a, .i b => a < b

def kv : Operand → KV
  | .temp t => .t t
  | .imm v => .i v

/-- 定義の計算するもの（値番号で）。 -/
inductive Key where
  | phi (b : BlockId) (args : List (BlockId × Option KV))
  | bin (op : Nat) (a b : KV)
  | addr (s : String)
  | frame (s : Option SlotId) (b : Option KV)
  | check (code rel : Nat) (a b : KV)
  deriving BEq, Hashable

/-- 値番号：temp → 代表の temp か定数（ないのは ⊤）。 -/
abbrev Numbers := HashMap Temp Operand

/-- オペランドの番号（番号のない temp はそれ自身）。 -/
def numOf (vn : Numbers) : Operand → Operand
  | .temp t => vn.getD t (.temp t)
  | o => o

private def findOrAdd (table : HashMap Key Operand) (k : Key) (t : Temp) : Operand × HashMap Key Operand :=
  match table[k]? with
  | some v => (v, table)
  | none => (.temp t, table.insert k (.temp t))

/-- φ の番号：番号のある引数のただ 1 つの番号か、鍵の番号。全て ⊤ なら none。 -/
def phiValue (vn : Numbers) (table : HashMap Key Operand) (reached : HashSet BlockId) (b : BlockId)
    (p : Phi) : Option Operand × HashMap Key Operand :=
  let args := (p.args.filter (reached.contains ·.1)).qsort (·.1 < ·.1) |>.map fun (k, a) =>
    match a with
    | .temp t => (k, vn[t]?)
    | .imm _ => (k, some a)
  let known := args.foldl (init := (#[] : Array Operand)) fun ks (_, v) => match v with
    | some v => if ks.contains v then ks else ks.push v
    | none => ks
  if known.isEmpty then (none, table)
  else if known.size == 1 then (some known[0]!, table)
  else
    let (v, table) := findOrAdd table (.phi b (args.toList.map fun (k, v) => (k, v.map kv))) p.dst
    (some v, table)

/-- q の定める t の番号。 -/
def value (vn : Numbers) (table : HashMap Key Operand) (q : Quad) (t : Temp) : Operand × HashMap Key Operand :=
  match q with
  | .copy _ s => (numOf vn s, table)
  | .bin _ op a b =>
    match numOf vn a, numOf vn b with
    | .imm x, .imm y => (.imm (wrap (evaluate op x y)), table)
    | x, y =>
      let (kx, ky) := (kv x, kv y)
      let (kx, ky) := if commutative op && ky.lt kx then (ky, kx) else (kx, ky)
      findOrAdd table (.bin (opIdx op) kx ky) t
  | .addr _ s => findOrAdd table (.addr s) t
  | .frameAddr _ s b => findOrAdd table (.frame s (b.map fun b => kv (numOf vn (.temp b)))) t
  | _ => (.temp t, table)                     -- 読み出しと呼出し：それだけの値

/-- 逆後順に 1 周：番号と、どれか変わったか。 -/
def pass (f : Fn) (vn0 : Numbers) (reached : HashSet BlockId) (rpo : Array BlockId) : Numbers × Bool := Id.run do
  let mut vn := vn0
  let mut table : HashMap Key Operand := {}
  let mut changed := false
  for b in rpo do
    let x := f.blk b
    for p in x.phis do
      let (v, table') := phiValue vn table reached b p
      table := table'
      if let some v := v then
        if vn[p.dst]? != some v then
          vn := vn.insert p.dst v
          changed := true
    for q in x.body do
      for t in defs q do
        let (v, table') := value vn table q t
        table := table'
        if vn[t]? != some v then
          vn := vn.insert t v
          changed := true
  return (vn, changed)

/-- 到達できるブロックで定義される全ての temp の値番号（Simpson の RPO 算法）。 -/
def number (f : Fn) (rpo : Array BlockId) : Numbers := Id.run do
  let mut vn : Numbers := {}
  for t in f.params ++ f.link.toList do vn := vn.insert t (.temp t)
  let reached : HashSet BlockId := rpo.foldl (·.insert ·) {}
  -- 番号は ⊤ から始まり、1 周ごとに分かれるだけ（合流はしない）：定義の数とブロックの数の分で足りる
  let defsCount := f.blockList.foldl (fun n x => n + x.phis.size + x.body.size) 0
  let bound := defsCount + rpo.size + 3
  for step in [0:bound + 1] do
    if step == bound then return fuelOut "Gvn.number"
    let (vn', changed) := pass f vn reached rpo
    vn := vn'
    if !changed then return vn
  return vn

/-- 除去の有効範囲付きの表：代表 → ここでその値を持つ temp、ここまでに通った検査、今のブロックの足したもの。 -/
structure Scope where
  avail : HashMap Temp Temp := {}
  checks : HashSet Key := {}
  added : Array Temp := #[]
  addedChecks : Array Key := #[]
  changed : Bool := false

/-- t が写しになれるもの：定数か、同じ値を持つ支配する temp。none なら t がその値を持つ（added に記す）。 -/
def Scope.holder (s : Scope) (vn : Numbers) (t : Temp) : Option Operand × Scope :=
  match numOf vn (.temp t) with
  | .imm v => (some (.imm v), s)
  | .temp v =>
    match s.avail[v]? with
    | some h => (some (.temp h), s)
    | none => (none, { s with avail := s.avail.insert v t, added := s.added.push v })

/-- 1 つのブロックの除去。 -/
def eliminateBlock (vn : Numbers) (s0 : Scope) (x : OBlock) : OBlock × Scope := Id.run do
  let mut s := s0
  let mut phis := #[]
  let mut copies := #[]
  for p in x.phis do
    let (h, s') := s.holder vn p.dst
    s := s'
    match h with
    | none => phis := phis.push p
    | some h =>
      copies := copies.push (Quad.copy p.dst h)
      s := { s with changed := true }
  let mut body := #[]
  for q in x.body do
    if let .check c r a b := q then
      let k := Key.check c (opIdx r) (kv (numOf vn a)) (kv (numOf vn b))
      if s.checks.contains k then
        s := { s with changed := true }
      else
        s := { s with checks := s.checks.insert k, addedChecks := s.addedChecks.push k }
        body := body.push q
    else if isPure q then
      let dst := (def? q).getD 0
      let (h, s') := s.holder vn dst
      s := s'
      match h, q with
      | none, _ => body := body.push q
      | some h, .copy _ src =>
        if src == h then body := body.push q
        else
          body := body.push (.copy dst h)
          s := { s with changed := true }
      | some h, _ =>
        body := body.push (.copy dst h)
        s := { s with changed := true }
    else
      -- 読み出しと呼出し：それだけの値の代表
      for t in defs q do s := (s.holder vn t).2
      body := body.push q
  return ({ x with phis, body := copies ++ body }, s)

end Gvn

open Gvn in
/-- 楽観的な大域値番号付けと除去（Simpson の RPO 算法）。φ を通る等しさ（同じ歩みで回る 2 つの
    誘導変数）も見つけ、`dvnt` の見つけるものは全て見つける。何か変えたか。 -/
def gvn (f0 : Fn) : Fn × Bool := Id.run do
  let d := dominators f0
  let vn := number f0 d.rpo
  let mut f := f0
  let mut s : Scope := {}
  let mut stack : Array (BlockId × Bool × Array Temp × Array Key) := #[(f.entry, false, #[], #[])]
  -- 止まる：支配木の各ブロックを 1 度ずつ、入るときと出るときに積む
  while h : stack.size > 0 do
    let (b, leaving, added, addedChecks) := stack[stack.size - 1]
    stack := stack.pop
    if leaving then
      s := { s with avail := added.foldl (·.erase ·) s.avail, checks := addedChecks.foldl (·.erase ·) s.checks }
      continue
    let (x, s') := eliminateBlock vn { s with added := #[], addedChecks := #[] } (f.blk b)
    s := s'
    f := f.set x
    stack := stack.push (b, true, s.added, s.addedChecks)
    for c in (d.kids b).reverse do stack := stack.push (c, false, #[], #[])
  return (f, s.changed)

end SableC.Opt
