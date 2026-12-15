/-
  Select：命令選択（Quad IR → temp の上の RISC-V 命令）。Python の `sable/select.py`。

  Quad IR は既に RISC-V の形（オペランドは原子、メモリは base + off、比較は分岐と一体）なので、
  Maximal Munch のタイル貼りは quad ごとの 1 つの場合分けになる。残るのは 12 ビットに収まる即値の形を選び、
  収まらなければ `li` で作ること。
  手続きの入口と出口の規約もここで明示する：引数を a0..a7 から temp へ移し（9 個目からは呼出し元が自分の sp に置いたものを
  fp, fp+8, ... から読む）、呼ばれ側保存レジスタを入口で temp へ、
  出口で元へ移す（退避するかは割付器が決める）。呼出しは引数レジスタを読み、呼出し側保存の全てを書く 1 命令。
-/
import SableC.Quad
import SableC.Assem
import SableC.Cfg

namespace SableC.Select

open Assem

private def branchName : Op → String
  | .eq => "beq" | .ne => "bne" | .lt => "blt" | .ge => "bge" | .le => "ble" | .gt => "bgt"
  | .ltu => "bltu" | .geu => "bgeu" | .leu => "bleu" | .gtu => "bgtu" | _ => "?"

private def aluName : Op → String
  | .add => "add" | .sub => "sub" | .mul => "mul" | .div => "div" | .rem => "rem"
  | .and => "and" | .or => "or" | .xor => "xor" | .shl => "sll" | .shr => "srl" | .sar => "sra"
  | _ => "?"

private def aluImm? : Op → Option String
  | .add => some "addi" | .and => some "andi" | .or => some "ori" | .xor => some "xori"
  | .shl => some "slli" | .shr => some "srli" | .sar => some "srai" | _ => none

private def fits12 (v : Int) : Bool := -2048 ≤ v && v < 2048

def blockLabel (fname : String) (b : BlockId) : String := s!".L{fname}.B{b}"

/-- 命令選択の状態：出した命令、次の temp、呼ばれ側保存レジスタとその退避先。 -/
structure St where
  fname : String
  out : Array Instr := #[]
  nextTemp : Nat
  calleeSaved : List Temp
  saves : Array (Temp × Temp) := #[]
  long : Bool

/-- 命令選択のモナド。 -/
abbrev SelectM := StateT St (Except BackError)

private def tmp : SelectM Temp := modifyGet fun s => (s.nextTemp, { s with nextTemp := s.nextTemp + 1 })

private def emit (i : Instr) : SelectM Unit := modify fun s => { s with out := s.out.push i }

private def op (asm : String) (dst src : List Temp) (jumps : Option (List String) := none)
    (slot : Option SlotId := none) : SelectM Unit :=
  emit (.oper asm dst src jumps slot)

private def mv (d s : Temp) : SelectM Unit := do
  if d != s then emit (.move "mv `d0, `s0" d s)

/-- オペランドをレジスタに：0 は zero、それ以外の即値は新しい temp へ li。 -/
private def reg : Operand → SelectM Temp
  | .temp t => pure t
  | .imm v => do
    if v == 0 then return ZERO
    let t ← tmp
    op s!"li `d0, {v}" [t] []
    return t

private def to (d : Temp) : Operand → SelectM Unit
  | .imm v => op s!"li `d0, {v}" [d] []
  | .temp t => mv d t

private def compare (d : Temp) (op0 : Op) (a0 b0 : Operand) : SelectM Unit := do
  let (o, a, b) := match op0 with
    | .gt | .gtu | .le | .leu => (op0.swap, b0, a0)
    | _ => (op0, a0, b0)
  if o == .eq || o == .ne then
    let ra ← reg a
    let x ← match b with
      | .imm 0 => pure ra
      | .imm v =>
        if fits12 v then do
          let x ← tmp
          op s!"xori `d0, `s0, {v}" [x] [ra]
          pure x
        else do
          let x ← tmp
          let rb ← reg b
          op "xor `d0, `s0, `s1" [x] [ra, rb]
          pure x
      | .temp _ => do
        let x ← tmp
        let rb ← reg b
        op "xor `d0, `s0, `s1" [x] [ra, rb]
        pure x
    op (if o == .eq then "seqz `d0, `s0" else "snez `d0, `s0") [d] [x]
    return
  let unsigned := o == .ltu || o == .geu
  let ins := if unsigned then "sltu" else "slt"
  let target ← if o == .lt || o == .ltu then pure d else tmp
  match b with
  | .imm v =>
    if fits12 v then
      let ra ← reg a
      op s!"{if unsigned then "sltiu" else "slti"} `d0, `s0, {v}" [target] [ra]
    else
      let ra ← reg a
      let rb ← reg b
      op s!"{ins} `d0, `s0, `s1" [target] [ra, rb]
  | .temp _ =>
    let ra ← reg a
    let rb ← reg b
    op s!"{ins} `d0, `s0, `s1" [target] [ra, rb]
  if target != d then                                   -- GE：LT の否定
    op "xori `d0, `s0, 1" [d] [target]

private def binop (d : Temp) (o : Op) (a0 b0 : Operand) : SelectM Unit := do
  let (a, b) := match a0, b0 with
    | .imm _, .temp _ =>
      if [Op.add, .and, .or, .xor, .mul, .eq, .ne].contains o then (b0, a0) else (a0, b0)
    | _, _ => (a0, b0)
  if o.isRel then
    compare d o a b
    return
  if let .imm v := b then
    if o == .sub && fits12 (-v) then
      let ra ← reg a
      op s!"addi `d0, `s0, {-v}" [d] [ra]
      return
    if let some name := aluImm? o then
      let isShift := o == .shl || o == .shr || o == .sar
      if isShift || fits12 v then
        let v := if isShift then v % 64 else v
        let ra ← reg a
        op s!"{name} `d0, `s0, {v}" [d] [ra]
        return
  let ra ← reg a
  let rb ← reg b
  op s!"{aluName o} `d0, `s0, `s1" [d] [ra, rb]

private def load (d b : Temp) (o : Int) (w : Nat) : SelectM Unit := do
  let ins := if w == 1 then "lbu" else "ld"
  if fits12 o then
    op s!"{ins} `d0, {o}(`s0)" [d] [b]
  else
    let t ← tmp
    op s!"li `d0, {o}" [t] []
    op "add `d0, `s0, `s1" [t] [b, t]
    op s!"{ins} `d0, 0(`s0)" [d] [t]

private def store (b : Temp) (o : Int) (s : Operand) (w : Nat) : SelectM Unit := do
  let ins := if w == 1 then "sb" else "sd"
  let sr ← reg s
  if fits12 o then
    op s!"{ins} `s0, {o}(`s1)" [] [sr, b]
  else
    let t ← tmp
    op s!"li `d0, {o}" [t] []
    op "add `d0, `s0, `s1" [t] [b, t]
    op s!"{ins} `s0, 0(`s1)" [] [sr, t]

private def quad : Quad → SelectM Unit
  | .bin d o a b => binop d o a b
  | .copy d s => to d s
  | .load d b o w => load d b o w
  | .store b o s w => store b o s w
  | .frameAddr d s b => do
    let base := b.getD FP
    match s with
    | none => op "addi `d0, `s0, 0" [d] [base]
    | some sl => op "addi `d0, `s0, {off}" [d] [base] none (some sl)
  | .addr d n => op s!"la `d0, {n}" [d] []
  | .call d fn args lk => do
    -- 9 個目からはスタック：sp, sp+8, ... に置いてから a0..a7 を埋める
    for (a, i) in (args.drop 8).zip (List.range (args.length - 8)) do
      store SP (8 * (i : Int)) a 8
    let mut used : Array Temp := #[]
    for (a, r) in args.zip ARGS do
      to r a
      used := used.push r
    if let some l := lk then
      to T2 l
      used := used.push T2
    op s!"call {fn}" CALLER used.toList
    if let some d := d then mv d (ARGS.get! 0)
  | .check c r a b => do
    let ra ← reg a
    let rb ← reg b
    -- `j` でなく `call`：ランタイムは全ての本文の後にあり、`j` の ±1 MiB を越えうる（戻らないので ra は壊してよい）
    op s!"{branchName r} `s0, `s1, 1f\n    call __rt_error{c}\n1:" [] [ra, rb]

private def term (t : Term) (nxt : Option BlockId) : SelectM Unit := do
  let fname := (← get).fname
  match t with
  | .jump tg =>
    if some tg != nxt then
      op s!"j {blockLabel fname tg}" [] [] (some [blockLabel fname tg])
  | .branch r0 a b th0 el0 =>
    -- then へ落ちるなら否定で分岐する
    let (r, th, el) := if some th0 == nxt then (r0.negate, el0, th0) else (r0, th0, el0)
    let ra ← reg a
    let rb ← reg b
    let lt := blockLabel fname th
    let le := blockLabel fname el
    -- 落下先はラベルでなければならない：次が else ならそれ、さもなくば下の `j else` の前のラベル
    let n := (← get).out.size
    let fall := if some el == nxt then le else lt ++ ".f" ++ toString n
    if (← get).long then
      op s!"{branchName r.negate} `s0, `s1, 1f\n    j {lt}\n1:" [] [ra, rb] (some [lt, fall])
    else
      op s!"{branchName r} `s0, `s1, {lt}" [] [ra, rb] (some [lt, fall])
    if some el != nxt then
      emit (.label s!"{fall}:" fall)
      op s!"j {le}" [] [] (some [le])
  | .ret v =>
    if let some v := v then to (ARGS.get! 0) v
    let saves := (← get).saves
    for (s, t) in saves do mv s t
    let src := (if v.isSome then [ARGS.get! 0] else []) ++ saves.toList.map (·.1)
    op "ret" [] src (some [])

private def run (f : Function) (order : Array BlockId) : SelectM Unit := do
  emit (.label s!"{f.name}:" f.name)
  for s in (← get).calleeSaved do
    let t ← tmp
    modify fun st => { st with saves := st.saves.push (s, t) }
    mv t s
  for (p, r) in f.params.zip ARGS do mv p r
  -- 9 個目からは呼出し元が自分の sp（＝こちらの fp）に置いた：fp, fp+8, ... から読む
  for (p, i) in (f.params.drop 8).zip (List.range (f.params.length - 8)) do
    load p FP (8 * (i : Int)) 8
  if let some l := f.link then mv l T2
  let bm := Cfg.blockMap f
  for k in [0:order.size] do
    let b := order[k]!
    let nxt := order[k + 1]?
    let blk := bm[b]!
    let lab := blockLabel f.name b
    emit (.label s!"{lab}:" lab)
    for q in blk.body do quad q
    term blk.term nxt

/-- 選択した命令列と、使い終えた後の次の temp 番号。
    `long` なら条件分岐はすべて長い形（割付け後に長すぎた関数の選び直し、`Back.compileFunction`）。
    そうでなければ短い形で選び、900 命令を超えたら長い形で選び直す（Python の `select.select`）。 -/
def select (f : Function) (calleeSaved : List Temp) (long : Bool := false) :
    Except BackError (Array Instr × Nat) := do
  let order ← Cfg.layout f
  let go (long : Bool) (nextTemp : Nat) : Except BackError (Array Instr × Nat) := do
    let (_, s) ← (run f order).run { fname := f.name, nextTemp, calleeSaved, long }
    return (s.out, s.nextTemp)
  if long then return ← go true f.nextTemp
  let r ← go false f.nextTemp
  -- 条件分岐は ±4 KiB しか届かない。temp の番号は 1 回目の続きから（Python と同じ）
  if r.1.size > 900 then go true r.2
  else return r

end SableC.Select
