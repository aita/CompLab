/-
  Lower：検査済みの AST から Quad IR へ。手続きごとに一つの Function（Python の `sable/lower.py`）。
  本：doc/03-quad.md §4–§10。

  Appel 7 章を木なしで：値が要らない限り条件は値にしない。`cond e t f` は与えられた二つの
  ブロックへの分岐を出し、`and`/`or`/`not` は行き先を組み替えるだけ（短絡評価）。

  変数の置き場所は逃避解析が決めた：
    * temp（`reg`）           — 自分の手続きだけで使うスカラー；
    * フレームのスロット（`frame`）— 手続きで宣言したそれ以外；
    * 静的データ（`global`）   — 主プログラムで宣言したそれ以外と、型つき定数；
    * ポインタの先（`ref…`）   — var 引数、const の集成体、文字列関数の隠れた結果。
  水準 2 以上の手続きは親のフレームポインタを静的リンクとして受け取り、外側の手続きの
  フレームは各フレームのリンク用スロットをたどって見つける。
-/
import SableC.Quad
import SableC.Semant

namespace SableC

open Std (HashMap)

/-- 変数の置き場所。 -/
inductive Loc where
  | reg (t : Temp)
  | frame (slot : SlotId) (level : Nat)
  | global (label : String)
  | refReg (t : Temp)                       -- アドレスが temp にある
  | refFrame (slot : SlotId) (level : Nat)  -- アドレスがスロットにある
  deriving Inhabited

/-- 比較演算子の Quad の比較。 -/
def A.BinOp.toRel? : A.BinOp → Option Op
  | .eq => some .eq | .ne => some .ne | .lt => some .lt | .le => some .le
  | .gt => some .gt | .ge => some .ge
  | .in_ | .add | .sub | .or | .xor | .mul | .rdiv | .div | .mod | .and | .shl | .shr => none

/-- 算術・ビット演算子の Quad の演算（div と mod の 0 除算の検査は呼ぶ側）。比較と in は none。 -/
def A.BinOp.toArith? : A.BinOp → Option Op
  | .add => some .add | .sub => some .sub | .mul => some .mul | .div => some .div | .mod => some .rem
  | .and => some .and | .or => some .or | .xor => some .xor | .shl => some .shl | .shr => some .shr
  | .eq | .ne | .lt | .le | .gt | .ge | .in_ | .rdiv => none

/-- 静的データのラベル：主プログラムでは G.x と C.k、ユニット U では U$x と U$.C.k（付録 B §1.5）。
    型つき定数は手続きのもの（二つの手続きがそれぞれ `k` を持てる）。ユニットでは、コンパイラが作る
    `U$.` の名前の下に置き、どのルーチンの `U$R` ともぶつからない。 -/
def globalLabel (I : Info) (v : VarSym) : String :=
  let unit := match v.owner with | some o => (I.rt o).unit | none => ""
  let pre := if unit != "" then unit ++ "$" else ""
  if v.kind != .typedConst then (if unit != "" then pre ++ v.name else "G." ++ v.name)
  else
    let cpre := if unit != "" then pre ++ ".C." else "C."
    match v.owner with
    | some o =>
      let R := I.rt o
      if R.level == 0 then cpre ++ v.name
      else s!"{cpre}{R.label.drop (if unit != "" then pre.length else 2)}.{v.name}"
    | none => cpre ++ v.name

/-- 即値（64 ビットに丸める）。 -/
def imm (v : Int) : Operand := .imm (wrap v)

/-- 文字列を Latin-1 のバイト列に。 -/
def latin1 (s : String) : List UInt8 := s.toList.map fun c => c.toNat.toUInt8

/-- 64 ビットのリトルエンディアンのバイト列。 -/
def le64 (n : Int) : List UInt8 :=
  let u := toU64 n
  (List.range 8).map fun k => ((u >>> (8 * k)) % 256).toUInt8

/-- 型つき定数のスカラーか文字列の初期値のバイト列。 -/
def encodeScalar (I : Info) (init : A.Expr) (t : Ty) : List UInt8 :=
  let ts := I.tys
  let v := I.consts[init.nid]?.getD (.int 0)
  if ts.isReal t then le64 (v.toReal?.getD 0)
  else if ts.isString t then
    let s := match v with | .str s => s | .int n => String.singleton (Char.ofNat n.toNat) | .real _ => ""
    let raw := (latin1 s).take (ts.maxlen t)
    let out := raw.length.toUInt8 :: raw
    out ++ List.replicate (ts.maxlen t + 1 - out.length) 0
  else
    let n := v.ord
    if ts.sizeOf t == 1 then [(toU64 n % 256).toUInt8] else le64 n

/-- 型つき定数の初期値のバイト列。 -/
def encodeInit (I : Info) (init : A.Expr) (t : Ty) : List UInt8 :=
  let ts := I.tys
  match init with
  | .initList _ _ items => items.attach.flatMap fun ⟨x, _⟩ => encodeInit I x (ts.arrayElem t)
  | _ =>
    if ts.isSet t then
      -- この大きさの集合が持つ要素のビット（代入と同じ）
      let bits := (I.setValue init).getD (Array.mkArray 256 false)
      let n := (ts.sizeOf t).toNat
      (List.range n).map fun b => ((List.range 8).foldl (fun acc k =>
        if bits[8 * b + k]! then acc ||| (1 <<< k) else acc) (0 : Nat)).toUInt8
    else if ts.isPointer t then List.replicate 8 0           -- nil
    else encodeScalar I init t

/-- 下降の状態：モジュール全体の表と、いま下ろしている関数の表。 -/
structure LState where
  info : Info
  -- モジュール全体
  data : Array Data := #[]
  strings : HashMap (String × Nat) String := {}   -- （文字列, バイト数）→ ラベル
  slots : HashMap SlotId Slot := {}
  slotOwner : Array (SlotId × RId) := #[]     -- 作った順
  varSlot : HashMap VId SlotId := {}
  linkSlot : HashMap RId SlotId := {}
  nextSlot : Nat := 1
  -- 今の関数
  r : RId := 0
  params : Array Temp := #[]
  link : Option Temp := none
  blocks : Array (Array Quad × Term) := #[]
  fslots : Array Slot := #[]
  nextTemp : Nat := 32
  cur : BlockId := 0
  loc : HashMap VId Loc := {}
  loops : List (BlockId × BlockId) := []      -- (break の行き先, continue の行き先)
  exit : BlockId := 0
  withs : HashMap (Nat × Nat) Temp := {}
  resultPtr : Option Temp := none
  /-- 実数の引数・結果を持つ手続き（`Module.fsig`）。 -/
  fsig : HashMap String FSig := {}

/-- 下降のモナド。誤り（内部の誤りだけ）は位置つきの診断一つ。 -/
abbrev LowerM := StateT LState (Except Diag)

namespace Lower

private def info : LowerM Info := return (← get).info
private def tys : LowerM TyTab := return (← get).info.tys
/-- 内部の誤り（意味解析を通ったプログラムでは起きない）。 -/
private def bug {α} (msg : String) : LowerM α := throw ⟨⟨0, 0⟩, s!"internal error in lowering: {msg}"⟩

private def newSlot (owner : RId) (size align : Nat) (name : String := "") : LowerM SlotId := do
  let st ← get
  let s := st.nextSlot
  set { st with nextSlot := s + 1, slots := st.slots.insert s ⟨s, size, align, name⟩,
                slotOwner := st.slotOwner.push (s, owner) }
  return s

/-- 文字列定数のラベル（同じ文字列は一つにまとめる）。size が要る大きさより大きければ 0 で埋める。 -/
private def string (s : String) (size : Nat := 0) : LowerM String := do
  let st ← get
  let raw := latin1 s
  let size := max size (raw.length + 1)
  if let some l := st.strings[(s, size)]? then return l
  let label := s!"{st.info.unit}{if st.info.unit != "" then "$" else ""}S.{st.strings.size}"
  let init := ByteArray.mk ((raw.length.toUInt8 :: raw).toArray)
  let d : Data := { label, size, align := 1, init := some init, readonly := true }
  set { st with strings := st.strings.insert (s, size) label, data := st.data.push d }
  return label

/-- 実数の引数か結果を持つ手続きを覚える（`Module.fsig`、Python の `ModuleState.sign`）。 -/
private def sign (label : String) (sig : FSig) : LowerM Unit := do
  if sig.1.any id || sig.2 then modify fun st => { st with fsig := st.fsig.insert label sig }

/-- どの引数が実数か（文字列関数の隠れた結果のバッファが先）と、結果が実数か（Python の `signature`）。 -/
def signature (I : Info) (r : RId) : FSig :=
  let R := I.rt r
  let ts := I.tys
  ((if I.returnsString r then [false] else []) ++
     R.params.toList.map (fun p => ts.isReal (I.var p).type && !I.isRef p),
   match R.result with | some t => ts.isReal t | none => false)

/-- SysReal（runtime/sysreal.pas）の、コンパイルしたコードが呼ぶ手続きの型（Python の `REAL_LIB`）。 -/
def realLib (fn : String) : FSig :=
  match fn with
  | "Round" => ([true], false)
  | "WriteReal" => ([true, false, false], false)
  | "StrReal" => ([true, false, false, false, false], false)
  | _ => ([true], true)          -- Sin、Cos、ArcTan、Exp、Ln、Int、Frac

-- ------------------------------------------------------------------ 出力

private def newBlock : LowerM BlockId := modifyGet fun st =>
  (st.blocks.size, { st with blocks := st.blocks.push (#[], .ret none) })

private def emit (q : Quad) : LowerM Unit := modify fun st =>
  { st with blocks := st.blocks.modify st.cur fun (b, t) => (b.push q, t) }

private def tmp : LowerM Temp := modifyGet fun st => (st.nextTemp, { st with nextTemp := st.nextTemp + 1 })

private def setTerm (b : BlockId) (t : Term) : LowerM Unit := modify fun st =>
  { st with blocks := st.blocks.modify b fun (q, _) => (q, t) }

private def curTerm (t : Term) : LowerM Unit := do setTerm (← get).cur t

/-- 今のブロックを閉じる。後のコードは新しい（到達しない）ブロックに入る。 -/
private def endT (t : Term) : LowerM Unit := do
  curTerm t
  let b ← newBlock
  modify fun st => { st with cur := b }

private def start (b : BlockId) : LowerM Unit := modify fun st => { st with cur := b }

private def jumpTo (b : BlockId) : LowerM Unit := do
  curTerm (.jump b)
  start b

private def endTo (b : BlockId) : LowerM Unit := do
  curTerm (.jump b)
  let n ← newBlock
  start n

private def bin (op : Op) (a b : Operand) : LowerM Temp := do
  let d ← tmp
  emit (.bin d op a b)
  return d

private def asTemp (o : Operand) : LowerM Temp := do
  match o with
  | .temp t => return t
  | _ =>
    let d ← tmp
    emit (.copy d o)
    return d

private def call (fn : String) (args : List Operand) (result : Bool := true) (link : Option Operand := none) :
    LowerM (Option Temp) := do
  let d ← if result then some <$> tmp else pure none
  emit (.call d fn args link)
  return d

private def rt (fn : String) (args : List Operand) : LowerM Temp := do
  let some d ← call ("__rt_" ++ fn) args | bug "rt"
  return d

private def rtProc (fn : String) (args : List Operand) : LowerM Unit :=
  discard <| call ("__rt_" ++ fn) args (result := false)

/-- これ以下の語数の記録・配列は、ランタイムを呼ばずにその場で写し、0 にする。 -/
def inlineWordsMax : Int := 8

/-- `__rt_memcpy`・`__rt_memzero` を呼ばず、8 バイトの読み書きで写し、0 にする記録・配列の値の語の数
    （Python の `lower.inline_words`）：8 バイトに整列し、大きさが 8 の倍数で `inlineWordsMax` 語以下のもの。
    同じ型の 2 つの値は同じ場所か重ならないので、語ごとに写してもバイトごとに写したのと同じ。集合と
    文字列は呼び出しのまま（-O が文ごと書き換える。`Opt/Inplace.lean`）。 -/
def inlineWords (ts : TyTab) (t : Ty) : Option Nat :=
  match ts.get t with
  | .record .. | .array .. =>
    let n := ts.sizeOf t
    if ts.alignOf t ≥ 8 && n % 8 == 0 && 0 < n && n ≤ 8 * inlineWordsMax then some (n / 8).toNat else none
  | _ => none

/-- 型 `t` の（スカラーでない）値を番地 `src` から `dst` へ写す：小さければ語ごとに（`inlineWords`）、
    でなければ `__rt_memcpy` で。 -/
private def copyBlock (dst src : Temp) (t : Ty) : LowerM Unit := do
  let ts ← tys
  match inlineWords ts t with
  | none => rtProc "memcpy" [.temp dst, .temp src, imm (ts.sizeOf t)]
  | some n =>
    for k in [0:n] do
      let w ← tmp
      emit (.load w src (8 * k) 8)
      emit (.store dst (8 * k) (.temp w) 8)

/-- SysReal の `fn` を呼ぶ：結果があればその temp。 -/
private def lib (fn : String) (args : List Operand) : LowerM (Option Temp) := do
  let label := "SysReal$" ++ fn
  sign label (realLib fn)
  call label args (result := fn != "WriteReal" && fn != "StrReal")

/-- Trunc：-2^63 ≤ x < 2^63 でなければ実行時エラー 207（NaN はどちらも成り立たない）。 -/
private def truncReal (x : Operand) : LowerM Temp := do
  let lo ← bin .fle (.imm (-4332462841530417152)) x       -- -2^63 のビット列
  emit (.check 207 .ne (.temp lo) (imm 0))
  let hi ← bin .flt x (.imm 4890909195324358656)            -- 2^63 のビット列
  emit (.check 207 .ne (.temp hi) (imm 0))
  bin .f2i x (imm 0)

private def slotAddr (slot : SlotId) (base : Option Temp := none) : LowerM Temp := do
  let d ← tmp
  emit (.frameAddr d (some slot) base)
  return d

private def tempSlot (size : Nat) (align : Nat := 8) (name : String := "tmp") : LowerM Temp := do
  let s ← newSlot (← get).r size align name
  modify fun st => { st with fslots := st.fslots.push ⟨s, size, align, name⟩ }
  slotAddr s

/-- 読み書きの幅：1 バイトか 8 バイト。 -/
private def width (ts : TyTab) (t : Ty) : Nat := if ts.sizeOf t == 1 then 1 else 8

-- ------------------------------------------------------------------ 変数

private def varLoc (v : VId) : LowerM Loc := do
  let st ← get
  if let some l := st.loc[v]? then return l
  let I := st.info
  let s := I.var v
  let ownerLevel := s.owner.map fun o => (I.rt o).level
  if s.kind == .typedConst || ownerLevel == some 0 then return .global (globalLabel I s)
  if let some sl := st.varSlot[v]? then
    let some o := s.owner | bug "owner"
    let lvl := (I.rt o).level
    if I.isRef v || (s.kind == .result && I.returnsString o) then return .refFrame sl lvl
    return .frame sl lvl
  bug s!"no location for {s.name}"

/-- 水準 `level` の外側の手続きのフレームポインタ（none なら自分のフレーム）。 -/
private def frameOf (level : Nat) : LowerM (Option Temp) := do
  let st ← get
  let I := st.info
  if level == (I.rt st.r).level then return none
  let some fp0 := st.link | bug "no static link"
  let mut fp := fp0
  let mut r := (I.rt st.r).parent
  for _ in [0:I.rts.size] do
    let some rr := r | bug "frameOf"
    if (I.rt rr).level ≤ level then break
    let d ← tmp
    let some ls := (← get).linkSlot[rr]? | bug "link slot"
    let a ← slotAddr ls (some fp)
    emit (.load d a 0 8)
    fp := d
    r := (I.rt rr).parent
  return some fp

private def frameLocAddr (slot : SlotId) (level : Nat) : LowerM Temp := do
  let fp ← frameOf level
  slotAddr slot fp

private def globalAddr (label : String) : LowerM Temp := do
  let d ← tmp
  emit (.addr d label)
  return d

private def varPlace (v : VId) : LowerM (Temp × Int) := do
  match ← varLoc v with
  | .refReg t => return (t, 0)
  | .refFrame s l =>
    let d ← tmp
    let a ← frameLocAddr s l
    emit (.load d a 0 8)
    return (d, 0)
  | .reg _ => bug s!"{((← info).var v).name} lives in a register and has no address"
  | .global l => return (← globalAddr l, 0)
  | .frame s l => return (← frameLocAddr s l, 0)

private def readVar (v : VId) : LowerM Operand := do
  if let .reg t ← varLoc v then return .temp t
  let (b, o) ← varPlace v
  let ts ← tys
  let t := ((← info).var v).type
  if !ts.isScalar t then return .temp b
  let d ← tmp
  emit (.load d b o (width ts t))
  return .temp d

-- ------------------------------------------------------------------ 場所

private def ty (e : A.Expr) : LowerM Ty := do
  match (← info).types[e.nid]? with
  | some t => return t
  | none => bug s!"no type for expression at {e.pos}"

private def constOf (e : A.Expr) : LowerM (Option CVal) := return (← info).consts[e.nid]?

private def scale (k : Operand) (es : Int) : LowerM Operand := do
  if es == 1 then return k
  let n := es.toNat
  if n &&& (n - 1) == 0 then return .temp (← bin .shl k (imm (Nat.log2 n)))
  return .temp (← bin .mul k (imm es))

private def isReg (e : A.Expr) : LowerM (Option Temp) := do
  let e := (← info).unalias e
  if let .name .. := e then
    if let some (.var v) := (← info).refs[e.nid]? then
      if let .reg t ← varLoc v then return some t
  return none

/-- e は var の文字列引数か。型の最大長より長い文字列を持ちうる（`Semant` の `sameForVar` は
長い文字列を通す）。 -/
private def isVarStringParam (e : A.Expr) : LowerM Bool := do
  let I ← info
  let e := I.unalias e
  if let .name .. := e then
    if let some (.var v) := I.refs[e.nid]? then
      let V := I.var v
      return V.kind == .param && V.mode == .var
  return false

/-- 呼び出しの "(" で {$R+} だったか。 -/
private def callRcheck : A.Expr → Bool
  | .call _ _ _ _ rc => rc
  | _ => false

private def rangeCheck (v : Operand) (t : Ty) : LowerM Unit := do
  let ts ← tys
  if ts.isSubrange t || ts.isEnum t then
    let (lo, hi) := ts.bounds t
    let k ← if lo != 0 then Operand.temp <$> bin .sub v (imm lo) else pure v
    emit (.check 201 .leu k (imm (hi - lo)))

/-- 0..63 に切った a..b のビット（Python の `small_range`）：
      a2 := a; if a2 < 0 then a2 := 0;  b2 := b; if b2 > 63 then b2 := 63;
      m := 0; if a2 <= b2 then m := (-1 shl a2) and (-1 shr (63 - b2)) -/
private def smallRange (a b : Operand) : LowerM Temp := do
  let clamp (x : Operand) (rel : Op) (edge : Int) : LowerM Temp := do
    let d ← tmp
    emit (.copy d x)
    let fix ← newBlock
    let join ← newBlock
    curTerm (.branch rel (.temp d) (imm edge) fix join)
    start fix
    emit (.copy d (imm edge))
    jumpTo join
    return d
  let a2 ← clamp a .lt 0
  let b2 ← clamp b .gt 63
  let m ← tmp
  emit (.copy m (imm 0))
  let some_ ← newBlock
  let join ← newBlock
  curTerm (.branch .le (.temp a2) (.temp b2) some_ join)
  start some_
  let x ← bin .shl (imm (-1)) (.temp a2)
  let k ← bin .sub (imm 63) (.temp b2)
  let y ← bin .shr (imm (-1)) (.temp k)
  emit (.bin m .and (.temp x) (.temp y))
  jumpTo join
  return m

mutual

/-- メモリにある指示子：そのアドレスを「基底 + 定数オフセット」で。 -/
private partial def place (e : A.Expr) : LowerM (Temp × Int) := do
  match (← info).unalias e with
  | .name .. =>
    match (← info).refs[e.nid]? with
    | some (.withField w k off _) =>
      let some t := (← get).withs[(w, k)]? | bug "with"
      return (t, off)
    | some (.var v) => varPlace v
    -- 文字列定数や引数のない関数：値（下の最後の場合と同じ）
    | _ => return (← asTemp (← value e), 0)
  | .field _ _ b n _ =>
    let bt ← ty b
    let (base, off) ← place b
    let some (fo, _) := (← tys).field? bt n | bug "field"
    return (base, wrap (off + fo))
  | .index _ _ b ix rc =>
    let bt ← ty b
    let (base, off) ← place b
    let ts ← tys
    let (lo, hi, es) :=
      if ts.isString bt then ((0 : Int), (ts.maxlen bt : Int), (1 : Int))
      else let (lo, hi) := ts.bounds (ts.arrayIndex bt); (lo, hi, ts.sizeOf (ts.arrayElem bt))
    if let some v ← constOf ix then
      return (base, wrap (off + (v.ord - lo) * es))
    let i ← value ix
    let (k, loOff) ← if rc then do
        let k ← if lo != 0 then Operand.temp <$> bin .sub i (imm lo) else pure i
        emit (.check 201 .leu k (imm (hi - lo)))
        pure (k, (0 : Int))
      else pure (i, lo * es)
    let scaled ← scale k es
    -- 番地は 64 ビット：lo * es が 2^63 を越えれば回る（doc/03-quad.md）
    return (← bin .add (.temp base) scaled, wrap (off - loOff))
  | .deref _ _ b rc =>
    let p ← asTemp (← value b)
    if rc then emit (.check 204 .ne (.temp p) (imm 0))
    return (p, 0)
  | _ =>
    -- 変数でない集成体の値（文字列関数の結果、文字列定数）
    return (← asTemp (← value e), 0)

private partial def address (e : A.Expr) : LowerM Temp := do
  let (b, o) ← place e
  if o == 0 then return b
  bin .add (.temp b) (imm o)

/-- スカラーの値を指示子に代入する。 -/
private partial def store (target : A.Expr) (v : Operand) (t : Ty) : LowerM Unit := do
  if let some r ← isReg target then
    -- レジスタに置いた 1 バイトの変数は、メモリのバイトと同じく 256 で回る
    match v with
    | .temp _ => if width (← tys) t == 1 then emit (.bin r .and v (imm 255)) else emit (.copy r v)
    | .imm n => if width (← tys) t == 1 then emit (.copy r (imm (n % 256))) else emit (.copy r v)
    return
  let (b, o) ← place target
  emit (.store b o v (width (← tys) t))

-- ------------------------------------------------------------------ 条件

private partial def cond (e : A.Expr) (t f : BlockId) : LowerM Unit := do
  if let some v ← constOf e then
    endT (.jump (if v.ord != 0 then t else f))
    return
  let ts ← tys
  match e with
  | .unary _ _ .not x =>
    if ts.isBool (ts.baseOf (← ty x)) then return ← cond x f t
  | .binary _ _ .and l r =>
    if ts.isBool (ts.baseOf (← ty l)) then
      let mid ← newBlock
      cond l mid f
      start mid
      return ← cond r t f
  | .binary _ _ .or l r =>
    if ts.isBool (ts.baseOf (← ty l)) then
      let mid ← newBlock
      cond l t mid
      start mid
      return ← cond r t f
  | .binary _ _ .in_ l r => return ← in_ l r t f
  | .binary _ _ op l r =>
    if let some rel := op.toRel? then
      let lt ← ty l
      let rt' ← ty r
      if ts.isReal lt || ts.isReal rt' then
        return ← endT (.branch .ne (.temp (← realCompare op l r)) (imm 0) t f)
      if ts.isScalar lt && ts.isScalar rt' && !ts.isSet lt then
        let a ← value l
        let b ← value r
        return ← endT (.branch rel a b t f)
      if ts.isSet lt && ts.isSet rt' then
        return ← setCompare op l r t f
      -- 文字列（片方が Char なら 1 文字の文字列にする）
      let a ← stringAddr l
      let b ← stringAddr r
      let c ← rt "str_cmp" [.temp a, .temp b]
      return ← endT (.branch rel (.temp c) (imm 0) t f)
  | _ => pure ()
  let x ← value e
  endT (.branch .ne x (imm 0) t f)

/-- 集合を st の表現にする：レジスタのビットか、32 バイトのアドレスか。 -/
private partial def setValue (e : A.Expr) (st : Ty) : LowerM Operand := do
  let v ← value e
  let et ← ty e
  let ts ← tys
  if !ts.isSet et || ts.isSmallSet et == ts.isSmallSet st then return v
  if ts.isSmallSet st then
    -- 32 バイトからレジスタへ：要素 0..63 は先頭 8 バイト
    let d ← tmp
    emit (.load d (← asTemp v) 0 8)
    return .temp d
  -- レジスタから 32 バイトへ：ビットはリトルエンディアンで 0..7 バイト目、残りは空
  let m ← tempSlot 32 8 "set"
  rtProc "memzero" [.temp m, imm 32]
  emit (.store m 0 v 8)
  return .temp m

private partial def setCompare (op : A.BinOp) (l r : A.Expr) (t f : BlockId) : LowerM Unit := do
  let (op, l, r) := if op == .ge then (A.BinOp.le, r, l) else (op, l, r)
  let lt ← ty l
  let rt' ← ty r
  -- どちらかがメモリの集合ならメモリで比べる
  let st := if (← tys).isSmallSet lt && !(← tys).isSmallSet rt' then rt' else lt
  let a ← setValue l st
  let b ← setValue r st
  if (← tys).isSmallSet st then
    let (a, b) ← if op == .le then do        -- a ⊆ b ⇔ a and not b = 0
        let nb ← bin .xor b (imm (-1))
        let x ← bin .and a (.temp nb)
        pure (Operand.temp x, imm 0)
      else pure (a, b)
    return ← endT (.branch (if op == .ne then .ne else .eq) a b t f)
  let k ← rt (if op == .le then "set_le" else "set_eq") [a, b]
  endT (.branch (if op == .ne then .eq else .ne) (.temp k) (imm 0) t f)

private partial def in_ (l r0 : A.Expr) (t f : BlockId) : LowerM Unit := do
  let st ← ty r0
  let I ← info
  let r0' := I.unalias r0
  let r := match r0' with
    | .name .. => match I.refs[r0'.nid]? with
      | some (.const _ _ (.set c)) => c
      | _ => r0'
    | _ => r0'
  if let .setCons _ _ elems := r then
    let allConst := elems.all fun (x, y) => I.consts.contains x.nid && y.all (I.consts.contains ·.nid)
    if allConst then
      -- 定数の構成子：比較の連鎖（Turbo Pascal と同じ）
      let x ← asTemp (← value l)
      for (lo, hi) in elems do
        let nxt ← newBlock
        let a := (I.consts[lo.nid]?.getD (.int 0)).ord
        match hi with
        | none => curTerm (.branch .eq (.temp x) (imm a) t nxt)
        | some hi =>
          let b := (I.consts[hi.nid]?.getD (.int 0)).ord
          let k ← if a != 0 then Operand.temp <$> bin .sub (.temp x) (imm a) else pure (.temp x)
          curTerm (if b ≥ a then .branch .leu k (imm (b - a)) t nxt else .jump nxt)
        start nxt
      return ← endT (.jump f)
  if (← tys).isSmallSet st then
    let s ← value r
    let x ← asTemp (← value l)
    let inrange ← newBlock
    endT (.branch .ltu (.temp x) (imm 64) inrange f)
    start inrange
    let sh ← bin .shr s (.temp x)
    let bit ← bin .and (.temp sh) (imm 1)
    return ← endT (.branch .ne (.temp bit) (imm 0) t f)
  let s ← value r
  let x ← value l
  let k ← rt "set_in" [x, s]
  endT (.branch .ne (.temp k) (imm 0) t f)

-- ------------------------------------------------------------------ 式

/-- スカラーの値か、集成体のアドレス。 -/
private partial def value (e : A.Expr) : LowerM Operand := do
  let I ← info
  let ts := I.tys
  if let (some v, some t) := (I.consts[e.nid]?, I.types[e.nid]?) then
    let isStrV := match v with | .str s => s.length != 1 | _ => false
    let isReal := match v with | .real _ => true | _ => false
    if !isReal && (ts.isString t || isStrV) then
      let a ← tmp
      let s := match v with | .str s => s | .int n => String.singleton (Char.ofNat n.toNat) | .real _ => ""
      emit (.addr a (← string s))
      return .temp a
    if let .real b := v then return .imm b
    return imm v.ord
  let e := I.unalias e
  match e with
  | .name .. =>
    if I.calls.contains e.nid then return ← callExpr e []
    match I.refs[e.nid]? with
    | some (.var v) => readVar v
    | some (.withField ..) => loadPlace e
    | some (.const _ _ (.set c)) => setCons c
    | _ => bug "unexpected name"
  | .field .. | .index .. | .deref .. => loadPlace e
  | .call _ _ _ args _ => callExpr e args
  | .nilLit .. => return imm 0
  | .unary _ _ op x =>
    let xv ← value x
    match op with
    | .neg =>
      if ts.isReal (← ty x) then return .temp (← bin .fneg xv (imm 0))   -- 0.0 は -0.0 に：0 - x ではない
      return .temp (← bin .sub (imm 0) xv)
    | .pos => return xv
    | .not =>
      if ts.isBool (ts.baseOf (← ty x)) then return .temp (← bin .xor xv (imm 1))
      return .temp (← bin .xor xv (imm (-1)))
  | .binary _ _ op l r => binary e op l r
  | .setCons .. => setCons e
  | .addrOf _ _ x => return .temp (← address x)
  | _ => bug "cannot lower expression"

private partial def loadPlace (e : A.Expr) : LowerM Operand := do
  let t ← ty e
  let (b, o) ← place e
  let ts ← tys
  if !ts.isScalar t then
    return .temp (← if o == 0 then pure b else bin .add (.temp b) (imm o))
  let d ← tmp
  emit (.load d b o (width ts t))
  return .temp d

private partial def asBool (e : A.Expr) : LowerM Operand := do
  let d ← tmp
  let bt ← newBlock
  let bf ← newBlock
  let join ← newBlock
  cond e bt bf
  start bt
  emit (.copy d (imm 1))
  endTo join
  start bf
  emit (.copy d (imm 0))
  jumpTo join
  return .temp d

private partial def binary (e : A.Expr) (op : A.BinOp) (l r : A.Expr) : LowerM Operand := do
  let lt ← ty l
  let rt' ← ty r
  let rest ← ty e
  let ts ← tys
  let rel := op.toRel?
  if ts.isBool (ts.baseOf rest) && ([.and, .or, .in_].contains op ||
      (rel.isSome && !(ts.isScalar lt && ts.isScalar rt' && !ts.isSet lt))) then
    return ← asBool e
  if rel.isSome && (ts.isReal lt || ts.isReal rt') then
    return .temp (← realCompare op l r)
  if let some rel := rel then
    let a ← value l
    let b ← value r
    return .temp (← bin rel a b)
  if ts.isReal rest then
    let fop : Op := match op with | .add => .fadd | .sub => .fsub | .mul => .fmul | _ => .fdiv
    let a ← realValue l
    let b ← realValue r
    return .temp (← bin fop a b)
  if ts.isString rest then
    let a ← stringAddr l
    let b ← stringAddr r
    let dst ← tempSlot 256 1 "concat"
    rtProc "str_concat" [.temp dst, .temp a, .temp b]
    return .temp dst
  if ts.isSet rest then
    let a ← setValue l rest
    let b ← setValue r rest
    if ts.isSmallSet rest then
      if op == .add then return .temp (← bin .or a b)
      if op == .mul then return .temp (← bin .and a b)
      let nb ← bin .xor b (imm (-1))
      return .temp (← bin .and a (.temp nb))
    let dst ← tempSlot 32 8 "set"
    rtProc (if op == .add then "set_union" else if op == .mul then "set_inter" else "set_diff")
      [.temp dst, a, b]
    return .temp dst
  let some o := op.toArith? | bug s!"operator '{op.spelling}'"
  let a ← value l
  let b ← value r
  if op == .div || op == .mod then
    emit (.check 200 .ne b (imm 0))
  return .temp (← bin o a b)

/-- 実数としての値：整数は変換する（混ざった算術、実数への代入、値引数の Turbo Pascal の規則）。 -/
private partial def realValue (e : A.Expr) : LowerM Operand := do
  if (← tys).isReal (← ty e) then return ← value e
  if let some (.int v) ← constOf e then return .imm (Real.ofInt v)
  return .temp (← bin .i2f (← value e) (imm 0))

/-- 片方が実数の比較の 0 か 1。NaN は何とも等しくなく（<> は真）、`f==`・`f<`・`f<=` はどれも偽：
    > と >= は否定でなく左右を入れ替える。 -/
private partial def realCompare (op : A.BinOp) (l r : A.Expr) : LowerM Temp := do
  let a ← realValue l
  let b ← realValue r
  match op with
  | .eq => bin .feq a b
  | .ne => do let x ← bin .feq a b; bin .xor (.temp x) (imm 1)
  | .lt => bin .flt a b
  | .le => bin .fle a b
  | .gt => bin .flt b a
  | _ => bin .fle b a

/-- SysReal の WriteReal と StrReal の x と幅と小数の桁数：幅がなければ 17（` 1.0000000000E+00`）、
    小数の桁数がなければ -1（指数の形）。 -/
private partial def realFormat (a : A.Arg) : LowerM (List Operand) := do
  let w ← match a.width with | some w => value w | none => pure (imm 17)
  let d ← match a.decimals with | some d => value d | none => pure (imm (-1))
  return [← realValue a.expr, w, d]

private partial def setCons (e : A.Expr) : LowerM Operand := do
  let .setCons _ _ elems := e | bug "set constructor"
  let some st := (← info).setCtx[e.nid]? | bug "set context"
  if (← tys).isSmallSet st then
    -- 0..63 の外の要素は何も足さない（メモリの集合は rt_set_range が 0..255 に切る）。
    -- 定数の要素は範囲の中（意味解析が調べた）。
    let mut acc : Operand := imm 0
    for (lo, hi) in elems do
      let a ← value lo
      let m ← match hi with
        | none => do
          let one ← match a with
            | .imm _ => pure (imm 1)
            | _ => do pure (.temp (← bin .ltu a (imm 64)))
          bin .shl one a
        | some hi => do
          let b ← value hi
          match a, b with
          | .imm _, .imm _ =>
            let x ← bin .shl (imm (-1)) a
            let k ← bin .sub (imm 63) b
            let y ← bin .shr (imm (-1)) (.temp k)
            bin .and (.temp x) (.temp y)
          | _, _ => smallRange a b
      acc := .temp (← bin .or acc (.temp m))
    return acc
  let dst ← tempSlot 32 8 "set"
  rtProc "memzero" [.temp dst, imm 32]
  for (lo, hi) in elems do
    let a ← value lo
    match hi with
    | none => rtProc "set_range" [.temp dst, a, a]
    | some hi => rtProc "set_range" [.temp dst, a, ← value hi]
  return .temp dst

private partial def stringAddr (e : A.Expr) : LowerM Temp := do
  let t ← ty e
  if (← tys).isString t then return ← asTemp (← value e)
  -- 文字列が要るところの Char：フレームに 1 文字の文字列を作る
  let c ← value e
  let d ← tempSlot 2 1 "char"
  emit (.store d 0 (imm 1) 1)
  emit (.store d 1 c 1)
  return d

-- ------------------------------------------------------------------ 呼び出し

private partial def callExpr (e : A.Expr) (args : List A.Arg) : LowerM Operand := do
  let I ← info
  match I.calls[e.nid]? with
  | some (.builtin b) => builtin e b args
  | some .cast =>
    let [a] := args | throw ⟨e.pos, "builtin cast not lowered"⟩
    cast e a.expr
  | some (.routine r) =>
    let R := I.rt r
    let ts := I.tys
    let mut argv : Array Operand := #[]
    let mut result : Option Temp := none
    if I.returnsString r then
      let res ← tempSlot 256 1 "result"
      result := some res
      argv := argv.push (.temp res)
    for (a, pv) in args.zip R.params.toList do
      let P := I.var pv
      if P.mode == .var then
        argv := argv.push (.temp (← address a.expr))
      else if ts.isString P.type && P.mode == .const then
        -- const は値引数と同じ意味：呼ばれた側は最大長 n で切った n + 1 バイトを s[n] まで読める。
        -- 定数は 0 で埋めて読み出し専用の領域に置き、最大長が n の文字列の変数は番地で渡し、
        -- 他は 0 にした作業領域に写す。var の文字列引数も写す：長い文字列を渡せるので、
        -- 型の最大長は下限でしかない
        let n := ts.maxlen P.type
        match I.consts[a.expr.nid]? with
        | some (.str s) =>
          let t ← tmp
          emit (.addr t (← string (s.take n) (n + 1)))
          argv := argv.push (.temp t)
        | some (.int c) =>
          let t ← tmp
          emit (.addr t (← string ((String.singleton (Char.ofNat c.toNat)).take n) (n + 1)))
          argv := argv.push (.temp t)
        | _ =>
          let src ← stringAddr a.expr
          let aty ← ty a.expr
          let m := if ts.isString aty then ts.maxlen aty else 1
          if m == n && !(← isVarStringParam a.expr) then
            argv := argv.push (.temp src)
          else
            let d ← tempSlot (n + 1) 1 "const"
            rtProc "memzero" [.temp d, imm (n + 1)]
            rtProc "str_assign" [.temp d, imm n, .temp src]
            argv := argv.push (.temp d)
      else if ts.isString P.type then
        argv := argv.push (.temp (← stringAddr a.expr))
      else if ts.isSet P.type then
        let v ← setValue a.expr P.type
        argv := argv.push (← if ts.isSmallSet P.type then pure v else do pure (.temp (← asTemp v)))
      else if !ts.isScalar P.type then
        argv := argv.push (.temp (← asTemp (← value a.expr)))
      else if ts.isReal P.type then
        argv := argv.push (← realValue a.expr)
      else
        -- {$R+} なら部分範囲と列挙の値を代入と同じく検査する
        let v ← value a.expr
        if callRcheck e then rangeCheck v P.type
        if width ts P.type == 1 && ts.sizeOf (← ty a.expr) != 1 then
          -- 値引数を渡すのは代入：広い値はバイトに回す
          match v with
          | .imm n => argv := argv.push (imm (n % 256))
          | v => argv := argv.push (.temp (← bin .and v (imm 255)))
        else
          argv := argv.push v
    let mut link : Option Operand := none
    if I.hasLink r then
      let some par := R.parent | bug "parent"
      let fp ← match ← frameOf (I.rt par).level with
        | some fp => pure fp
        | none => do
          let fp ← tmp
          emit (.frameAddr fp none none)
          pure fp
      link := some (.temp fp)
    sign R.label (signature I r)
    if let some res := result then
      discard <| call R.label argv.toList (result := false) (link := link)
      return .temp res
    let d ← call R.label argv.toList (result := R.result.isSome) (link := link)
    return match d with | some d => .temp d | none => imm 0
  | none => bug "call target"

/-- Chr、Byte(...)、Char(...)：広い値は畳み込みと同じくバイトに回す。 -/
private partial def cast (e x : A.Expr) : LowerM Operand := do
  let ts ← tys
  if ts.sizeOf (← ty e) == 1 && ts.sizeOf (← ty x) != 1 then
    match ← value x with
    | .imm n => return imm (n % 256)
    | v => return .temp (← bin .and v (imm 255))
  else value x

private partial def builtin (e : A.Expr) (b : Builtin) (args : List A.Arg) : LowerM Operand := do
  let ts ← tys
  let x := args.head?.map (·.expr)
  let argE (k : Nat) : A.Expr := (args[k]!).expr
  match b, x with
  | .write, _ | .writeln, _ =>
    for a in args do
      let t ← ty a.expr
      if ts.isReal t then
        discard <| lib "WriteReal" (← realFormat a)
        continue
      let w ← match a.width with
        | some w => value w
        | none => pure (imm 0)
      let b := ts.baseOf t
      if ts.isString t then rtProc "write_str" [.temp (← stringAddr a.expr), w]
      else if ts.isChar b then rtProc "write_char" [← value a.expr, w]
      else if ts.isBool b then rtProc "write_bool" [← value a.expr, w]
      else rtProc "write_int" [← value a.expr, w]
    if b == .writeln then rtProc "writeln" []
  | .read, _ | .readln, _ =>
    for a in args do
      let t ← ty a.expr
      if ts.isString t then
        rtProc "read_str" [.temp (← address a.expr), imm (ts.maxlen t)]
      else
        let v ← rt (if ts.isChar (ts.baseOf t) then "read_char" else "read_int") []
        -- {$R+} なら部分範囲に読む値を代入と同じく検査する
        if callRcheck e then rangeCheck (.temp v) t
        store a.expr (.temp v) t
    if b == .readln then rtProc "readln" []
  | .inc, some x | .dec, some x =>
    let t ← ty x
    let step ← if args.length == 2 then value (argE 1) else pure (imm 1)
    let op : Op := if b == .inc then .add else .sub
    if let some r ← isReg x then
      let n ← bin op (.temp r) step
      store x (.temp n) t
    else
      let (b, o) ← place x
      let old ← tmp
      emit (.load old b o (width ts t))
      let n ← bin op (.temp old) step
      emit (.store b o (.temp n) (width ts t))
  | .break_, _ | .continue_, _ =>
    let some (brk, cont) := (← get).loops.head? | bug "break outside a loop"
    endT (.jump (if b == .break_ then brk else cont))
  | .exit, _ => endT (.jump (← get).exit)
  | .runerror, some x =>
    -- いつも落ちる検査：番号は定数（意味解析）
    let some (.int code) ← constOf x | bug "runerror"
    emit (.check code.toNat .ne (imm 0) (imm 0))
  | .realbits, some x => return .temp (← bin .f2b (← realValue x) (imm 0))
  | .bitsreal, some x => return .temp (← bin .b2f (← value x) (imm 0))
  | .halt, _ =>
    let v ← match x with
      | some x => value x
      | none => pure (imm 0)
    rtProc "halt" [v]
  | .new, some x =>
    let pt ← ty x
    let some tgt := ts.pointerTarget pt | bug "new"
    let p ← rt "new" [imm (ts.sizeOf tgt)]
    store x (.temp p) pt
  | .dispose, _ => pure ()
  | .str, some x =>
    let st ← ty (argE 1)
    if ts.isReal (← ty x) then
      let fa ← realFormat args[0]!
      let a ← address (argE 1)
      discard <| lib "StrReal" (fa ++ [.temp a, imm (ts.maxlen st)])
      return imm 0
    -- 幅を先に（Write と同じ）
    let w ← match args[0]!.width with | some w => value w | none => pure (imm 0)
    let v ← value x
    let a ← address (argE 1)
    rtProc "int_str" [v, .temp a, imm (ts.maxlen st), w]
  | .chr, some x => return ← cast e x
  | .ord, some x => return ← value x
  | .succ, some x | .pred, some x =>
    return .temp (← bin (if b == .succ then .add else .sub) (← value x) (imm 1))
  | .abs, some x =>
    if ts.isReal (← ty x) then return .temp (← bin .fabs (← value x) (imm 0))
    let v ← value x
    let s ← bin .sar v (imm 63)
    let y ← bin .xor v (.temp s)
    return .temp (← bin .sub (.temp y) (.temp s))
  | .sqr, some x =>
    if ts.isReal (← ty x) then
      let v ← asTemp (← value x)
      return .temp (← bin .fmul (.temp v) (.temp v))
    let v ← asTemp (← value x)
    return .temp (← bin .mul (.temp v) (.temp v))
  | .odd, some x => return .temp (← bin .and (← value x) (imm 1))
  | .sqrt, some x =>
    let v ← realValue x
    -- Sqrt(-0.0) は -0.0。負か NaN は実行時エラー 207
    let ok ← bin .fle (imm 0) v
    emit (.check 207 .ne (.temp ok) (imm 0))
    return .temp (← bin .fsqrt v (imm 0))
  | .trunc, some x => return .temp (← truncReal (← realValue x))
  | .sin, some x | .cos, some x | .arctan, some x | .exp, some x | .ln, some x | .round, some x
  | .int_, some x | .frac, some x =>
    let fn := match b with
      | .sin => "Sin" | .cos => "Cos" | .arctan => "ArcTan" | .exp => "Exp" | .ln => "Ln"
      | .round => "Round" | .int_ => "Int" | _ => "Frac"
    let some d ← lib fn [← realValue x] | bug "lib"
    return .temp d
  | .upcase, some x => return .temp (← rt "upcase" [← value x])
  | .length, some x =>
    if !ts.isString (← ty x) then return imm 1
    let d ← tmp
    let a ← stringAddr x
    emit (.load d a 0 1)
    return .temp d
  | .copy, some x =>
    let dst ← tempSlot 256 1 "copy"
    let s ← stringAddr x
    let p ← value (argE 1)
    let n ← value (argE 2)
    rtProc "str_copy" [.temp dst, .temp s, p, n]
    return .temp dst
  | .pos, some x =>
    let a ← stringAddr x
    let b ← stringAddr (argE 1)
    return .temp (← rt "str_pos" [.temp a, .temp b])
  | _, _ => throw ⟨e.pos, s!"builtin {b.name} not lowered"⟩
  return imm 0

end

-- ------------------------------------------------------------------ 文

mutual

private partial def stmt (s : A.Stmt) : LowerM Unit := do
  match s with
  | .assign _ tgt val rc => assign tgt val rc
  | .callStmt _ c => discard <| value c
  | .compound _ ss => for x in ss do stmt x
  | .if_ _ c th el =>
    let bt ← newBlock
    let join ← newBlock
    let bf ← if el.isSome then newBlock else pure join
    cond c bt bf
    start bt
    stmt th
    match el with
    | none => jumpTo join
    | some el =>
      endTo join
      start bf
      stmt el
      jumpTo join
  | .while_ _ c b =>
    let test ← newBlock
    let body ← newBlock
    let done ← newBlock
    jumpTo test
    cond c body done
    start body
    modify fun st => { st with loops := (done, test) :: st.loops }
    stmt b
    modify fun st => { st with loops := st.loops.tail }
    jumpTo test
    start done
  | .repeat_ _ b c =>
    let body ← newBlock
    let test ← newBlock
    let done ← newBlock
    jumpTo body
    modify fun st => { st with loops := (done, test) :: st.loops }
    for x in b do stmt x
    modify fun st => { st with loops := st.loops.tail }
    jumpTo test
    cond c done body
    start done
  | .for_ n _ var lo hi down body => for_ n var lo hi down body
  | .case_ _ e arms el => case_ e arms el
  | .with_ n _ recs b =>
    for (rec, k) in recs.zip (List.range recs.length) do
      -- レコードは一度だけ求める：with p^ do の本体で p が変わってもよい
      let a0 ← address rec
      let a ← tmp
      emit (.copy a (.temp a0))
      modify fun st => { st with withs := st.withs.insert (n, k) a }
    stmt b
  | .empty _ => pure ()

private partial def assign (tgt val : A.Expr) (rc : Bool) : LowerM Unit := do
  let tt ← ty tgt
  let ts ← tys
  if ts.isString tt then
    let src ← stringAddr val
    let a ← address tgt
    rtProc "str_assign" [.temp a, imm (ts.maxlen tt), .temp src]
  else if ts.isScalar tt then
    let v ← if ts.isSet tt then setValue val tt else if ts.isReal tt then realValue val else value val
    if rc then rangeCheck v tt
    store tgt v tt
  else
    let src ← asTemp (← if ts.isSet tt then setValue val tt else value val)
    let a ← address tgt
    copyBlock a src tt

private partial def for_ (n : Nat) (var lo hi : A.Expr) (down : Bool) (body : A.Stmt) : LowerM Unit := do
  let some v := (← info).forVars[n]? | bug "for variable"
  let vty := ((← info).var v).type
  let hiTy ← ty hi
  let lo ← value lo
  let mut hi ← value hi
  if width (← tys) vty == 1 && (← tys).sizeOf hiTy != 1 then
    -- 上限は制御変数の型に変換する（Turbo Pascal と同じ）
    hi ← match hi with
      | .imm n => pure (imm (n % 256))
      | v => do pure (.temp (← bin .and v (imm 255)))
  else if let .temp h := hi then
    -- 上限は一度だけ評価する
    let d ← tmp
    emit (.copy d (.temp h))
    hi := .temp d
  store var lo vty
  let bBody ← newBlock
  let step ← newBlock
  let incr ← newBlock
  let done ← newBlock
  let i ← value var
  curTerm (.branch (if down then .lt else .gt) i hi done bBody)
  start bBody
  modify fun st => { st with loops := (done, step) :: st.loops }
  stmt body
  modify fun st => { st with loops := st.loops.tail }
  jumpTo step
  let i ← value var
  curTerm (.branch .eq i hi done incr)
  start incr
  let nx ← bin (if down then .sub else .add) i (imm 1)
  store var (.temp nx) vty
  curTerm (.jump bBody)
  start done

private partial def case_ (e : A.Expr) (arms : List A.CaseArm) (el : Option (List A.Stmt)) : LowerM Unit := do
  let sel ← asTemp (← value e)
  let done ← newBlock
  let I ← info
  for .mk _ labels armBody in arms do
    let body ← newBlock
    let nxt ← newBlock
    for ((lo, hi), k) in labels.zip (List.range labels.length) do
      let last := k == labels.length - 1
      let miss ← if last then pure nxt else newBlock
      let a := (I.consts[lo.nid]?.getD (.int 0)).ord
      match hi with
      | none => curTerm (.branch .eq (.temp sel) (imm a) body miss)
      | some hi =>
        let b := (I.consts[hi.nid]?.getD (.int 0)).ord
        let t ← if a != 0 then Operand.temp <$> bin .sub (.temp sel) (imm a) else pure (.temp sel)
        curTerm (.branch .leu t (imm (b - a)) body miss)
      start miss
    start body
    stmt armBody
    curTerm (.jump done)
    start nxt
  if let some el := el then
    for x in el do stmt x
  jumpTo done

end

-- ------------------------------------------------------------------ 手続き

/-- sable_main と U$.init の始め（付録 B §1.6）：

      if U$.inited <> 0 then return;  U$.inited := 1;   （U$.init だけ）
      uses に書いた各ユニット V の V$.init を、書いた順に呼ぶ -/
private def initUnits : LowerM Unit := do
  let I ← info
  if I.unit != "" then
    let flag ← globalAddr s!"{I.unit}$.inited"
    let done ← tmp
    emit (.load done flag 0 1)
    let first ← newBlock
    curTerm (.branch .ne (.temp done) (imm 0) (← get).exit first)
    start first
    emit (.store flag 0 (imm 1) 1)
  for label in I.inits do
    discard <| call label [] (result := false)

/-- 変数の置き場所を記録する。 -/
private def setLoc (v : VId) (l : Loc) : LowerM Unit := modify fun st => { st with loc := st.loc.insert v l }

/-- 引数を受け取る（Python の `bind_params`）：引数ごとに temp を 1 つ。メモリに住む引数は
    入口でスロットに写す（var 引数は番地を、集成体は中身を）。 -/
private def bindParams (r : RId) : LowerM Unit := do
  let I ← info
  let R := I.rt r
  let ts := I.tys
  for p in R.params do
    let pt ← tmp
    modify fun st => { st with params := st.params.push pt }
    let P := I.var p
    let vs := (← get).varSlot[p]?
    if I.isRef p then
      match vs with
      | some s =>
        let a ← slotAddr s
        emit (.store a 0 (.temp pt) 8)
        setLoc p (.refFrame s R.level)
      | none => setLoc p (.refReg pt)
    else if let some s := vs then
      setLoc p (.frame s R.level)
      let dst ← slotAddr s
      if ts.isScalar P.type then
        emit (.store dst 0 (.temp pt) (width ts P.type))
      else if ts.isString P.type then
        rtProc "str_assign" [.temp dst, imm (ts.maxlen P.type), .temp pt]
      else
        copyBlock dst pt P.type
    else
      setLoc p (.reg pt)

/-- 局所変数（と関数の結果）を置き、0 から始める（Python の `init_locals`。Sable の規則）。 -/
private def initLocals (r : RId) : LowerM Unit := do
  let I ← info
  let R := I.rt r
  let ts := I.tys
  let locals := R.locals ++ (match R.resultVar with | some v => #[v] | none => #[])
  for v in locals do
    let V := I.var v
    let vs := (← get).varSlot[v]?
    if V.kind == .result && I.returnsString r then
      let some s := vs | bug "result slot"
      let some rp := (← get).resultPtr | bug "result pointer"
      let a ← slotAddr s
      emit (.store a 0 (.temp rp) 8)
      setLoc v (.refFrame s R.level)
      -- 呼び出し側のバッファは空文字列から始まる
      emit (.store rp 0 (imm 0) 1)
    else if R.level == 0 && V.escapes then
      setLoc v (.global (globalLabel I V))
    else if let some s := vs then
      setLoc v (.frame s R.level)
      let a ← slotAddr s
      if ts.sizeOf V.type ≤ 8 && ts.isScalar V.type then
        emit (.store a 0 (imm 0) (width ts V.type))
      else if let some n := inlineWords ts V.type then
        for k in [0:n] do
          emit (.store a (8 * k) (imm 0) 8)
      else
        rtProc "memzero" [.temp a, imm (ts.sizeOf V.type)]
    else
      let t ← tmp
      setLoc v (.reg t)
      emit (.copy t (imm 0))

/-- 手続きの状態を初めにし（入口 0、出口 1）、フレームのスロット、静的リンク、文字列の結果の
    置き場所の番地を受け取る。実数を使うモジュールでは temp 32..63 は浮動小数点のレジスタ
    （doc/23-real.md §4）。 -/
private def beginRoutine (r : RId) : LowerM BlockId := do
  let I ← info
  modify fun st => { st with r, params := #[], link := none, blocks := #[], fslots := #[],
                             nextTemp := if I.reals then 64 else 32,
                             cur := 0, loc := {}, loops := [], withs := {}, resultPtr := none }
  let entry ← newBlock
  start entry
  let ex ← newBlock
  modify fun st => { st with exit := ex }
  let st ← get
  for (s, owner) in st.slotOwner do
    if owner == r then
      if let some sl := st.slots[s]? then
        modify fun st => { st with fslots := st.fslots.push sl }
  if I.hasLink r then
    let l ← tmp
    modify fun st => { st with link := some l }
    if let some ls := (← get).linkSlot[r]? then
      let a ← slotAddr ls
      emit (.store a 0 (.temp l) 8)
  if I.returnsString r then
    let rp ← tmp
    modify fun st => { st with resultPtr := some rp, params := st.params.push rp }
  return entry

/-- 一つの手続きを Function に下ろす（Python の `FnLower.run`）：入口で引数と局所変数を置き、
    本体の文を下ろし、出口で結果を返す。 -/
private def run (r : RId) : LowerM Function := do
  let I ← info
  let R := I.rt r
  let entry ← beginRoutine r
  bindParams r
  initLocals r
  for g in I.globals do
    setLoc g (.global (globalLabel I (I.var g)))
  if r == I.main then initUnits

  for s in R.body.getD [] do stmt s
  let ex := (← get).exit
  jumpTo ex
  match R.resultVar with
  | some rv =>
    if !I.returnsString r then
      let v ← readVar rv
      setTerm ex (.ret (some v))
    else setTerm ex (.ret none)
  | none => setTerm ex (.ret none)

  let st ← get
  let blocks := (List.range st.blocks.size).toArray.map fun k =>
    let (body, term) := st.blocks[k]!
    ({ id := k, body, term } : Block)
  return { name := R.label, params := st.params.toList, link := st.link, entry,
           blocks, slots := st.fslots, nextTemp := st.nextTemp, nextBlock := st.blocks.size, fregs := I.reals }

/-- モジュール全体。逃避する変数の置き場所は、どの手続きを下ろすより先に決める
    （入れ子の手続きは親のスロットを知っていなければならない）。 -/
def module : LowerM Module := do
  let I ← info
  let ts := I.tys
  for r in I.routines do
    let R := I.rt r
    let vs := R.locals ++ R.params ++ (match R.resultVar with | some v => #[v] | none => #[])
    for v in vs do
      let V := I.var v
      if V.kind == .param && I.isRef v then
        if V.escapes then
          let s ← newSlot r 8 8 V.name
          modify fun st => { st with varSlot := st.varSlot.insert v s }
      else if R.level == 0 then
        if V.escapes then
          let d : Data := { label := globalLabel I V, size := (ts.sizeOf V.type).toNat,
                            align := (max (ts.alignOf V.type) 8).toNat, init := none }
          modify fun st => { st with data := st.data.push d }
      else if V.escapes || (V.kind == .result && I.returnsString r) then
        let s ← if V.kind == .result && I.returnsString r then newSlot r 8 8 "result"
          else newSlot r (ts.sizeOf V.type).toNat (ts.alignOf V.type).toNat V.name
        modify fun st => { st with varSlot := st.varSlot.insert v s }
    if I.hasLink r && !R.nested.isEmpty then
      let s ← newSlot r 8 8 "link"
      modify fun st => { st with linkSlot := st.linkSlot.insert r s }
  for g in I.globals do
    let V := I.var g
    let some init := V.init | bug "typed constant without a value"
    let d : Data := { label := globalLabel I V, size := (ts.sizeOf V.type).toNat,
                      align := (max (ts.alignOf V.type) 8).toNat,
                      init := some (ByteArray.mk (encodeInit I init V.type).toArray) }
    modify fun st => { st with data := st.data.push d }
  let mut exports := #[]
  if I.unit != "" then
    -- U$.init を 1 回だけ走らせる 1 バイトの印（付録 B §1.6）
    modify fun st => { st with data := st.data.push { label := s!"{I.unit}$.inited", size := 1, align := 1,
                                                       init := none } }
    exports := exports.push (I.rt I.main).label
    for sym in I.exports do
      match sym with
      | .routine r => exports := exports.push (I.rt r).label
      | .var v => exports := exports.push (globalLabel I (I.var v))
      | _ => pure ()
  for r in I.routines do
    sign (I.rt r).label (signature I r)
  let mut funcs := #[]
  for r in I.routines do
    funcs := funcs.push (← run r)
  return { functions := funcs, data := (← get).data, main := (I.rt I.main).label, exports, fsig := (← get).fsig }

end Lower

/-- 下降：意味解析の結果から Quad IR のモジュールへ。 -/
def lower (info : Info) : Except Diag Module :=
  (Lower.module.run { info }).map (·.1)

end SableC
