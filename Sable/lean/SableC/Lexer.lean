/-
  Lexer：文字の列から字句の列へ（Python の `sable/lexer.py`）。
  本：doc/01-syntax.md §1–§2。
  識別子と予約語は大文字小文字を区別しないので小文字に揃え、元の綴りはメッセージ用に残す。
  `{$` で始まる注釈はコンパイラ指令で、それ自体が一つの字句になる。
-/
import SableC.Source
import SableC.Real

namespace SableC

/-- 予約語。Lean の予約語と重なるものは `_` を付ける。綴りは `Kw.spelling`。 -/
inductive Kw where
  | and | array | begin | case | const | div | do_ | downto | else_ | end_ | for_ | forward
  | function | if_ | implementation | in_ | interface | mod | nil | not | of | or | packed | procedure
  | program | record | repeat_ | set | shl | shr | string | then_ | to | type_ | unit | until | uses
  | var | while_ | with_ | xor
  deriving Repr, DecidableEq, Inhabited

namespace Kw

/-- ソースでの綴り（小文字）。 -/
def spelling : Kw → String
  | .and => "and" | .array => "array" | .begin => "begin" | .case => "case" | .const => "const"
  | .div => "div" | .do_ => "do" | .downto => "downto" | .else_ => "else" | .end_ => "end"
  | .for_ => "for" | .forward => "forward" | .function => "function" | .if_ => "if"
  | .implementation => "implementation" | .in_ => "in" | .interface => "interface"
  | .mod => "mod" | .nil => "nil" | .not => "not" | .of => "of" | .or => "or" | .packed => "packed"
  | .procedure => "procedure" | .program => "program" | .record => "record" | .repeat_ => "repeat"
  | .set => "set" | .shl => "shl" | .shr => "shr" | .string => "string" | .then_ => "then"
  | .to => "to" | .type_ => "type" | .unit => "unit" | .until => "until" | .uses => "uses" | .var => "var"
  | .while_ => "while" | .with_ => "with" | .xor => "xor"

/-- 全ての予約語。 -/
def all : List Kw :=
  [.and, .array, .begin, .case, .const, .div, .do_, .downto, .else_, .end_, .for_, .forward,
   .function, .if_, .implementation, .in_, .interface, .mod, .nil, .not, .of, .or, .packed,
   .procedure, .program, .record, .repeat_, .set, .shl, .shr, .string, .then_, .to, .type_, .unit,
   .until, .uses, .var, .while_, .with_, .xor]

/-- `all` に全ての予約語がある（構成子を足して `all` を忘れると、ここで止まる）。 -/
theorem mem_all (k : Kw) : k ∈ all := by cases k <;> decide

/-- 小文字の綴りから予約語へ。 -/
def ofString? (s : String) : Option Kw := all.find? (·.spelling == s)

end Kw

/-- 区切り記号・演算子の記号。綴りは `Punct.spelling`。 -/
inductive Punct where
  | assign | le | ge | ne | dotdot | plus | minus | star | slash | eq | lt | gt
  | lparen | rparen | lbrack | rbrack | comma | semi | colon | dot | caret | at
  deriving Repr, DecidableEq, Inhabited

namespace Punct

/-- ソースでの綴り。 -/
def spelling : Punct → String
  | .assign => ":=" | .le => "<=" | .ge => ">=" | .ne => "<>" | .dotdot => ".." | .plus => "+"
  | .minus => "-" | .star => "*" | .slash => "/" | .eq => "=" | .lt => "<" | .gt => ">"
  | .lparen => "(" | .rparen => ")" | .lbrack => "[" | .rbrack => "]" | .comma => ","
  | .semi => ";" | .colon => ":" | .dot => "." | .caret => "^" | .at => "@"

/-- 長いものから順に（最長一致がこの並びの素直な走査になる）。 -/
def all : List Punct :=
  [.assign, .le, .ge, .ne, .dotdot, .plus, .minus, .star, .slash, .eq, .lt, .gt,
   .lparen, .rparen, .lbrack, .rbrack, .comma, .semi, .colon, .dot, .caret, .at]

/-- `all` に全ての記号がある。 -/
theorem mem_all (p : Punct) : p ∈ all := by cases p <;> decide

end Punct

/-- 字句の種類と値。識別子は小文字に揃えた名前、文字列は解読後の中身、指令は `{$` と `}` の間。 -/
inductive TokKind where
  | ident (name : String)
  | int (value : Int)
  /-- 実数の字句（`1.5`、`2e10`）：最も近い double のビット列。 -/
  | real (bits : Int)
  | string (value : String)
  | directive (body : String)
  | kw (k : Kw)
  | sym (s : Punct)
  | eof
  deriving Repr, BEq, Inhabited

/-- 字句：種類（と値）、書かれたとおりの綴り、位置。 -/
structure Token where
  kind : TokKind
  text : String
  pos : Pos
  deriving Repr, Inhabited

/-- 2 桁か 4 桁か 8 桁の 16 進（小文字）。 -/
def hexDigits (width n : Nat) : String :=
  let ds := (Nat.toDigits 16 n).asString
  "".pushn '0' (width - ds.length) ++ ds

/-- Python の `str.isprintable`、U+00FF までの文字で（呼ばれるのはそこまで：`pyRepr` を見よ）。 -/
def printable (c : Nat) : Bool :=
  if c < 0x20 || c == 0x7f then false
  else c < 0x7f || (0xA0 < c && c != 0xAD)

/-- Python の `repr(str)`（メッセージ用）：引用符の選び方、\\ と \t \n \r、印字できない文字の \xNN。
    `s` の文字は U+00FF まで：呼ぶのは `showChar`（U+00FF まで）と `Token.describe` だけで、
    describe される字句の綴りは ASCII（識別子、数、記号）か U+00FF までの文字列（それより上は字句解析が
    断る）。指令の字句は構文解析が読み飛ばすので describe されない。 -/
def pyRepr (s : String) : String :=
  let q := if s.contains '\'' && !s.contains '"' then '"' else '\''
  let body := s.foldl (fun acc c =>
    let n := c.toNat
    if c == q || c == '\\' then (acc.push '\\').push c
    else if c == '\t' then acc ++ "\\t"
    else if c == '\n' then acc ++ "\\n"
    else if c == '\r' then acc ++ "\\r"
    else if printable n then acc.push c
    else acc ++ "\\x" ++ hexDigits 2 n) ""
  (String.singleton q ++ body).push q

/-- メッセージでの一文字：U+00FF までは Python の repr、その上は U+XXXX。 -/
def showChar (c : Char) : String :=
  if c.toNat ≤ 255 then pyRepr (String.singleton c)
  else "U+" ++ (hexDigits 4 c.toNat).toUpper

namespace Token
/-- 予約語 `k` か。 -/
def isKw (t : Token) (k : Kw) : Bool := t.kind == .kw k
/-- 記号 `s` か。 -/
def isSym (t : Token) (s : Punct) : Bool := t.kind == .sym s
/-- メッセージでの字句の表し方。 -/
def describe (t : Token) : String := if t.kind == .eof then "end of file" else pyRepr t.text
end Token

/-- 字句解析の状態：文字の配列と、いまの添字・行・桁。 -/
structure LexState where
  s : Array Char
  i : Nat := 0
  line : Nat := 1
  col : Nat := 1

/-- 字句解析のモナド：状態と、最初の誤りで止まる `Except Diag`。 -/
abbrev LexM := StateT LexState (Except Diag)

namespace Lexer

private def pos : LexM Pos := do let st ← get; return ⟨st.line, st.col⟩

private def peek (k : Nat := 0) : LexM (Option Char) := do
  let st ← get
  return st.s[st.i + k]?

/-- いまの文字の終わりか。 -/
private def atEnd : LexM Bool := do
  let st ← get
  return st.i ≥ st.s.size

private def advance (n : Nat := 1) : LexM Unit := do
  for _ in [0:n] do
    let st ← get
    match st.s[st.i]? with
    | some '\n' => set { st with i := st.i + 1, line := st.line + 1, col := 1 }
    | some _ => set { st with i := st.i + 1, col := st.col + 1 }
    | none => set { st with i := st.i + 1 }

private def fail {α} (p : Pos) (msg : String) : LexM α := throw ⟨p, msg⟩

/-- s[a:b] -/
private def slice (a b : Nat) : LexM String := do
  let st ← get
  return String.mk (st.s.extract a b).toList

private def startsWith (lit : String) : LexM Bool := do
  let st ← get
  let cs := lit.toList
  return (List.range cs.length).all fun k => st.s[st.i + k]? == some cs[k]!

private def isHex (c : Char) : Bool := c.isDigit || ('a' ≤ c && c ≤ 'f') || ('A' ≤ c && c ≤ 'F')

private def hexVal (s : String) : Nat :=
  s.foldl (fun acc c =>
    let d := if c.isDigit then c.toNat - '0'.toNat
      else if 'a' ≤ c && c ≤ 'f' then c.toNat - 'a'.toNat + 10 else c.toNat - 'A'.toNat + 10
    acc * 16 + d) 0

private def isIdentChar (c : Char) : Bool := c.isAlphanum || c == '_'

private def isSpace (c : Char) : Bool :=
  c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == '\x0c'

/-- 指令の本文の前後から字句の間の空白（`isSpace`）だけを除く。Python の `strip(BLANKS)` と同じ
（`String.trim` は Unicode の空白の一部も除くので、`{$R+\x0b}` などで食い違った）。 -/
def trimBlanks (s : String) : String :=
  String.mk ((s.toList.dropWhile isSpace).reverse.dropWhile isSpace).reverse

/-- `f` を満たす文字を読み飛ばす（残りの文字数で抑えた繰り返し）。 -/
private def readWhile (f : Char → Bool) : LexM Unit := do
  let st ← get
  for _ in [st.i:st.s.size] do
    match ← peek with
    | some c => if f c then advance else break
    | none => break

/-- 注釈を読み飛ばす。指令ならその中身を返す。 -/
private def comment : LexM (Option String) := do
  let p ← pos
  let close ← if (← peek) == some '{' then advance; pure "}" else advance 2; pure "*)"
  let body := (← get).i
  let st ← get
  for _ in [st.i:st.s.size + 1] do
    if ← startsWith close then break
    if ← atEnd then fail p "unterminated comment"
    advance
  let text ← slice body (← get).i
  advance close.length
  if text.startsWith "$" then return some (trimBlanks (text.drop 1))
  return none

/-- 'it''s' と #13#10 を並べて書いたものは一つの文字列になる。 -/
private def string (p : Pos) : LexM String := do
  let mut out := ""
  repeat
    if (← peek) == some '\'' then
      advance
      repeat
        match ← peek with
        | none | some '\n' => fail p "unterminated string"
        | some c =>
          if c.toNat > 255 then fail p s!"character {showChar c} cannot be in a string (codes 0..255 only)"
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
          if h.isEmpty then fail p "hexadecimal digits expected after '#$'"
          pure (hexVal h)
        else do
          readWhile Char.isDigit
          if d == (← get).i then fail p "character code expected after '#'"
          pure (← slice d (← get).i).toNat!
      if code > 255 then fail p s!"character code {code} is out of range"
      out := out.push (Char.ofNat code)
    else
      break
  if out.length > 255 then fail p "string constant longer than 255 characters"
  return out

/-- 次の字句。空白と注釈を飛ばし、指令は字句として返す。 -/
def next : LexM Token := do
  repeat
    readWhile isSpace
    let c ← peek
    unless c == some '{' || (c == some '(' && (← peek 1) == some '*') do break
    let p ← pos
    if let some d ← comment then return ⟨.directive d, "{$" ++ d ++ "}", p⟩
  let p ← pos
  let start := (← get).i
  let some c ← peek | return ⟨.eof, "", p⟩
  if c.isAlpha || c == '_' then
    readWhile isIdentChar
    let text ← slice start (← get).i
    let low := text.toLower
    return ⟨(Kw.ofString? low).elim (.ident low) .kw, text, p⟩
  if c.isDigit then
    readWhile Char.isDigit
    -- "1..10" の最初の点を食べない：実数は点の後に数字がある
    let isD (o : Option Char) : Bool := match o with | some c => c.isDigit | none => false
    let mut real := false
    if (← peek) == some '.' && isD (← peek 1) then
      real := true
      advance
      readWhile Char.isDigit
    let e ← peek
    if e == some 'e' || e == some 'E' then
      let s1 ← peek 1
      if isD s1 || ((s1 == some '+' || s1 == some '-') && isD (← peek 2)) then
        real := true
        advance 2
        readWhile Char.isDigit
    let text ← slice start (← get).i
    if real then
      match Real.ofLiteral text with
      | some b => return ⟨.real b, text, p⟩
      | none => fail p "real constant out of range"
    return ⟨.int text.toNat!, text, p⟩
  if c == '$' then
    advance
    let h := (← get).i
    readWhile isHex
    if h == (← get).i then fail p "hexadecimal digits expected after '$'"
    return ⟨.int (hexVal (← slice h (← get).i)), ← slice start (← get).i, p⟩
  if c == '\'' || c == '#' then
    let v ← string p
    return ⟨.string v, ← slice start (← get).i, p⟩
  for s in Punct.all do
    if ← startsWith s.spelling then
      advance s.spelling.length
      return ⟨.sym s, s.spelling, p⟩
  fail p s!"unexpected character {showChar c}"

/-- 全ての字句（最後は `eof`）。 -/
def tokens : LexM (Array Token) := do
  let mut out := #[]
  repeat
    let t ← next
    out := out.push t
    if t.kind == .eof then break
  return out

end Lexer

/-- 改行は LF、CR LF、CR のどれでもよい（Python の universal newlines と同じ）。 -/
def normalizeNewlines (text : String) : String :=
  (text.replace "\r\n" "\n").replace "\r" "\n"

/-- 字句解析：ソースの文字列から字句の配列へ。 -/
def lex (text : String) : Except Diag (Array Token) :=
  (Lexer.tokens.run { s := (normalizeNewlines text).toList.toArray }).map (·.1)

end SableC
