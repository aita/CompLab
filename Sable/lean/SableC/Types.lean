/-
  Types：Pascal の型、その大きさ、代入互換（Python の `sable/types.py`）。

  型は同一性で比べる（Turbo Pascal の名前等価：別々に宣言した配列型は見た目が同じでも別の型）。
  そこで型はすべて表（`TyTab`）に置き、その添字 `Ty` で指す。添字が等しいことが同一性。
  ポインタ型の行き先は後で決まる（前方参照の ^Name）ので、表の中身は書き換えられる。
-/
namespace SableC

abbrev Ty := Nat

def INT_MIN : Int := -(2 ^ 63)
def INT_MAX : Int := 2 ^ 63 - 1

inductive TyD where
  | int
  | bool
  | char
  | enum (name : String) (members : Array String)
  | subrange (base : Ty) (lo hi : Int) (name : String)      -- base は Int・Char・Bool か列挙型
  | array (index elem : Ty) (name : String)
  /-- 欄：名前、オフセット、型（宣言順）。 -/
  | record (fields : Array (String × Int × Ty)) (size : Nat) (name : String)
  | set (base : Ty) (name : String)                          -- base の値は 0..255
  | pointer (target : Option Ty) (name : String)            -- none は前方参照が未解決
  | string (maxlen : Nat)
  | nil
  | error                                                    -- 誤りのあった式の型：何とでも互換
  deriving Inhabited, Repr

abbrev TyTab := Array TyD

-- 前もって作る型（表の先頭に固定の添字で置く）
def INTEGER : Ty := 0
def BOOLEAN : Ty := 1
def CHAR : Ty := 2
def STRING : Ty := 3
def NIL : Ty := 4
def ERROR : Ty := 5
def BYTE : Ty := 6

def initialTypes : TyTab :=
  #[.int, .bool, .char, .string 255, .nil, .error, .subrange INTEGER 0 255 "Byte"]

namespace TyTab
variable (ts : TyTab)

def get (t : Ty) : TyD := ts[t]!

/-- 型の種類（Python の `type(t)`）。 -/
def tag (t : Ty) : Nat :=
  match ts.get t with
  | .int => 0 | .bool => 1 | .char => 2 | .enum .. => 3 | .subrange .. => 4 | .array .. => 5
  | .record .. => 6 | .set .. => 7 | .pointer .. => 8 | .string _ => 9 | .nil => 10 | .error => 11

def isInt (t : Ty) : Bool := ts.tag t == 0
def isBool (t : Ty) : Bool := ts.tag t == 1
def isChar (t : Ty) : Bool := ts.tag t == 2
def isEnum (t : Ty) : Bool := ts.tag t == 3
def isSubrange (t : Ty) : Bool := ts.tag t == 4
def isArray (t : Ty) : Bool := ts.tag t == 5
def isRecord (t : Ty) : Bool := ts.tag t == 6
def isSet (t : Ty) : Bool := ts.tag t == 7
def isPointer (t : Ty) : Bool := ts.tag t == 8
def isString (t : Ty) : Bool := ts.tag t == 9
def isNil (t : Ty) : Bool := ts.tag t == 10
def isError (t : Ty) : Bool := ts.tag t == 11

def isOrdinal (t : Ty) : Bool := ts.tag t ≤ 4

/-- 部分範囲型ならその親の型、ほかはそれ自身。 -/
partial def baseOf (t : Ty) : Ty :=
  match ts.get t with
  | .subrange b .. => baseOf b
  | _ => t

def bounds (t : Ty) : Int × Int :=
  match ts.get t with
  | .int => (INT_MIN, INT_MAX)
  | .bool => (0, 1)
  | .char => (0, 255)
  | .enum _ m => (0, m.size - 1)
  | .subrange _ lo hi _ => (lo, hi)
  | _ => (0, 0)          -- Python では TypeError（順序型でない）

def setBase (t : Ty) : Ty := match ts.get t with | .set b _ => b | _ => ERROR
def maxlen (t : Ty) : Nat := match ts.get t with | .string n => n | _ => 255
def arrayIndex (t : Ty) : Ty := match ts.get t with | .array i _ _ => i | _ => ERROR
def arrayElem (t : Ty) : Ty := match ts.get t with | .array _ e _ => e | _ => ERROR
def pointerTarget (t : Ty) : Option Ty := match ts.get t with | .pointer x _ => x | _ => none
def recordFields (t : Ty) : Array (String × Int × Ty) :=
  match ts.get t with | .record fs .. => fs | _ => #[]
def field? (t : Ty) (f : String) : Option (Int × Ty) :=
  (ts.recordFields t).findSome? fun (n, o, ft) => if n == f then some (o, ft) else none

/-- 要素が 0 から数えて 64 個以内の集合は一つのレジスタ（8 バイト）に入る。 -/
def isSmallSet (t : Ty) : Bool :=
  let (lo, hi) := ts.bounds (ts.setBase t)
  lo ≥ 0 && hi ≤ 63

/-- 一つのレジスタに入り、一つの値としてコピーされるもの。 -/
def isScalar (t : Ty) : Bool :=
  if ts.isSet t then ts.isSmallSet t
  else ts.isOrdinal t || ts.isPointer t || ts.isNil t || ts.isError t

partial def sizeOf (t : Ty) : Int :=
  match ts.get t with
  | .int | .pointer .. | .nil | .error => 8
  | .bool | .char => 1
  | .enum _ m => if m.size ≤ 256 then 1 else 8
  | .subrange _ lo hi _ => if 0 ≤ lo && hi ≤ 255 then 1 else 8
  | .set .. => if ts.isSmallSet t then 8 else 32
  | .string n => n + 1
  | .array ix el _ => let (lo, hi) := ts.bounds ix; (hi - lo + 1) * sizeOf el
  | .record _ n _ => n

partial def alignOf (t : Ty) : Int :=
  match ts.get t with
  | .array _ el _ => alignOf el
  | .record fs .. => fs.foldl (fun m (_, _, ft) => max m (alignOf ft)) 1
  | .string _ => 1
  | .set .. => 8
  | _ => ts.sizeOf t

partial def showTy (t : Ty) : String :=
  match ts.get t with
  | .int => "Integer" | .bool => "Boolean" | .char => "Char"
  | .enum n _ => if n != "" then n else "?"
  | .subrange _ lo hi n => if n != "" then n else s!"{lo}..{hi}"
  | .array ix el n => if n != "" then n else s!"array[{showTy ix}] of {showTy el}"
  | .record _ _ n => if n != "" then n else "record"
  | .set b n => if n != "" then n else s!"set of {showTy b}"
  | .pointer tt n => if n != "" then n else "^" ++ (match tt with | some x => showTy x | none => "?")
  | .string n => if n == 255 then "string" else s!"string[{n}]"
  | .nil => "nil"
  | .error => "<error>"

def sameOrdinalFamily (a b : Ty) : Bool :=
  let ba := ts.baseOf a
  let bb := ts.baseOf b
  ts.tag ba == ts.tag bb && (!ts.isEnum ba || ba == bb)

def assignable (dst src : Ty) : Bool :=
  if ts.isError dst || ts.isError src then true
  else if dst == src then true
  else if ts.isOrdinal dst && ts.isOrdinal src then ts.sameOrdinalFamily dst src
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
