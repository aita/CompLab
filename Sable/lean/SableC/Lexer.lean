/-
  Lexer：文字の列から字句の列へ（Python の `sable/lexer.py`）。
  識別子と予約語は大文字小文字を区別しないので小文字に揃え、元の綴りはメッセージ用に残す。
  `{$` で始まる注釈はコンパイラ指令で、それ自体が一つの字句になる。
-/
import SableC.Source

namespace SableC

inductive K where
  | ident | int | string | directive | keyword | sym | eof
  deriving Repr, BEq, Inhabited

/-- 字句の値：整数か文字列（識別子・予約語は小文字、文字列は解読後の中身）。 -/
inductive TokVal where
  | int (v : Int)
  | str (s : String)
  deriving Repr, BEq, Inhabited

structure Token where
  kind : K
  value : TokVal
  text : String
  pos : Pos
  deriving Repr, Inhabited

def keywords : List String :=
  ("and array begin case const div do downto else end for forward function if in " ++
   "mod nil not of or packed procedure program record repeat set shl shr string " ++
   "then to type until uses var while with xor").splitOn " "

/-- 長いものから順に（最長一致がこの並びの素直な走査になる）。 -/
def symbols : List String :=
  [":=", "<=", ">=", "<>", "..", "+", "-", "*", "/", "=", "<", ">",
   "(", ")", "[", "]", ",", ";", ":", ".", "^", "@"]

/-- Python の `repr(str)` の簡易版（メッセージ用）。 -/
def pyRepr (s : String) : String :=
  if s.contains '\'' && !s.contains '"' then "\"" ++ s ++ "\""
  else
    let body := s.foldl (fun acc c =>
      if c == '\'' then acc ++ "\\'" else if c == '\\' then acc ++ "\\\\" else acc.push c) ""
    "'" ++ body ++ "'"

namespace Token
def strVal (t : Token) : String := match t.value with | .str s => s | .int v => toString v
def isKw (t : Token) (w : String) : Bool := t.kind == .keyword && t.value == .str w
def isSym (t : Token) (s : String) : Bool := t.kind == .sym && t.value == .str s
/-- メッセージでの字句の表し方。 -/
def describe (t : Token) : String := if t.kind == .eof then "end of file" else pyRepr t.text
end Token

structure LexState where
  s : Array Char
  i : Nat := 0
  line : Nat := 1
  col : Nat := 1

abbrev LexM := StateT LexState (Except Diag)

namespace Lexer

def pos : LexM Pos := do let st ← get; return ⟨st.line, st.col⟩

def peek (k : Nat := 0) : LexM (Option Char) := do
  let st ← get
  return st.s[st.i + k]?

def advance (n : Nat := 1) : LexM Unit := do
  for _ in [0:n] do
    let st ← get
    match st.s[st.i]? with
    | some '\n' => set { st with i := st.i + 1, line := st.line + 1, col := 1 }
    | some _ => set { st with i := st.i + 1, col := st.col + 1 }
    | none => set { st with i := st.i + 1 }

def fail {α} (p : Pos) (msg : String) : LexM α := throw (p, msg)

/-- s[a:b] -/
def slice (a b : Nat) : LexM String := do
  let st ← get
  return String.mk (st.s.extract a b).toList

def startsWith (lit : String) : LexM Bool := do
  let st ← get
  let cs := lit.toList
  return (List.range cs.length).all fun k => st.s[st.i + k]? == some cs[k]!

def isHex (c : Char) : Bool := c.isDigit || ('a' ≤ c && c ≤ 'f') || ('A' ≤ c && c ≤ 'F')

def hexVal (s : String) : Nat :=
  s.foldl (fun acc c =>
    let d := if c.isDigit then c.toNat - '0'.toNat
      else if 'a' ≤ c && c ≤ 'f' then c.toNat - 'a'.toNat + 10 else c.toNat - 'A'.toNat + 10
    acc * 16 + d) 0

def isIdentChar (c : Char) : Bool := c.isAlphanum || c == '_'

partial def skipSpace : LexM Unit := do
  match ← peek with
  | some c => if c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == '\x0c' then advance; skipSpace
  | none => pure ()

/-- 注釈を読み飛ばす。指令ならその中身を返す。 -/
partial def comment : LexM (Option String) := do
  let p ← pos
  let close ← if (← peek) == some '{' then advance; pure "}" else advance 2; pure "*)"
  let body := (← get).i
  let rec loop : LexM Unit := do
    if ← startsWith close then return
    if (← get).i ≥ (← get).s.size then fail p "unterminated comment"
    advance; loop
  loop
  let text ← slice body (← get).i
  advance close.length
  if text.startsWith "$" then return some (text.drop 1).trim
  return none

partial def readWhile (f : Char → Bool) : LexM Unit := do
  match ← peek with
  | some c => if f c then advance; readWhile f
  | none => pure ()

/-- 'it''s' と #13#10 を並べて書いたものは一つの文字列になる。 -/
partial def string (p : Pos) : LexM String := do
  let mut out := ""
  repeat
    if (← peek) == some '\'' then
      advance
      repeat
        let ch ← peek
        match ch with
        | none | some '\n' => fail p "unterminated string"
        | some c =>
          advance
          if c == '\'' then
            if (← peek) == some '\'' then
              advance; out := out.push '\''; continue
            break
          out := out.push c
    else if (← peek) == some '#' then
      advance
      let d := (← get).i
      let code ← if (← peek) == some '$' then do
          advance
          readWhile isHex
          let h ← slice (d + 1) (← get).i
          -- Python では int("" or "x", 16) が例外になる。ここでは診断にする
          if h.isEmpty then fail p "character code expected after '#'"
          pure (hexVal h)
        else do
          readWhile Char.isDigit
          if d == (← get).i then fail p "character code expected after '#'"
          pure (← slice d (← get).i).toNat!
      if code > 255 then fail p s!"character code {code} is out of range"
      out := out.push (Char.ofNat code)
    else
      break
  return out

partial def next : LexM Token := do
  skipSpace
  let p ← pos
  let c ← peek
  if c == some '{' || (c == some '(' && (← peek 1) == some '*') then
    match ← comment with
    | some d => return ⟨.directive, .str d, "{$" ++ d ++ "}", p⟩
    | none => return ← next
  let start := (← get).i
  match c with
  | none => return ⟨.eof, .str "", "", p⟩
  | some c =>
    if c.isAlpha || c == '_' then
      readWhile isIdentChar
      let text ← slice start (← get).i
      let low := text.toLower
      return ⟨if keywords.contains low then .keyword else .ident, .str low, text, p⟩
    if c.isDigit then
      -- "1..10" の最初の点を食べないように数字だけ読む
      readWhile Char.isDigit
      let text ← slice start (← get).i
      return ⟨.int, .int text.toNat!, text, p⟩
    if c == '$' then
      advance
      let h := (← get).i
      readWhile isHex
      if h == (← get).i then fail p "hexadecimal digits expected after '$'"
      return ⟨.int, .int (hexVal (← slice h (← get).i)), ← slice start (← get).i, p⟩
    if c == '\'' || c == '#' then
      let v ← string p
      return ⟨.string, .str v, ← slice start (← get).i, p⟩
    for sym in symbols do
      if ← startsWith sym then
        advance sym.length
        return ⟨.sym, .str sym, sym, p⟩
    fail p s!"unexpected character {pyRepr (String.singleton c)}"

partial def tokens : LexM (Array Token) := do
  let mut out := #[]
  repeat
    let t ← next
    out := out.push t
    if t.kind == .eof then break
  return out

end Lexer

def lex (text : String) : Except Diag (Array Token) :=
  (Lexer.tokens.run { s := text.toList.toArray }).map (·.1)

end SableC
