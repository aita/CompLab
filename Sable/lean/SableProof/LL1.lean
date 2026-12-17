/-
  LL1：Sable の文法（設計書の「文法」節）を文脈自由文法として書き、
  本：doc/01-syntax.md §5–§6、doc/11-lean.md §7。主な定理は `sable_conflicts`。
  nullable・FIRST・FOLLOW を燃料付きの構造再帰で計算して、LL(1) 表の衝突セルを列挙する。

  終端記号の集合は Nat のビット列（カーネルの GMP 演算で速い）。
  FIRST と FOLLOW の表は、非終端記号ごとに 128 ビットずつの区画を持つ 1 つの Nat。
-/
namespace Sable.LL1

/-- 終端記号（字句）。 -/
inductive T where
  | ident | number | strLit
  | kProgram | kUses | kConst | kType | kVar | kProcedure | kFunction | kForward
  | kBegin | kEnd | kIf | kThen | kElse | kCase | kOf | kWhile | kDo | kRepeat | kUntil
  | kFor | kTo | kDownto | kWith | kString | kPacked | kArray | kRecord | kSet | kNil
  | kNot | kDiv | kMod | kAnd | kOr | kXor | kShl | kShr | kIn
  | lparen | rparen | semi | comma | dot | colon | eq | assign | lbrack | rbrack | dotdot
  | caret | atSign | plus | minus | star | slash | ne | lt | le | gt | ge
  | eof
  deriving DecidableEq, Repr

/-- 非終端記号。EBNF の { } と [ ] と ( | ) は、それぞれ名前のある非終端記号に展開する。 -/
inductive N where
  | Program | ProgParams | ProgUses | Block | Decls | Decl | IdentList | IdentListTail
  | ConstSection | ConstDecls | ConstDecl | ConstDeclRest | TypedConst | TypedConstTail
  | TypeSection | TypeDecls | VarSection | VarDecls
  | Ty | StringSize | Packed | SimpleTypes | OptFields | SimpleType | OptRange
  | Fields | FieldsTail | OptField
  | Routine | RoutineHead | RoutineBody | TypeRef | OptParams | Params | ParamGroups
  | ParamGroup | ParamMode
  | Compound | StmtSeq | StmtSeqTail | Stmt | OptAssign | ElsePart | CaseArms | CaseTail
  | CaseElse | ForDir | Designators | CaseArm | CaseLabels | CaseLabel | CaseRange
  | Expr | OptRel | RelOp | SimpleExpr | Sign | AddTerms | AddOp | Term | MulFactors | MulOp
  | Factor | ParenTail | OptElems | Elems | Elem | ElemRange
  | Designator | Selectors | Selector | Exprs | Args | ArgList | Arg | OptWidth | OptDecimals
  deriving DecidableEq, Repr

inductive Sym where
  | t (a : T)
  | n (A : N)
  deriving DecidableEq, Repr

instance : Coe T Sym := ⟨Sym.t⟩
instance : Coe N Sym := ⟨Sym.n⟩

abbrev Prod := N × List Sym
abbrev Grammar := List Prod

open T N in
def part0 : Grammar := [
  (Program, [kProgram, ident, ProgParams, semi, ProgUses, Block, dot, eof]),
  (ProgParams, [lparen, IdentList, rparen]), (ProgParams, []),
  (ProgUses, [kUses, IdentList, semi]), (ProgUses, []),
  (Block, [Decls, Compound]),
  (Decls, [Decl, Decls]), (Decls, []),
  (Decl, [ConstSection]), (Decl, [TypeSection]), (Decl, [VarSection]), (Decl, [Routine]),
  (IdentList, [ident, IdentListTail]),
  (IdentListTail, [comma, ident, IdentListTail]), (IdentListTail, []),
  (ConstSection, [kConst, ConstDecl, ConstDecls]),
  (ConstDecls, [ConstDecl, ConstDecls]), (ConstDecls, []),
  (ConstDecl, [ident, ConstDeclRest, semi]),
  (ConstDeclRest, [eq, Expr]), (ConstDeclRest, [colon, Ty, eq, TypedConst]),
  (TypeSection, [kType, ident, eq, Ty, semi, TypeDecls]),
  (TypeDecls, [ident, eq, Ty, semi, TypeDecls]), (TypeDecls, []) ]

open T N in
def part1 : Grammar := [
  (VarSection, [kVar, IdentList, colon, Ty, semi, VarDecls]),
  (VarDecls, [IdentList, colon, Ty, semi, VarDecls]), (VarDecls, []),
  (Ty, [SimpleType]),
  (Ty, [kString, StringSize]),
  (Ty, [Packed, kArray, lbrack, SimpleType, SimpleTypes, rbrack, kOf, Ty]),
  (Ty, [kRecord, OptFields, kEnd]),
  (Ty, [kSet, kOf, SimpleType]),
  (Ty, [caret, ident]),
  (StringSize, [lbrack, Expr, rbrack]), (StringSize, []),
  (Packed, [kPacked]), (Packed, []),
  (SimpleTypes, [comma, SimpleType, SimpleTypes]), (SimpleTypes, []),
  (OptFields, [Fields]), (OptFields, []),
  (SimpleType, [lparen, IdentList, rparen]),
  (SimpleType, [SimpleExpr, OptRange]) ]

open T N in
def part2 : Grammar := [
  (OptRange, [dotdot, SimpleExpr]), (OptRange, []),
  (Fields, [IdentList, colon, Ty, FieldsTail]),
  (FieldsTail, [semi, OptField, FieldsTail]), (FieldsTail, []),
  (OptField, [IdentList, colon, Ty]), (OptField, []),
  (Routine, [RoutineHead, semi, RoutineBody, semi]),
  (RoutineHead, [kProcedure, ident, OptParams]),
  (RoutineHead, [kFunction, ident, OptParams, colon, TypeRef]),
  (RoutineBody, [Block]), (RoutineBody, [kForward]),
  (TypeRef, [ident]), (TypeRef, [kString]),
  (OptParams, [Params]), (OptParams, []),
  (Params, [lparen, ParamGroup, ParamGroups, rparen]),
  (ParamGroups, [semi, ParamGroup, ParamGroups]), (ParamGroups, []),
  (ParamGroup, [ParamMode, IdentList, colon, TypeRef]),
  (ParamMode, [kVar]), (ParamMode, [kConst]), (ParamMode, []) ]

open T N in
def part3 : Grammar := [
  (Compound, [kBegin, StmtSeq, kEnd]),
  (StmtSeq, [Stmt, StmtSeqTail]),
  (StmtSeqTail, [semi, Stmt, StmtSeqTail]), (StmtSeqTail, []),
  (Stmt, [Designator, OptAssign]),
  (Stmt, [Compound]),
  (Stmt, [kIf, Expr, kThen, Stmt, ElsePart]),
  (Stmt, [kCase, Expr, kOf, CaseArm, CaseArms, CaseElse, kEnd]),
  (Stmt, [kWhile, Expr, kDo, Stmt]),
  (Stmt, [kRepeat, StmtSeq, kUntil, Expr]),
  (Stmt, [kFor, ident, assign, Expr, ForDir, Expr, kDo, Stmt]),
  (Stmt, [kWith, Designator, Designators, kDo, Stmt]),
  (Stmt, []),
  (OptAssign, [assign, Expr]), (OptAssign, []),
  (ElsePart, [kElse, Stmt]), (ElsePart, []) ]

open T N in
def part4 : Grammar := [
  -- 腕の間の ; と、else・end の前の ; 一つ（空の腕 `1: ; ; 2:` は書けない）
  (CaseArms, [semi, CaseTail]), (CaseArms, []),
  (CaseTail, [CaseArm, CaseArms]), (CaseTail, []),
  (CaseElse, [kElse, StmtSeq]), (CaseElse, []),
  (ForDir, [kTo]), (ForDir, [kDownto]),
  (Designators, [comma, Designator, Designators]), (Designators, []),
  (CaseArm, [CaseLabel, CaseLabels, colon, Stmt]),
  (CaseLabels, [comma, CaseLabel, CaseLabels]), (CaseLabels, []),
  (CaseLabel, [Expr, CaseRange]),
  (CaseRange, [dotdot, Expr]), (CaseRange, []),
  (Expr, [SimpleExpr, OptRel]),
  (OptRel, [RelOp, SimpleExpr]), (OptRel, []),
  (RelOp, [eq]), (RelOp, [ne]), (RelOp, [lt]), (RelOp, [le]), (RelOp, [gt]), (RelOp, [ge]),
  (RelOp, [kIn]),
  (SimpleExpr, [Sign, Term, AddTerms]) ]

open T N in
def part5 : Grammar := [
  (Sign, [plus]), (Sign, [minus]), (Sign, []),
  (AddTerms, [AddOp, Term, AddTerms]), (AddTerms, []),
  (AddOp, [plus]), (AddOp, [minus]), (AddOp, [kOr]), (AddOp, [kXor]),
  (Term, [Factor, MulFactors]),
  (MulFactors, [MulOp, Factor, MulFactors]), (MulFactors, []),
  (MulOp, [star]), (MulOp, [kDiv]), (MulOp, [kMod]), (MulOp, [kAnd]), (MulOp, [kShl]),
  (MulOp, [kShr]),
  (Factor, [number]), (Factor, [strLit]), (Factor, [kNil]), (Factor, [Designator]),
  (Factor, [kNot, Factor]), (Factor, [atSign, Designator]),
  (Factor, [lbrack, OptElems, rbrack]),
  (OptElems, [Elem, Elems]), (OptElems, []),
  (Elems, [comma, Elem, Elems]), (Elems, []),
  (Elem, [Expr, ElemRange]),
  (ElemRange, [dotdot, Expr]), (ElemRange, []) ]

open T N in
def part6 : Grammar := [
  (Designator, [ident, Selectors]),
  (Selectors, [Selector, Selectors]), (Selectors, []),
  (Selector, [dot, ident]),
  (Selector, [lbrack, Expr, Exprs, rbrack]),
  (Selector, [caret]),
  (Selector, [Args]),
  (Exprs, [comma, Expr, Exprs]), (Exprs, []),
  (Args, [lparen, Arg, ArgList, rparen]),
  (ArgList, [comma, Arg, ArgList]), (ArgList, []),
  (Arg, [Expr, OptWidth]),
  (OptWidth, [colon, Expr, OptDecimals]), (OptWidth, []) ]

open T N in
/-- 実数（doc/23-real.md）：割り算の `/` と、`Write` の `x:幅:桁`。 -/
def part7 : Grammar := [
  (MulOp, [slash]),
  (OptDecimals, [colon, Expr]), (OptDecimals, []) ]

/-- 共通部分（typedConst と factor の括弧以外）。 -/
def common : Grammar := part0 ++ part1 ++ part2 ++ part3 ++ part4 ++ part5 ++ part6 ++ part7

open T N in
/-- 設計書に書かれたとおりの文法：
    `typedConst = expr | "(" typedConst { "," typedConst } ")"`、`factor = ... | "(" expr ")"`。 -/
def original : Grammar := common ++ ([
  (TypedConst, [Expr]),
  (TypedConst, [lparen, TypedConst, TypedConstTail, rparen]),
  (TypedConstTail, [comma, TypedConst, TypedConstTail]), (TypedConstTail, []),
  (Factor, [lparen, Expr, rparen]) ] : Grammar)

open T N in
/-- 修正した文法：`typedConst = expr`、`factor = ... | "(" expr { "," expr } ")"`。
    集成体の定数 `(1, 2, 3)` は括弧の式の並びとして読み、意味解析が型に合わせて解釈する。 -/
def sable : Grammar := common ++ ([
  (TypedConst, [Expr]),
  (Factor, [lparen, Expr, ParenTail, rparen]),
  (ParenTail, [comma, Expr, ParenTail]), (ParenTail, []) ] : Grammar)

/-! ## 計算 -/

def tIdx (a : T) : Nat := a.toCtorIdx
def nIdx (A : N) : Nat := A.toCtorIdx

def W : Nat := 128
def mask : Nat := 2 ^ W - 1

def slot (tbl : Nat) (i : Nat) : Nat := (tbl >>> (W * i)) &&& mask
def addSlot (tbl : Nat) (i : Nat) (s : Nat) : Nat := tbl ||| (s <<< (W * i))
def bit (i : Nat) : Nat := 1 <<< i
def has (s : Nat) (i : Nat) : Bool := (s >>> i) % 2 == 1

/-- nullable：非終端記号のビット集合。1 回の更新。 -/
def nullStep (g : Grammar) (nl : Nat) : Nat :=
  g.foldl (fun acc (A, rhs) =>
    if rhs.all (fun s => match s with | .t _ => false | .n B => has nl (nIdx B))
    then acc ||| bit (nIdx A) else acc) nl

/-- 燃料付きの反復：変化しなくなるか、燃料が尽きるまで。 -/
def iter (f : Nat → Nat) : Nat → Nat → Nat
  | 0, x => x
  | n + 1, x => let y := f x; if y == x then x else iter f n y

def fuelOf (g : Grammar) : Nat := 2 * g.length + 2

def nullable (g : Grammar) : Nat := iter (nullStep g) (fuelOf g) 0

/-- 記号列の FIRST と、列全体が nullable か。 -/
def firstSeq (nl first : Nat) : List Sym → Nat × Bool
  | [] => (0, true)
  | .t a :: _ => (bit (tIdx a), false)
  | .n B :: rest =>
    let f := slot first (nIdx B)
    if has nl (nIdx B) then
      let (f', b) := firstSeq nl first rest
      (f ||| f', b)
    else (f, false)

def firstStep (g : Grammar) (nl : Nat) (first : Nat) : Nat :=
  g.foldl (fun acc (A, rhs) => addSlot acc (nIdx A) (firstSeq nl acc rhs).1) first

def firstTbl (g : Grammar) : Nat :=
  let nl := nullable g
  iter (firstStep g nl) (fuelOf g * W) 0

/-- 産出規則 A → rhs の右辺の各非終端記号に FOLLOW を流す。 -/
def followProd (nl first : Nat) (A : N) : List Sym → Nat → Nat
  | [], fo => fo
  | .t _ :: rest, fo => followProd nl first A rest fo
  | .n B :: rest, fo =>
    let (f, b) := firstSeq nl first rest
    let add := if b then f ||| slot fo (nIdx A) else f
    followProd nl first A rest (addSlot fo (nIdx B) add)

def followStep (g : Grammar) (nl first : Nat) (fo : Nat) : Nat :=
  g.foldl (fun acc (A, rhs) => followProd nl first A rhs acc) fo

def followTbl (g : Grammar) : Nat :=
  let nl := nullable g
  let first := firstTbl g
  iter (followStep g nl first) (fuelOf g * W) (addSlot 0 (nIdx .Program) (bit (tIdx .eof)))

/-- 産出規則の予測集合（LL(1) 表で、この規則を置く列）。 -/
def predict (nl first fo : Nat) (p : Prod) : Nat :=
  let (f, b) := firstSeq nl first p.2
  if b then f ||| slot fo (nIdx p.1) else f

/-- 非終端記号の番号ごとに、2 つ以上の規則が置かれる列のビット集合。 -/
def conflictMask (preds : List Nat) : Nat :=
  (preds.foldl (fun (seen, conf) s => (seen ||| s, conf ||| (seen &&& s))) (0, 0)).2

def lhsList (g : Grammar) : List Nat :=
  g.foldl (fun acc (A, _) => if acc.contains (nIdx A) then acc else acc ++ [nIdx A]) []

/-- 衝突セルの一覧：（非終端記号の番号, 終端記号の番号）。 -/
def conflicts (g : Grammar) : List (Nat × Nat) :=
  let nl := nullable g
  let first := firstTbl g
  let fo := followTbl g
  (lhsList g).flatMap fun a =>
    let ps := (g.filter (fun p => nIdx p.1 == a)).map (predict nl first fo)
    let cm := conflictMask ps
    ((List.range W).filter (fun i => has cm i)).map fun i => (a, i)

/-! ## 定理 -/

/-- 修正した文法の LL(1) 表の衝突は、ちょうど 2 セル：
    ① if 文の末尾（ElsePart）で else を見たとき、② 型の先頭（SimpleType）で ( を見たとき。 -/
theorem sable_conflicts :
    conflicts sable = [(nIdx .SimpleType, tIdx .lparen), (nIdx .ElsePart, tIdx .kElse)] := by
  decide +kernel

/-- 設計書のとおりの文法には、3 つめの衝突（TypedConst で ( を見たとき）がある。 -/
theorem original_conflicts :
    conflicts original =
      [(nIdx .SimpleType, tIdx .lparen), (nIdx .ElsePart, tIdx .kElse),
       (nIdx .TypedConst, tIdx .lparen)] := by
  decide +kernel

/-- 計算した表が本当に不動点であること（燃料が足りていたこと）。 -/
theorem sable_fixpoints :
    nullStep sable (nullable sable) = nullable sable ∧
    firstStep sable (nullable sable) (firstTbl sable) = firstTbl sable ∧
    followStep sable (nullable sable) (firstTbl sable) (followTbl sable) = followTbl sable := by
  decide +kernel

end Sable.LL1
