/-
  Semant：意味解析。有効範囲、型、定数、逃避解析（Python の `sable/semant.py`）。
  本：doc/02-semant.md。

  結果は AST の節（の通し番号）をキーにした表（`Info`）。AST は変えない。
  誤りは一つずつ投げずに集める：誤りのあった式は `ERROR` 型になり、何とでも互換なので連鎖しない。

  逃避解析（Appel 6.2 FindEscape）はその場で行う：宣言した手続き以外から使われる変数、
  アドレスを取られる変数（`@x` や var 引数）、集成体はメモリに置く。ほかは temp に置く。

  記号（変数・手続き）は後から書き換わる（escapes など）ので表に置き、添字で指す。
-/
import Std.Data.HashMap
import SableC.Ast
import SableC.Types
import SableC.Real

namespace SableC

open Std (HashMap)

/-- 変数の記号の番号（`Info.vars` の添字）。 -/
abbrev VId := Nat
/-- 手続きの記号の番号（`Info.rts` の添字）。 -/
abbrev RId := Nat

/-- 定数の値：整数か文字列（1 文字の文字列は Char）か実数（double のビット列）。 -/
inductive CVal where
  | int (v : Int)
  | str (s : String)
  | real (bits : Int)
  deriving Inhabited, BEq, Repr

/-- Python の `ordinal_value`（実数は呼ばれない）。 -/
def CVal.ord : CVal → Int
  | .int v => v
  | .str s => (s.get 0).toNat
  | .real _ => 0

/-- 数の定数を実数に（Python の `float(v)`）：整数は変換し、文字列は none。 -/
def CVal.toReal? : CVal → Option Int
  | .int v => some (Real.ofInt v)
  | .real b => some b
  | .str _ => none

/-- 変数の種類。 -/
inductive VarKind where
  | local_ | param | result | typedConst
  deriving Repr, DecidableEq, Inhabited

/-- 変数の記号。`escapes` は逃避解析が書き換える。 -/
structure VarSym where
  name : String
  type : Ty
  level : Nat
  kind : VarKind
  mode : A.ParamMode := .val     -- 引数の渡し方
  escapes : Bool := false
  init : Option A.Expr := none   -- 型つき定数の初期値
  owner : Option RId := none
  deriving Inhabited

/-- 手続き・関数の記号（主プログラムも一つの手続き）。 -/
structure RoutineSym where
  name : String
  label : String
  level : Nat
  parent : Option RId
  params : Array VId := #[]
  result : Option Ty := none
  resultVar : Option VId := none
  locals : Array VId := #[]
  nested : Array RId := #[]
  body : Option (List A.Stmt) := none
  defined : Bool := false
  pos : Pos := ⟨0, 0⟩
  /-- 宣言したときの見出し（引数と結果）：forward の後の本体と比べる。 -/
  head : List A.Param × Option A.TypeExpr × Bool := ([], none, false)   -- 引数、結果、関数か
  /-- 書いたとおりの名前（`name` は小文字）。 -/
  text : String := ""
  /-- 属するユニットの名前（宣言の綴り）。主プログラムでは ""。 -/
  unit : String := ""
  /-- ユニットの interface に見出しがある（`head` がその見出し）。 -/
  iface : Bool := false
  deriving Inhabited

/-- 定数記号の値。集合の定数はその構成子（式）のまま持つ。 -/
inductive ConstVal where
  | val (v : CVal)
  | set (cons : A.Expr)
  deriving Inhabited

/-- 組み込みの手続き・関数。綴り（小文字）は `Builtin.name`。 -/
inductive Builtin where
  | write | writeln | read | readln | inc | dec | ord | chr | succ | pred | low | high | length
  | copy | pos | str | upcase | abs | sqr | odd | sizeof | halt | new | dispose | break_ | continue_
  | exit | sqrt | sin | cos | arctan | exp | ln | trunc | round | int_ | frac | pi
  /-- SysReal（runtime/sysreal.pas）だけが見るもの：実数のビット列と整数の間、定数の実行時エラー。 -/
  | realbits | bitsreal | runerror
  deriving Repr, DecidableEq, Inhabited

namespace Builtin

/-- 小文字の綴り（名前の表のキーで、メッセージにも出る）。 -/
def name : Builtin → String
  | .write => "write" | .writeln => "writeln" | .read => "read" | .readln => "readln"
  | .inc => "inc" | .dec => "dec" | .ord => "ord" | .chr => "chr" | .succ => "succ"
  | .pred => "pred" | .low => "low" | .high => "high" | .length => "length" | .copy => "copy"
  | .pos => "pos" | .str => "str" | .upcase => "upcase" | .abs => "abs" | .sqr => "sqr"
  | .odd => "odd" | .sizeof => "sizeof" | .halt => "halt" | .new => "new" | .dispose => "dispose"
  | .break_ => "break" | .continue_ => "continue" | .exit => "exit" | .sqrt => "sqrt" | .sin => "sin"
  | .cos => "cos" | .arctan => "arctan" | .exp => "exp" | .ln => "ln" | .trunc => "trunc"
  | .round => "round" | .int_ => "int" | .frac => "frac" | .pi => "pi" | .realbits => "realbits"
  | .bitsreal => "bitsreal" | .runerror => "runerror"

/-- どこでも見える組み込み（Python の `BUILTINS`）。 -/
def all : List Builtin :=
  [.write, .writeln, .read, .readln, .inc, .dec, .ord, .chr, .succ, .pred, .low, .high, .length,
   .copy, .pos, .str, .upcase, .abs, .sqr, .odd, .sizeof, .halt, .new, .dispose, .break_,
   .continue_, .exit, .sqrt, .sin, .cos, .arctan, .exp, .ln, .trunc, .round, .int_, .frac, .pi]

/-- SysReal だけが見る組み込み（Python の `REAL_UNIT_BUILTINS`）。 -/
def realUnit : List Builtin := [.realbits, .bitsreal, .runerror]

/-- `all` と `realUnit` に全ての組み込みがある。 -/
theorem mem_all (b : Builtin) : b ∈ all ∨ b ∈ realUnit := by cases b <;> decide

/-- 値を返さない（文としてだけ呼べる）もの。 -/
def isProc : Builtin → Bool
  | .write | .writeln | .read | .readln | .inc | .dec | .str | .halt | .new | .dispose | .break_
  | .continue_ | .exit | .runerror => true
  | _ => false

end Builtin

/-- 名前が指すもの。 -/
inductive Sym where
  | var (v : VId)
  | routine (r : RId)
  | const (name : String) (type : Ty) (value : ConstVal)
  | type_ (name : String) (type : Ty)
  | builtin (b : Builtin)
  /-- `with` で見えるようになった欄：レコードのアドレスは temp にある。 -/
  | withField (withId : Nat) (index : Nat) (offset : Int) (type : Ty)
  /-- `uses` に書いたユニット（`Info.units` の添字）。修飾名 `U.x` の `U`。 -/
  | unit (u : Nat)
  deriving Inhabited

/-- `uses` に書いたユニット：その interface が宣言した名前（Python の `UnitSym`）。 -/
structure UnitSym where
  /-- `unit` の見出しに書いた名前。 -/
  name : String
  names : HashMap String Sym
  /-- 初期化のラベル `U$.init`。 -/
  init : String
  deriving Inhabited

/-- 呼び出しの行き先。`cast` は順序型どうしの型変換 `T(x)`。 -/
inductive CallTarget where
  | routine (r : RId)
  | builtin (b : Builtin)
  | cast
  deriving Inhabited

/-- 解析で分かったこと全部（節の通し番号がキー）。 -/
structure Info where
  tys : TyTab := initialTypes
  vars : Array VarSym := #[]
  rts : Array RoutineSym := #[]
  types : HashMap Nat Ty := {}
  refs : HashMap Nat Sym := {}
  consts : HashMap Nat CVal := {}
  calls : HashMap Nat CallTarget := {}
  setCtx : HashMap Nat Ty := {}
  forVars : HashMap Nat VId := {}
  /-- 修飾名 `U.x` の `Field` の番号 → `x` の名前（Python の `alias`）。名前の節には `Field` と
      同じ番号を使うので、型・定数・呼出しの表は両方に効く。 -/
  alias : HashMap Nat A.Name := {}
  /-- 修飾名の番号 → ユニット `U`（`units` の添字）。 -/
  qual : HashMap Nat Nat := {}
  /-- 1 回のコンパイルで読んだユニット。 -/
  units : Array UnitSym := #[]
  -- ここから下はモジュールごと（`fresh`・`withOwn`）。上の表と記号は全てのモジュールで分け合う
  routines : Array RId := #[]
  main : RId := 0
  globals : Array VId := #[]          -- .bss か .data に置くもの（型つき定数）
  /-- ユニットの名前（宣言の綴り）。主プログラムでは ""。 -/
  unit : String := ""
  /-- `uses` に書いた各ユニットの `U$.init`（書いた順）。 -/
  inits : Array String := #[]
  /-- ユニットの interface の変数と手続き：`.globl` にする。 -/
  exports : Array Sym := #[]
  /-- モジュールが実数を使う：浮動小数点のレジスタを持ち、SysReal を使う（doc/23-real.md）。 -/
  reals : Bool := false
  deriving Inhabited

namespace Info
/-- 同じコンパイルの別のモジュールのための Info：節をキーにした表と記号は分け合い、
    モジュールが定義するものの並びは空から（Python の `Info.share`）。 -/
def fresh (I : Info) : Info :=
  { I with routines := #[], main := 0, globals := #[], unit := "", inits := #[], exports := #[], reals := false }
/-- 分け合う表は `shared` のもの、モジュールのものは `own` のもの。 -/
def withOwn (shared own : Info) : Info :=
  { shared with routines := own.routines, main := own.main, globals := own.globals, unit := own.unit,
                inits := own.inits, exports := own.exports, reals := own.reals }
/-- `U.x` を `x` の名前として読む（Python の `info.alias.get(e, e)`）。 -/
def unalias (I : Info) (e : A.Expr) : A.Expr :=
  match e with
  | .field n .. => match I.alias[n]? with
    | some nm => .name n nm.pos nm
    | none => e
  | _ => e
/-- 変数の記号。 -/
def var (I : Info) (v : VId) : VarSym := I.vars[v]!
/-- 手続きの記号。 -/
def rt (I : Info) (r : RId) : RoutineSym := I.rts[r]!
/-- 値ではなく値のアドレスを持つ引数か。 -/
def isRef (I : Info) (v : VId) : Bool :=
  let s := I.var v
  s.kind == .param && (s.mode == .var || (s.mode == .const && !I.tys.isScalar s.type))
/-- 静的リンクを受け取るか（水準 2 以上）。 -/
def hasLink (I : Info) (r : RId) : Bool := (I.rt r).level ≥ 2
/-- 文字列を返す関数か（結果は呼出し側のバッファ）。 -/
def returnsString (I : Info) (r : RId) : Bool :=
  match (I.rt r).result with
  | some t => I.tys.isString t
  | none => false

/-- 定数の集合式の要素（調べ終えた式）：定数だけの構成子、集合の定数の名前、それらの + - *。
    定数でなければ none。どの集合も 0..255 の外の要素は持たないので、そこだけを見る。 -/
partial def setValue (I : Info) (e : A.Expr) : Option (Array Bool) :=
  match I.unalias e with
  | .setCons _ _ elems =>
    elems.foldlM (init := Array.mkArray 256 false) fun acc (lo, hi) => do
      let a ← I.consts[lo.nid]?
      let b ← match hi with | some h => I.consts[h.nid]? | none => some a
      let mut acc := acc
      for k in [(max a.ord 0).toNat : (min b.ord 255 + 1).toNat] do acc := acc.set! k true
      return acc
  | .name n .. =>
    match I.refs[n]? with
    | some (.const _ _ (.set cons)) => I.setValue cons
    | _ => none
  | .binary _ _ op l r => do
    let f : Bool → Bool → Bool ← match op with
      | .add => some (· || ·) | .sub => some (fun x y => x && !y) | .mul => some (· && ·) | _ => none
    let a ← I.setValue l
    let b ← I.setValue r
    return (a.zip b).map fun (x, y) => f x y
  | _ => none
end Info

/-- 要素の並びを lo..hi の連なりに。 -/
def intRanges (bits : Array Bool) : List (Nat × Nat) :=
  (List.range bits.size).foldl (init := []) (fun acc k =>
    if !bits[k]! then acc
    else match acc with
      | (lo, hi) :: rest => if hi + 1 == k then (lo, k) :: rest else (k, k) :: acc
      | [] => [(k, k)]) |>.reverse

-- ------------------------------------------------------------------ 定数の計算

/-- 64 ビットの 2 の補数に丸める。 -/
def wrap64 (v : Int) : Int :=
  let m : Int := 2 ^ 64
  let r := v % m
  if r ≥ 2 ^ 63 then r - m else r

/-- 64 ビットの符号なしの値（Nat）にする。 -/
def toU64 (v : Int) : Nat := (v % (2 ^ 64 : Int)).toNat

/-- 64 ビットのビット演算。 -/
def bitAnd (a b : Int) : Int := wrap64 (toU64 a &&& toU64 b)
def bitOr (a b : Int) : Int := wrap64 (toU64 a ||| toU64 b)
def bitXor (a b : Int) : Int := wrap64 (toU64 a ^^^ toU64 b)

/-- 定数式の二項演算（Python の `fold`）。0 除算は none（比較と in も none だが、呼ばれない）。 -/
def fold (op : A.BinOp) (a b : Int) : Option Int :=
  match op with
  | .add => some (wrap64 (a + b))
  | .sub => some (wrap64 (a - b))
  | .mul => some (wrap64 (a * b))
  | .div =>
    if b == 0 then none else
    let q : Int := (a.natAbs / b.natAbs : Nat)
    some (wrap64 (if (a < 0) == (b < 0) then q else -q))
  | .mod =>
    if b == 0 then none else
    let r : Int := (a.natAbs % b.natAbs : Nat)
    some (wrap64 (if a ≥ 0 then r else -r))
  | .and => some (bitAnd a b)
  | .or => some (bitOr a b)
  | .xor => some (bitXor a b)
  | .shl => some (wrap64 ((toU64 a <<< (toU64 b % 64)) % 2 ^ 64))
  | .shr => some (wrap64 (toU64 a >>> (toU64 b % 64)))
  | .eq | .ne | .lt | .le | .gt | .ge | .in_ => none     -- 呼ぶ側が比較を先に扱う
  | .rdiv => none                                          -- 実数の割り算は呼ぶ側が扱う

/-- Int(x)、Trunc(x)、Round(x) は `Real` に（Python の `real_int`・`real_trunc`・`real_round`）。 -/
def realInt := Real.int

/-- 型 `t` の値が実数か、実数を持つか（モジュールは SysReal を使う）。レコード型は DAG で、
    `W1 = record a, b: W0 end` は W0 を二度指すので、40 段では道が 2^40 本ある。型ごとに一度だけ
    調べる（答えを表に覚える）。 -/
partial def hasRealIn (ts : TyTab) (t : Ty) : StateM (HashMap Ty Bool) Bool := do
  if let some b := (← get)[t]? then return b
  let b ← match ts.get t with
    | .real => pure true
    | .array _ el _ => hasRealIn ts el
    | .record fs .. => fs.anyM fun (_, _, ft) => hasRealIn ts ft
    | _ => pure false
  modify (·.insert t b)
  return b

/-- 型 `t` の値が実数か、実数を持つか（`hasRealIn` を空の表から）。 -/
def hasReal (ts : TyTab) (t : Ty) : Bool := (hasRealIn ts t).run' {}

/-- 実数を整数にするには、どうするかを言う。 -/
def truncHint (ts : TyTab) (dst src : Ty) : String :=
  if ts.isReal src && ts.isOrdinal dst then ": use Trunc or Round" else ""

-- ------------------------------------------------------------------ 検査器

/-- 有効範囲：名前の表の並び（先頭が最も内側）。 -/
abbrev Scope := List (HashMap String Sym)

/-- 意味解析の状態：分かったこと、集めた誤り、いまの手続き・ループの深さ・有効範囲。 -/
structure CState where
  info : Info := {}
  errors : Array Diag := #[]
  routine : Option RId := none
  loops : Nat := 0
  scope : Scope := []
  pending : Array (Ty × String × Pos) := #[]    -- 行き先が未解決のポインタ型
  withRecords : HashMap Nat (List A.Expr) := {} -- with の番号 → その記録（constRoot が辿る）

/-- 意味解析のモナド。誤りは投げずに `CState.errors` に集める。 -/
abbrev CheckM := StateM CState

namespace Checker
open A

private def tys : CheckM TyTab := return (← get).info.tys
private def newTy (d : TyD) : CheckM Ty := modifyGet fun st =>
  (st.info.tys.size, { st with info := { st.info with tys := st.info.tys.push d } })
private def setTy (t : Ty) (d : TyD) : CheckM Unit :=
  modify fun st => { st with info := { st.info with tys := st.info.tys.set! t d } }

private def getVar (v : VId) : CheckM VarSym := return (← get).info.var v
private def modVar (v : VId) (f : VarSym → VarSym) : CheckM Unit :=
  modify fun st => { st with info := { st.info with vars := st.info.vars.modify v f } }
private def newVar (s : VarSym) : CheckM VId := modifyGet fun st =>
  (st.info.vars.size, { st with info := { st.info with vars := st.info.vars.push s } })
private def getR (r : RId) : CheckM RoutineSym := return (← get).info.rt r
private def modR (r : RId) (f : RoutineSym → RoutineSym) : CheckM Unit :=
  modify fun st => { st with info := { st.info with rts := st.info.rts.modify r f } }
private def newR (s : RoutineSym) : CheckM RId := modifyGet fun st =>
  (st.info.rts.size, { st with info := { st.info with rts := st.info.rts.push s } })
private def modInfo (f : Info → Info) : CheckM Unit := modify fun st => { st with info := f st.info }

private def isRef (v : VId) : CheckM Bool := return (← get).info.isRef v

private def err (pos : Pos) (msg : String) : CheckM Ty := do
  modify fun st => { st with errors := st.errors.push ⟨pos, msg⟩ }
  return ERROR

private def err_ (pos : Pos) (msg : String) : CheckM Unit := discard <| err pos msg

private def constOf (e : Expr) : CheckM (Option CVal) := return (← get).info.consts[e.nid]?
private def setConst (e : Expr) (v : CVal) : CheckM Unit :=
  modInfo fun I => { I with consts := I.consts.insert e.nid v }
private def usesReals : CheckM Unit := modInfo fun I => { I with reals := true }
private def typeOf? (e : Expr) : CheckM (Option Ty) := return (← get).info.types[e.nid]?
private def refOf? (e : Expr) : CheckM (Option Sym) := return (← get).info.refs[e.nid]?
private def setRef (e : Expr) (s : Sym) : CheckM Unit := modInfo fun I => { I with refs := I.refs.insert e.nid s }
private def setCall (e : Expr) (c : CallTarget) : CheckM Unit :=
  modInfo fun I => { I with calls := I.calls.insert e.nid c }

private def lookup (name : String) : CheckM (Option Sym) := do
  return (← get).scope.findSome? (·[name]?)

private def pushScope : CheckM Unit := modify fun st => { st with scope := {} :: st.scope }

private def headHas (name : String) : CheckM (Option Sym) := do
  match (← get).scope with
  | h :: _ => return h[name]?
  | [] => return none

private def setHead (name : String) (s : Sym) : CheckM Unit :=
  modify fun st => match st.scope with
    | h :: rest => { st with scope := h.insert name s :: rest }
    | [] => { st with scope := [HashMap.empty.insert name s] }

private def declare (name : Name) (sym : Sym) : CheckM Unit := do
  if let some prev ← headHas name.id then
    -- 手続きが続けてよいのは自分の見出し（forward）だけ：本体のあるものには続けない
    let ok ← match sym, prev with
      | .routine _, .routine pr => do pure !(← getR pr).defined
      | _, _ => pure false
    unless ok do
      err_ name.pos s!"'{name.text}' is already declared in this scope"
  else if let some r := (← get).routine then
    -- 関数の有効範囲では、関数の名前は結果（Turbo Pascal と同じ）
    let R ← getR r
    if R.result.isSome && name.id == R.name then
      err_ name.pos s!"'{name.text}' is already declared in this scope"
  setHead name.id sym

/-- 一番外の有効範囲：組み込みの型・定数・手続き。 -/
private def topScope : HashMap String Sym := Id.run do
  let mut m : HashMap String Sym := {}
  for (n, t) in [("integer", INTEGER), ("longint", INTEGER), ("byte", BYTE), ("char", CHAR),
                 ("boolean", BOOLEAN), ("real", REAL), ("double", REAL), ("string", STRING)] do
    m := m.insert n (.type_ n t)
  m := m.insert "false" (.const "false" BOOLEAN (.val (.int 0)))
  m := m.insert "true" (.const "true" BOOLEAN (.val (.int 1)))
  m := m.insert "maxint" (.const "maxint" INTEGER (.val (.int INT_MAX)))
  m := m.insert "maxlongint" (.const "maxlongint" INTEGER (.val (.int INT_MAX)))
  for b in Builtin.all do
    m := m.insert b.name (.builtin b)
  return m

/-- 変数を使う：別の手続きからなら逃避する。 -/
private def touch (v : VId) : CheckM Unit := do
  let s ← getVar v
  if let some r := (← get).routine then
    if let some o := s.owner then
      if o != r && s.kind != .typedConst then modVar v fun s => { s with escapes := true }

private def isStringish (ts : TyTab) (t : Ty) : Bool :=
  ts.isString t || ts.isChar t || (ts.isSubrange t && ts.isChar (ts.baseOf t))

/-- 集合 a と b を + - * や比較で合わせられるか。要素の親の型が同じでなければならない
    （Char の集合と 0..63 の集合は合わせられない）。 -/
private def sameSetFamily (ts : TyTab) (a b : Ty) : Bool :=
  let x := ts.setBase a
  let y := ts.setBase b
  ts.isError x || ts.isError y || ts.sameOrdinalFamily x y

/-- var 引数は引数の型と同じでなければならない。文字列の変数は引数の型より短くなければよい
    （呼ばれた側はその長さまで書く）。 -/
private def sameForVar (ts : TyTab) (p a : Ty) : Bool :=
  if p == a || ts.isError a then true
  else if ts.isString p && ts.isString a then ts.maxlen a ≥ ts.maxlen p
  else ts.isOrdinal p && ts.isOrdinal a && ts.sameOrdinalFamily p a
    && ts.bounds p == ts.bounds a && ts.sizeOf p == ts.sizeOf a

/-- 番号 `n` の `Field` が修飾名 `U.x` なら、その `x` の名前の節（`Info.unalias`）。 -/
private def aliasOf? (n : Nat) : CheckM (Option Expr) := do
  return (← get).info.alias[n]?.map fun nm => .name n nm.pos nm

/-- 名前の節が変数（か with の欄）を指すか。 -/
private def nameIsVar (e : Expr) : CheckM Bool := do
  match ← refOf? e with
  | some (.var _) | some (.withField ..) => return true
  | _ => return false

private def isDesignator (e : Expr) : CheckM Bool := do
  match e with
  | .name .. => nameIsVar e
  | .field n _ b .. =>
    match ← aliasOf? n with
    | some a => nameIsVar a
    | none => isDesignator b
  | .index _ _ b _ _ => isDesignator b
  | .deref .. => return true
  | _ => return false

/-- 名前の節が const 引数を指すなら、その名前。 -/
private def constParam? (e : Expr) (nm : Name) : CheckM (Option Name) := do
  if let some (.var v) ← refOf? e then
    let s ← getVar v
    if s.kind == .param && s.mode == .const then return some nm
  return none

/-- 指示子が含まれる const 引数（cs[1]、cr.f、`with cr do` の欄の名前）と、誤りを報告する位置。
ポインタの先（cp^.f）なら引数は変わらない。`via` は通った with の欄の名前の位置。 -/
private partial def constRootAt (via : Option Pos) (e : Expr) : CheckM (Option (String × Pos)) := do
  let found (o : Option Name) : Option (String × Pos) := o.map fun c => (c.text, via.getD c.pos)
  match e with
  | .name _ _ nm =>
    match ← refOf? e with
    | some (.withField w k _ _) =>
      match (← get).withRecords[w]? >>= (·[k]?) with
      | some r => constRootAt (some (via.getD nm.pos)) r
      | none => return none
    | _ => return found (← constParam? e nm)
  | .field n _ b .. =>
    match ← aliasOf? n with
    | some a@(.name _ _ nm) => return found (← constParam? a nm)
    | _ => constRootAt via b
  | .index _ _ b _ _ => constRootAt via b
  | _ => return none

private def constRoot (e : Expr) : CheckM (Option (String × Pos)) := constRootAt none e

/-- e を変える（Inc、Read、var 引数など）：const 引数ではいけない。 -/
private def noConst (e : Expr) : CheckM Unit := do
  if let some (text, pos) ← constRoot e then
    err_ pos s!"cannot modify the const parameter '{text}'"

/-- 名前の節の変数のアドレスが要る。 -/
private def nameAddressTaken (e : Expr) : CheckM Unit := do
  if let some (.var v) ← refOf? e then
    unless ← isRef v do modVar v fun s => { s with escapes := true }

/-- 指示子の根の変数のアドレスが要る。 -/
private def addressTaken (e : Expr) : CheckM Unit := do
  match e with
  | .name .. => nameAddressTaken e
  | .field n _ b .. =>
    match ← aliasOf? n with
    | some a => nameAddressTaken a
    | none =>
      if let some bt ← typeOf? b then
        if (← tys).isPointer bt then return
      addressTaken b
  | .index _ _ b _ _ =>
    if let some bt ← typeOf? b then
      if (← tys).isPointer bt then return
    addressTaken b
  | _ => pure ()

private def inside (r : RId) : CheckM Bool := do
  let mut x := (← get).routine
  let I := (← get).info
  for _ in [0:I.rts.size + 1] do
    match x with
    | some y => if y == r then return true else x := (I.rt y).parent
    | none => return false
  return false

-- ------------------------------------------------------------------ 修飾名

/-- `U.x` の `U` がその場所でユニットを指す（ほかの名前に隠されていない）なら、`x` の名前として読む
    （Python の `unalias`）。名前の節は `Field` と同じ番号で作り、`alias` と `qual` に覚える。 -/
private def unalias (e : Expr) : CheckM Expr := do
  let .field n _ (.name _ bp bn) f ft := e | return e
  if let some nm := (← get).info.alias[n]? then return .name n nm.pos nm
  let some (.unit u) ← lookup bn.id | return e
  let nm : Name := ⟨bp, f, s!"{bn.text}.{ft}"⟩
  modInfo fun I => { I with alias := I.alias.insert n nm, qual := I.qual.insert n u }
  return .name n bp nm

/-- 名前を引く：修飾名ならそのユニットの interface で、ほかは有効範囲で（Python の `lookup_name`）。 -/
private def lookupName (e : Expr) (nm : Name) : CheckM (Option Sym) := do
  let I := (← get).info
  match I.qual[e.nid]? with
  | some u => return I.units[u]!.names[nm.id]?
  | none => lookup nm.id

/-- 型の名前（修飾名 `U.T` も）を引く（Python の `lookup_in`）。 -/
private def lookupIn (unit : Option String) (name : String) : CheckM (Option Sym) := do
  match unit with
  | none => lookup name
  | some u =>
    match ← lookup u with
    | some (.unit i) => return (← get).info.units[i]!.names[name]?
    | _ => return none

/-- 式が型の名前ならその型（`U.T` も）。 -/
private def typeSymOf (a : Expr) : CheckM (Option Ty) := do
  let a ← unalias a
  match a with
  | .name _ _ nm =>
    match ← lookupName a nm with
    | some (.type_ _ t) => return some t
    | _ => return none
  | _ => return none

/-- 実数の定数式の値：無限大（と NaN）は誤り（大きすぎる字句と同じ）。 -/
private def realConst (e : Expr) (p : Pos) (v : Int) : CheckM Unit := do
  if !Real.isFinite v then err_ p "real constant out of range"
  else setConst e (.real v)

-- ------------------------------------------------------------------ 式

mutual

private partial def expr (e : Expr) (want : Option Ty := none) (stmt : Bool := false) : CheckM Ty := do
  let t ← expr_ (← unalias e) want stmt
  if (← tys).isReal t then usesReals
  modInfo fun I => { I with types := I.types.insert e.nid t }
  return t

private partial def expr_ (e : Expr) (want : Option Ty) (stmt : Bool) : CheckM Ty := do
  match e with
  | .initList _ p _ => err p "a parenthesised list is only the value of a typed constant"
  | .intLit _ p v =>
    if v > INT_MAX then return ← err p "integer constant out of range"
    setConst e (.int v)
    return INTEGER
  | .realLit _ _ v =>
    setConst e (.real v)
    return REAL
  | .strLit _ _ s =>
    setConst e (.str s)
    if s.length == 1 then return CHAR
    newTy (.string (max s.length 1))
  | .nilLit .. => return NIL
  | .name _ _ nm => name e nm stmt
  | .field _ p b f ftext =>
    let bt ← expr b
    let ts ← tys
    if ts.isError bt then return bt
    if !ts.isRecord bt then return ← err p s!"'{ts.showTy bt}' has no fields"
    match ts.field? bt f with
    | some (_, ft) => return ft
    | none => err p s!"no field '{ftext}'"
  | .index _ p b ix _ =>
    let bt ← expr b
    let it ← expr ix
    let ts ← tys
    if ts.isError bt then return bt
    if ts.isString bt then
      let bi := ts.baseOf it
      if !(ts.isInt bi || ts.isError bi) then err_ ix.pos "string index must be an integer"
      else if let some (.int v) ← constOf ix then
        unless 0 ≤ v && v ≤ ts.maxlen bt do err_ ix.pos "constant index out of range"
      return CHAR
    if !ts.isArray bt then return ← err p s!"'{ts.showTy bt}' cannot be indexed"
    let index := ts.arrayIndex bt
    unless ts.assignable index it do
      err_ ix.pos s!"index of type {ts.showTy it} for {ts.showTy index}"
    if let some v ← constOf ix then
      if ts.isOrdinal it then
        let (lo, hi) := ts.bounds index
        unless lo ≤ v.ord && v.ord ≤ hi do err_ ix.pos "constant index out of range"
    return ts.arrayElem bt
  | .deref _ p b _ =>
    let bt ← expr b
    let ts ← tys
    if ts.isError bt then return bt
    match ts.pointerTarget bt with
    | some t => if ts.isPointer bt then return t else err p s!"'{ts.showTy bt}' is not a pointer"
    | none => err p s!"'{ts.showTy bt}' is not a pointer"
  | .call _ p fn args _ => call e p fn args stmt
  | .unary _ p op x =>
    let xt ← expr x want
    let xv ← constOf x
    let ts ← tys
    if ts.isError xt then return xt
    let b := ts.baseOf xt
    match op with
    | .not =>
      if ts.isBool b then
        if let some v := xv then setConst e (.int (1 - v.ord))
        return BOOLEAN
      if ts.isInt b then
        if let some (.int v) := xv then setConst e (.int (-v - 1))
        return INTEGER
      err p s!"'not' on {ts.showTy xt}"
    | .neg | .pos =>
      if ts.isReal xt then
        if let some x := xv.bind CVal.toReal? then setConst e (.real (if op == .neg then Real.neg x else x))
        return REAL
      if !ts.isInt b then return ← err p s!"'{op.spelling}' on {ts.showTy xt}"
      if let some (.int v) := xv then setConst e (.int (wrap64 (if op == .neg then -v else v)))
      return INTEGER
  | .binary _ p op l r => binary e p op l r want
  | .setCons _ _ elems =>
    let mut base : Option Ty := none
    let mut mixed := false
    for (lo, hi) in elems do
      for x in [some lo, hi] do
        let some x := x | continue
        let xt ← expr x
        let ts ← tys
        if !ts.isOrdinal xt && !ts.isError xt then
          err_ x.pos "set elements must be ordinal"
        else if base.isNone || base.any ts.isError then
          base := some (ts.baseOf xt)
        else if !ts.sameOrdinalFamily base.get! xt then
          err_ x.pos "set elements of different types"
          mixed := true
    let ts ← tys
    let st ← match want with
      -- 型のない [] （[] = [k] の反対側）は何も求めない：小さい集合では k = 255 が落ちる。
      -- 求められたのと違う要素の集合は自分の型のまま（['a'] は set of 0..63 にならない）で、
      -- 置かれた所が食い違いを知らせる（要素の食い違いを知らせた後は求めどおり）
      | some w =>
        let fits := mixed || match base with
          | some b => ts.isError b || ts.sameOrdinalFamily b (ts.setBase w)
          | none => true
        if ts.isSet w && !ts.isError (ts.setBase w) && fits then pure w else mkSet base
      | none => mkSet base
    modInfo fun I => { I with setCtx := I.setCtx.insert e.nid st }
    let ts ← tys
    let sb := ts.setBase st
    if !ts.isError sb then
      -- 定数の要素は集合の範囲に入っていること（変数の要素は範囲の外なら落ちる）
      let (slo, shi) := ts.bounds sb
      for (lo, hi) in elems do
        for x in [some lo, hi] do
          let some x := x | continue
          let some v ← constOf x | continue
          let some xt ← typeOf? x | continue
          if ts.isOrdinal xt && ts.sameOrdinalFamily xt sb && !(slo ≤ v.ord && v.ord ≤ shi) then
            let msg := "constant set element out of range"
            -- 構成子は二度調べることがある
            unless (← get).errors.contains ⟨x.pos, msg⟩ do err_ x.pos msg
    return st
  | .addrOf _ p x =>
    let xt ← expr x
    if !(← isDesignator x) then return ← err p "'@' needs a variable"
    addressTaken x
    newTy (.pointer (some xt) "")
where
  mkSet (base : Option Ty) : CheckM Ty := do
    let ts ← tys
    match base with
    | some b =>
      if ts.isError b || ts.isEnum b || ts.isBool b then newTy (.set b "")
      else
        let sr ← newTy (.subrange b 0 255 "")
        newTy (.set sr "")
    | none => newTy (.set ERROR "")

private partial def binary (e : Expr) (p : Pos) (op : BinOp) (left right : Expr) (want : Option Ty) : CheckM Ty := do
  let mut lt ← expr left (if op.isSetArith then want else none)
  let rt ← if op == .in_ then expr right
    else do
      let ts ← tys
      let rt ← expr right (if ts.isSet lt then some lt else none)
      if (← tys).isSet rt then
        if let .setCons .. := left then
          lt ← expr left (some rt)
      pure rt
  let lv ← constOf left
  let rv ← constOf right
  let ts ← tys
  if ts.isError lt || ts.isError rt then return ERROR
  let lb := ts.baseOf lt
  let rb := ts.baseOf rt
  let sh := ts.showTy
  if op == .in_ then
    if !ts.isSet rt then return ← err p "'in' needs a set on the right"
    let sb := ts.setBase rt
    if !ts.sameOrdinalFamily lt sb && !ts.isError sb then
      return ← err p s!"{sh lt} is not an element type of {sh rt}"
    return BOOLEAN
  if op.isRel && (ts.isReal lt || ts.isReal rt) then
    if !(ts.isNumeric lt && ts.isNumeric rt) then return ← err p s!"cannot compare {sh lt} with {sh rt}"
    if let (some x, some y) := (lv.bind CVal.toReal?, rv.bind CVal.toReal?) then
      let r := match op with
        | .eq => Real.eq x y | .ne => !Real.eq x y | .lt => Real.lt x y | .le => Real.le x y
        | .gt => Real.lt y x | _ => Real.le y x
      setConst e (.int (if r then 1 else 0))
    return BOOLEAN
  if op.isRel then
    if ts.isOrdinal lt && ts.isOrdinal rt then
      if !ts.sameOrdinalFamily lt rt then return ← err p s!"cannot compare {sh lt} with {sh rt}"
      if let (some a, some b) := (lv, rv) then
        let (a, b) := (a.ord, b.ord)
        let r := match op with
          | .eq => a == b | .ne => a != b | .lt => a < b | .le => a ≤ b | .gt => a > b | _ => a ≥ b
        setConst e (.int (if r then 1 else 0))
      return BOOLEAN
    if isStringish ts lt && isStringish ts rt then return BOOLEAN
    if (ts.isPointer lt || ts.isNil lt) && (ts.isPointer rt || ts.isNil rt) && (op == .eq || op == .ne) then
      return BOOLEAN
    if ts.isSet lt && ts.isSet rt && [.eq, .ne, .le, .ge].contains op && sameSetFamily ts lt rt then
      return BOOLEAN
    return ← err p s!"cannot compare {sh lt} with {sh rt}"
  if op.isLogic && ts.isBool lb && ts.isBool rb then
    if let (some a, some b) := (lv, rv) then
      if let some v := fold op a.ord b.ord then setConst e (.int v)
    return BOOLEAN
  if op == .add && isStringish ts lt && isStringish ts rt then
    if let (some (.str a), some (.str b)) := (lv, rv) then
      if a.length + b.length > 255 then err_ p "string constant longer than 255 characters"
      setConst e (.str ((a ++ b).take 255))
    return STRING
  if ts.isSet lt && ts.isSet rt && op.isSetArith && sameSetFamily ts lt rt then
    -- どちらかがメモリの集合なら結果もメモリの集合：要素を落とさない
    return if ts.isSmallSet lt && !ts.isSmallSet rt then rt else lt
  if [.add, .sub, .mul, .rdiv].contains op && ts.isNumeric lt && ts.isNumeric rt &&
      (op == .rdiv || ts.isReal lt || ts.isReal rt) then
    -- 実数の演算：整数のオペランドは先に変換し、/ はいつも実数
    if let (some x, some y) := (lv.bind CVal.toReal?, rv.bind CVal.toReal?) then
      if op == .rdiv && Real.eq y 0 then return ← err p "division by zero in a constant expression"
      realConst e p (match op with
        | .add => Real.add x y | .sub => Real.sub x y | .mul => Real.mul x y | _ => Real.div x y)
    return REAL
  if (op == .div || op == .mod) && (ts.isReal lt || ts.isReal rt) then
    return ← err p s!"'{op.spelling}' is integer division; '/' divides reals"
  if ts.isInt lb && ts.isInt rb && !op.isRel && op != .in_ && op != .rdiv then
    if let (some (.int a), some (.int b)) := (lv, rv) then
      match fold op a b with
      | none => return ← err p "division by zero in a constant expression"
      | some v => setConst e (.int v)
    return INTEGER
  err p s!"operator '{op.spelling}' on {sh lt} and {sh rt}"

private partial def name (e : Expr) (nm : Name) (stmt : Bool) : CheckM Ty := do
  let some sym ← lookupName e nm | err nm.pos s!"'{nm.text}' is not declared"
  setRef e sym
  match sym with
  | .unit _ => err nm.pos s!"unit '{nm.text}' used as a value"
  | .var v => touch v; return (← getVar v).type
  | .const _ t v =>
    if let .val c := v then setConst e c
    return t
  | .withField _ _ _ t => return t
  | .type_ .. => err nm.pos s!"type '{nm.text}' used as a value"
  | .routine r =>
    setCall e (.routine r)
    checkArgs e r [] stmt
  | .builtin b =>
    setCall e (.builtin b)
    builtin e b [] stmt

private partial def call (e : Expr) (p : Pos) (fn : Expr) (args : List Arg) (stmt : Bool) : CheckM Ty := do
  let fn ← unalias fn
  let .name _ _ nm := fn | err p "only a routine can be called"
  let some sym ← lookupName fn nm | err p s!"'{nm.text}' is not declared"
  setRef fn sym
  match sym with
  | .routine r =>
    setCall e (.routine r)
    checkArgs e r args stmt
  | .builtin b =>
    setCall e (.builtin b)
    builtin e b args stmt
  | .type_ _ t =>
    if let [a] := args then
      -- 順序型どうしの型変換。例：Char(65)、Color(2)
      let aty ← expr a.expr
      let ts ← tys
      if ts.isOrdinal t && (ts.isOrdinal aty || ts.isError aty) then
        -- 1 バイトの型は下位バイトを取る（Chr と同じ）
        if let some v ← constOf a.expr then
          setConst e (.int (if ts.sizeOf t == 1 then bitAnd v.ord 255 else v.ord))
        setCall e .cast
        return t
    err p s!"'{nm.text}' is not a routine"
  | _ => err p s!"'{nm.text}' is not a routine"

private partial def checkArgs (e : Expr) (r : RId) (args : List Arg) (stmt : Bool) : CheckM Ty := do
  let R ← getR r
  if R.result.isNone && !stmt then return ← err e.pos s!"procedure '{R.text}' used as a value"
  if args.length != R.params.size then
    err_ e.pos s!"'{R.text}' takes {R.params.size} arguments, {args.length} given"
  for (a, pv) in args.zip R.params.toList do
    let P ← getVar pv
    if a.width.isSome then err_ a.pos "a width is allowed only in Write and Str"
    let aty ← expr a.expr (some P.type)
    let ts ← tys
    if P.mode == .var then
      if !(← isDesignator a.expr) then
        err_ a.pos "a var argument must be a variable"
      else if !sameForVar ts P.type aty then
        err_ a.pos s!"var argument of type {ts.showTy aty} for {ts.showTy P.type}"
      else
        noConst a.expr
      addressTaken a.expr
    else if !ts.assignable P.type aty then
      err_ a.pos s!"argument of type {ts.showTy aty} for {ts.showTy P.type}{truncHint ts P.type aty}"
    else if P.mode == .const && !ts.isScalar P.type && (← isDesignator a.expr) then
      addressTaken a.expr
  return R.result.getD ERROR

private partial def builtin (e : Expr) (b : Builtin) (args : List Arg) (stmt : Bool) : CheckM Ty := do
  let name := b.name
  let arity (lo hi : Nat) : CheckM Bool := do
    if !(lo ≤ args.length && args.length ≤ hi) then
      err_ e.pos (if lo != hi then s!"{name} takes {lo}..{hi} arguments" else s!"{name} takes {lo} argument(s)")
      return false
    return true
  /- 整数の式であること（Inc の歩幅、Write の幅、Copy の位置と長さ）。 -/
  let intArg (x : Expr) (pos : Pos) (msg : String) : CheckM Unit := do
    let t ← expr x
    let ts ← tys
    let bt := ts.baseOf t
    unless ts.isInt bt || ts.isError bt do err_ pos msg
  /- Write と Str の `x:w` と `x:w:d`：整数。`:d` は実数だけ（Python の `format_args`）。 -/
  let formatArgs (a : Arg) (t : Ty) : CheckM Unit := do
    if let some w := a.width then intArg w w.pos "width must be an integer"
    if let some d := a.decimals then intArg d d.pos "decimals must be an integer"
    if let some d := a.decimals then
      let ts ← tys
      unless ts.isReal t || ts.isError t do err_ d.pos "decimals are allowed only for a real"
  if b.isProc && !stmt then return ← err e.pos s!"'{name}' is a procedure"
  if !b.isProc && stmt then err_ e.pos s!"'{name}' is a function; its value is unused"
  -- 幅を書けるのは Write と Str だけ（Python の `no_width`、ほかの全ての組み込みで先に見る）
  unless b matches .write | .writeln | .str do
    for a in args do
      if a.width.isSome then err_ a.pos "a width is allowed only in Write and Str"
  /- 引数 1 つ目が値の組み込み（Ord、Chr、…、Copy、Pos）の共通の前半：引数の数（`hi` まで）、
     1 つ目の型と定数値。型が誤りならそこで止める。`k` は型、定数値、型の表、基底の型を受け取る。 -/
  let unary (hi : Nat) (k : Ty → Option CVal → TyTab → Ty → CheckM Ty) : CheckM Ty := do
    if !(← arity 1 hi) then return ERROR
    let a0 := args[0]!
    let t ← expr a0.expr
    let v ← constOf a0.expr
    let ts ← tys
    if ts.isError t then return t
    k t v ts (ts.baseOf t)
  match b with
  | .write | .writeln =>
    for a in args do
      let t ← expr a.expr
      let ts ← tys
      if !(ts.isOrdinal t && !ts.isEnum (ts.baseOf t)) && !isStringish ts t && !ts.isError t && !ts.isReal t then
        err_ a.pos s!"cannot write a {ts.showTy t}"
      formatArgs a t
    return ERROR
  | .read | .readln =>
    for a in args do
      let t ← expr a.expr
      let ts ← tys
      let bt := ts.baseOf t
      if !(← isDesignator a.expr) then
        err_ a.pos "Read needs variables"
      else if !(ts.isInt bt || ts.isChar bt || ts.isError bt) && !ts.isString t then
        err_ a.pos s!"cannot read a {ts.showTy t}"
      else
        noConst a.expr
      addressTaken a.expr
    return ERROR
  | .break_ | .continue_ =>
    discard <| arity 0 0
    if (← get).loops == 0 then err_ e.pos s!"{name} outside a loop"
    return ERROR
  | .exit =>
    discard <| arity 0 0
    return ERROR
  | .runerror =>
    if ← arity 1 1 then
      discard <| expr args[0]!.expr
      let c ← constOf args[0]!.expr
      unless [106, 200, 201, 203, 204, 207].any (fun k => c == some (.int k)) do
        err_ args[0]!.pos "RunError needs the constant code of a run-time error"
    return ERROR
  | .realbits | .bitsreal =>
    if ← arity 1 1 then
      let aty ← expr args[0]!.expr
      let ts ← tys
      let ab := ts.baseOf aty
      unless (if b == .realbits then ts.isReal ab || ts.isInt ab else ts.isInt ab) do
        err_ args[0]!.pos s!"{name} of {ts.showTy aty}"
    usesReals
    return if b == .realbits then INTEGER else REAL
  | .pi =>
    discard <| arity 0 0
    setConst e (.real Real.pi)
    return REAL
  | .inc | .dec =>
    if ← arity 1 2 then
      let a0 := args[0]!
      let t ← expr a0.expr
      let ts ← tys
      if !(← isDesignator a0.expr) || (!ts.isOrdinal t && !ts.isError t) then
        err_ a0.pos s!"{name} needs an ordinal variable"
      else
        noConst a0.expr
      if let [_, step] := args then intArg step.expr step.pos "the step must be an integer"
    return ERROR
  | .halt =>
    if (← arity 0 1) && !args.isEmpty then
      let t ← expr args[0]!.expr
      let ts ← tys
      -- 実数なら終了コードはそのビット列の下位 1 バイトになってしまう
      if ts.isReal t then
        err_ args[0]!.pos s!"argument of type {ts.showTy t} for {ts.showTy INTEGER}{truncHint ts INTEGER t}"
    return ERROR
  | .new | .dispose =>
    if ← arity 1 1 then
      let t ← expr args[0]!.expr
      let ts ← tys
      if !(ts.isPointer t || ts.isError t) || !(← isDesignator args[0]!.expr) then
        err_ args[0]!.pos s!"{name} needs a pointer variable"
      else if b == .new then
        noConst args[0]!.expr
    return ERROR
  | .str =>
    if ← arity 2 2 then
      let t ← expr args[0]!.expr
      let ts ← tys
      let bt := ts.baseOf t
      unless ts.isInt bt || ts.isError bt || ts.isReal bt do
        err_ args[0]!.pos "Str converts an integer or a real"
      formatArgs args[0]! t
      if args[1]!.width.isSome then err_ args[1]!.pos "a width is allowed only in Write and Str"
      let st ← expr args[1]!.expr
      let ts ← tys
      if !(ts.isString st || ts.isError st) || !(← isDesignator args[1]!.expr) then
        err_ args[1]!.pos "Str needs a string variable"
      else
        noConst args[1]!.expr
      addressTaken args[1]!.expr
    return ERROR
  | .sizeof =>
    if ← arity 1 1 then
      let t ← typeOrExpr args[0]!.expr        -- string[n] は新しい型を作るので、表はその後で読む
      setConst e (.int ((← tys).sizeOf t))
    return INTEGER
  | .low | .high =>
    unless ← arity 1 1 do return ERROR
    let t0 ← typeOrExpr args[0]!.expr
    let ts ← tys
    let t := if ts.isArray t0 then ts.arrayIndex t0 else t0
    if ts.isString t then
      setConst e (.int (if b == .low then 0 else ts.maxlen t))
      return INTEGER
    if ts.isError t then return ERROR         -- 誤りはもう報告した
    if !ts.isOrdinal t then return ← err e.pos s!"{name} of {ts.showTy t}"
    let (lo, hi) := ts.bounds t
    setConst e (.int (if b == .low then lo else hi))
    return t
  | .ord => unary 1 fun t v ts _ => do
    if !ts.isOrdinal t then return ← err e.pos "Ord needs an ordinal"
    if let some v := v then setConst e (.int v.ord)
    return INTEGER
  | .chr => unary 1 fun _ v ts bt => do
    if !ts.isInt bt then return ← err e.pos "Chr needs an integer"
    if let some (.int v) := v then setConst e (.str (String.singleton (Char.ofNat (toU64 v % 256))))
    return CHAR
  | .succ | .pred => unary 1 fun t v ts bt => do
    if !ts.isOrdinal t then return ← err e.pos s!"{name} needs an ordinal"
    if let some v := v then
      let nv := v.ord + (if b == .succ then 1 else -1)
      setConst e (if ts.isChar bt && 0 ≤ nv && nv ≤ 255 then .str (String.singleton (Char.ofNat nv.toNat)) else .int nv)
    return t
  | .abs | .sqr => unary 1 fun t v ts bt => do
    if ts.isReal t then
      if let some (.real x) := v then realConst e e.pos (if b == .abs then Real.abs x else Real.mul x x)
      return REAL
    if !ts.isInt bt then return ← err e.pos s!"{name} needs an integer"
    if let some (.int v) := v then setConst e (.int (wrap64 (if b == .abs then v.natAbs else v * v)))
    return INTEGER
  | .sqrt | .sin | .cos | .arctan | .exp | .ln | .trunc | .round | .int_ | .frac => unary 1 fun t v ts _ => do
    if !ts.isNumeric t then return ← err e.pos s!"{name} needs a real"
    usesReals                                  -- 整数の引数は実数に変換する
    let x := v.bind CVal.toReal?
    if b == .trunc || b == .round then
      if let some x := x then
        match (if b == .round then Real.round x else Real.trunc x) with
        | none => return ← err e.pos "integer constant out of range"
        | some n => setConst e (.int n)
      return INTEGER
    if let some x := x then
      if b == .int_ then realConst e e.pos (Real.int x)
      else if b == .frac then realConst e e.pos (Real.sub x (Real.int x))
    return REAL
  | .odd => unary 1 fun _ v ts bt => do
    if !ts.isInt bt then return ← err e.pos "Odd needs an integer"
    if let some (.int v) := v then setConst e (.int (bitAnd v 1))
    return BOOLEAN
  | .upcase => unary 1 fun _ v ts bt => do
    if !ts.isChar bt then return ← err e.pos "UpCase needs a Char"
    if let some (.str s) := v then
      setConst e (.str (if "a" ≤ s && s ≤ "z" then s.toUpper else s))
    return CHAR
  | .length => unary 1 fun t v ts _ => do
    if !isStringish ts t then return ← err e.pos "Length needs a string"
    if let some (.str s) := v then setConst e (.int s.length)
    return INTEGER
  | .copy => unary 3 fun t _ ts _ => do
    if args.length != 3 then return ← err e.pos "Copy takes 3 arguments"
    if !isStringish ts t then err_ e.pos "Copy needs a string"
    for a in args.drop 1 do intArg a.expr a.pos "Copy's position and count are integers"
    return STRING
  | .pos => unary 2 fun t _ _ _ => do
    if args.length != 2 then return ← err e.pos "Pos takes 2 arguments"
    let st ← expr args[1]!.expr
    let ts ← tys
    if !isStringish ts t || !isStringish ts st then err_ e.pos "Pos needs strings"
    return INTEGER

/-- SizeOf・Low・High の引数：型の名前か string[n] か式。 -/
private partial def typeOrExpr (a : Expr) : CheckM Ty := do
  if let some t ← typeSymOf a then return t
  if let .index _ p (.name _ _ nm) n _ := ← unalias a then
    -- string[n]："string" と綴る名前はないので、これは予約語
    if nm.id == "string" then return ← stringType p n
  expr a

/-- string[n] -/
private partial def stringType (p : Pos) (n : Expr) : CheckM Ty := do
  discard <| expr n
  match ← constOf n with
  | some (.int k) => if 1 ≤ k && k ≤ 255 then newTy (.string k.toNat)
                     else err p "string length must be a constant in 1..255"
  | _ => err p "string length must be a constant in 1..255"

end

-- ------------------------------------------------------------------ 型の式

/-- Python の `type_expr`。前方参照のポインタは `pending` に入れる。 -/
private def typeExpr (te : TypeExpr) (name : String) : CheckM Ty := do
  match te with
  | .tname p n u =>
    match ← lookupIn u n with
    | some (.type_ _ t) =>
      if hasReal (← tys) t then usesReals
      return t
    | _ => err p s!"'{match u with | some u => u ++ "." ++ n | none => n}' is not a type"
  | .tstring _ none => return STRING
  | .tstring p (some e) => stringType p e
  | .tenum _ names =>
    let et ← newTy (.enum name (names.map (·.text)).toArray)
    for (n, k) in names.zip (List.range names.length) do
      declare n (.const n.id et (.val (.int k)))
    return et
  | .tsubrange p lo hi =>
    let lt ← expr lo
    let ht ← expr hi
    let (some lv, some hv) := (← constOf lo, ← constOf hi)
      | err p "subrange bounds must be constants"
    let ts ← tys
    if !ts.isOrdinal lt || !ts.isOrdinal ht then return ← err p "subrange bounds must be ordinal"
    if !ts.sameOrdinalFamily lt ht then return ← err p "subrange bounds have different types"
    let (a, b) := (lv.ord, hv.ord)
    if a > b then return ← err p "empty subrange"
    newTy (.subrange (ts.baseOf lt) a b name)
  | .tarray p ix el =>
    let it ← typeExpr ix ""
    let et ← typeExpr el ""
    let ts ← tys
    if ts.isError it || ts.isError et then return ERROR
    if !ts.isOrdinal it || ts.isInt it then return ← err ix.pos "array index must be a bounded ordinal type"
    let (lo, hi) := ts.bounds it
    if (hi - lo + 1) * ts.sizeOf et > 2 ^ 26 then return ← err p "array is too large"
    newTy (.array it et name)
  | .trecord p groups =>
    let mut fields : Array (String × Int × Ty) := #[]
    let mut off : Int := 0
    for ⟨(names, fte), _hmem⟩ in groups.attach do
      let ft ← typeExpr fte ""
      let ts ← tys
      if ts.isError ft then continue
      let a := ts.alignOf ft
      for n in names do
        off := (off + a - 1) / a * a
        match fields.findIdx? (·.1 == n.id) with
        | some i =>
          err_ n.pos s!"duplicate field '{n.text}'"
          fields := fields.set! i (n.id, off, ft)
        | none => fields := fields.push (n.id, off, ft)
        off := off + ts.sizeOf ft
    let rec0 ← newTy (.record fields 0 name 1)
    let ts ← tys
    let a := fields.foldl (fun m (_, _, ft) => max m (ts.alignOf ft)) 1
    let size := (max 1 ((off + a - 1) / a * a)).toNat
    -- 配列と同じく 64 MiB まで（大きさが 2^63 から遠いように）
    if size > 2 ^ 26 then return ← err p "record is too large"
    setTy rec0 (.record fields size name a)
    return rec0
  | .tset p b =>
    let bt ← typeExpr b ""
    let ts ← tys
    if ts.isError bt then return bt
    if !ts.isOrdinal bt then return ← err p "set base must be an ordinal type"
    let (lo, hi) := ts.bounds bt
    if lo < 0 || hi > 255 then return ← err p "set elements must have ordinal values in 0..255"
    newTy (.set bt name)
  | .tpointer p tn (some u) =>
    match ← lookupIn (some u) tn with
    | some (.type_ _ t) => newTy (.pointer (some t) name)
    | _ => err p s!"type '{u}.{tn}' in '^{u}.{tn}' is not declared"
  | .tpointer p tn none =>
    match ← lookup tn with
    | some (.type_ _ t) => newTy (.pointer (some t) name)
    | _ =>
      let pt ← newTy (.pointer none name)
      modify fun st => { st with pending := st.pending.push (pt, tn, p) }
      return pt
termination_by te
decreasing_by
  all_goals simp_wf
  all_goals first
    | omega
    | (have := List.sizeOf_lt_of_mem _hmem; simp at this; omega)

/-- 未解決のポインタを捨てる `type_expr(te, "", [])`。 -/
private def typeExprFresh (te : TypeExpr) (name : String) : CheckM Ty := do
  let saved := (← get).pending
  modify fun st => { st with pending := #[] }
  let t ← typeExpr te name
  modify fun st => { st with pending := saved }
  return t

private def resolvePointers : CheckM Unit := do
  for (p, name, pos) in (← get).pending do
    match ← lookup name with
    | some (.type_ _ t) => setTy p (.pointer (some t) (match (← tys).get p with | .pointer _ n => n | _ => ""))
    | _ =>
      err_ pos s!"type '{name}' in '^{name}' is not declared"
      setTy p (.pointer (some ERROR) (match (← tys).get p with | .pointer _ n => n | _ => ""))
  modify fun st => { st with pending := #[] }

-- ------------------------------------------------------------------ 文

/-- ラベルの値。値のないものは none（誤りは報告済み）。 -/
private def caseLabel (e : Expr) (sel : Ty) : CheckM (Option Int) := do
  let t ← expr e
  let some v ← constOf e | do err_ e.pos "case label must be a constant"; return some 0
  let ts ← tys
  if !ts.sameOrdinalFamily t sel && !ts.isError sel then
    err_ e.pos s!"case label of type {ts.showTy t} for a {ts.showTy sel} selector"
  if !ts.isOrdinal t then return none
  let (lo, hi) := ts.bounds sel
  if ts.isOrdinal sel && ts.sameOrdinalFamily t sel && !(lo ≤ v.ord && v.ord ≤ hi) then
    -- Turbo Pascal と同じく、選択子の型に入らないラベルは誤り
    err_ e.pos "constant out of range"
    return none
  return some v.ord

private def condition (e : Expr) : CheckM Unit := do
  let t ← expr e
  let ts ← tys
  let b := ts.baseOf t
  unless ts.isBool b || ts.isError b do err_ e.pos s!"Boolean expected, {ts.showTy t} found"

private def lvalue (e : Expr) : CheckM Ty := do
  if let n@(.name _ _ nm) ← unalias e then
    let sym ← lookupName n nm
    -- 関数の名前への代入は結果を決める（入れ子の手続きの中からでも）
    if let some (.routine r) := sym then
      if let some rv := (← getR r).resultVar then
        if ← inside r then
          setRef e (.var rv)
          touch rv
          let t := (← getVar rv).type
          modInfo fun I => { I with types := I.types.insert e.nid t }
          return t
    match sym with
    | some (.const ..) | some (.routine _) | some (.unit _) => return ← err nm.pos s!"cannot assign to '{nm.text}'"
    | some (.var v) =>
      let s ← getVar v
      if s.kind == .param && s.mode == .const then
        return ← err nm.pos s!"cannot assign to the const parameter '{nm.text}'"
    | _ => pure ()
  let t ← expr e
  if !(← isDesignator e) then return ← err e.pos "cannot assign to this expression"
  if let some (text, pos) ← constRoot e then
    return ← err pos s!"cannot assign to the const parameter '{text}'"
  return t

private partial def stmt (s : Stmt) : CheckM Unit := do
  match s with
  | .assign p tgt val _ =>
    let tt ← lvalue tgt
    let vt ← expr val (some tt)
    let ts ← tys
    unless ts.assignable tt vt do err_ p s!"cannot assign {ts.showTy vt} to {ts.showTy tt}{truncHint ts tt vt}"
  | .callStmt p c =>
    discard <| expr c none true
    if (← get).info.calls[c.nid]?.isNone then
      err_ p "a statement must be an assignment or a procedure call"
  | .compound _ ss => for x in ss do stmt x
  | .if_ _ c th el =>
    condition c
    stmt th
    if let some el := el then stmt el
  | .while_ _ c b =>
    condition c
    modify fun st => { st with loops := st.loops + 1 }
    stmt b
    modify fun st => { st with loops := st.loops - 1 }
  | .repeat_ _ b c =>
    modify fun st => { st with loops := st.loops + 1 }
    for x in b do stmt x
    modify fun st => { st with loops := st.loops - 1 }
    condition c
  | .for_ n _ var lo hi _ b =>
    let .name _ _ v := var | return
    let sym ← lookup v.id
    setRef var (sym.getD (.const "?" ERROR (.val (.int 0))))
    let mut vt := ERROR
    let simple ← match sym with
      | some (.var x) => do pure ((← getVar x).kind != .typedConst && !(← isRef x))
      | _ => pure false
    if !simple then
      err_ v.pos "the control variable must be a simple variable"
    else if let some (.var x) := sym then
      let xs ← getVar x
      if xs.kind == .param && xs.mode == .const then
        err_ v.pos s!"cannot modify the const parameter '{v.text}'"
      else if !(← tys).isOrdinal xs.type then
        err_ v.pos "the control variable must be of an ordinal type"
      else
        vt := xs.type
        modInfo fun I => { I with forVars := I.forVars.insert n x }
        touch x
    for e in [lo, hi] do
      let et ← expr e (some vt)
      let ts ← tys
      unless ts.assignable vt et do
        err_ e.pos s!"bound of type {ts.showTy et} for a {ts.showTy vt} variable"
    modify fun st => { st with loops := st.loops + 1 }
    stmt b
    modify fun st => { st with loops := st.loops - 1 }
  | .case_ _ e arms el =>
    let et ← expr e
    let ts ← tys
    if !ts.isOrdinal et && !ts.isError et then err_ e.pos "case selector must be ordinal"
    let mut seen : Array (Int × Int) := #[]
    for .mk _ labels body in arms do
      for (lo, hi) in labels do
        let a ← caseLabel lo et
        let b ← match hi with
          | some h => caseLabel h et
          | none => pure a
        let (some a, some b) := (a, b) | continue
        if a > b then
          err_ lo.pos "empty range in a case label"
          continue
        for (c, d) in seen do
          if a ≤ d && c ≤ b then err_ lo.pos "duplicate case label"
        seen := seen.push (a, b)
      stmt body
    if let some el := el then
      for x in el do stmt x
  | .with_ n _ recs b =>
    let outer := (← get).scope
    pushScope
    modify fun st => { st with withRecords := st.withRecords.insert n recs }
    for (r, k) in recs.zip (List.range recs.length) do
      let rt ← expr r
      let ts ← tys
      if !ts.isRecord rt then
        if !ts.isError rt then err_ r.pos "with needs a record"
        continue
      addressTaken r
      for (fname, off, ft) in ts.recordFields rt do
        setHead fname (.withField n k off ft)
    stmt b
    modify fun st => { st with scope := outer }
  | .empty _ => pure ()

-- ------------------------------------------------------------------ 宣言

/-- 型つき定数の初期値を調べる。集成体は配列の要素ごとに。 -/
private def checkInit (init : Expr) (t : Ty) : CheckM Unit := do
  let ts ← tys
  if let .initList _ p items := init then
    if !ts.isArray t then
      err_ p "a parenthesised list initialises only an array"
      return
    let (lo, hi) := ts.bounds (ts.arrayIndex t)
    if (items.length : Int) != hi - lo + 1 then
      err_ p s!"{hi - lo + 1} values expected, {items.length} given"
    for ⟨it, _⟩ in items.attach do checkInit it (ts.arrayElem t)
    return
  let et ← expr init (if (← tys).isSet t then some t else none)
  let ts ← tys
  if ts.isSet t && ts.isSet et then
    if ((← get).info.setValue init).isNone then err_ init.pos "constant expression expected"
    else if !ts.assignable t et then err_ init.pos s!"cannot initialise {ts.showTy t} with {ts.showTy et}"
    return
  if let .nilLit .. := init then
    if ts.isPointer t then return             -- ポインタの定数は nil だけ
  match ← constOf init with
  | none => err_ init.pos "constant expression expected"
  | some v =>
    if !ts.assignable t et then
      err_ init.pos s!"cannot initialise {ts.showTy t} with {ts.showTy et}"
    else if ts.isOrdinal t && !((ts.bounds t).1 ≤ v.ord && v.ord ≤ (ts.bounds t).2) then
      err_ init.pos "constant out of range"

/-- 畳み込んだ集合の定数の構成子：要素の連なりを定数の節で。節の番号は `of`（宣言の値の節）から
    作る：構文解析の番号（2^40 未満）とも、ほかの宣言のものとも重ならない。 -/
private def setConstructor (of : Expr) (bits : Array Bool) (t : Ty) : CheckM Expr := do
  let base := (← tys).setBase t
  let p := of.pos
  let mut k := 0
  let mut ranges : Array (Expr × Option Expr) := #[]
  let mkLit (k : Nat) (v : Nat) : CheckM Expr := do
    let x : Expr := .intLit ((1 <<< 40) + of.nid * 1024 + k) p v
    modInfo fun I => { I with types := I.types.insert x.nid base }
    setConst x (.int v)
    return x
  for (lo, hi) in intRanges bits do
    let a ← mkLit k lo
    k := k + 1
    if hi > lo then
      ranges := ranges.push (a, some (← mkLit k hi))
      k := k + 1
    else ranges := ranges.push (a, none)
  let e : Expr := .setCons ((1 <<< 40) + of.nid * 1024 + k) p ranges.toList
  modInfo fun I => { I with setCtx := I.setCtx.insert e.nid t, types := I.types.insert e.nid t }
  return e

private def constDecl (d : Decl) (r : RId) : CheckM Unit := do
  let .const _ nm ty value := d | return
  match ty with
  | none =>
    if let .initList _ p _ := value then
      err_ p "a parenthesised list needs a type: write 'const name: T = (...)'"
      declare nm (.const nm.id ERROR (.val (.int 0)))
      return
    let t ← expr value
    if let .setCons _ _ elems := value then
      if (← tys).isSet t then
        let I := (← get).info
        let allConst := elems.all fun (x, y) => I.consts.contains x.nid && (y.all (I.consts.contains ·.nid))
        if !allConst then err_ value.pos "constant expression expected"
        declare nm (.const nm.id t (.set value))
        return
    if (← tys).isSet t then
      -- L - ['q'] や集合の定数の名前：畳み込んで構成子にする
      let bits ← match (← get).info.setValue value with
        | some b => pure b
        | none => do err_ value.pos "constant expression expected"; pure (Array.mkArray 256 false)
      declare nm (.const nm.id t (.set (← setConstructor value bits t)))
      return
    let v ← match ← constOf value with
      | some v => pure v
      | none => do err_ value.pos "constant expression expected"; pure (.int 0)
    declare nm (.const nm.id t (.val v))
  | some te =>
    let t ← typeExprFresh te ""
    checkInit value t
    let v ← newVar { name := nm.id, type := t, level := 0, kind := .typedConst, escapes := true,
                     init := some value, owner := some r }
    declare nm (.var v)
    modInfo fun I => { I with globals := I.globals.push v }

/-- 見出しの型の書き方（Python の `same_heading` の `ref`）：型の名前か string。ほかは一つ一つ別物。 -/
private def tyKey : Option TypeExpr → String
  | none => "-"
  | some (.tname _ n none) => "n:" ++ n
  | some (.tname _ n (some u)) => "n:" ++ u ++ "." ++ n
  | some (.tstring _ none) => "s"
  | some t => s!"?{t.pos}"

/-- 二つの見出しが同じか：引数の名前・渡し方・型の名前と、結果の型と、関数か手続きか。 -/
private def sameHeading (a b : List Param × Option TypeExpr × Bool) : Bool :=
  let ps (h : List Param × Option TypeExpr × Bool) : List (ParamMode × List String × String) :=
    h.1.map fun g => (g.mode, g.names.map (·.id), tyKey (some g.type))
  ps a == ps b && tyKey a.2.1 == tyKey b.2.1 && a.2.2 == b.2.2

/-- 新しい手続きの記号を作り、引数と結果の変数を宣言する。 -/
private def newRoutine (parent : RId) (P : RoutineSym) (dpos : Pos) (nm : Name) (params : List Param)
    (result : Option TypeExpr) (isFn : Bool) : CheckM RId := do
  -- ラベル：主プログラムは P.R、ユニット U は U$R、入れ子は親のラベル + .Q（付録 B §1.5）
  let label := if P.level > 0 then s!"{P.label}.{nm.text}"
    else if P.unit != "" then s!"{P.unit}${nm.text}"
    else "P." ++ nm.text
  let r ← newR { name := nm.id, label, level := P.level + 1, parent := some parent, pos := dpos,
                 head := (params, result, isFn), text := nm.text, unit := P.unit }
  declare nm (.routine r)
  modR parent fun R => { R with nested := R.nested.push r }
  modInfo fun I => { I with routines := I.routines.push r }
  if isFn && result.isNone then
    err_ nm.pos s!"the function '{nm.text}' needs a result type"
  let lvl := P.level + 1
  -- 関数の名前は結果：引数には使えない。2 つの引数に同じ名前も使えない
  let mut seen : List String := if result.isSome then [nm.id] else []
  for g in params do
    let t ← typeExprFresh g.type ""
    for n in g.names do
      if seen.contains n.id then
        err_ n.pos s!"'{n.text}' is already declared in this scope"
      seen := n.id :: seen
      let v ← newVar { name := n.id, type := t, level := lvl, kind := .param, mode := g.mode,
                       owner := some r }
      let ref ← isRef v
      let sc := (← tys).isScalar t
      modVar v fun s => { s with escapes := !ref && !sc }      -- フレームにコピーする
      modR r fun R => { R with params := R.params.push v }
  if let some res := result then
    let rt ← typeExprFresh res ""
    let ts ← tys
    if !(ts.isScalar rt || ts.isString rt) then
      err_ res.pos "a function returns a scalar, a pointer or a string"
    let rv ← newVar { name := nm.id, type := rt, level := lvl, kind := .result, owner := some r,
                      escapes := ts.isString rt }
    modR r fun R => { R with result := some rt, resultVar := some rv }
  return r

mutual

/-- 宣言部（Python の `decls`）。 -/
private partial def decls (ds : List Decl) (r : RId) : CheckM Unit := do
  let saved := (← get).pending
  modify fun st => { st with pending := #[] }
  let R ← getR r
  let lvl := R.level
  -- ユニットの最上位の変数はいつもメモリに置く：他のオブジェクトが読むかもしれない
  let inUnit := lvl == 0 && R.unit != ""
  for d in ds do
    match d with
    | .const .. => constDecl d r
    | .type _ nm te =>
      let t ← typeExpr te nm.text
      declare nm (.type_ nm.id t)
    | .var _ names te =>
      let t ← typeExpr te ""
      let sc := (← tys).isScalar t
      for n in names do
        let v ← newVar { name := n.id, type := t, level := lvl, kind := .local_, owner := some r,
                         escapes := !sc || inUnit }
        declare n (.var v)
        modR r fun R => { R with locals := R.locals.push v }
    | .routine .. =>
      resolvePointers
      routineDecl d r
  resolvePointers
  modify fun st => { st with pending := saved }

/-- ブロック：宣言部と本体。 -/
private partial def block (b : Block) (r : RId) : CheckM Unit := do
  let .mk _ ds body := b
  decls ds r
  modify fun st => { st with routine := some r }
  for s in body do stmt s

private partial def routineDecl (d : Decl) (parent : RId) : CheckM Unit := do
  let .routine dpos nm params result body isFn := d | return
  let h := (params, result, isFn)
  let P ← getR parent
  let prev ← headHas nm.id
  let r ← match prev with
    | some (.routine pr) =>
      let PR ← getR pr
      if !PR.defined && PR.level == P.level + 1 && body.isNone then
        -- 2 度目の forward 宣言（か interface の見出しの後の forward）
        err_ nm.pos s!"'{nm.text}' is already declared in this scope"
        pure pr
      else if !PR.defined && PR.level == P.level + 1 then   -- forward 宣言か interface の見出しの本体
        if body.isSome && PR.iface then
          -- interface の見出しは字句まで同じに繰り返す（付録 B §1.1）
          if !sameHeading PR.head h then
            err_ dpos s!"'{nm.text}' does not match its heading in the interface"
        -- Turbo Pascal と同じく、本体は引数の並びと関数の結果の型を省いてよい
        else if body.isSome && !(sameHeading PR.head h ||
            params.isEmpty && (sameHeading ([], PR.head.2) h ||
              isFn && result.isNone && sameHeading ([], none, PR.head.2.2) h)) then
          err_ dpos s!"'{nm.text}' does not match its forward declaration"
        pure pr
      else newRoutine parent P dpos nm params result isFn
    | _ => newRoutine parent P dpos nm params result isFn
  let some bd := body | return
  modR r fun R => { R with defined := true }
  let outerScope := (← get).scope
  let outerRoutine := (← get).routine
  pushScope
  modify fun st => { st with routine := some r }
  for v in (← getR r).params do
    setHead (← getVar v).name (.var v)
  block bd r
  let .mk _ _ stmts := bd
  modR r fun R => { R with body := some stmts }
  modify fun st => { st with scope := outerScope, routine := outerRoutine }

end

/-- 定義のない手続き：forward の本体がない、interface の見出しの本体がない。 -/
private def checkDefined (main : RId) : CheckM Unit := do
  for r in (← get).info.routines do
    let R ← getR r
    if !R.defined && r != main then
      if R.iface then err_ R.pos s!"'{R.text}' is declared in the interface but not implemented"
      else err_ R.pos s!"forward routine '{R.text}' is never defined"

/-- `uses A, B`：ユニットごとに 1 層、書いた順に、組み込みの内側・自分の宣言の外側に積む
    （後のユニットが前のものを隠す）。層にはユニット自身の名前も入る（修飾子として）。
    `loaded` は読み終えたユニット（小文字の名前 → `Info.units` の添字）：探して読むのは呼ぶ側
    （`Front`）で、ここに来る前に済んでいる。2 度目の名前は誤りで、読みもしない。 -/
private def useUnits (names : List Name) (loaded : HashMap String Nat) : CheckM Unit := do
  let mut seen : List String := []
  for n in names do
    if seen.contains n.id then
      err_ n.pos s!"'{n.text}' is already declared in this scope"
      continue
    seen := n.id :: seen
    let some u := loaded[n.id]? | err_ n.pos s!"unit '{n.text}' not found"; continue
    let U := (← get).info.units[u]!
    let layer := U.names.fold (init := ({} : HashMap String Sym).insert n.id (.unit u)) fun m k v => m.insert k v
    modify fun st => { st with scope := layer :: st.scope }
    modInfo fun I => { I with inits := I.inits.push U.init }

/-- プログラム全体を調べる。 -/
def program (prog : A.Program) (loaded : HashMap String Nat := {}) : CheckM Unit := do
  modify fun st => { st with scope := [topScope] }
  let main ← newR { name := "main", label := "sable_main", level := 0, parent := none, pos := prog.pos }
  modInfo fun I => { I with main, routines := I.routines.push main }
  modify fun st => { st with routine := some main }
  useUnits prog.uses loaded
  pushScope
  block prog.block main
  let .mk _ _ stmts := prog.block
  modR main fun R => { R with body := some stmts }
  checkDefined main

/-- ユニットの前半：uses と interface（Python の `unit_interface`）。interface が宣言した名前が、
    使う側に見える名前。返すのは `Info.units` に足した `UnitSym` の添字。 -/
def unitInterface (u : A.UnitDef) (loaded : HashMap String Nat) : CheckM Nat := do
  modify fun st => { st with scope := [topScope] }
  let name := u.name.text
  if name == "SysReal" then                          -- Python の `REAL_UNIT`
    modify fun st => { st with scope := match st.scope with
      | h :: rest => (Builtin.realUnit.foldl (fun m b => m.insert b.name (.builtin b)) h) :: rest
      | [] => [] }
  let init ← newR { name := "init", label := s!"{name}$.init", level := 0, parent := none, pos := u.pos,
                    unit := name, defined := true }
  modInfo fun I => { I with unit := name, main := init, routines := I.routines.push init }
  modify fun st => { st with routine := some init }
  useUnits u.uses loaded
  pushScope
  decls u.iface init
  let names := (← get).scope.head!
  for (_, sym) in names.toList do
    match sym with
    | .var _ => modInfo fun I => { I with exports := I.exports.push sym }
    | .routine r =>
      modR r fun R => { R with iface := true }
      modInfo fun I => { I with exports := I.exports.push sym }
    | _ => pure ()
  modifyGet fun st =>
    (st.info.units.size,
     { st with info := { st.info with units := st.info.units.push { name, names, init := s!"{name}$.init" } } })

/-- ユニットの後半：interface が残した有効範囲で、implementation の宣言と初期化部
    （Python の `unit_implementation`）。 -/
def unitImplementation (u : A.UnitDef) : CheckM Unit := do
  let init := (← get).info.main
  decls (u.impl.getD []) init
  modify fun st => { st with routine := some init }
  let body := u.init.getD []
  modR init fun R => { R with body := some body }
  for s in body do stmt s
  checkDefined init

end Checker

/-- 誤りがあれば位置順に並べた診断。 -/
def CState.result (st : CState) : Except FrontError CState :=
  if st.errors.isEmpty then .ok st else .error (sortDiags st.errors.toList)

/-- 意味解析（ユニットなし）。誤りがあれば位置順に並べた診断を返す。 -/
def check (prog : A.Program) : Except FrontError Info :=
  (·.info) <$> ((Checker.program prog).run {}).2.result

end SableC
