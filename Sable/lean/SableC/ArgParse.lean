/-
  ArgParse：Python の argparse（3.13）を、sablec が使う範囲で（SableOCaml の `pyargparse.ml` と同じ写し）。
  本：doc/17-sablec.md §1（コマンド行）。
  同じ引数を同じ意味で受け、同じものを同じ文で断る：長いオプションの一意な頭（`--du` は `--dump`）、
  値をつなげて書く形（`-ofoo`、`-o=foo`、`--k=9`）、ダッシュ 1 つのフラグの連なり（`-cO`）、`--`、
  値としての負の数、整数の値は Python の `int()`（`+9`、`1_0`、前後の空白、Unicode の数字）。

  パーサはオプション（argparse が知っている順。頭の一致と "ambiguous option" はその全てで決まる）、
  互いに排他なグループ、`nargs='?'` の位置引数 1 つで決まる。
-/

namespace SableC.ArgParse

/-- オプション：名前（`["-h", "--help"]`）と、値を取るか。 -/
structure OptSpec where
  names : List String
  takesArg : Bool
  deriving Inhabited

/-- Python の `repr(str)`（引数の誤りの文の中の値）。 -/
def pyRepr (s : String) : String :=
  let q := if s.contains '\'' && !s.contains '"' then '"' else '\''
  let hex (n : Nat) : String :=
    let d := "0123456789abcdef".toList
    String.mk [d[n / 16]!, d[n % 16]!]
  let body := s.foldl (init := "") fun acc c =>
    if c == '\\' then acc ++ "\\\\"
    else if c == '\n' then acc ++ "\\n"
    else if c == '\r' then acc ++ "\\r"
    else if c == '\t' then acc ++ "\\t"
    else if c == q then acc.push '\\' |>.push c
    else if c.toNat < 32 || c.toNat == 127 then acc ++ "\\x" ++ hex c.toNat
    else acc.push c
  String.singleton q ++ body ++ String.singleton q

/-- Unicode の十進数字（Nd）の 0 の符号位置（Python 3.13 の知るもの）。それぞれ 1..9 が続く。 -/
def digitZeros : List Nat :=
  [0x30, 0x660, 0x6F0, 0x7C0, 0x966, 0x9E6, 0xA66, 0xAE6, 0xB66, 0xBE6, 0xC66, 0xCE6, 0xD66, 0xDE6, 0xE50, 0xED0,
   0xF20, 0x1040, 0x1090, 0x17E0, 0x1810, 0x1946, 0x19D0, 0x1A80, 0x1A90, 0x1B50, 0x1BB0, 0x1C40, 0x1C50, 0xA620,
   0xA8D0, 0xA900, 0xA9D0, 0xA9F0, 0xAA50, 0xABF0, 0xFF10, 0x104A0, 0x10D30, 0x11066, 0x110F0, 0x11136, 0x111D0,
   0x112F0, 0x11450, 0x114D0, 0x11650, 0x116C0, 0x11730, 0x118E0, 0x11950, 0x11C50, 0x11D50, 0x11DA0, 0x11F50,
   0x16A60, 0x16AC0, 0x16B50, 0x1D7CE, 0x1D7D8, 0x1D7E2, 0x1D7EC, 0x1D7F6, 0x1E140, 0x1E2F0, 0x1E4F0, 0x1E950,
   0x1FBF0]

/-- 十進数字の値。 -/
def digitValue (c : Char) : Option Nat :=
  digitZeros.findSome? fun z => if z ≤ c.toNat && c.toNat ≤ z + 9 then some (c.toNat - z) else none

/-- `str.strip()` の空白。 -/
def isSpace (c : Char) : Bool :=
  let n := c.toNat
  (9 ≤ n && n ≤ 13) || (0x1c ≤ n && n ≤ 0x20) || n == 0x85 || n == 0xa0 || n == 0x1680 ||
    (0x2000 ≤ n && n ≤ 0x200a) || n == 0x2028 || n == 0x2029 || n == 0x202f || n == 0x205f || n == 0x3000

/-- Python の `int(s)`：前後の空白、符号、数字の間に 1 つずつの `_`。 -/
def pythonInt (s : String) : Option Int :=
  let cs := ((s.toList.dropWhile isSpace).reverse.dropWhile isSpace).reverse
  let (neg, cs) := match cs with
    | '-' :: r => (true, r)
    | '+' :: r => (false, r)
    | l => (false, l)
  let rec go (acc : Nat) (prevDigit : Bool) : List Char → Option Nat
    | [] => if prevDigit then some acc else none
    | '_' :: r => if prevDigit then go acc false r else none
    | c :: r => (digitValue c).bind fun d => go (acc * 10 + d) true r
  match cs with
  | [] | '_' :: _ => none
  | _ => (go 0 false cs).map fun v => if neg then -(v : Int) else v

/-- argparse の `_negative_number_matcher`：`^-\d+$|^-\d*\.\d+$`。 -/
def negativeNumber (s : String) : Bool :=
  match s.toList with
  | '-' :: r =>
    let digit (c : Char) := (digitValue c).isSome
    (!r.isEmpty && r.all digit) ||
      (match r.dropWhile digit with
       | '.' :: t => !t.isEmpty && t.all digit
       | _ => false)
  | _ => false

/-- `_parse_optional` の組：アクション（none は知らないオプション）、オプションの文字列、`=` か ""、明示の値。 -/
structure Tup where
  act : Option Nat
  ostr : String
  sep : Option String
  explicit : Option String

private def partition (s : String) : String × Option String × Option String :=
  match s.splitOn "=" with
  | a :: b :: rest => (a, some "=", some ("=".intercalate (b :: rest)))
  | _ => (s, none, none)

private def optionTuples (strs : List (String × Nat)) (s : String) : List Tup :=
  let (prefix_, sep, explicit) := partition s
  if s.length ≥ 2 && s.get ⟨1⟩ == '-' then
    strs.filterMap fun (o, i) => if o.startsWith prefix_ then some { act := some i, ostr := o, sep, explicit } else none
  else
    let short := s.take 2
    let shortArg := s.drop 2
    strs.filterMap fun (o, i) =>
      if o == short then some { act := some i, ostr := o, sep := some "", explicit := some shortArg }
      else if o.startsWith prefix_ then some { act := some i, ostr := o, sep, explicit }
      else none

/-- none：位置引数。 -/
private def parseOptional (strs : List (String × Nat)) (s : String) : Option (List Tup) :=
  if s.isEmpty || s.front != '-' then none
  else match strs.lookup s with
    | some i => some [{ act := some i, ostr := s, sep := none, explicit := none }]
    | none =>
      if s.length == 1 then none
      else
        let (o, sep, explicit) := partition s
        match sep, strs.lookup o with
        | some _, some i => some [{ act := some i, ostr := o, sep, explicit }]
        | _, _ =>
          match optionTuples strs s with
          | [] =>
            if negativeNumber s then none
            else if s.contains ' ' then none
            else some [{ act := none, ostr := s, sep := none, explicit := none }]
          | ts => some ts

/-- 読んだ結果：オプションのアクション（順に、値を取るものは値つき）、位置引数、余り（"unrecognized arguments"）。 -/
structure Parsed where
  actions : Array (Nat × Option String) := #[]
  positional : Option String := none
  extras : Array String := #[]

/-- オプションの名前（誤りの文の形：名前を `/` でつなぐ）。 -/
private def actionName (options : Array OptSpec) (i : Nat) : String := "/".intercalate options[i]!.names

/-- argparse の pattern：`O` はオプション、`-` は最初の "--"、`A` はそれ以外（"--" の後は全て A）。
    オプションの位置には、その読み方（候補）も返す。 -/
private def classifyArgs (strs : List (String × Nat)) (args : Array String) :
    Array (Option (List Tup)) × Array Char := Id.run do
  let n := args.size
  let mut optionals : Array (Option (List Tup)) := Array.mkArray n none
  let mut pattern : Array Char := Array.mkArray n 'A'
  for i in [0:n] do
    if args[i]! == "--" then
      pattern := pattern.set! i '-'
      break
    if let some ts := parseOptional strs args[i]! then
      optionals := optionals.set! i (some ts)
      pattern := pattern.set! i 'O'
  return (optionals, pattern)

/-- argparse の `consume_optional`：位置 `next` のオプション `t`（とダッシュ 1 つのフラグの連なり
    `-cO`）が受け取るアクション、次に読む位置、そして余り（知らないオプション）。 -/
private def consumeOptional (options : Array OptSpec) (strs : List (String × Nat)) (args : Array String)
    (pattern : Array Char) (next : Nat) (t : Tup) :
    Except String (Array (Nat × Option String) × Nat × Option String) := do
  let n := args.size
  let takesArg (i : Nat) := options[i]!.takesArg
  let ignored (i : Nat) (e : String) : Except String Unit :=
    throw s!"argument {actionName options i}: ignored explicit argument {pyRepr e}"
  let mut acts : Array (Nat × Option String) := #[]
  let mut act := t.act
  let mut ostr := t.ostr
  let mut sep := t.sep
  let mut explicit := t.explicit
  let mut stop := next + 1
  let mut extra : Option String := none
  -- 1 回ごとに明示の値が 1 文字以上短くなるので、値の長さ + 1 回で終わる
  let bound := (t.explicit.map String.length).getD 0 + 1
  let mut finished := false
  for _ in [0:bound] do
    match act, explicit with
    | none, _ =>
      extra := some args[next]!
      finished := true
      break
    | some i, some e =>
      if !takesArg i && ostr.get ⟨1⟩ != '-' && e != "" then
        -- ダッシュ 1 つのフラグの連なり：-cO
        if (match sep with | some s => s != "" | none => false) || e.front == '-' then ignored i e
        acts := acts.push (i, none)
        let o := "-" ++ String.singleton e.front
        match strs.lookup o with
        | some j =>
          let e := e.drop 1
          act := some j
          ostr := o
          if e.isEmpty then sep := none; explicit := none
          else if e.front == '=' then sep := some "="; explicit := some (e.drop 1)
          else sep := some ""; explicit := some e
        | none =>
          extra := some ("-" ++ e)
          finished := true
          break
      else if takesArg i then
        acts := acts.push (i, some e)
        finished := true
        break
      else ignored i e
    | some i, none =>
      if !takesArg i then acts := acts.push (i, none)
      else if next + 1 < n && pattern[next + 1]! == 'A' then
        acts := acts.push (i, some args[next + 1]!)
        stop := next + 2
      else throw s!"argument {actionName options i}: expected one argument"
      finished := true
      break
  if !finished then throw "internal error: argparse's loop over run-together flags did not finish"
  return (acts, stop, extra)

/-- argparse の `_parse_known_args`（位置引数は `nargs='?'` の 1 つ）。`check i v` は各アクションを
    受け取る順に呼ばれ（Python の `type=` と `choices=`）、その誤りで止まる。
    左から、位置引数を読めるだけ読み、次のオプションを `consumeOptional` で読む、を繰り返す。 -/
def parse (options : Array OptSpec) (groups : List (List Nat)) (check : Nat → Option String → Except String Unit)
    (argv : List String) : Except String Parsed := do
  let strs : List (String × Nat) :=
    (options.toList.enum.map fun (i, o) => o.names.map (·, i)).flatten
  let args := argv.toArray
  let n := args.size
  let (optionals, pattern) := classifyArgs strs args
  let isOption (i : Nat) := (optionals[i]!).isSome
  let skipWhile (p : Char → Bool) (k0 : Nat) : Nat := Id.run do
    let mut k := k0
    while k < n && p pattern[k]! do k := k + 1
    return k
  let slice (a b : Nat) : List String := (args.extract a b).toList
  let mut res : Parsed := {}
  let mut seen : List Nat := []
  let mut positionalsLeft := true
  let mut start := 0
  -- 最後のオプションの位置 + 1（なければ 0）
  let endOpt := (List.range n).foldl (fun e i => if isOption i then i + 1 else e) 0
  -- 位置引数を start から：ダッシュ、高々 1 つの A、ダッシュ。some stop：消費した
  let consumePositionals (start : Nat) : Option (Nat × Option String) :=
    let k := skipWhile (· == '-') start
    let hadA := k < n && pattern[k]! == 'A'
    let k := skipWhile (· == '-') (if hadA then k + 1 else k)
    if k == start && k < n && pattern[k]! == 'O' then none
    else
      let got := slice start k
      let got := if (pattern.extract start k).contains '-' then
        (match got.span (· != "--") with | (a, _ :: b) => a ++ b | (a, []) => a) else got
      some (k, got.head?)
  while start < endOpt do
    let next := ((List.range' start (n - start)).find? isOption).getD n
    let consumed := if positionalsLeft && start != next then consumePositionals start else none
    if let some (stop, v) := consumed then
      if stop > start then
        res := { res with positional := v }
        positionalsLeft := false
        start := stop
        continue
      res := { res with positional := v }
      positionalsLeft := false
    res := { res with extras := res.extras ++ (slice start next).toArray }

    -- next のオプション（とそれに連なるもの）
    let ts := (optionals[next]!).getD []
    let t ← match ts with
      | [t] => pure t
      | _ => throw s!"ambiguous option: {args[next]!} could match {", ".intercalate (ts.map (·.ostr))}"
    let (acts, stop, extra) ← consumeOptional options strs args pattern next t
    for (i, v) in acts do
      -- 互いに排他なグループ
      for g in groups do
        if g.contains i then
          for j in g do
            if j != i && seen.contains j then
              throw s!"argument {actionName options i}: not allowed with argument {actionName options j}"
      seen := i :: seen
      check i v
      res := { res with actions := res.actions.push (i, v) }
    if let some x := extra then res := { res with extras := res.extras.push x }
    start := stop
  if positionalsLeft then
    if let some (stop, v) := consumePositionals start then
      res := { res with positional := v }
      start := stop
  return { res with extras := res.extras ++ (slice start n).toArray }

end SableC.ArgParse
