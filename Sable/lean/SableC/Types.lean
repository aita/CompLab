/-
  Types：Pascal の型、その大きさ、代入互換（Python の `sable/types.py`）。
  本：doc/02-semant.md §3–§5。

  型は同一性で比べる（Turbo Pascal の名前等価：別々に宣言した配列型は見た目が同じでも別の型）。
  そこで型はすべて表（`TyTab`）に置き、その添字 `Ty` で指す。添字が等しいことが同一性。
  ポインタ型の行き先は後で決まる（前方参照の ^Name）ので、表の中身は書き換えられる。
-/
namespace SableC

/-- 型：型の表（`TyTab`）の添字。添字が等しいことが型の同一性。 -/
abbrev Ty := Nat

/-- Integer の範囲（64 ビット）。 -/
def INT_MIN : Int := -(2 ^ 63)
def INT_MAX : Int := 2 ^ 63 - 1

/-- 型の中身。名前のある型は `name` を持つ（空なら無名）。 -/
inductive TyD where
  | int
  | bool
  | char
  /-- IEEE 754 の binary64（8 バイト、浮動小数点のレジスタに入る。doc/23-real.md）。 -/
  | real
  | enum (name : String) (members : Array String)
  | subrange (base : Ty) (lo hi : Int) (name : String)      -- base は Int・Char・Bool か列挙型
  | array (index elem : Ty) (name : String)
  /-- 欄：名前、オフセット、型（宣言順）。align は欄の整列の最大で、持っておく（使うたびに欄から
  求めると、レコードの入れ子の深さに指数の時間が掛かった）。 -/
  | record (fields : Array (String × Int × Ty)) (size : Nat) (name : String) (align : Int)
  | set (base : Ty) (name : String)                          -- base の値は 0..255
  | pointer (target : Option Ty) (name : String)            -- none は前方参照が未解決
  | string (maxlen : Nat)
  | nil
  | error                                                    -- 誤りのあった式の型：何とでも互換
  deriving Inhabited, Repr

/-- 型の種類（Python の `type(t)`）。 -/
inductive TyKind where
  | int | bool | char | real | enum | subrange | array | record | set | pointer | string | nil | error
  deriving Repr, DecidableEq, Inhabited

/-- 型の中身の種類。 -/
def TyD.kind : TyD → TyKind
  | .int => .int | .bool => .bool | .char => .char | .real => .real | .enum .. => .enum | .subrange .. => .subrange
  | .array .. => .array | .record .. => .record | .set .. => .set | .pointer .. => .pointer
  | .string _ => .string | .nil => .nil | .error => .error

/-- 型の表：`Ty` はこの添字。 -/
abbrev TyTab := Array TyD

-- 前もって作る型（表の先頭に固定の添字で置く）
def INTEGER : Ty := 0
def BOOLEAN : Ty := 1
def CHAR : Ty := 2
def STRING : Ty := 3
def NIL : Ty := 4
def ERROR : Ty := 5
def BYTE : Ty := 6
def REAL : Ty := 7

/-- 前もって作る型の表。 -/
def initialTypes : TyTab :=
  #[.int, .bool, .char, .string 255, .nil, .error, .subrange INTEGER 0 255 "Byte", .real]

namespace TyTab
variable (ts : TyTab)

/-- 型の中身。 -/
def get (t : Ty) : TyD := ts[t]!

/-- 型の種類。 -/
def kind (t : Ty) : TyKind := (ts.get t).kind

/-- 型の種類の判定。 -/
def isInt (t : Ty) : Bool := ts.kind t == .int
def isBool (t : Ty) : Bool := ts.kind t == .bool
def isChar (t : Ty) : Bool := ts.kind t == .char
def isEnum (t : Ty) : Bool := ts.kind t == .enum
def isSubrange (t : Ty) : Bool := ts.kind t == .subrange
def isArray (t : Ty) : Bool := ts.kind t == .array
def isRecord (t : Ty) : Bool := ts.kind t == .record
def isSet (t : Ty) : Bool := ts.kind t == .set
def isPointer (t : Ty) : Bool := ts.kind t == .pointer
def isString (t : Ty) : Bool := ts.kind t == .string
def isNil (t : Ty) : Bool := ts.kind t == .nil
def isError (t : Ty) : Bool := ts.kind t == .error
def isReal (t : Ty) : Bool := ts.kind t == .real

/-- 順序型（整数・Boolean・Char・列挙・部分範囲）。 -/
def isOrdinal (t : Ty) : Bool :=
  match ts.kind t with
  | .int | .bool | .char | .enum | .subrange => true
  | _ => false

/-- 部分範囲型ならその親の型、ほかはそれ自身。部分範囲の親をたどる鎖は表の大きさより短い
    （意味解析が作る表に循環はない）ので、表の大きさを燃料にして全域にする。 -/
def baseOf (t : Ty) : Ty := go ts.size t
where
  go : Nat → Ty → Ty
    | 0, t => t
    | n + 1, t => match ts.get t with
      | .subrange b .. => go n b
      | _ => t

/-- 順序型の下限と上限。 -/
def bounds (t : Ty) : Int × Int :=
  match ts.get t with
  | .int => (INT_MIN, INT_MAX)
  | .bool => (0, 1)
  | .char => (0, 255)
  | .enum _ m => (0, m.size - 1)
  | .subrange _ lo hi _ => (lo, hi)
  | _ => (0, 0)          -- Python では TypeError（順序型でない）

/-- 集合の要素の型。 -/
def setBase (t : Ty) : Ty := match ts.get t with | .set b _ => b | _ => ERROR
/-- 文字列型の最大の長さ。 -/
def maxlen (t : Ty) : Nat := match ts.get t with | .string n => n | _ => 255
/-- 配列の添字の型。 -/
def arrayIndex (t : Ty) : Ty := match ts.get t with | .array i _ _ => i | _ => ERROR
/-- 配列の要素の型。 -/
def arrayElem (t : Ty) : Ty := match ts.get t with | .array _ e _ => e | _ => ERROR
/-- ポインタの行き先の型（未解決なら none）。 -/
def pointerTarget (t : Ty) : Option Ty := match ts.get t with | .pointer x _ => x | _ => none
/-- レコードの欄。 -/
def recordFields (t : Ty) : Array (String × Int × Ty) :=
  match ts.get t with | .record fs .. => fs | _ => #[]
/-- 欄のオフセットと型。 -/
def field? (t : Ty) (f : String) : Option (Int × Ty) :=
  (ts.recordFields t).findSome? fun (n, o, ft) => if n == f then some (o, ft) else none

/-- 要素が 0 から数えて 64 個以内の集合は一つのレジスタ（8 バイト）に入る。 -/
def isSmallSet (t : Ty) : Bool :=
  let (lo, hi) := ts.bounds (ts.setBase t)
  lo ≥ 0 && hi ≤ 63

/-- 一つのレジスタに入り、一つの値としてコピーされるもの。 -/
def isScalar (t : Ty) : Bool :=
  if ts.isSet t then ts.isSmallSet t
  else ts.isOrdinal t || ts.isReal t || ts.isPointer t || ts.isNil t || ts.isError t

/-- 整数（の部分範囲）か実数：+ - * / のオペランド。 -/
def isNumeric (t : Ty) : Bool :=
  let b := ts.baseOf t
  ts.isInt b || ts.isReal b

/- 次の三つは表の中の型をたどる（配列の要素、レコードの欄、ポインタの行き先）。構造に沿った再帰では
   ないので `partial` のままにする（意味解析が作る表に循環はない）。 -/

/-- バイト数。 -/
partial def sizeOf (t : Ty) : Int :=
  match ts.get t with
  | .int | .real | .pointer .. | .nil | .error => 8
  | .bool | .char => 1
  | .enum _ m => if m.size ≤ 256 then 1 else 8
  | .subrange _ lo hi _ => if 0 ≤ lo && hi ≤ 255 then 1 else 8
  | .set .. => if ts.isSmallSet t then 8 else 32
  | .string n => n + 1
  | .array ix el _ => let (lo, hi) := ts.bounds ix; (hi - lo + 1) * sizeOf el
  | .record _ n _ _ => n

/-- 整列（バイト）。 -/
partial def alignOf (t : Ty) : Int :=
  match ts.get t with
  | .array _ el _ => alignOf el
  | .record _ _ _ a => a
  | .string _ => 1
  | .set .. => 8
  | _ => ts.sizeOf t

/-- メッセージでの型の書き方（Python の `str(t)`）。 -/
partial def showTy (t : Ty) : String :=
  match ts.get t with
  | .int => "Integer" | .bool => "Boolean" | .char => "Char" | .real => "Real"
  | .enum n _ => if n != "" then n else "?"
  | .subrange b lo hi n =>
    -- ['a'] と ['a'..'z'] は Char の集合
    if n != "" then n else if ts.isChar b && lo == 0 && hi == 255 then "Char" else s!"{lo}..{hi}"
  | .array ix el n => if n != "" then n else s!"array[{showTy ix}] of {showTy el}"
  | .record _ _ n _ => if n != "" then n else "record"
  | .set b n => if n != "" then n else s!"set of {showTy b}"
  | .pointer tt n => if n != "" then n else "^" ++ (match tt with | some x => showTy x | none => "?")
  | .string n => if n == 255 then "string" else s!"string[{n}]"
  | .nil => "nil"
  | .error => "<error>"

/-- 同じ順序型の族か（部分範囲は親で比べ、列挙型は同一でなければならない）。 -/
def sameOrdinalFamily (a b : Ty) : Bool :=
  let ba := ts.baseOf a
  let bb := ts.baseOf b
  ts.kind ba == ts.kind bb && (!ts.isEnum ba || ba == bb)

/-- 代入互換（Python の `assignable`）。 -/
def assignable (dst src : Ty) : Bool :=
  if ts.isError dst || ts.isError src then true
  else if dst == src then true
  else if ts.isOrdinal dst && ts.isOrdinal src then ts.sameOrdinalFamily dst src
  -- 実数が要る所で整数は実数になる。逆はない
  else if ts.isReal dst then let b := ts.baseOf src; ts.isReal b || ts.isInt b
  else if ts.isString dst then
    ts.isString src || ts.isChar src || (ts.isSubrange src && ts.isChar (ts.baseOf src))
  else if ts.isPointer dst then
    ts.isNil src || (ts.isPointer src &&
      (match ts.pointerTarget src, ts.pointerTarget dst with
       | some a, some b => a == b
       | _, _ => true))
  else if ts.isSet dst && ts.isSet src then
    ts.setBase src == ERROR || ts.sameOrdinalFamily (ts.setBase dst) (ts.setBase src)
  else false

end TyTab

end SableC
