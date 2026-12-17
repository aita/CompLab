/-
  Select：命令選択（Quad IR → temp の上の RISC-V 命令）。Python の `sable/select.py`。
  本：doc/07-select.md（Appel 9 章の Maximal Munch）。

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
import SableC.Opt.Fn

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

/-- 各引数の置き場所（どの機械でも）：(false, k) はそのクラスの k 番目の引数レジスタ、
    (true, k) はスタックの sp + 8k（Python の `arg_places`、doc/23-real.md §4）。 -/
def argPlaces (reals : List Bool) : List (Bool × Nat) := Id.run do
  let mut ni := 0
  let mut nf := 0
  let mut stack := 0
  let mut out : Array (Bool × Nat) := #[]
  for r in reals do
    let n := if r then nf else ni
    if n < 8 then
      out := out.push (false, n)
      if r then nf := nf + 1 else ni := ni + 1
    else
      out := out.push (true, stack)
      stack := stack + 1
  return out.toList

/-- 手続きが浮動小数点のレジスタに触れるか（Python の `uses_reals`）：実数の temp、実数の引数か結果、
    またはそれらを持つ手続きの呼出しがある。そうした手続きだけが呼ばれ側保存の浮動小数点レジスタを
    退避し、呼出しで呼出し側保存のものを壊す。 -/
def usesReals (f : Function) (fsig : Std.HashMap String FSig) (freal : Std.HashSet Temp) : Bool :=
  f.fregs && (!freal.isEmpty || fsig.contains f.name ||
    f.blocks.any fun b => b.body.any fun q => match q with | .call _ fn _ _ => fsig.contains fn | _ => false)

/-- 手続きの実数の temp（Python の `fclass.real_temps`）。 -/
def realTemps (f : Function) (fsig : Std.HashMap String FSig) : Std.HashSet Temp :=
  if f.fregs then Opt.realTemps (Opt.Fn.ofFunction f) fsig else {}

private def faluName : Op → String
  | .fadd => "fadd.d" | .fsub => "fsub.d" | .fmul => "fmul.d" | .fdiv => "fdiv.d"
  | .feq => "feq.d" | .flt => "flt.d" | .fle => "fle.d"
  | .fneg => "fneg.d" | .fabs => "fabs.d" | .fsqrt => "fsqrt.d" | _ => "?"

def blockLabel (fname : String) (b : BlockId) : String := s!".L{fname}.B{b}"

/-- -O が命令選択に求めるもの（Python の `Tuning` と、それから `Selector.run` が求めるもの）。
    -O0 では none で、選択はこれまでと同じ。 -/
structure Tuning where
  /-- ブロックの順（`cfg.rotated_layout`）と、then へ飛ぶ分岐。 -/
  order : Array BlockId
  flip : Std.HashSet BlockId := {}
  /-- ループのブロック → 定数を作る前ヘッダ、前ヘッダ → 作ってよい数（`cfg.hoist_homes`）。 -/
  homes : Std.HashMap BlockId BlockId := {}
  room : Std.HashMap BlockId (Option Nat) := {}
  /-- jal で呼ぶ手続き。 -/
  near : List String := []
  /-- フレームを作るブロック（`cfg.shrink_wrap`）。 -/
  wrap : Option BlockId := none

/-- 命令選択の状態：出した命令、次の temp、呼ばれ側保存レジスタとその退避先。 -/
structure St where
  fname : String
  out : Array Instr := #[]
  nextTemp : Nat
  calleeSaved : List Temp
  saves : Array (Temp × Temp) := #[]
  long : Bool
  tune : Option Tuning := none
  /-- フレームができた後か（shrink-wrap した手続きのフレームのラベルの前は false）。 -/
  framed : Bool := true
  /-- 選択中のブロック。 -/
  cur : BlockId := 0
  /-- （前ヘッダ, 値）→ temp と、前ヘッダで作る定数（作った順）。 -/
  consts : Std.HashMap (BlockId × Int) Temp := {}
  /-- 実数の定数の同じ表。 -/
  fconsts : Std.HashMap (BlockId × Int) Temp := {}
  pending : Std.HashMap BlockId (Array (Int × Temp)) := {}
  /-- モジュールが実数を使う（`Function.fregs`）、実数の temp（`fclass`）、実数の関数の型。 -/
  fregs : Bool := false
  freal : Std.HashSet Temp := {}
  fsig : Std.HashMap String FSig := {}
  /-- 手続きが浮動小数点のレジスタに触れる（`usesReals`）。 -/
  fp : Bool := false

/-- 命令選択のモナド。 -/
abbrev SelectM := StateT St (Except BackError)

private def tmp : SelectM Temp := modifyGet fun s => (s.nextTemp, { s with nextTemp := s.nextTemp + 1 })

private def emit (i : Instr) : SelectM Unit := modify fun s => { s with out := s.out.push i }

private def op (asm : String) (dst src : List Temp) (jumps : Option (List String) := none)
    (slot : Option SlotId := none) : SelectM Unit :=
  emit (.oper asm dst src jumps slot)

/-- 実数の新しい temp。 -/
private def ftmp : SelectM Temp := modifyGet fun s =>
  (s.nextTemp, { s with nextTemp := s.nextTemp + 1, freal := s.freal.insert s.nextTemp })

/-- temp が浮動小数点のレジスタにあるか。 -/
private def isf (t : Temp) : SelectM Bool := do
  let s ← get
  return s.freal.contains t || (s.fregs && 32 ≤ t && t < 64)

/-- 64 ビットの `v` の `li` が 2 命令以下か（`lui` と `addiw`、または `addi` と `slli`）。
    Python の `select.short_li`。`v` の後ろの 0 の数は `v ≠ 0` なので 64 未満。 -/
def shortLi (v : Int) : Bool :=
  let u := v % 2 ^ 64
  let w : Int := if u ≥ 2 ^ 63 then u - 2 ^ 64 else u
  if -(2 ^ 31 : Int) ≤ w && w < 2 ^ 31 then true
  else
    let s := (List.range 64).find? (fun k => u / 2 ^ k % 2 == 1) |>.getD 64
    let c := w / 2 ^ s          -- 割り切れるので切り捨てと同じ（Python の算術右シフト）
    12 ≤ s && -2048 ≤ c && c < 2048

/-- 実数の定数を `d0 へ：0 は x0 から、短いものは t6 を通して、ほかはリテラルプールから
    （doc/23-real.md §6）。 -/
private def fconstAsm (v : Int) : String × List Temp :=
  if v == 0 then ("fmv.d.x `d0, `s0", [ZERO])
  else if shortLi v then (s!"li t6, {v}\n    fmv.d.x `d0, t6", [])
  else (s!"la t6, {literal v}\n    fld `d0, 0(t6)", [])

private def mv (d s : Temp) : SelectM Unit := do
  if d != s then
    let f := (← get).fregs && (← isf d)
    emit (.move (if f then "fmv.d `d0, `s0" else "mv `d0, `s0") d s)

/-- `v` を持つレジスタ：-O のループの中なら前ヘッダで作るもの（`run` が最後に入れる）、
    さもなくば新しい temp へ li。 -/
private def const (v : Int) : SelectM Temp := do
  let s ← get
  let homes := match s.tune with | some t => t.homes | none => {}
  let room := match s.tune with | some t => t.room | none => {}
  let mut pre := homes[s.cur]?
  if let some p := pre then
    if !s.consts.contains (p, v) then
      if let some (some r) := room[p]? then
        if ((s.pending.getD p #[]).size) ≥ r then pre := none
  match pre with
  | none =>
    let t ← tmp
    op s!"li `d0, {v}" [t] []
    return t
  | some p =>
    if let some t := (← get).consts[(p, v)]? then return t
    let t ← tmp
    modify fun s => { s with consts := s.consts.insert (p, v) t,
                             pending := s.pending.insert p ((s.pending.getD p #[]).push (v, t)) }
    return t

/-- 実数のビットが v の浮動小数点レジスタ：`const` と同じく、-O では前ヘッダで作る。 -/
private def fconst (v : Int) : SelectM Temp := do
  let s ← get
  let homes := match s.tune with | some t => t.homes | none => {}
  let room := match s.tune with | some t => t.room | none => {}
  let mut pre := homes[s.cur]?
  if let some p := pre then
    if !s.fconsts.contains (p, v) then
      if let some (some r) := room[p]? then
        if ((s.pending.getD p #[]).size) ≥ r then pre := none
  match pre with
  | none =>
    let t ← ftmp
    let (asm, src) := fconstAsm v
    op asm [t] src
    return t
  | some p =>
    if let some t := (← get).fconsts[(p, v)]? then return t
    let t ← ftmp
    modify fun s => { s with fconsts := s.fconsts.insert (p, v) t,
                             pending := s.pending.insert p ((s.pending.getD p #[]).push (v, t)) }
    return t

/-- オペランドを浮動小数点のレジスタに。 -/
private def freg : Operand → SelectM Temp
  | .imm v => fconst v
  | .temp t => do
    if ← isf t then return t
    let x ← ftmp
    op "fmv.d.x `d0, `s0" [x] [t]
    return x

/-- `make r` はクラス `real` のレジスタを書く。d はその値を得る（d が他方のクラスなら移す）。 -/
private def into (d : Temp) (real : Bool) (make : Temp → SelectM Unit) : SelectM Unit := do
  if (← isf d) == real then
    make d
    return
  let r ← if real then ftmp else tmp
  make r
  op (if real then "fmv.x.d `d0, `s0" else "fmv.d.x `d0, `s0") [d] [r]

/-- オペランドをレジスタに：0 は zero、それ以外の即値は `const`。実数の temp は整数のレジスタへ移す。 -/
private def reg : Operand → SelectM Temp
  | .temp t => do
    if (← get).fregs && (← isf t) then
      let x ← tmp
      op "fmv.x.d `d0, `s0" [x] [t]
      return x
    return t
  | .imm v => do
    if v == 0 then return ZERO
    const v

private def to (d : Temp) : Operand → SelectM Unit
  | .imm v => op s!"li `d0, {v}" [d] []
  | .temp t => mv d t

/-- d := o、d と o のクラスが何であっても。 -/
private def moveTo (d : Temp) (o : Operand) : SelectM Unit := do
  if !(← get).fregs then to d o
  else if ← isf d then
    match o with
    | .imm v =>
      let (asm, src) := fconstAsm v
      op asm [d] src
    | .temp t =>
      if ← isf t then
        if d != t then emit (.move "fmv.d `d0, `s0" d t)
      else op "fmv.d.x `d0, `s0" [d] [t]
  else match o with
    | .temp t => if ← isf t then op "fmv.x.d `d0, `s0" [d] [t] else to d o
    | .imm _ => to d o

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

private def load (ins : String) (d b : Temp) (o : Int) : SelectM Unit := do
  if fits12 o then
    op s!"{ins} `d0, {o}(`s0)" [d] [b]
  else if (← get).tune.isSome then                  -- オフセットは前ヘッダで作った定数かもしれない
    let c ← const o
    let t ← tmp
    op "add `d0, `s0, `s1" [t] [b, c]
    op s!"{ins} `d0, 0(`s0)" [d] [t]
  else
    let t ← tmp
    op s!"li `d0, {o}" [t] []
    op "add `d0, `s0, `s1" [t] [b, t]
    op s!"{ins} `d0, 0(`s0)" [d] [t]

private def store (ins : String) (sr b : Temp) (o : Int) : SelectM Unit := do
  if fits12 o then
    op s!"{ins} `s0, {o}(`s1)" [] [sr, b]
  else if (← get).tune.isSome then
    let c ← const o
    let t ← tmp
    op "add `d0, `s0, `s1" [t] [b, c]
    op s!"{ins} `s0, 0(`s1)" [] [sr, t]
  else
    let t ← tmp
    op s!"li `d0, {o}" [t] []
    op "add `d0, `s0, `s1" [t] [b, t]
    op s!"{ins} `s0, 0(`s1)" [] [sr, t]

private def quadLoad (d b : Temp) (o : Int) (w : Nat) : SelectM Unit := do
  let fr := (← get).fregs
  if fr && w == 8 && (← isf d) then load "fld" d b o
  else if fr && (← isf d) then into d false fun r => load (if w == 1 then "lbu" else "ld") r b o
  else load (if w == 1 then "lbu" else "ld") d b o

private def quadStore (b : Temp) (o : Int) (s : Operand) (w : Nat) : SelectM Unit := do
  let fr := (← get).fregs
  let real ← match s with | .temp t => isf t | .imm _ => pure false
  match s with
  | .temp t =>
    if fr && real then
      store "fsd" t b o
      return
  | .imm _ => pure ()
  let sr ← reg s
  store (if w == 1 then "sb" else "sd") sr b o

/-- 実数の演算子、または実数と整数の間の演算子。 -/
private def fbinop (d : Temp) (o : Op) (a b : Operand) : SelectM Unit := do
  match o with
  | .fadd | .fsub | .fmul | .fdiv =>
    into d true fun r => do
      let x ← freg a
      let y ← freg b
      op s!"{faluName o} `d0, `s0, `s1" [r] [x, y]
  | .feq | .flt | .fle =>
    into d false fun r => do
      let x ← freg a
      let y ← freg b
      op s!"{faluName o} `d0, `s0, `s1" [r] [x, y]
  | .fneg | .fabs | .fsqrt =>
    into d true fun r => do
      let x ← freg a
      op s!"{faluName o} `d0, `s0" [r] [x]
  | .i2f => into d true fun r => do
      let x ← reg a
      op "fcvt.d.l `d0, `s0" [r] [x]
  | .f2i => into d false fun r => do
      let x ← freg a
      op "fcvt.l.d `d0, `s0, rtz" [r] [x]
  | _ => moveTo d a                 -- f2b・b2f：ビットを、要ればクラスをまたいで移す

private def quad : Quad → SelectM Unit
  | .bin d o a b => do
    if o.realResult || o.realOperands then fbinop d o a b
    else if (← get).fregs && (← isf d) then into d false fun r => binop r o a b
    else binop d o a b
  | .copy d s => moveTo d s
  | .load d b o w => quadLoad d b o w
  | .store b o s w => quadStore b o s w
  | .frameAddr d s b => do
    let base := b.getD FP
    match s with
    | none => op "addi `d0, `s0, 0" [d] [base]
    | some sl => op "addi `d0, `s0, {off}" [d] [base] none (some sl)
  | .addr d n => op s!"la `d0, {n}" [d] []
  | .call d fn args lk => do
    let sig := (← get).fsig[fn]?
    let reals := match sig with | some (rs, _) => rs | none => args.map fun _ => false
    let places := argPlaces reals
    -- 置き場所がスタックのもの（9 個目から）：sp, sp+8, ... に置いてから引数レジスタを埋める
    for (a, (stack, k)) in args.zip places do
      if stack then quadStore SP (8 * (k : Int)) a 8
    let mut used : Array Temp := #[]
    for ((a, r), (stack, k)) in (args.zip reals).zip places do
      if !stack then
        let rg := (if r then FARGS else ARGS).getD k 0
        moveTo rg (a)
        used := used.push rg
    if let some l := lk then
      to T2 l
      used := used.push T2
    -- -O：このモジュールの、外に出さない手続きへは jal（±1 MiB）
    let near := match (← get).tune with | some t => t.near.contains fn | none => false
    let clobber := CALLER ++ (if (← get).fp then FTEMPS ++ FARGS else [])
    op s!"{if near then "jal" else "call"} {fn}" clobber used.toList
    if let some d := d then
      moveTo d (.temp (match sig with | some (_, true) => FARGS.get! 0 | _ => ARGS.get! 0))
  | .check c r a b => do
    let ra ← reg a
    let rb ← reg b
    -- `j` でなく `call`：ランタイムは全ての本文の後にあり、`j` の ±1 MiB を越えうる（戻らないので ra は壊してよい）
    op s!"{branchName r} `s0, `s1, 1f\n    call __rt_error{c}\n1:" [] [ra, rb]

private def term (t : Term) (nxt : Option BlockId) (here : BlockId) : SelectM Unit := do
  let fname := (← get).fname
  match t with
  | .jump tg =>
    if some tg != nxt then
      op s!"j {blockLabel fname tg}" [] [] (some [blockLabel fname tg])
  | .branch r0 a b th0 el0 =>
    -- then へ落ちるなら（-O では、冷たい then へ飛ぶなら）否定で分岐する
    let flip := match (← get).tune with | some t => t.flip.contains here | none => false
    let (r, th, el) :=
      if some th0 == nxt || (some el0 != nxt && flip) then (r0.negate, el0, th0) else (r0, th0, el0)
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
    let ret := match (← get).fsig[fname]? with | some (_, true) => FARGS.get! 0 | _ => ARGS.get! 0
    if let some v := v then moveTo ret v
    let saves := (← get).saves
    if (← get).framed then
      for (s, t) in saves do mv s t
    let src := (if v.isSome then [ret] else []) ++ saves.toList.map (·.1)
    op "ret" [] src (some [])

private def run (f : Function) (order0 : Array BlockId) : SelectM Unit := do
  emit (.label s!"{f.name}:" f.name)
  let tune := (← get).tune
  let wrap := tune.bind (·.wrap)
  modify fun st => { st with framed := wrap.isNone }
  for s in (← get).calleeSaved do
    let t ← if s ≥ 32 then ftmp else tmp
    modify fun st => { st with saves := st.saves.push (s, t) }
    if wrap.isNone then mv t s
  let reals := match (← get).fsig[f.name]? with | some (rs, _) => rs | none => f.params.map fun _ => false
  let places := argPlaces reals
  for ((p, r), (stack, k)) in (f.params.zip reals).zip places do
    if !stack then moveTo p (.temp ((if r then FARGS else ARGS).getD k 0))
  -- スタックのもの（9 個目から）は呼出し元が自分の sp（＝こちらの fp）に置いた：fp, fp+8, ... から読む
  for (p, (stack, k)) in f.params.zip places do
    if stack then quadLoad p FP (8 * (k : Int)) 8
  if let some l := f.link then mv l T2
  let bm := Cfg.blockMap f
  -- shrink-wrap した手続き：入口、フレームなしで返るブロック、残り
  let order ← match wrap with
    | none => pure order0
    | some w =>
      let some e := bm[f.entry]? | throw (.missingBlock f.name f.entry)
      let .branch _ _ _ th el := e.term | throw (.missingBlock f.name f.entry)
      let x := if el == w then th else el
      pure (#[f.entry, x] ++ order0.filter fun b => b != f.entry && b != x)
  let pres : Std.HashSet BlockId := match tune with
    | some t => t.homes.fold (fun s _ p => s.insert p) {}
    | none => {}
  let mut atPos : Array (BlockId × Nat) := #[]
  for k in [0:order.size] do
    let b := order[k]!
    let nxt := order[k + 1]?
    let blk := bm[b]!
    let lab := blockLabel f.name b
    emit (.label s!"{lab}:" lab)
    if some b == wrap then                         -- フレームはここで作る（emit）
      let fl := Assem.frameLabel f.name
      emit (.label s!"{fl}:" fl)
      modify fun st => { st with framed := true }
      for (s, x) in (← get).saves do mv x s
    modify fun st => { st with cur := b }
    for q in blk.body do quad q
    if pres.contains b then atPos := atPos.push (b, (← get).out.size)
    term blk.term nxt b
  -- 定数を、各前ヘッダの最後のジャンプの前に（後ろの位置から）
  let pending := (← get).pending
  let freal := (← get).freal
  for (p, pos) in atPos.qsort (fun x y => x.2 > y.2) do
    let lis : Array Instr := (pending.getD p #[]).map fun (v, t) =>
      if freal.contains t then let (asm, src) := fconstAsm v; .oper asm [t] src none none
      else .oper s!"li `d0, {v}" [t] [] none none
    modify fun st => { st with out := st.out.extract 0 pos ++ lis ++ st.out.extract pos st.out.size }

/-- 選択した命令列と、使い終えた後の次の temp 番号、実数の temp（選択で作ったものも）。
    `long` なら条件分岐はすべて長い形（割付け後に長すぎた関数の選び直し、`Back.compileFunction`）。
    そうでなければ短い形で選び、900 命令を超えたら長い形で選び直す（Python の `select.select`）。
    `calleeSaved` は、実数を使うモジュールでは浮動小数点のものも含む（浮動小数点のレジスタに触れない
    手続きでは除く）。 -/
def select (f : Function) (calleeSaved : List Temp) (long : Bool := false) (tune : Option Tuning := none)
    (fsig : Std.HashMap String FSig := {}) :
    Except BackError (Array Instr × Nat × Std.HashSet Temp) := do
  let order ← match tune with
    | some t => pure t.order
    | none => Cfg.layout f
  let go (long : Bool) (nextTemp : Nat) : Except BackError (Array Instr × Nat × Std.HashSet Temp) := do
    -- 実数の temp は選択のたびに数え直す（Python の `Selector` と同じ）
    let freal := realTemps f fsig
    let fp := usesReals f fsig freal
    let calleeSaved := if fp then calleeSaved else calleeSaved.filter (· < 32)
    let (_, s) ← (run f order).run { fname := f.name, nextTemp, calleeSaved, long, tune,
                                      fregs := f.fregs, freal, fsig, fp }
    return (s.out, s.nextTemp, s.freal)
  if long then return ← go true f.nextTemp
  let r ← go false f.nextTemp
  -- 条件分岐は ±4 KiB しか届かない。temp の番号は 1 回目の続きから（Python と同じ）
  if r.1.size > 900 then go true r.2.1
  else return r

end SableC.Select
