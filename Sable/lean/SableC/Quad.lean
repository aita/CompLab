/-
  Quad IR：Lean 版コンパイラの前半と後半の境界。Python の `sable/quad.py` と同じ形。
  JSON での形は `lean/QUAD.md`（Python の `sable/quadjson.py` と同じ）。

  temp は 0..31 が物理レジスタ、32 以上が仮想。前半は 32 から振る。
  演算は RV64 の 64 ビット 2 の補数。値は `Int` で持ち、`wrap` で 64 ビットに戻す。
-/
namespace SableC

/-- temp の番号（0..31 は物理レジスタ）。 -/
abbrev Temp := Nat
/-- ブロックの番号。 -/
abbrev BlockId := Nat
/-- フレームのスロットの番号（モジュール全体で一意）。 -/
abbrev SlotId := Nat

/-- オペランド：temp か即値。 -/
inductive Operand where
  | temp (t : Temp)
  | imm (v : Int)
  deriving Repr, BEq, Inhabited

/-- 二項演算と比較。綴りは `Op.spelling`。 -/
inductive Op where
  | add | sub | mul | div | rem | and | or | xor | shl | shr | sar
  | eq | ne | lt | le | gt | ge | ltu | leu | gtu | geu
  deriving Repr, Inhabited, DecidableEq

namespace Op
/-- JSON と表示での綴り（`quad.py` の `Op` の値と同じ）。 -/
def spelling : Op → String
  | add => "+" | sub => "-" | mul => "*" | div => "div" | rem => "rem"
  | and => "and" | or => "or" | xor => "xor" | shl => "shl" | shr => "shr" | sar => "sar"
  | eq => "==" | ne => "!=" | lt => "<" | le => "<=" | gt => ">" | ge => ">="
  | ltu => "<u" | leu => "<=u" | gtu => ">u" | geu => ">=u"

/-- 全ての演算。 -/
def all : List Op :=
  [add, sub, mul, div, rem, and, or, xor, shl, shr, sar, eq, ne, lt, le, gt, ge, ltu, leu, gtu, geu]

/-- `all` に全ての演算がある。 -/
theorem mem_all (o : Op) : o ∈ all := by cases o <;> decide

/-- 綴りから演算へ。 -/
def ofSpelling? (s : String) : Option Op := all.find? (·.spelling == s)

/-- 比較か。 -/
def isRel : Op → Bool
  | eq | ne | lt | le | gt | ge | ltu | leu | gtu | geu => true
  | _ => false

/-- 比較の否定（`a < b` の否定は `a >= b`）。 -/
def negate : Op → Op
  | eq => ne | ne => eq | lt => ge | ge => lt | le => gt | gt => le
  | ltu => geu | geu => ltu | leu => gtu | gtu => leu | o => o

/-- 比較の左右を入れ替えたもの（`a < b` は `b > a`）。 -/
def swap : Op → Op
  | lt => gt | gt => lt | le => ge | ge => le | ltu => gtu | gtu => ltu | leu => geu | geu => leu | o => o
end Op

/-- 基本ブロックの中の命令。 -/
inductive Quad where
  | bin (dst : Temp) (op : Op) (a b : Operand)
  | copy (dst : Temp) (src : Operand)
  | load (dst : Temp) (base : Temp) (off : Int) (width : Nat)        -- width は 1 か 8
  | store (base : Temp) (off : Int) (src : Operand) (width : Nat)
  /-- フレームのスロットの番地。`base = none` なら今のフレーム、`some b` なら b が外側のフレームポインタ。
      `slot = none` ならフレームポインタそのもの。 -/
  | frameAddr (dst : Temp) (slot : Option SlotId) (base : Option Temp)
  | addr (dst : Temp) (sym : String)
  | call (dst : Option Temp) (fn : String) (args : List Operand) (link : Option Operand)
  /-- `a rel b` でなければ実行時エラー `code`（200 0 除算、201 範囲、204 nil）。 -/
  | check (code : Nat) (rel : Op) (a b : Operand)
  deriving Repr, Inhabited

/-- ブロックの終端。 -/
inductive Term where
  | branch (rel : Op) (a b : Operand) (thn els : BlockId)
  | jump (target : BlockId)
  | ret (value : Option Operand)
  deriving Repr, Inhabited

/-- 基本ブロック。 -/
structure Block where
  id : BlockId
  body : Array Quad
  term : Term
  deriving Repr, Inhabited

/-- フレームのスロット：大きさと整列。 -/
structure Slot where
  id : SlotId
  size : Nat
  align : Nat
  name : String := ""
  deriving Repr, Inhabited

/-- 一つの手続き・関数。 -/
structure Function where
  name : String
  params : List Temp
  link : Option Temp
  entry : BlockId
  blocks : Array Block          -- 順序は意味を持たない（配置は後半が決める）
  slots : Array Slot            -- スロット ID はモジュール全体で一意
  nextTemp : Nat
  nextBlock : Nat
  deriving Repr, Inhabited

/-- 静的データ。 -/
structure Data where
  label : String
  size : Nat
  align : Nat
  init : Option ByteArray       -- none なら 0 で初期化（.bss）
  readonly : Bool := false

/-- モジュール：関数と静的データ。 -/
structure Module where
  functions : Array Function
  data : Array Data
  main : String := "sable_main"
  /-- 他のオブジェクトに見せるラベル（`.globl`）：ユニットの `U$.init` と interface の手続き・変数。 -/
  exports : Array String := #[]

/-- 後半（tidy・命令選択・割付け・emit）の誤り。`toString` が表示する文（Python 版と同じ）。 -/
inductive BackError where
  /-- 色の数が少なすぎる。 -/
  | kTooSmall
  /-- 関数 `fn` の中で、ブロック `b` を指しているのに無い。 -/
  | missingBlock (fn : String) (b : BlockId)
  /-- 証明済みの検査器が割付けを拒否した。`why` は失敗した検査の名前。 -/
  | rejected (fn : String) (why : List String)
  /-- IRC が規定の回数で終わらない。 -/
  | noConvergence (fn : String)
  /-- 割付けのループを抜けた（起きない）。 -/
  | unreachable (fn : String)
  /-- 12 ビットに収まらないオフセットを置けない命令。 -/
  | largeOffset (text : String)
  /-- 関数 `fn` の命令が知らないスロットを指す。 -/
  | unknownSlot (fn : String) (slot : SlotId)
  /-- 読み出し専用のデータに初期値がない。 -/
  | noInit (label : String)
  /-- Quad JSON の読み込みの誤り（`sablec-back` だけ）。 -/
  | quadJson (msg : String)
  deriving Repr, BEq, Inhabited

instance : ToString BackError where
  toString
    | .kTooSmall => "K must be at least 9: a0..a7 are needed for every call"
    | .missingBlock fn b => s!"{fn}: missing block {b}"
    | .rejected fn why => s!"{fn}: register allocation rejected by the checker: {", ".intercalate why}"
    | .noConvergence fn => s!"{fn}: register allocation does not converge"
    | .unreachable fn => s!"{fn}: unreachable"
    | .largeOffset text => s!"cannot place a large frame offset in: {text}"
    | .unknownSlot fn slot => s!"{fn}: unknown slot {slot}"
    | .noInit label => s!"read-only data {label} has no initial value"
    | .quadJson msg => msg

/-- 64 ビットの 2 の補数に戻す。 -/
def wrap (v : Int) : Int :=
  let m : Int := 2 ^ 64
  let r := v % m
  if r ≥ 2 ^ 63 then r - m else r

end SableC
