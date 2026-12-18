# 1. 字句解析と構文解析

ソースの文字列を字句の列にするのが `lexer.py`、字句の列を構文木（`ast.py`）にするのが `parser.py` です。
構文解析器は **LL(1) の再帰下降**で、文法の規則 1 つに Python の関数が 1 つ対応します。字句を 1 つ
先読みすれば、どの規則を使うかが必ず決まります。

**決まらない場所が文法に 2 つだけあります。**どちらも Turbo Pascal と同じ読み方にわざと決めてあり、
その「ちょうど 2 つ」であることは Lean で証明してあります（[11 章 §7](11-lean.md#7-文法の-ll1-性)）。
しかも証明しようとしたら、設計書の文法には **3 つめ**が隠れていました。この章の後半はその話です。

---

## 1. 字句

`lexer.py` の `Lexer.next` が字句を 1 つずつ切り出します。字句の種類は `K` の 8 つです。

| 種類 | 例 | 値 |
|---|---|---|
| `IDENT` | `Count` | 小文字にした名前（`count`）。元の綴りは `text` に残る |
| `KEYWORD` | `BEGIN` | 小文字にした予約語（`begin`） |
| `INT` | `42`、`$FF` | 整数の値（`$` は 16 進） |
| `REAL` | `1.5`、`2e10` | 最も近い double（Python の `float`。[23 章](23-real.md)） |
| `STRING` | `'it''s'#13` | 復号した文字列 |
| `DIRECTIVE` | `{$R+}` | `$` の後ろ（`R+`） |
| `SYM` | `:=`、`..` | 記号そのもの |
| `EOF` | | |

**識別子と予約語は大文字小文字を区別しません。**字句の段で小文字に揃えるので、以降の段は綴りの違いを
知りません。元の綴りはエラーメッセージのために残しています。

```
$ cat lx5.pas
PROGRAM L;
VAR Count: INTEGER;
BEGIN
  count := 2; WRITELN(COUNT * $10)
END.
$ python3 -m sable lx5.pas --interp
32
```

識別子と数字は ASCII の文字だけです（`é` や `²` は `unexpected character` になります）。改行は LF、
CR LF、CR だけのどれでもかまいません。字句解析器が最初に全て LF に揃えるので、位置の行と桁は
どの書き方でも同じです。文字列の字句は 255 文字までで、`U+00FF` より上の文字は書けません
（Sable の文字列は 1 文字 1 バイトです）。

`end.` の後ろには注釈と空白しか書けません。何か書くと誤りです：

```
$ printf 'program p; begin end. x\n' > tr.pas
$ python3 -m sable tr.pas
tr.pas:1:23: end of file expected but 'x' found
```

予約語は `KEYWORDS` にある次の 38 語です。`True`、`False`、`MaxInt`、`Integer`、`WriteLn` などは
予約語ではなく、外側の有効範囲にあらかじめ宣言された名前です（[2 章](02-semant.md)）。

```
and array begin case const div do downto else end for forward function if in
mod nil not of or packed procedure program record repeat set shl shr string
then to type until uses var while with xor
```

**記号は最長一致**です。`SYMBOLS` を長いものから並べてあるので、先頭から順に試すだけで `:=` が `:` と
`=` に割れることはありません。数字は数字の続く限り読むので、`1..10` の最初の `.` を数の一部として
飲み込むことはありません（Sable には実数がないので、`1.5` という字句はそもそもありません）。

**文字列**は `'...'` の中で `''` が `'` 1 文字を表し、`#13` や `#$41` は文字コードで 1 文字を表します。
これらを隙間なく並べたものは 1 つの字句です（`Lexer.string`）。

```
$ python3 -c "from sable.lexer import lex
for t in lex(\"x:=a[1..2]; { c { d } (* { *) s:='it''s'#13#\$41; {\$R+,I-} \$1F\"): print(t.pos, t.kind.name, repr(t.value), repr(t.text))"
1:1 IDENT 'x' 'x'
1:2 SYM ':=' ':='
1:4 IDENT 'a' 'a'
1:5 SYM '[' '['
1:6 INT 1 '1'
1:7 SYM '..' '..'
1:9 INT 2 '2'
1:10 SYM ']' ']'
1:11 SYM ';' ';'
1:31 IDENT 's' 's'
1:32 SYM ':=' ':='
1:34 STRING "it's\rA" "'it''s'#13#$41"
1:48 SYM ';' ';'
1:50 DIRECTIVE 'R+,I-' '{$R+,I-}'
1:59 INT 31 '$1F'
1:62 EOF '' ''
```

**注釈**は `{ ... }` と `(* ... *)` の 2 通りで、**入れ子にはなりません**。上の `{ c { d }` は最初の `}`
で終わっています。同じことをプログラムで見るとこうなります。

```
$ cat lx4.pas
program L;
var x: Integer;
begin
  { outer { inner } x := 1;
  WriteLn(x)
end.
$ python3 -m sable lx4.pas --interp
1
```

注釈の本体が `$` で始まると、それは注釈ではなく**指令**の字句です（`Lexer.comment`）。`{$R+}` と
`(*$R+*)` は同じ意味です。

字句の誤りは、見つけた時点で 1 つだけ報告して止まります。

```
lx.pas:3:11: unterminated string
lx2.pas:3:11: character code 300 is out of range
lx3.pas:3:13: unexpected character '%'
p3.pas:4:10: unterminated comment
```

文字列は行をまたげません。閉じていない注釈の位置は、注釈の**始まり**です。

Python の `int()` は 4300 桁を越える 10 進の文字列を読みません。字句解析は先頭の 0 を除いた桁が
4300 を越える整数を「どの範囲よりも大きい数」として返すので、とても長いリテラルも
`integer constant out of range`、`#` の文字コードも `character code ... is out of range`（全桁）になります。

---

## 2. 指令 `{$R+}`

指令の字句は、構文解析器がどこに現れても読み飛ばします。`Parser.advance` は字句を 1 つ進めるたびに
`skip_directives` を呼び、そこで `R+` と `R-` だけを見て `self.rcheck` を切り替えます。`{$R+,I-}` の
ように `,` で並べてもよく、`R` 以外は黙って無視します。

切り替えた状態は、**そのとき作った構文木の節点**に写し取ります。範囲検査が要るのは添字 `Index`、
ポインタの参照外し `Deref`、代入 `Assign`、呼び出し `Call`（値引数と `Read` の値を検査する。`(` の所の
状態）の 4 つで、それぞれが `rcheck` という欄を持っています。
だから `{$R+}` はプログラムの途中に置けて、そこから後ろだけに効きます。

```pascal
program Toggle;
var a: array[1..3] of Integer; i: Integer;
begin
  i := 3;
  a[i] := 7;
  WriteLn('unchecked');
  (*$R+*)
  i := 4;
  a[i] := 7;
  WriteLn('not reached')
end.
```

```
$ python3 -m sable rt.pas -O0 --dump=quad
==== quad ====
function sable_main()
B0:
    %32 = 0
    %32 = 3
    %33 = addr G.a
    %34 = %32 shl 3
    %35 = %33 + %34
    store8 [%35 + -8] = 7
    %36 = addr S.0
    call __rt_write_str(%36, 0)
    call __rt_writeln()
    %32 = 4
    %37 = addr G.a
    %38 = %32 - 1
    check201 %38 <=u 2
    %39 = %38 shl 3
    %40 = %37 + %39
    store8 [%40 + 0] = 7
    %41 = addr S.1
    call __rt_write_str(%41, 0)
    call __rt_writeln()
    jump B1
B1:
    ret
$ python3 -m sable rt.pas --run
unchecked
Runtime error 201
```

1 つめの `a[i]` には検査がなく、下限 1 のぶんを番地の `-8` に畳み込んでいます。2 つめには
`check201` が付きました。

---

## 3. 文法

`parser.py` が読む文法を EBNF で書くと次のとおりです。`{ }` は 0 回以上の繰り返し、`[ ]` は省略可、
`|` は選択です。Lean の `LL1.lean` の `sable` は、これを名前のある非終端記号に展開したものです。

```
program     = "program" ident [ "(" identList ")" ] ";" [ "uses" identList ";" ] block "." EOF .
block       = { constSection | typeSection | varSection | routine } compound .
constSection= "const" constDecl { constDecl } .
constDecl   = ident ( "=" expr | ":" type "=" typedConst ) ";" .
typedConst  = expr .
typeSection = "type" ident "=" type ";" { ident "=" type ";" } .
varSection  = "var" identList ":" type ";" { identList ":" type ";" } .
type        = simpleType
            | "string" [ "[" expr "]" ]
            | [ "packed" ] "array" "[" simpleType { "," simpleType } "]" "of" type
            | "record" [ fieldList ] "end"
            | "set" "of" simpleType
            | "^" ( ident | "string" ) .
simpleType  = "(" identList ")" | simpleExpr [ ".." simpleExpr ] .
fieldList   = identList ":" type { ";" [ identList ":" type ] } .
routine     = ( "procedure" ident [ params ] | "function" ident [ params ] [ ":" typeRef ] )
              ";" ( block | "forward" ) ";" .
params      = "(" paramGroup { ";" paramGroup } ")" .
paramGroup  = [ "var" | "const" ] identList ":" typeRef .
typeRef     = ident | "string" .
compound    = "begin" stmt { ";" stmt } "end" .
stmt        = designator [ ":=" expr ]
            | compound
            | "if" expr "then" stmt [ "else" stmt ]
            | "case" expr "of" caseArms [ "else" stmt { ";" stmt } ] "end"
            | "while" expr "do" stmt
            | "repeat" stmt { ";" stmt } "until" expr
            | "for" ident ":=" expr ( "to" | "downto" ) expr "do" stmt
            | "with" designator { "," designator } "do" stmt
            | .                                             (空文)
caseArms    = caseArm [ ";" [ caseArms ] ] .            (else と end の前の ; は一つまで)
caseArm     = caseLabel { "," caseLabel } ":" stmt .
caseLabel   = expr [ ".." expr ] .
expr        = simpleExpr [ ( "=" | "<>" | "<" | "<=" | ">" | ">=" | "in" ) simpleExpr ] .
simpleExpr  = [ "+" | "-" ] term { ( "+" | "-" | "or" | "xor" ) term } .
term        = factor { ( "*" | "/" | "div" | "mod" | "and" | "shl" | "shr" ) factor } .
factor      = number | string | "nil" | designator | "not" factor | "@" designator
            | "(" expr { "," expr } ")"
            | "[" [ elem { "," elem } ] "]" .
elem        = expr [ ".." expr ] .
designator  = ( ident | "string" ) { "." ident | "[" expr { "," expr } "]" | "^" | "(" arg { "," arg } ")" } .
arg         = expr [ ":" expr [ ":" expr ] ] .
identList   = ident { "," ident } .
```

`routine` の `"forward"` は予約語で、`Parser.routine` は `self.at_kw("forward")` で見分けます。
`forward` のときは本体を `None` にして返し、名前の突き合わせは意味解析がします。関数の `":" typeRef`
を省けるのは `forward` 宣言の後の本体だけですが（Turbo Pascal と同じ）、構文はそれを知らないので、
省いてよいかは意味解析が決めます（`Routine.function` が関数か手続きかを覚えています）。以前の
`heading` は関数ならいつも `:` を求めたので、本体の `function F;` が「':' expected but ';' found」に
なっていました（[16 章](16-props.md)のバグ 21）。

`designator` の先頭の `"string"` は、`SizeOf(string)`・`SizeOf(string[5])`・`High(string)` のための
ものです。予約語 `string` を名前 `string` として読み、意味解析は組み込みの型の名前として引きます
（`string` と綴る名前は宣言できないので、ほかの名前とは混ざりません）。`type` の `"^" "string"` も同じく
`TPointer` の行き先を `string` にします。以前はどちらも名前しか読まず、`SizeOf(String)` と `^String` が
構文の誤りでした（バグ 23 と 24）。

いくつか、文法の段で決めていることがあります。

**名前の種類は決めません。**`designator` は「名前の後に `.f`、`[i]`、`^`、`(引数)` が並んだもの」で、
変数の参照も、関数の呼び出しも、型による変換 `Char(65)` も、全てこの形で読みます。`x` が変数か、
引数のない関数か、型かは、構文解析の時点では分からないからです。文も同じで、名前で始まる文は
`designator` を読んでから、`:=` が続けば代入、続かなければ手続き呼び出しです（`Parser.stmt`）。

**入れ子の深さと式の木の高さには上限があります。**構文解析も意味解析も下降も木を再帰でたどるので、
`Parser` は文・式・型・手続きの入れ子を 256 段まで（`MAX_DEPTH`、超えると `too deeply nested`）、
式の木の高さを 1000 まで（`MAX_HEIGHT`、超えると `expression too complex`）に制限します。高さも
数えるのは、`1 + x + x + ...` のような長い鎖が、入れ子でなくても長さと同じだけ深い木になるからです。
Lean 版と OCaml 版の構文解析器も同じ数え方をするので、同じ位置で同じ誤りになります。

**引数と関数の結果の型は名前だけです**（`typeRef`）。`procedure P(a: array[1..3] of Integer)` とは
書けず、先に `type` で名前を付けます。型は名前で同一性を判定するので（[2 章](02-semant.md)）、
その場で書いた型を持つ実引数はどこにも存在し得ないからです。

**演算子の優先順位は 4 段で、規則の入れ子がそのまま表しています。**`expr` → `simpleExpr` → `term` →
`factor` の順に強く結び付きます。Pascal の文法なので、普通の言語に慣れていると驚く点が 2 つあります。

- 関係演算子は最も弱く、しかも 1 つの `expr` に 1 つまでです。`x > 2 and x < 5` は
  `x > (2 and x) < 5` と読もうとして、2 つめの `<` で止まります。

  ```
  m5.pas:6:18: 'then' expected but '<' found
  ```

  `(x > 2) and (x < 5)` と括弧を付けます。
- 符号 `+` `-` は `simpleExpr` の先頭にしか書けず、**最初の項全体**に掛かります。`-1 shr 60` は
  `-(1 shr 60)` で 0 になります。項の途中の符号は書けません。

  ```
  lang1.pas:18:47: expression expected but '-' found      （7 mod -2 と書いた）
  ```

  `7 mod (-2)` と括弧を付けます。

**`/` は実数の割り算です**（[23 章](23-real.md)）。構文の上では `*` と同じ乗算の仲間で、`7 / 2` は
整数どうしでも 3.5 です。その結果を整数の変数に入れようとすると、意味解析が誤りにします。

```
m4.pas:4:3: cannot assign Real to Integer: use Trunc or Round
```

実数のリテラルは、数字の後に `.` と数字か、`e`/`E` と（符号と）数字が続くものです。`1..2` の `..` は
数字が続かないので部分範囲のままで、`1.` も実数になりません。`Write` の引数の `x:8:3` は、`arg` の
2 つ目の `:` です。

---

## 4. 1 つの規則に 1 つの関数

規則と関数はほぼ名前どおりに対応しています。

| 規則 | 関数 |
|---|---|
| `program`、`block` | `Parser.program`、`Parser.block` |
| `constDecl`、`typedConst` | `const_decl`、`typed_const` |
| `type`、`simpleType`、`typeRef` | `type_`、`simple_type`、`type_ref` |
| `routine`、`paramGroup` | `routine`、`param_group` |
| `compound`、`stmt { ";" stmt }`、`stmt` | `compound`、`stmt_seq`、`stmt` |
| `case`、`caseArm`、`caseLabel` | `case`、`case_arm`、`case_label` |
| `expr`、`simpleExpr`、`term`、`factor` | `expr`、`simple_expr`、`term`、`factor` |
| `elem`、`designator`、`arg` | `set_elem`、`designator`、`arg` |

どの関数も、今の字句（`self.tok`）を 1 つ見て、どの選択肢を取るかを決めます。たとえば `stmt` は
識別子なら代入か呼び出し、`begin` なら複合文、`if` なら if 文…と分岐し、どれでもなければ空文です。
空文は `stmt_seq` が捨てるので、`begin ; ; end` のような `;` の余りは何も生みません。

`a[i, j]` は `Index(Index(a, i), j)` として読みます。`array[0..9, 0..9] of T` も同じく
`array[0..9] of array[0..9] of T` として作るので（`Parser.type_`）、多次元の配列は配列の配列です。

誤りの扱いは単純で、**最初の誤りで止まります**。`Parser.fail` が `CompileError` を作って投げ、
`__main__.py` が `ファイル:行:桁: メッセージ` の形で出します。

```
$ python3 -m sable p2.pas
p2.pas:5:3: 'end' expected but 'x' found
```

これは `x := 1` の後の `;` を忘れたプログラムです。構文の誤りを読み飛ばして続ける回復はしていません。
意味解析の誤りは逆に、全部集めてから出します（[2 章 §10](02-semant.md#10-誤りを集める--errort)）。

---

## 5. わざと残した 2 つの衝突

LL(1) 表を作ると、2 つの規則が同じセルに入る場所が 2 つあります。`parser.py` の冒頭の注釈が
それを宣言していて、どちらもコードの中に `conflict 1`、`conflict 2` という注釈があります。

### ① `else` は最も内側の `if` に付く

`if a then if b then s1 else s2` の `else` は、外の `if` のものとも内の `if` のものとも読めます。
`ElsePart` の FOLLOW に `else` が入るので（外側の `if` の `else` が続き得るので）、`else` を見ても
「ここで `ElsePart` を空にする」か「`else stmt` を読む」かが表からは決まりません。

`Parser.stmt` は**見えたら読む**ことにしています。だから `else` は常に最も内側の `if` に付きます。
`case` の腕の中でも同じで、腕の末尾の `if` の後に `;` なしで `else` が来ると、それは `case` の
`else` ではなく `if` の `else` です。

```pascal
program DanglingElse;
var a, b: Integer;
begin
  a := 1; b := 2;
  if a = 1 then
    if b = 3 then WriteLn('b = 3')
    else WriteLn('inner else');
  case a of
    1: if b = 3 then WriteLn('b = 3')
    else WriteLn('this else belongs to the if, not to the case')
  end
end.
```

```
$ python3 -m sable de.pas --interp
inner else
this else belongs to the if, not to the case
```

`case` の `else` にしたいなら、腕の後に `;` を書きます。

### ② 型の先頭の `(` は常に列挙型

`simpleType` は `(red, green)` のような列挙型か、`lo..hi` の部分範囲型です。部分範囲の下限は
`simpleExpr` なので、`(K + 1)..9` のように `(` で始まることもあり得ます。`simpleType` の先頭で `(`
を見ても、どちらかが決まりません。

`Parser.simple_type` は `(` を見たら**必ず列挙型**として読みます。だから `(` で始まる下限は書けず、
こうなります。

```
$ cat c1.pas
program C;
const K = 2;
type R = (K + 1)..9;
begin
end.
$ python3 -m sable c1.pas
c1.pas:3:13: ')' expected but '+' found
```

括弧を外して `K + 1..9` と書けば、下限は `K + 1` です（`..` は `simpleExpr` の外にあるので、
`+` が先に結び付きます）。

```
$ cat c2.pas
program C;
const K = 2;
type R = K + 1..9;
var v: R;
begin
  v := 5; WriteLn(Low(R), ' ', High(R), ' ', v)
end.
$ python3 -m sable c2.pas --interp
3 9 5
```

どちらの衝突も Turbo Pascal と同じ解決です。先読みを 2 つ以上にしたり、規則を書き換えたりして
消すこともできますが、文法が読みにくくなるだけで得るものがないので、残しています。

---

## 6. 3 つめの衝突 — Lean が見つけたもの

LL(1) 性を Lean で証明しようとして、設計書に書いた文法をそのまま `LL1.lean` に写したところ、
衝突は 3 つありました（定理 `original_conflicts`）。3 つめは型付き定数の値です。

```
typedConst = expr | "(" typedConst { "," typedConst } ")" .
factor     = ... | "(" expr ")" | ... .
```

型付き定数の値は、式か、配列の初期値の並び `(1, 2, 3)` です。ところが式も `factor` の `"(" expr ")"`
を通って `(` で始まり得ます。`typedConst` の先頭で `(` を見ても、それが `((1 + 2) * 3)` のような
括弧付きの式なのか、`(1, 2, 3)` という並びなのかは、1 字句では決まりません。

当時の Python の `typed_const` は、`(` を見たら位置を覚えておき、最初の要素の後ろに `,` があるかを
見て、なければ覚えた位置まで巻き戻して式として読み直していました。バックトラックです。動いては
いても、「`parser.py` は LL(1) の再帰下降で、衝突は 2 つ」というこの章の主張とは食い違っていた
わけです。

直し方は、**並びを式の側に吸収する**ことでした。

```
typedConst = expr .
factor     = ... | "(" expr { "," expr } ")" | ... .
```

`(` の後に式が 1 つなら括弧付きの式、`,` で 2 つ以上続けば並び（`InitList`）です。この判断は `(` と
最初の式を読んだ**後**の `,` で行うので、LL(1) のままです。直した文法で衝突がちょうど 2 セル（①と②）
であることが、定理 `sable_conflicts` です。経緯は `lean/CERT.md` の変更履歴の最後の項目にあります。

Python 側はこの形に合わせました。`Parser.typed_const` は `self.expr()` を呼ぶだけになり、並びは
`Parser.factor` が作ります。

```python
        if self.at_sym("("):
            # factor = "(" expr {"," expr} ")": one expression is a
            # parenthesised expression, several are an aggregate.
            self.advance()
            e = self.expr()
            if self.at_sym(","):
                items: list[A.Init] = [e]
                while self.at_sym(","):
                    self.advance()
                    items.append(self.expr())
                self.sym(")")
                return A.InitList(p, tuple(items))
            self.sym(")")
            return e
```

そのぶん、並びがどこで許されるかを決める仕事は意味解析に移りました。型付き定数の値として配列の型を
期待しているときだけ並びを受け付け（`Checker.check_init`）、式の位置に現れたら誤りにします。

```pascal
program C;
const V: array[1..3] of Integer = (10, 20, 30);
      W: array[1..2] of Integer = ((1), (2));
var x: Integer;
begin
  x := (1 + 2) * 3;
  WriteLn(V[2], ' ', W[2], ' ', x)
end.
```

```
$ python3 -m sable c4.pas --interp
20 2 9
$ cat c5.pas
program C;
var x: Integer;
begin
  x := (1, 2)
end.
$ python3 -m sable c5.pas
c5.pas:4:8: a parenthesised list is only the value of a typed constant
```

2 次元の配列は並びの並びで書けます（`((1, 2, 3), (4, 5, 6))`）。代償が 1 つあり、**要素が 1 つの配列は
並びで初期化できません**。`(7)` は括弧付きの式 7 であって、並びではないからです。

```
c8.pas:4:37: cannot initialise array[1..1] of Integer with Integer
```

（`Pr: array[1..1] of Integer = (7);` と書いたもの。）

この一件は、証明が単に「正しいことを確かめる」だけでなく、**設計書と実装のずれを見つける道具**に
なった例です。人が文法を目で見て「LL(1) だ」と思っていたものが、計算させると違っていました。

---

## 参考文献

- N. Wirth, *Algorithms + Data Structures = Programs*, Prentice-Hall, 1976, 5 章。1 つの規則に 1 つの
  手続きを書く再帰下降と、Pascal の文法そのもの。
- A. V. Aho, M. S. Lam, R. Sethi, J. D. Ullman, *Compilers: Principles, Techniques, and Tools*（第 2 版）,
  4.3〜4.4 節。FIRST・FOLLOW と LL(1) 表、そして「ぶら下がり else」。
- Borland, *Turbo Pascal Reference Guide*（7.0）。`else` と型の先頭の `(` の読み方、`{$R+}` の意味は
  これに倣っています。

## 実装の地図

| | |
|---|---|
| `lexer.py` | `Lexer.next`（字句 1 つ）、`comment`（注釈と指令）、`string`（`''` と `#nn` の連結）、`KEYWORDS`、`SYMBOLS` |
| `parser.py` | 規則ごとの関数。`skip_directives`（`{$R+}`）、`stmt`（衝突①）、`simple_type`（衝突②）、`typed_const` と `factor`（3 つめの直し方） |
| `ast.py` | 構文木。節点は位置と構文だけを持ち、`eq=False` で、同じオブジェクトだけが同じキーになる |
| `source.py` | `Pos` と、全ての段が投げる `CompileError` |
| `lean/SableProof/LL1.lean` | 文法を CFG として書き、LL(1) 表の衝突を数える（[11 章 §7](11-lean.md#7-文法の-ll1-性)） |

---

[← 0. プログラムが機械語になるまで](00-pipeline.md) ／ [目次](index.md) ／ [2. 意味解析 →](02-semant.md)
