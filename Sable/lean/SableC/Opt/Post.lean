/-
  Post：割付けの後の -O の変形（doc/21-backopt.md §17、§18）。Python の `sable/peephole.py` と
  （advanced：-O だけ。覗き穴は McKeeman 1965、スケジューリングは臨界路を優先度にしたリストスケジューリング。）
  `sable/sched.py` の RISC-V の部分（sablec は RISC-V だけなので、x86-64 の `lea` と AArch64 の
  番地の形の規則は要らない）。

  - mergeMoves：両端が同じ色の move（emit が落とすもの）で結ばれた temp を 1 つにし、move を消す。
  - peephole：1 命令と 2 命令の窓を滑らせ、規則の表で書き換える（`identity`、`reload`、`fold`）。
  - schedule：ラベル・分岐・呼出しで区切った直線の部分ごとのリストスケジューリング。依存は色を
    通したレジスタとメモリ、優先度は臨界路の長さ、同点はコードの前のもの。模型の上で早く終わる
    ときだけ新しい順を使う。

  どれも temp の上の命令と色に働く。証明書は割付けの出力のもの（この 3 つの前）のままで、この 3 つは
  入らない。Pipeline は変形した後の命令について、色の塗り方が今も正しいこと（生存、干渉、`result`）だけを
  同じ検査器で確かめる（`--verify` でも。doc/21-backopt.md §19）。
-/
import Std.Data.HashMap
import Std.Data.HashSet
import SableC.Assem
import SableC.Opt.Fuel

namespace SableC.Opt.Post

open Std
open SableC.Assem

abbrev Colour := HashMap Temp Temp

def reg (c : Colour) (t : Temp) : Temp := c.getD t t

/-- `parent` を根まで辿る。連鎖は辺の数（`parent` の大きさ）より長くない（上限つきの繰り返し）。 -/
def root (parent : HashMap Temp Temp) (t : Temp) : Temp := Id.run do
  let mut x := t
  for _ in [0:parent.size + 1] do
    match parent[x]? with
    | some p => x := p
    | none => return x
  return fuelOut "Post.root"

/-- 両端が同じ色の move で結ばれた temp は、その中で最小のもの（ただし、作り直した temp のコピー
    （証明書がその唯一の使用を検査する）は、ほかにあれば名前にしない）になる。move は消える。 -/
def mergeMoves (code : Array Instr) (c : Colour) (copies : HashSet Temp) : Array Instr := Id.run do
  let mut parent : HashMap Temp Temp := {}
  for i in code do
    if let .move _ d s := i then
      if reg c d == reg c s then
        let a := root parent d
        let b := root parent s
        if a != b then
          -- コピーでないものが先、同じなら番号の小さいもの
          let before := (!copies.contains a && copies.contains b) || (copies.contains a == copies.contains b && a < b)
          let lo := if before then a else b
          let hi := if lo == a then b else a
          parent := parent.insert hi lo
  let r := root parent
  return code.filterMap fun i => match i with
    | .move a d s => if r d != r s then some (.move a (r d) (r s)) else none
    | .oper a d s js sl => some (.oper a (d.map r) (s.map r) js sl)
    | .label .. => some i

/-- 10 進の整数（負でもよい）で、ほかに何もない。 -/
def number (s : String) : Option Int :=
  let digits := if s.startsWith "-" then s.drop 1 else s
  if !digits.isEmpty && digits.all Char.isDigit then s.toInt? else none

def after (asm pre : String) : Option Int :=
  if asm.startsWith pre then number (asm.drop pre.length) else none

/-- 定めた役目のレジスタ（zero、sp、fp）：規則はこれに触る命令を書き換えない。 -/
def fixed : List Temp := [FP, ZERO, SP]

def plain (c : Colour) (ts : List Temp) : Bool := ts.all fun t => !fixed.contains (reg c t)

def mv (d s : Temp) : Instr := .move "mv `d0, `s0" d s

/-- 窓 1：何もしない演算（0 を足す、0 だけずらす、-1 との and …）は move に。 -/
def identity (c : Colour) : Instr → Option Instr
  | .oper a [d] [s] none none =>
    if plain c [d, s] && ["addi `d0, `s0, 0", "ori `d0, `s0, 0", "xori `d0, `s0, 0", "slli `d0, `s0, 0",
        "srli `d0, `s0, 0", "srai `d0, `s0, 0", "andi `d0, `s0, -1"].contains a then some (mv d s) else none
  | _ => none

/-- 1 つのレジスタに定数 `n` を足して 1 つのレジスタに書く命令なら `n`。 -/
def addend : Instr → Option Int
  | .oper a [_] [_] none none => after a "addi `d0, `s0, "
  | _ => none

/-- 窓 2：同じレジスタに続けて定数を足す 2 命令は、和を足す 1 命令（和が 0 なら move）に。 -/
def fold (c : Colour) (x y : Instr) : Option Instr :=
  match addend x, addend y, x, y with
  | some a, some b, .oper _ [xd] [xs] _ _, .oper _ [yd] [ys] _ _ =>
    let r := reg c xd
    if reg c ys != r || reg c yd != r || !plain c [xd, xs] then none
    else
      let n := a + b
      if n == 0 then some (mv yd xs)
      else if -2048 ≤ n && n < 2048 then some (.oper s!"addi `d0, `s0, {n}" [yd] [xs] none none)
      else none
  | _, _, _, _ => none

/-- 窓 2：spill のスロットに書いた直後に読み戻すなら、値はまだ書いたレジスタにある。読み出しを move に
    する（書き込みは後の読み出しのために残す）。 -/
def reload (c : Colour) (spills : HashSet SlotId) (x y : Instr) : Option Instr :=
  match x, y with
  | .oper "sd `s0, {off}(`s1)" _ [v, xb] _ (some s), .oper "ld `d0, {off}(`s0)" [w] [yb] _ (some s') =>
    if s == s' && spills.contains s && reg c xb == reg c yb then some (mv w v) else none
  | _, _ => none

/-- 書き換えた命令列と、書き換えの数。`spills` は手続きの spill のスロット（割付けの spill の命令だけが
    読み書きする）。 -/
def peephole (code0 : Array Instr) (c : Colour) (copies : HashSet Temp) (spills : HashSet SlotId) :
    Array Instr × Nat := Id.run do
  let code := mergeMoves code0 c copies
  let mut out : Array Instr := #[]
  let mut n := 0
  for i0 in code do
    let mut i := i0
    if let some y := identity c i then
      n := n + 1
      i := y
    out := out.push i
    -- 出力の最後の 2 つを、規則が書き換える限り（1 つにしたものが、さらにその前と 1 つになることも）。
    -- 1 つにするたびに出力が 1 つ縮み、`reload` は最初に 1 度しか働かない（その後の最後の命令は
    -- 読み出しでない）ので、出力の長さより 1 多い回数で止まる
    for _ in [0:out.size + 1] do
      if out.size < 2 then break
      let x := out[out.size - 2]!
      let y := out[out.size - 1]!
      if let .label .. := x then break
      if let .label .. := y then break
      if let some z := reload c spills x y then
        out := out.pop.push z
        n := n + 1
        continue
      match fold c x y with
      | some z =>
        out := (out.pop.pop).push z
        n := n + 1
      | none => break
  -- 規則が作った move のうち、両端が同じレジスタのものも消える
  return (mergeMoves out c copies, n)

/-! ## 命令のスケジューリング -/

def LOAD : Nat := 3
def MUL : Nat := 3
def DIV : Nat := 12

def LOADS : List String := ["ld", "lw", "lwu", "lh", "lhu", "lb", "lbu", "fld"]
def STORES : List String := ["sd", "sw", "sh", "sb", "fsd"]
def MULS : List String := ["mul", "mulh", "mulhu", "mulhsu", "mulw", "madd", "msub", "smulh", "umulh"]
def DIVS : List String := ["div", "divu", "rem", "remu", "divw", "remw", "sdiv", "udiv"]
def STOPS : List String := ["call", "jal", "jalr", "bl", "blr", "ret", "ecall", "syscall"]

/-- 命令の各行の語（空の行は除く）。 -/
def lines (asm : String) : List (List String) :=
  (asm.splitOn "\n").filterMap fun l =>
    match (l.split Char.isWhitespace).filter (!·.isEmpty) with
    | [] => none
    | w => some w

/-- 直線の部分を区切る命令：ラベル、分岐、呼出し、戻り、止まりうるもの（`__rt_`、局所ラベル）。 -/
def barrier : Instr → Bool
  | .label .. => true
  | .move .. => false
  | .oper a _ _ js _ =>
    js.isSome || (a.splitOn "__rt_").length > 1 || (lines a).any fun w => STOPS.contains w.head! || w.head!.endsWith ":"

/-- "store"、"load"、またはメモリに触らなければ ""。 -/
def memory : Instr → String
  | .oper a .. =>
    let ops := (lines a).map (·.head!)
    if ops.any STORES.contains then "store" else if ops.any LOADS.contains then "load" else ""
  | _ => ""

def latency (i : Instr) : Nat :=
  match i with
  | .oper a .. =>
    (lines a).foldl (fun n w => max n (if MULS.contains w.head! then MUL else if DIVS.contains w.head! then DIV else 1))
      (if memory i == "load" then LOAD else 1)
  | _ => 1

def slotOf : Instr → Option SlotId
  | .oper _ _ _ _ sl => sl
  | _ => none

/-- 直線の部分 1 つ：新しい順と、元の場所から動いた命令の数。 -/
def scheduleRun (run : Array Instr) (c : Colour) : Array Instr × Nat := Id.run do
  let n := run.size
  if n < 2 then return (run, 0)
  let regs := run.map fun i => (i.defs.map (reg c), i.uses.map (reg c))
  let mem := run.map memory
  let lat := run.map latency
  let meets (a b : List Temp) : Bool := a.any b.contains
  let mut succ : Array (Array (Nat × Nat)) := Array.mkArray n #[]
  let mut pred : Array (Array (Nat × Nat)) := Array.mkArray n #[]
  for j in [0:n] do
    for k in [0:j] do
      let (dk, uk) := regs[k]!
      let (dj, uj) := regs[j]!
      let disjoint := match slotOf run[k]!, slotOf run[j]! with
        | some a, some b => a != b
        | _, _ => false
      let e : Option Nat :=
        if meets dk uj then some lat[k]!
        else if meets dk dj || meets uk dj
            || (mem[k]! != "" && mem[j]! != "" && (mem[k]! == "store" || mem[j]! == "store") && !disjoint) then some 1
        else none
      if let some e := e then
        succ := succ.modify k (·.push (j, e))
        pred := pred.modify j (·.push (k, e))
  let mut prio : Array Nat := Array.mkArray n 0
  for j' in [0:n] do
    let j := n - 1 - j'
    prio := prio.set! j (succ[j]!.foldl (fun m (s, e) => max m (e + prio[s]!)) lat[j]!)
  let length (order : Array Nat) : Nat := Id.run do
    let mut start : Array Nat := Array.mkArray n 0
    let mut t := 0
    let mut fin := 0
    for j in order do
      let s := pred[j]!.foldl (fun m (p, e) => max m (start[p]! + e)) t
      start := start.set! j s
      t := s + 1
      fin := max fin (s + lat[j]!)
    return fin
  let mut waiting := pred.map (·.size)
  let mut earliest : Array Nat := Array.mkArray n 0
  let mut done : Array Bool := Array.mkArray n false
  let mut order : Array Nat := #[]
  let mut cycle := 0
  -- 1 周ごとに 1 命令を出すか、待つ（待った次の周には必ず出せる）ので、2n 周で終わる
  for _ in [0:2 * n] do
    if order.size == n then break
    let free := (List.range n).filter fun j => !done[j]! && waiting[j]! == 0
    match free.filter (earliest[·]! ≤ cycle) with
    | [] => cycle := free.foldl (fun m j => min m earliest[j]!) (earliest[free.head!]!)
    | first :: rest =>
      let pick := rest.foldl (fun p j => if prio[j]! > prio[p]! then j else p) first
      order := order.push pick
      done := done.set! pick true
      for (s, e) in succ[pick]! do
        waiting := waiting.modify s (· - 1)
        earliest := earliest.modify s (max · (cycle + e))
      cycle := cycle + 1
  if order.size != n then return fuelOut "Post.scheduleRun"
  if length order < length (Array.range n) then
    return (order.map (run[·]!), ((List.range n).filter fun p => order[p]! != p).length)
  return (run, 0)

/-- 並べ替えた命令列と、動いた命令の数。 -/
def schedule (code : Array Instr) (c : Colour) : Array Instr × Nat := Id.run do
  let mut out : Array Instr := #[]
  let mut run : Array Instr := #[]
  let mut moved := 0
  for i in code do
    if barrier i then
      let (new, m) := scheduleRun run c
      out := out ++ new |>.push i
      moved := moved + m
      run := #[]
    else run := run.push i
  let (new, m) := scheduleRun run c
  return (out ++ new, moved + m)

end SableC.Opt.Post
