/-
  Ast：抽象構文木（Python の `sable/ast.py`）。
  本：doc/01-syntax.md §3、doc/17-sablec.md §2（同一性を通し番号で写す）。
  節は構文と位置だけを持つ。意味解析が知ったこと（型、名前の指す記号）は節をキーにした表に入れる。
  Python は節の同一性（`eq=False`）をキーにするので、ここでは式と一部の文に構文解析器が通し番号 `id` を振る。
-/
import SableC.Source

namespace SableC.A

/-- 単項演算子。 -/
inductive UnOp where
  | neg | pos | not
  deriving Repr, DecidableEq, Inhabited

/-- ソースでの綴り（メッセージに出る）。 -/
def UnOp.spelling : UnOp → String
  | .neg => "-" | .pos => "+" | .not => "not"

/-- 二項演算子（関係・加法・乗法の 3 段）。 -/
inductive BinOp where
  | eq | ne | lt | le | gt | ge | in_
  | add | sub | or | xor
  | mul | rdiv | div | mod | and | shl | shr
  deriving Repr, DecidableEq, Inhabited

namespace BinOp

/-- ソースでの綴り（メッセージに出る）。 -/
def spelling : BinOp → String
  | .eq => "=" | .ne => "<>" | .lt => "<" | .le => "<=" | .gt => ">" | .ge => ">=" | .in_ => "in"
  | .add => "+" | .sub => "-" | .or => "or" | .xor => "xor"
  | .mul => "*" | .rdiv => "/" | .div => "div" | .mod => "mod" | .and => "and" | .shl => "shl" | .shr => "shr"

/-- 比較（`in` を除く）。 -/
def isRel : BinOp → Bool
  | .eq | .ne | .lt | .le | .gt | .ge => true
  | _ => false

/-- 論理にも整数のビット演算にもなるもの。 -/
def isLogic : BinOp → Bool
  | .and | .or | .xor => true
  | _ => false

/-- 集合にも使える算術（和・差・積）。 -/
def isSetArith : BinOp → Bool
  | .add | .sub | .mul => true
  | _ => false

end BinOp

/-- 引数の渡し方。 -/
inductive ParamMode where
  | val | var | const
  deriving Repr, DecidableEq, Inhabited

/-- 名前：位置、小文字に揃えた綴り（`id`）、書かれたとおりの綴り。 -/
structure Name where
  pos : Pos
  id : String        -- 小文字
  text : String      -- 書かれたとおり
  deriving Repr, Inhabited

mutual
/-- 式。最初の二つの引数はどれも通し番号と位置。 -/
inductive Expr where
  | intLit (n : Nat) (pos : Pos) (value : Int)
  /-- 実数の定数：最も近い double のビット列。 -/
  | realLit (n : Nat) (pos : Pos) (bits : Int)
  | strLit (n : Nat) (pos : Pos) (value : String)      -- 1 文字なら Char として使える
  | nilLit (n : Nat) (pos : Pos)
  | name (n : Nat) (pos : Pos) (nm : Name)
  /-- `name` は小文字の綴り、`text` は書かれたとおり（修飾名 `U.x` のメッセージに出る）。 -/
  | field (n : Nat) (pos : Pos) (base : Expr) (name : String) (text : String)
  | index (n : Nat) (pos : Pos) (base : Expr) (index : Expr) (rcheck : Bool)  -- a[i, j] は Index(Index(a, i), j)
  | deref (n : Nat) (pos : Pos) (base : Expr) (rcheck : Bool)
  | call (n : Nat) (pos : Pos) (fn : Expr) (args : List Arg) (rcheck : Bool)  -- rcheck は "(" での {$R+}（値引数と Read を検査する）
  | unary (n : Nat) (pos : Pos) (op : UnOp) (operand : Expr)
  | binary (n : Nat) (pos : Pos) (op : BinOp) (left right : Expr)
  | setCons (n : Nat) (pos : Pos) (elems : List (Expr × Option Expr))
  | addrOf (n : Nat) (pos : Pos) (operand : Expr)
  | initList (n : Nat) (pos : Pos) (items : List Expr)                  -- 集成体 (e, e, ...)
/-- 実引数。`width` は Write(x:5) の桁数、`decimals` は Write(x:8:3) の小数の桁数（実数の固定小数点）。 -/
inductive Arg where
  | mk (pos : Pos) (expr : Expr) (width : Option Expr) (decimals : Option Expr)
end

instance : Inhabited Expr := ⟨.nilLit 0 default⟩
instance : Inhabited Arg := ⟨.mk default default none none⟩

namespace Expr
/-- 節の通し番号（表のキー）。 -/
def nid : Expr → Nat
  | intLit n .. | realLit n .. | strLit n .. | nilLit n .. | name n .. | field n .. | index n .. | deref n ..
  | call n .. | unary n .. | binary n .. | setCons n .. | addrOf n .. | initList n .. => n
/-- 節の位置。 -/
def pos : Expr → Pos
  | intLit _ p .. | realLit _ p .. | strLit _ p .. | nilLit _ p .. | name _ p .. | field _ p .. | index _ p ..
  | deref _ p .. | call _ p .. | unary _ p .. | binary _ p .. | setCons _ p .. | addrOf _ p ..
  | initList _ p .. => p
end Expr

namespace Arg
/-- 実引数の位置。 -/
def pos : Arg → Pos | mk p _ _ _ => p
/-- 実引数の式。 -/
def expr : Arg → Expr | mk _ e _ _ => e
/-- Write の桁数（`x:5` の 5）。 -/
def width : Arg → Option Expr | mk _ _ w _ => w
/-- 小数の桁数（`x:8:3` の 3）。 -/
def decimals : Arg → Option Expr | mk _ _ _ d => d
end Arg

-- ------------------------------------------------------------------ 文

mutual
/-- 文。`for` と `with` は意味解析の表のキーになる通し番号を持つ。 -/
inductive Stmt where
  | assign (pos : Pos) (target value : Expr) (rcheck : Bool)
  | callStmt (pos : Pos) (call : Expr)         -- Name（引数なし）か Call
  | compound (pos : Pos) (stmts : List Stmt)
  | if_ (pos : Pos) (cond : Expr) (thn : Stmt) (els : Option Stmt)
  | case_ (pos : Pos) (expr : Expr) (arms : List CaseArm) (els : Option (List Stmt))
  | while_ (pos : Pos) (cond : Expr) (body : Stmt)
  | repeat_ (pos : Pos) (body : List Stmt) (cond : Expr)
  /-- `var` は Name の式（表のキーになる）。`n` は文の通し番号。 -/
  | for_ (n : Nat) (pos : Pos) (var : Expr) (lo hi : Expr) (down : Bool) (body : Stmt)
  | with_ (n : Nat) (pos : Pos) (records : List Expr) (body : Stmt)
  | empty (pos : Pos)
/-- case の腕：ラベル（値か範囲）の並びと本体。 -/
inductive CaseArm where
  | mk (pos : Pos) (labels : List (Expr × Option Expr)) (body : Stmt)
end

instance : Inhabited Stmt := ⟨.empty default⟩

-- ------------------------------------------------------------------ 型

/-- 型の式（宣言に書いたとおり）。 -/
inductive TypeExpr where
  /-- `unit` は修飾名 `U.T` の `U`（Python の `TName.unit`）。 -/
  | tname (pos : Pos) (name : String) (unit : Option String := none)
  | tstring (pos : Pos) (length : Option Expr)
  | tenum (pos : Pos) (names : List Name)
  | tsubrange (pos : Pos) (lo hi : Expr)
  | tarray (pos : Pos) (index elem : TypeExpr)   -- 多次元は入れ子
  | trecord (pos : Pos) (fields : List (List Name × TypeExpr))
  | tset (pos : Pos) (base : TypeExpr)
  | tpointer (pos : Pos) (target : String) (unit : Option String := none)
  deriving Inhabited

/-- 型の式の位置。 -/
def TypeExpr.pos : TypeExpr → Pos
  | tname p .. | tstring p _ | tenum p _ | tsubrange p _ _ | tarray p _ _ | trecord p _
  | tset p _ | tpointer p .. => p

-- ------------------------------------------------------------------ 宣言

/-- 引数の一群：`var a, b: T` など。 -/
structure Param where
  pos : Pos
  mode : ParamMode
  names : List Name
  type : TypeExpr            -- TName か長さのない TString

mutual
/-- 宣言。 -/
inductive Decl where
  /-- 型つき定数は初期値つきの変数。初期値は式（集成体も式）。 -/
  | const (pos : Pos) (name : Name) (type : Option TypeExpr) (value : Expr)
  | type (pos : Pos) (name : Name) (type : TypeExpr)
  | var (pos : Pos) (names : List Name) (type : TypeExpr)
  /-- `body = none` は forward 宣言。`result = none` は手続きか、結果の型を省いた関数の本体
      （`isFn` で見分ける）。 -/
  | routine (pos : Pos) (name : Name) (params : List Param) (result : Option TypeExpr) (body : Option Block)
      (isFn : Bool)
/-- ブロック：宣言の並びと本体（複文の中の文の並び）。 -/
inductive Block where
  | mk (pos : Pos) (decls : List Decl) (body : List Stmt)
end

instance : Inhabited Block := ⟨.mk default [] []⟩

/-- プログラム全体。 -/
structure Program where
  pos : Pos
  name : String
  block : Block
  /-- `uses` 節のユニット名（書いた順）。 -/
  uses : List Name := []

/-- ユニット `unit U; interface ... implementation ... [begin ... end].`（付録 B §1.1）。
    `iface` の手続きは見出しだけ（本体なし）。`impl` が none なのは interface だけを読んだとき
    （使う側に要るのはそれだけ。付録 B §1.4）。 -/
structure UnitDef where
  pos : Pos
  name : Name
  /-- interface の `uses` 節（書いた順）。 -/
  uses : List Name
  iface : List Decl
  impl : Option (List Decl)
  /-- 初期化部の文の並び（なければ none）。 -/
  init : Option (List Stmt)

/-- 1 つのファイル：プログラムかユニット。 -/
inductive CompUnit where
  | program (p : Program)
  | unit (u : UnitDef)

end SableC.A
