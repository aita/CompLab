/-
  Parser：文法規則ごとに一つの関数を持つ再帰下降、LL(1)（Python の `sable/parser.py`）。

  文法の LL(1) 衝突は二つだけで、どちらも Turbo Pascal と同じに解く：
    1. `if e then s` の後の `else` は常にその（最も内側の）if のもの（case の腕の中でも）；
    2. 型の始めの `(` は常に列挙型。
  名前が変数か関数か型かはここでは決めない（意味解析が引く）。
-/
import SableC.Lexer
import SableC.Ast

namespace SableC

structure PState where
  toks : Array Token
  i : Nat := 0
  rcheck : Bool := false
  nextId : Nat := 0          -- 節の通し番号
  depth : Nat := 0           -- いまの入れ子の深さ（maxDepth まで）
  h : Nat := 0               -- 最後に読んだ式の木の高さ（maxHeight まで）

abbrev ParseM := StateT PState (Except Diag)

namespace Parser
open A

/-- 再帰する段（ここ、意味解析、下降）がスタックに収まるための上限（Python の `MAX_DEPTH`、`MAX_HEIGHT`）：
    文・式・型・手続きの入れ子の深さと、式の木の高さ（1 + x + x + ... の長い鎖も木としては深い）。 -/
def maxDepth : Nat := 256
def maxHeight : Nat := 1000

def relOps : List String := ["=", "<>", "<", "<=", ">", ">="]
def addOps : List String := ["+", "-"]
def addWords : List String := ["or", "xor"]
def mulOps : List String := ["*"]
def mulWords : List String := ["div", "mod", "and", "shl", "shr"]

def tok : ParseM Token := do
  let st ← get
  return st.toks[st.i]!

def fresh : ParseM Nat := modifyGet fun st => (st.nextId, { st with nextId := st.nextId + 1 })

/-- 指令を読み飛ばす（{$R+} / {$R-} だけ意味を持つ）。 -/
partial def skipDirectives : ParseM Unit := do
  let t ← tok
  if t.kind == .directive then
    let text := t.strVal.toUpper
    for part in text.splitOn "," do
      let part := part.trim
      if part == "R+" || part == "R-" then
        modify fun st => { st with rcheck := part == "R+" }
    modify fun st => { st with i := st.i + 1 }
    skipDirectives

def advance : ParseM Token := do
  let t ← tok
  if t.kind != .eof then modify fun st => { st with i := st.i + 1 }
  skipDirectives
  return t

def fail {α} (msg : String) (pos : Option Pos := none) : ParseM α := do
  throw (pos.getD (← tok).pos, msg)

def enter : ParseM Unit := do
  modify fun st => { st with depth := st.depth + 1 }
  if (← get).depth > maxDepth then fail "too deeply nested"

def leave : ParseM Unit := modify fun st => { st with depth := st.depth - 1 }

/-- 新しい節の高さ。高すぎればその節の位置で誤り。 -/
def grow (h : Nat) (p : Pos) : ParseM Nat := do
  if h > maxHeight then fail "expression too complex" (some p)
  return h

def getH : ParseM Nat := return (← get).h
def setH (h : Nat) : ParseM Unit := modify fun st => { st with h := h }

def atKw (words : List String) : ParseM Bool := do
  let t ← tok
  return t.kind == .keyword && words.contains t.strVal

def atSym (syms : List String) : ParseM Bool := do
  let t ← tok
  return t.kind == .sym && syms.contains t.strVal

def kw (word : String) : ParseM Token := do
  unless ← atKw [word] do fail s!"'{word}' expected but {(← tok).describe} found"
  advance

def sym (s : String) : ParseM Token := do
  unless ← atSym [s] do fail s!"'{s}' expected but {(← tok).describe} found"
  advance

def ident : ParseM Name := do
  let t ← tok
  if t.kind != .ident then fail s!"identifier expected but {t.describe} found"
  let _ ← advance
  return ⟨t.pos, t.strVal, t.text⟩

partial def identList : ParseM (List Name) := do
  let mut names := #[← ident]
  while ← atSym [","] do
    let _ ← advance
    names := names.push (← ident)
  return names.toList

-- ------------------------------------------------------------------ 式

mutual

partial def expr : ParseM Expr := do
  enter
  let left ← simpleExpr
  if (← atSym relOps) || (← atKw ["in"]) then
    let t ← advance
    let h ← getH
    let r ← simpleExpr
    let e : Expr := .binary (← fresh) t.pos t.strVal left r
    setH (← grow (max h (← getH) + 1) t.pos)
    leave
    return e
  leave
  return left

partial def simpleExpr : ParseM Expr := do
  let p := (← tok).pos
  let mut sign : Option String := none
  if ← atSym ["+", "-"] then
    sign := some (← advance).strVal
  let mut e ← term
  if let some s := sign then
    e := .unary (← fresh) p s e
    setH (← grow ((← getH) + 1) p)
  while (← atSym addOps) || (← atKw addWords) do
    let t ← advance
    let h ← getH
    let r ← term
    e := .binary (← fresh) t.pos t.strVal e r
    setH (← grow (max h (← getH) + 1) t.pos)
  return e

partial def term : ParseM Expr := do
  let mut e ← factor
  while (← atSym mulOps) || (← atKw mulWords) do
    let t ← advance
    let h ← getH
    let r ← factor
    e := .binary (← fresh) t.pos t.strVal e r
    setH (← grow (max h (← getH) + 1) t.pos)
  if ← atSym ["/"] then
    fail "'/' is real division, and Sable has no Real; use 'div'"
  return e

partial def factor : ParseM Expr := do
  let t ← tok
  let p := t.pos
  if t.kind == .int then
    let _ ← advance
    let v := match t.value with | .int v => v | _ => 0
    setH 1
    return .intLit (← fresh) p v
  if t.kind == .string then
    let _ ← advance
    setH 1
    return .strLit (← fresh) p t.strVal
  if ← atKw ["nil"] then
    let _ ← advance
    setH 1
    return .nilLit (← fresh) p
  if t.kind == .ident then
    return ← designator
  if ← atSym ["("] then
    -- factor = "(" expr {"," expr} ")"：式が一つなら括弧、二つ以上なら集成体
    let _ ← advance
    let e ← expr
    if ← atSym [","] then
      let mut items := #[e]
      let mut h ← getH
      while ← atSym [","] do
        let _ ← advance
        items := items.push (← expr)
        h := max h (← getH)
      let _ ← sym ")"
      setH (← grow (h + 1) p)
      return .initList (← fresh) p items.toList
    let _ ← sym ")"
    return e
  if ← atKw ["not"] then
    let _ ← advance
    enter
    let x ← factor
    leave
    setH (← grow ((← getH) + 1) p)
    return .unary (← fresh) p "not" x
  if ← atSym ["@"] then
    let _ ← advance
    let x ← designator
    setH (← grow ((← getH) + 1) p)
    return .addrOf (← fresh) p x
  if ← atSym ["["] then
    let _ ← advance
    let mut elems := #[]
    let mut h := 0
    unless ← atSym ["]"] do
      elems := elems.push (← setElem)
      h ← getH
      while ← atSym [","] do
        let _ ← advance
        elems := elems.push (← setElem)
        h := max h (← getH)
    let _ ← sym "]"
    setH (← grow (h + 1) p)
    return .setCons (← fresh) p elems.toList
  if ← atSym ["/"] then
    fail "'/' is real division, and Sable has no Real; use 'div'"
  fail s!"expression expected but {t.describe} found"

/-- h は二つの式の高い方。 -/
partial def setElem : ParseM (Expr × Option Expr) := do
  let lo ← expr
  if ← atSym [".."] then
    let _ ← advance
    let h ← getH
    let hi ← expr
    setH (max h (← getH))
    return (lo, some hi)
  return (lo, none)

partial def designator : ParseM Expr := do
  let nm ← ident
  let mut e : Expr := .name (← fresh) nm.pos nm
  let mut h := 1
  repeat
    let p := (← tok).pos
    if ← atSym ["."] then
      let _ ← advance
      let f ← ident
      e := .field (← fresh) p e f.id
      h ← grow (h + 1) p
    else if ← atSym ["["] then
      let rc := (← get).rcheck
      let _ ← advance
      let ix ← expr
      e := .index (← fresh) p e ix rc
      h ← grow (max h (← getH) + 1) p
      while ← atSym [","] do
        let _ ← advance
        let ix ← expr
        e := .index (← fresh) p e ix rc
        h ← grow (max h (← getH) + 1) p
      let _ ← sym "]"
    else if ← atSym ["^"] then
      let _ ← advance
      e := .deref (← fresh) p e (← get).rcheck
      h ← grow (h + 1) p
    else if ← atSym ["("] then
      let _ ← advance
      let mut args := #[← arg]
      let mut ha ← getH
      while ← atSym [","] do
        let _ ← advance
        args := args.push (← arg)
        ha := max ha (← getH)
      let _ ← sym ")"
      e := .call (← fresh) p e args.toList
      h ← grow (max h ha + 1) p
    else
      break
  setH h
  return e

/-- h は式と幅の高い方。 -/
partial def arg : ParseM Arg := do
  let p := (← tok).pos
  let e ← expr
  let mut width := none
  if ← atSym [":"] then
    let _ ← advance
    let h ← getH
    width := some (← expr)
    setH (max h (← getH))
  return .mk p e width

end

-- ------------------------------------------------------------------ 型

/-- simpleType：列挙（衝突 2：`(` は常に列挙）、部分範囲、型名。 -/
def simpleType : ParseM TypeExpr := do
  let p := (← tok).pos
  if ← atSym ["("] then
    let _ ← advance
    let names ← identList
    let _ ← sym ")"
    return .tenum p names
  let lo ← simpleExpr
  if ← atSym [".."] then
    let _ ← advance
    return .tsubrange p lo (← simpleExpr)
  match lo with
  | .name _ _ nm => return .tname p nm.id
  | _ => fail "type expected" (some p)

mutual

partial def type_ : ParseM TypeExpr := do
  enter
  let t ← typeInner
  leave
  return t

partial def typeInner : ParseM TypeExpr := do
  let p := (← tok).pos
  if ← atKw ["string"] then
    let _ ← advance
    if ← atSym ["["] then
      let _ ← advance
      let n ← expr
      let _ ← sym "]"
      return .tstring p (some n)
    return .tstring p none
  if ← atKw ["packed"] then
    let _ ← advance
    unless ← atKw ["array"] do fail "'array' expected after 'packed'"
  if ← atKw ["array"] then
    let _ ← advance
    let _ ← sym "["
    let mut dims := #[← simpleType]
    while ← atSym [","] do
      let _ ← advance
      dims := dims.push (← simpleType)
    let _ ← sym "]"
    let _ ← kw "of"
    let mut elem ← type_
    for d in dims.reverse do
      elem := .tarray p d elem
    return elem
  if ← atKw ["record"] then
    let _ ← advance
    let mut fields := #[]
    if (← tok).kind == .ident then
      let names ← identList
      let _ ← sym ":"
      fields := fields.push (names, ← type_)
      while ← atSym [";"] do
        let _ ← advance
        if (← tok).kind == .ident then
          let names ← identList
          let _ ← sym ":"
          fields := fields.push (names, ← type_)
    let _ ← kw "end"
    return .trecord p fields.toList
  if ← atKw ["set"] then
    let _ ← advance
    let _ ← kw "of"
    return .tset p (← simpleType)
  if ← atSym ["^"] then
    let _ ← advance
    return .tpointer p (← ident).id
  simpleType

end

def typeRef : ParseM TypeExpr := do
  let p := (← tok).pos
  if ← atKw ["string"] then
    let _ ← advance
    return .tstring p none
  return .tname p (← ident).id

-- ------------------------------------------------------------------ 文

mutual

partial def compound : ParseM (Pos × List Stmt) := do
  let p := (← kw "begin").pos
  let stmts ← stmtSeq
  let _ ← kw "end"
  return (p, stmts)

partial def stmtSeq : ParseM (List Stmt) := do
  let mut stmts := #[← stmt]
  while ← atSym [";"] do
    let _ ← advance
    stmts := stmts.push (← stmt)
  return stmts.toList.filter fun s => match s with | .empty _ => false | _ => true

partial def stmt : ParseM Stmt := do
  enter
  let s ← stmtInner
  leave
  return s

partial def stmtInner : ParseM Stmt := do
  let t ← tok
  let p := t.pos
  if t.kind == .ident then
    let target ← designator
    if ← atSym [":="] then
      let rc := (← get).rcheck
      let _ ← advance
      return .assign p target (← expr) rc
    return .callStmt p target
  if ← atKw ["begin"] then
    let (cp, ss) ← compound
    return .compound cp ss
  if ← atKw ["if"] then
    let _ ← advance
    let cond ← expr
    let _ ← kw "then"
    let thn ← stmt
    let mut els := none
    if ← atKw ["else"] then          -- 衝突 1：最も内側の if が取る
      let _ ← advance
      els := some (← stmt)
    return .if_ p cond thn els
  if ← atKw ["case"] then
    return ← case_
  if ← atKw ["while"] then
    let _ ← advance
    let cond ← expr
    let _ ← kw "do"
    return .while_ p cond (← stmt)
  if ← atKw ["repeat"] then
    let _ ← advance
    let body ← stmtSeq
    let _ ← kw "until"
    return .repeat_ p body (← expr)
  if ← atKw ["for"] then
    let _ ← advance
    let v ← ident
    let var : Expr := .name (← fresh) v.pos v
    let _ ← sym ":="
    let lo ← expr
    let down ← if ← atKw ["to", "downto"] then pure ((← advance).strVal == "downto")
      else fail "'to' or 'downto' expected"
    let hi ← expr
    let _ ← kw "do"
    let body ← stmt
    return .for_ (← fresh) p var lo hi down body
  if ← atKw ["with"] then
    let _ ← advance
    let mut recs := #[← designator]
    while ← atSym [","] do
      let _ ← advance
      recs := recs.push (← designator)
    let _ ← kw "do"
    let body ← stmt
    return .with_ (← fresh) p recs.toList body
  return .empty p

partial def case_ : ParseM Stmt := do
  let p := (← kw "case").pos
  let e ← expr
  let _ ← kw "of"
  let mut arms := #[← caseArm]
  while ← atSym [";"] do
    let _ ← advance
    unless ← atKw ["else", "end"] do
      arms := arms.push (← caseArm)
  let mut els := none
  if ← atKw ["else"] then
    let _ ← advance
    els := some (← stmtSeq)
  let _ ← kw "end"
  return .case_ p e arms.toList els

partial def caseArm : ParseM CaseArm := do
  let p := (← tok).pos
  let mut labels := #[← caseLabel]
  while ← atSym [","] do
    let _ ← advance
    labels := labels.push (← caseLabel)
  let _ ← sym ":"
  return .mk p labels.toList (← stmt)

partial def caseLabel : ParseM (Expr × Option Expr) := do
  let lo ← expr
  if ← atSym [".."] then
    let _ ← advance
    return (lo, some (← expr))
  return (lo, none)

end

-- ------------------------------------------------------------------ 宣言

def constDecl : ParseM Decl := do
  let name ← ident
  if ← atSym [":"] then
    let _ ← advance
    let ty ← type_
    let _ ← sym "="
    -- typedConst = expr。集成体 (1, 2, 3) は factor（LL(1) にするため）
    let init ← expr
    let _ ← sym ";"
    return .const name.pos name (some ty) init
  let _ ← sym "="
  let value ← expr
  let _ ← sym ";"
  return .const name.pos name none value

def typeDecl : ParseM Decl := do
  let name ← ident
  let _ ← sym "="
  let ty ← type_
  let _ ← sym ";"
  return .type name.pos name ty

def varDecl : ParseM Decl := do
  let names ← identList
  let _ ← sym ":"
  let ty ← type_
  let _ ← sym ";"
  return .var names.head!.pos names ty

def paramGroup : ParseM Param := do
  let p := (← tok).pos
  let mut mode := "val"
  if ← atKw ["var", "const"] then
    mode := (← advance).strVal
  let names ← identList
  let _ ← sym ":"
  return ⟨p, mode, names, ← typeRef⟩

mutual

partial def block : ParseM Block := do
  let p := (← tok).pos
  let mut decls := #[]
  repeat
    if ← atKw ["const"] then
      let _ ← advance
      decls := decls.push (← constDecl)
      while (← tok).kind == .ident do decls := decls.push (← constDecl)
    else if ← atKw ["type"] then
      let _ ← advance
      decls := decls.push (← typeDecl)
      while (← tok).kind == .ident do decls := decls.push (← typeDecl)
    else if ← atKw ["var"] then
      let _ ← advance
      decls := decls.push (← varDecl)
      while (← tok).kind == .ident do decls := decls.push (← varDecl)
    else if ← atKw ["procedure", "function"] then
      decls := decls.push (← routine)
    else
      break
  let (_, body) ← compound
  return .mk p decls.toList body

partial def routine : ParseM Decl := do
  let isFn := (← advance).strVal == "function"
  let name ← ident
  let mut params := #[]
  if ← atSym ["("] then
    let _ ← advance
    params := params.push (← paramGroup)
    while ← atSym [";"] do
      let _ ← advance
      params := params.push (← paramGroup)
    let _ ← sym ")"
  let mut result := none
  if isFn then
    let _ ← sym ":"
    result := some (← typeRef)
  let _ ← sym ";"
  let body ← if ← atKw ["forward"] then do
      let _ ← advance; pure none
    else do
      enter
      let b ← block
      leave
      pure (some b)
  let _ ← sym ";"
  return .routine name.pos name params.toList result body

end

def program : ParseM Program := do
  let p := (← kw "program").pos
  let name ← ident
  if ← atSym ["("] then
    let _ ← advance
    let _ ← identList
    let _ ← sym ")"
  let _ ← sym ";"
  if ← atKw ["uses"] then
    let _ ← advance
    let _ ← identList
    let _ ← sym ";"
  let b ← block
  let _ ← sym "."
  -- '.' の後には何も書けない
  let t ← tok
  if t.kind != .eof then fail s!"end of file expected but {t.describe} found"
  return ⟨p, name.text, b⟩

end Parser

def parse (text : String) : Except Diag A.Program := do
  let toks ← lex text
  let go : ParseM A.Program := do Parser.skipDirectives; Parser.program
  return (← go.run { toks }).1

end SableC
