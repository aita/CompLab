/-
  Parser：文法規則ごとに一つの関数を持つ再帰下降、LL(1)（Python の `sable/parser.py`）。
  本：doc/01-syntax.md §3–§6（文法の LL(1) 性の証明は SableProof/LL1.lean、doc/11-lean.md §7）。

  文法の LL(1) 衝突は二つだけで、どちらも Turbo Pascal と同じに解く：
    1. `if e then s` の後の `else` は常にその（最も内側の）if のもの（case の腕の中でも）；
    2. 型の始めの `(` は常に列挙型。
  名前が変数か関数か型かはここでは決めない（意味解析が引く）。
-/
import SableC.Lexer
import SableC.Ast

namespace SableC

/-- 構文解析の状態：字句の配列と読む位置、{$R±} の状態、節の通し番号、入れ子の深さと式の高さ。 -/
structure PState where
  toks : Array Token
  i : Nat := 0
  rcheck : Bool := false
  nextId : Nat := 0          -- 節の通し番号
  depth : Nat := 0           -- いまの入れ子の深さ（maxDepth まで）
  h : Nat := 0               -- 最後に読んだ式の木の高さ（maxHeight まで）

/-- 構文解析のモナド：状態と、最初の誤りで止まる `Except Diag`。 -/
abbrev ParseM := StateT PState (Except Diag)

namespace Parser
open A

/-- 再帰する段（ここ、意味解析、下降）がスタックに収まるための上限（Python の `MAX_DEPTH`、`MAX_HEIGHT`）：
    文・式・型・手続きの入れ子の深さと、式の木の高さ（1 + x + x + ... の長い鎖も木としては深い）。 -/
def maxDepth : Nat := 256
def maxHeight : Nat := 1000

/-- 関係演算子（`in` を含む）の字句なら、その演算子。 -/
private def relOp? : TokKind → Option BinOp
  | .sym .eq => some .eq | .sym .ne => some .ne | .sym .lt => some .lt | .sym .le => some .le
  | .sym .gt => some .gt | .sym .ge => some .ge | .kw .in_ => some .in_
  | _ => none

/-- 加法演算子の字句なら、その演算子。 -/
private def addOp? : TokKind → Option BinOp
  | .sym .plus => some .add | .sym .minus => some .sub | .kw .or => some .or | .kw .xor => some .xor
  | _ => none

/-- 乗法演算子の字句なら、その演算子（`/` は含まない：Sable に実数はない）。 -/
private def mulOp? : TokKind → Option BinOp
  | .sym .star => some .mul | .sym .slash => some .rdiv | .kw .div => some .div | .kw .mod => some .mod | .kw .and => some .and
  | .kw .shl => some .shl | .kw .shr => some .shr
  | _ => none

private def tok : ParseM Token := do
  let st ← get
  return st.toks[st.i]!

private def fresh : ParseM Nat := modifyGet fun st => (st.nextId, { st with nextId := st.nextId + 1 })

/-- 指令を読み飛ばす（{$R+} / {$R-} だけ意味を持つ）。 -/
def skipDirectives : ParseM Unit := do
  repeat
    let .directive body := (← tok).kind | break
    for part in body.toUpper.splitOn "," do
      let part := Lexer.trimBlanks part
      if part == "R+" || part == "R-" then
        modify fun st => { st with rcheck := part == "R+" }
    modify fun st => { st with i := st.i + 1 }

/-- いまの字句を返して次へ進む（指令は読み飛ばす）。 -/
private def advance : ParseM Token := do
  let t ← tok
  if t.kind != .eof then modify fun st => { st with i := st.i + 1 }
  skipDirectives
  return t

/-- 読み捨てる `advance`。 -/
private def skip : ParseM Unit := discard advance

private def fail {α} (msg : String) (pos : Option Pos := none) : ParseM α := do
  throw ⟨pos.getD (← tok).pos, msg⟩

private def enter : ParseM Unit := do
  modify fun st => { st with depth := st.depth + 1 }
  if (← get).depth > maxDepth then fail "too deeply nested"

private def leave : ParseM Unit := modify fun st => { st with depth := st.depth - 1 }

/-- 入れ子の深さを数えながら `p` を読む。 -/
@[inline] private def nested {α} (p : ParseM α) : ParseM α := do
  enter
  let x ← p
  leave
  return x

/-- 新しい節の高さ。高すぎればその節の位置で誤り。 -/
private def grow (h : Nat) (p : Pos) : ParseM Nat := do
  if h > maxHeight then fail "expression too complex" (some p)
  return h

private def getH : ParseM Nat := return (← get).h
private def setH (h : Nat) : ParseM Unit := modify fun st => { st with h := h }

private def atKw (words : List Kw) : ParseM Bool := do
  match (← tok).kind with
  | .kw k => return words.contains k
  | _ => return false

private def atSym (s : Punct) : ParseM Bool := return (← tok).isSym s

private def atIdent : ParseM Bool := do
  match (← tok).kind with
  | .ident _ => return true
  | _ => return false

private def kw (word : Kw) : ParseM Token := do
  unless ← atKw [word] do fail s!"'{word.spelling}' expected but {(← tok).describe} found"
  advance

private def sym (s : Punct) : ParseM Token := do
  unless ← atSym s do fail s!"'{s.spelling}' expected but {(← tok).describe} found"
  advance

private def ident : ParseM Name := do
  let t ← tok
  let .ident id := t.kind | fail s!"identifier expected but {t.describe} found"
  skip
  return ⟨t.pos, id, t.text⟩

/-- `p { sep p }`：区切りで並んだ一つ以上。 -/
@[specialize] private def sepBy1 {α} (p : ParseM α) (sep : Punct := .comma) : ParseM (Array α) := do
  let mut xs := #[← p]
  while ← atSym sep do
    skip
    xs := xs.push (← p)
  return xs

/-- 読んだものと、そのときの式の高さ。 -/
@[inline] private def withH {α} (p : ParseM α) : ParseM (α × Nat) := do
  let x ← p
  return (x, ← getH)

private def identList : ParseM (List Name) := return (← sepBy1 ident).toList

-- ------------------------------------------------------------------ 式

mutual

/-- expr = simpleExpr [ relOp simpleExpr ] -/
partial def expr : ParseM Expr := nested do
  let left ← simpleExpr
  let t ← tok
  let some op := relOp? t.kind | return left
  skip
  let h ← getH
  let r ← simpleExpr
  let e : Expr := .binary (← fresh) t.pos op left r
  setH (← grow (max h (← getH) + 1) t.pos)
  return e

/-- simpleExpr = [ "+" | "-" ] term { addOp term } -/
partial def simpleExpr : ParseM Expr := do
  let p := (← tok).pos
  let sign : Option UnOp ← match (← tok).kind with
    | .sym .plus => skip; pure (some .pos)
    | .sym .minus => skip; pure (some .neg)
    | _ => pure none
  let mut e ← term
  if let some s := sign then
    e := .unary (← fresh) p s e
    setH (← grow ((← getH) + 1) p)
  repeat
    let t ← tok
    let some op := addOp? t.kind | break
    skip
    let h ← getH
    let r ← term
    e := .binary (← fresh) t.pos op e r
    setH (← grow (max h (← getH) + 1) t.pos)
  return e

/-- term = factor { mulOp factor } -/
partial def term : ParseM Expr := do
  let mut e ← factor
  repeat
    let t ← tok
    let some op := mulOp? t.kind | break
    skip
    let h ← getH
    let r ← factor
    e := .binary (← fresh) t.pos op e r
    setH (← grow (max h (← getH) + 1) t.pos)
  return e

/-- factor：定数、指示子、括弧と集成体、not、@、集合の構成子。 -/
partial def factor : ParseM Expr := do
  let t ← tok
  let p := t.pos
  match t.kind with
  | .int v =>
    skip
    setH 1
    return .intLit (← fresh) p v
  | .real b =>
    skip
    setH 1
    return .realLit (← fresh) p b
  | .string s =>
    skip
    setH 1
    return .strLit (← fresh) p s
  | .kw .nil =>
    skip
    setH 1
    return .nilLit (← fresh) p
  | .ident _ | .kw .string => designator     -- string は型の名前（SizeOf(string) など）
  | .sym .lparen =>
    -- factor = "(" expr {"," expr} ")"：式が一つなら括弧、二つ以上なら集成体
    skip
    let items ← sepBy1 (withH expr)
    let _ ← sym .rparen
    -- 式が一つなら括弧の中の式の高さのまま（状態の高さはもうそれ）
    let [(e, _)] := items.toList
      | do
        let h := items.foldl (fun m x => max m x.2) 0
        setH (← grow (h + 1) p)
        return .initList (← fresh) p (items.toList.map (·.1))
    return e
  | .kw .not =>
    skip
    let x ← nested factor
    setH (← grow ((← getH) + 1) p)
    return .unary (← fresh) p .not x
  | .sym .at =>
    skip
    let x ← designator
    setH (← grow ((← getH) + 1) p)
    return .addrOf (← fresh) p x
  | .sym .lbrack =>
    skip
    let elems ← if ← atSym .rbrack then pure #[] else sepBy1 (withH setElem)
    let _ ← sym .rbrack
    let h := elems.foldl (fun m x => max m x.2) 0
    setH (← grow (h + 1) p)
    return .setCons (← fresh) p (elems.toList.map (·.1))
  | _ => fail s!"expression expected but {t.describe} found"

/-- h は二つの式の高い方。 -/
partial def setElem : ParseM (Expr × Option Expr) := do
  let lo ← expr
  unless ← atSym .dotdot do return (lo, none)
  skip
  let h ← getH
  let hi ← expr
  setH (max h (← getH))
  return (lo, some hi)

/-- 指示子：名前の後に `.f`、`[i, j]`、`^`、`(引数)` が続く。 -/
partial def designator : ParseM Expr := do
  let nm ← if ← atKw [.string] then do
      let t ← advance
      pure ({ pos := t.pos, id := "string", text := t.text } : Name)
    else ident
  let mut e : Expr := .name (← fresh) nm.pos nm
  let mut h := 1
  repeat
    let p := (← tok).pos
    match (← tok).kind with
    | .sym .dot =>
      skip
      let f ← ident
      e := .field (← fresh) p e f.id f.text
      h ← grow (h + 1) p
    | .sym .lbrack =>
      let rc := (← get).rcheck
      skip
      -- a[i, j] は Index(Index(a, i), j)
      repeat
        let ix ← expr
        e := .index (← fresh) p e ix rc
        h ← grow (max h (← getH) + 1) p
        unless ← atSym .comma do break
        skip
      let _ ← sym .rbrack
    | .sym .caret =>
      skip
      e := .deref (← fresh) p e (← get).rcheck
      h ← grow (h + 1) p
    | .sym .lparen =>
      let rc := (← get).rcheck
      skip
      let args ← sepBy1 (withH arg)
      let _ ← sym .rparen
      e := .call (← fresh) p e (args.toList.map (·.1)) rc
      h ← grow (max h (args.foldl (fun m x => max m x.2) 0) + 1) p
    | _ => break
  setH h
  return e

/-- h は式と幅と小数の桁数のいちばん高いもの。 -/
partial def arg : ParseM Arg := do
  let p := (← tok).pos
  let e ← expr
  unless ← atSym .colon do return .mk p e none none
  skip
  let h ← getH
  let width ← expr
  let mut h := max h (← getH)
  let mut decimals := none
  if ← atSym .colon then
    skip
    decimals := some (← expr)
    h := max h (← getH)
  setH h
  return .mk p e (some width) decimals

end

-- ------------------------------------------------------------------ 型

/-- simpleType：列挙（衝突 2：`(` は常に列挙）、部分範囲、型名。 -/
private def simpleType : ParseM TypeExpr := do
  let p := (← tok).pos
  if ← atSym .lparen then
    skip
    let names ← identList
    let _ ← sym .rparen
    return .tenum p names
  let lo ← simpleExpr
  if ← atSym .dotdot then
    skip
    return .tsubrange p lo (← simpleExpr)
  match lo with
  | .name _ _ nm => return .tname p nm.id
  | .field _ _ (.name _ _ u) f _ => return .tname p f (some u.id)     -- U.T
  | _ => fail "type expected" (some p)

mutual

/-- 型（入れ子の深さを数える）。 -/
partial def type_ : ParseM TypeExpr := nested typeInner

/-- string、array、record、set、ポインタ、それ以外は simpleType。 -/
partial def typeInner : ParseM TypeExpr := do
  let p := (← tok).pos
  match (← tok).kind with
  | .kw .string =>
    skip
    unless ← atSym .lbrack do return .tstring p none
    skip
    let n ← expr
    let _ ← sym .rbrack
    return .tstring p (some n)
  | .kw .packed =>
    skip
    unless ← atKw [.array] do fail "'array' expected after 'packed'"
    arrayType p
  | .kw .array => arrayType p
  | .kw .record =>
    skip
    let mut fields := #[]
    if ← atIdent then
      let names ← identList
      let _ ← sym .colon
      fields := fields.push (names, ← type_)
      while ← atSym .semi do
        skip
        if ← atIdent then
          let names ← identList
          let _ ← sym .colon
          fields := fields.push (names, ← type_)
    let _ ← kw .end_
    return .trecord p fields.toList
  | .kw .set =>
    skip
    let _ ← kw .of
    return .tset p (← simpleType)
  | .sym .caret =>
    skip
    if ← atKw [.string] then                 -- ^string
      skip
      return .tpointer p "string" none
    let n ← ident
    if ← atSym .dot then                     -- ^U.T
      skip
      return .tpointer p (← ident).id (some n.id)
    return .tpointer p n.id
  | _ => simpleType

/-- `array [d1, d2, ...] of T`：多次元は入れ子の配列。 -/
partial def arrayType (p : Pos) : ParseM TypeExpr := do
  skip
  let _ ← sym .lbrack
  let dims ← sepBy1 simpleType
  let _ ← sym .rbrack
  let _ ← kw .of
  let elem ← type_
  return dims.foldr (fun d el => .tarray p d el) elem

end

/-- 引数と結果の型：型の名前か、長さのない string。 -/
private def typeRef : ParseM TypeExpr := do
  let p := (← tok).pos
  if ← atKw [.string] then
    skip
    return .tstring p none
  let n ← ident
  if ← atSym .dot then                       -- U.T
    skip
    return .tname p (← ident).id (some n.id)
  return .tname p n.id

-- ------------------------------------------------------------------ 文

mutual

/-- `begin stmtSeq end` -/
partial def compound : ParseM (Pos × List Stmt) := do
  let p := (← kw .begin).pos
  let stmts ← stmtSeq
  let _ ← kw .end_
  return (p, stmts)

/-- `;` で区切った文の並び（空文は除く）。 -/
partial def stmtSeq : ParseM (List Stmt) := do
  let stmts ← sepBy1 stmt .semi
  return stmts.toList.filter fun | .empty _ => false | _ => true

/-- 文（入れ子の深さを数える）。 -/
partial def stmt : ParseM Stmt := nested stmtInner

/-- 文の本体：先頭の字句で決まる（LL(1)）。 -/
partial def stmtInner : ParseM Stmt := do
  let t ← tok
  let p := t.pos
  match t.kind with
  | .ident _ =>
    let target ← designator
    unless ← atSym .assign do return .callStmt p target
    let rc := (← get).rcheck
    skip
    return .assign p target (← expr) rc
  | .kw .begin =>
    let (cp, ss) ← compound
    return .compound cp ss
  | .kw .if_ =>
    skip
    let cond ← expr
    let _ ← kw .then_
    let thn ← stmt
    unless ← atKw [.else_] do return .if_ p cond thn none
    skip                              -- 衝突 1：最も内側の if が取る
    return .if_ p cond thn (some (← stmt))
  | .kw .case => case_
  | .kw .while_ =>
    skip
    let cond ← expr
    let _ ← kw .do_
    return .while_ p cond (← stmt)
  | .kw .repeat_ =>
    skip
    let body ← stmtSeq
    let _ ← kw .until
    return .repeat_ p body (← expr)
  | .kw .for_ =>
    skip
    let v ← ident
    let var : Expr := .name (← fresh) v.pos v
    let _ ← sym .assign
    let lo ← expr
    unless ← atKw [.to, .downto] do fail "'to' or 'downto' expected"
    let down := (← advance).isKw .downto
    let hi ← expr
    let _ ← kw .do_
    let body ← stmt
    return .for_ (← fresh) p var lo hi down body
  | .kw .with_ =>
    skip
    let recs ← sepBy1 designator
    let _ ← kw .do_
    let body ← stmt
    return .with_ (← fresh) p recs.toList body
  | _ => return .empty p

/-- `case e of 腕 { ; 腕 } [ else 文の並び ] end` -/
partial def case_ : ParseM Stmt := do
  let p := (← kw .case).pos
  let e ← expr
  let _ ← kw .of
  let mut arms := #[← caseArm]
  while ← atSym .semi do
    skip
    unless ← atKw [.else_, .end_] do
      arms := arms.push (← caseArm)
  let els ← if ← atKw [.else_] then do skip; pure (some (← stmtSeq)) else pure none
  let _ ← kw .end_
  return .case_ p e arms.toList els

/-- case の腕：`ラベル { , ラベル } : 文`。 -/
partial def caseArm : ParseM CaseArm := do
  let p := (← tok).pos
  let labels ← sepBy1 caseLabel
  let _ ← sym .colon
  return .mk p labels.toList (← stmt)

/-- case のラベル：値か `lo..hi`。 -/
partial def caseLabel : ParseM (Expr × Option Expr) := do
  let lo ← expr
  unless ← atSym .dotdot do return (lo, none)
  skip
  return (lo, some (← expr))

end

-- ------------------------------------------------------------------ 宣言

private def constDecl : ParseM Decl := do
  let name ← ident
  if ← atSym .colon then
    skip
    let ty ← type_
    let _ ← sym .eq
    -- typedConst = expr。集成体 (1, 2, 3) は factor（LL(1) にするため）
    let init ← expr
    let _ ← sym .semi
    return .const name.pos name (some ty) init
  let _ ← sym .eq
  let value ← expr
  let _ ← sym .semi
  return .const name.pos name none value

private def typeDecl : ParseM Decl := do
  let name ← ident
  let _ ← sym .eq
  let ty ← type_
  let _ ← sym .semi
  return .type name.pos name ty

private def varDecl : ParseM Decl := do
  let names ← identList
  let _ ← sym .colon
  let ty ← type_
  let _ ← sym .semi
  return .var names.head!.pos names ty

private def paramGroup : ParseM Param := do
  let p := (← tok).pos
  let mode : ParamMode ← match (← tok).kind with
    | .kw .var => skip; pure .var
    | .kw .const => skip; pure .const
    | _ => pure .val
  let names ← identList
  let _ ← sym .colon
  return ⟨p, mode, names, ← typeRef⟩

/-- 節の予約語（const・type・var）を読み、識別子で始まる宣言を一つ以上読む。 -/
@[inline] private def declSection (decl : ParseM Decl) (decls : Array Decl) : ParseM (Array Decl) := do
  skip
  let mut decls := decls.push (← decl)
  while ← atIdent do decls := decls.push (← decl)
  return decls

/-- 手続きの見出し `procedure P(...);`・`function F(...): T;`（最後の `;` まで）。 -/
private def heading : ParseM (Name × List Param × Option TypeExpr × Bool) := do
  let isFn := (← advance).isKw .function
  let name ← ident
  let mut params := #[]
  if ← atSym .lparen then
    skip
    params ← sepBy1 paramGroup .semi
    let _ ← sym .rparen
  let mut result := none
  if isFn && !(← atSym .semi) then         -- forward の関数の本体は結果の型を省いてよい
    let _ ← sym .colon
    result := some (← typeRef)
  let _ ← sym .semi
  return (name, params.toList, result, isFn)

mutual

/-- 宣言部：const・type・var の節と手続きの宣言。`headings` なら（ユニットの interface）手続きは
    見出しだけ（Python の `Parser.decls`）。 -/
partial def decls (headings : Bool := false) : ParseM (List Decl) := do
  let mut decls := #[]
  repeat
    match (← tok).kind with
    | .kw .const => decls ← declSection constDecl decls
    | .kw .type_ => decls ← declSection typeDecl decls
    | .kw .var => decls ← declSection varDecl decls
    | .kw .procedure | .kw .function =>
      if headings then
        let (name, params, result, isFn) ← heading
        decls := decls.push (.routine name.pos name params result none isFn)
      else decls := decls.push (← routine)
    | _ => break
  return decls.toList

/-- ブロック：宣言部の後に複文。 -/
partial def block : ParseM Block := do
  let p := (← tok).pos
  let ds ← decls
  let (_, body) ← compound
  return .mk p ds body

/-- 手続き・関数の宣言（`forward` なら本体なし）。 -/
partial def routine : ParseM Decl := do
  let (name, params, result, isFn) ← heading
  let body ← if ← atKw [.forward] then do skip; pure none
    else some <$> nested block
  let _ ← sym .semi
  return .routine name.pos name params result body isFn

end

/-- '.' の後には何も書けない。 -/
private def eof : ParseM Unit := do
  let t ← tok
  if t.kind != .eof then fail s!"end of file expected but {t.describe} found"

/-- `uses A, B;` -/
private def usesClause : ParseM (List Name) := do
  let _ ← kw .uses
  let names ← identList
  let _ ← sym .semi
  return names

private def program : ParseM Program := do
  let p := (← kw .program).pos
  let name ← ident
  if ← atSym .lparen then
    skip
    let _ ← identList
    let _ ← sym .rparen
  let _ ← sym .semi
  let uses ← if ← atKw [.uses] then usesClause else pure []
  let b ← block
  let _ ← sym .dot
  eof
  return ⟨p, name.text, b, uses⟩

/-- `unit U; interface [uses] {宣言・見出し} implementation {宣言} (begin 文 end | end).`
    `ifaceOnly` なら `implementation` を読んだところで止まる（使う側はそれより先を読まない）。 -/
private def unit (ifaceOnly : Bool) : ParseM UnitDef := do
  let p := (← kw .unit).pos
  let name ← ident
  let _ ← sym .semi
  let _ ← kw .interface
  let uses ← if ← atKw [.uses] then usesClause else pure []
  let iface ← decls (headings := true)
  let _ ← kw .implementation
  if ifaceOnly then return ⟨p, name, uses, iface, none, none⟩
  let impl ← decls
  let init ← if ← atKw [.begin] then some <$> (·.2) <$> compound
    else do let _ ← kw .end_; pure none
  let _ ← sym .dot
  eof
  return ⟨p, name, uses, iface, some impl, init⟩

/-- compUnit = program | unit。 -/
private def compUnit (ifaceOnly : Bool) : ParseM CompUnit := do
  if ← atKw [.unit] then return .unit (← unit ifaceOnly)
  return .program (← program)

end Parser

/-- 構文解析：ソースの文字列からプログラムの AST へ（Python の `parse`）。最初の誤りで止まる。 -/
def parse (text : String) : Except Diag A.Program := do
  let toks ← lex text
  let go : ParseM A.Program := do Parser.skipDirectives; Parser.program
  return (← go.run { toks }).1

/-- プログラムかユニット（Python の `parse_comp_unit`）。ユニットは `ifaceOnly` なら interface だけ。
    節の通し番号は `firstId` から振り、次に使える番号も返す（1 回のコンパイルの全てのファイルで
    番号が重ならないように：意味解析の表は全てのファイルで分け合う）。 -/
def parseCompUnit (text : String) (ifaceOnly : Bool := false) (firstId : Nat := 0) :
    Except Diag (A.CompUnit × Nat) := do
  let toks ← lex text
  let go : ParseM A.CompUnit := do Parser.skipDirectives; Parser.compUnit ifaceOnly
  let (cu, st) ← go.run { toks, nextId := firstId }
  return (cu, st.nextId)

end SableC
