/-
  Quad IR：Lean 版コンパイラの前半と後半の境界。Python の `sable/quad.py` と同じ形。
  JSON での形は `lean/QUAD.md`（Python の `sable/quadjson.py` と同じ）。

  temp は 0..31 が物理レジスタ、32 以上が仮想。前半は 32 から振る。
  演算は RV64 の 64 ビット 2 の補数。値は `Int` で持ち、`wrap` で 64 ビットに戻す。
-/
namespace SableC

abbrev Temp := Nat
abbrev BlockId := Nat
abbrev SlotId := Nat

inductive Operand where
  | temp (t : Temp)
  | imm (v : Int)
  deriving Repr, BEq, Inhabited

inductive Op where
  | add | sub | mul | div | rem | and | or | xor | shl | shr | sar
  | eq | ne | lt | le | gt | ge | ltu | leu | gtu | geu
  deriving Repr, BEq, Inhabited, DecidableEq

namespace Op
/-- JSON と表示での綴り（`quad.py` の `Op` の値と同じ）。 -/
def spelling : Op → String
  | add => "+" | sub => "-" | mul => "*" | div => "div" | rem => "rem"
  | and => "and" | or => "or" | xor => "xor" | shl => "shl" | shr => "shr" | sar => "sar"
  | eq => "==" | ne => "!=" | lt => "<" | le => "<=" | gt => ">" | ge => ">="
  | ltu => "<u" | leu => "<=u" | gtu => ">u" | geu => ">=u"

def all : List Op :=
  [add, sub, mul, div, rem, and, or, xor, shl, shr, sar, eq, ne, lt, le, gt, ge, ltu, leu, gtu, geu]

def ofSpelling? (s : String) : Option Op := all.find? (·.spelling == s)

def isRel : Op → Bool
  | eq | ne | lt | le | gt | ge | ltu | leu | gtu | geu => true
  | _ => false

def negate : Op → Op
  | eq => ne | ne => eq | lt => ge | ge => lt | le => gt | gt => le
  | ltu => geu | geu => ltu | leu => gtu | gtu => leu | o => o

def swap : Op → Op
  | lt => gt | gt => lt | le => ge | ge => le | ltu => gtu | gtu => ltu | leu => geu | geu => leu | o => o
end Op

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

inductive Term where
  | branch (rel : Op) (a b : Operand) (thn els : BlockId)
  | jump (target : BlockId)
  | ret (value : Option Operand)
  deriving Repr, Inhabited

structure Block where
  id : BlockId
  body : Array Quad
  term : Term
  deriving Repr, Inhabited

structure Slot where
  id : SlotId
  size : Nat
  align : Nat
  name : String := ""
  deriving Repr, Inhabited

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

structure Data where
  label : String
  size : Nat
  align : Nat
  init : Option ByteArray       -- none なら 0 で初期化（.bss）
  readonly : Bool := false

structure Module where
  functions : Array Function
  data : Array Data
  main : String := "sable_main"

/-- 64 ビットの 2 の補数に戻す。 -/
def wrap (v : Int) : Int :=
  let m : Int := 2 ^ 64
  let r := v % m
  if r ≥ 2 ^ 63 then r - m else r

end SableC
