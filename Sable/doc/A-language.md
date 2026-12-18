# 付録A. 言語リファレンス

Sable で書ける形の一覧です。なぜそう処理されるかは各章にあります — 字句と構文は[1 章](01-syntax.md)、
型・有効範囲・引数の渡し方は[2 章](02-semant.md)、実行時の表現は[3 章](03-quad.md)と[9 章](09-emit.md)です。

言語は Turbo Pascal（7.0）の部分集合に近いものです。違いは §10 にまとめました。この付録の出力例は
全て、実際に `python3 -m sable 例.pas --run`（qemu 上の機械語）と `--interp`（Quad IR の解釈実行器）の
両方で走らせて、同じ結果になったものです。

---

## 1. プログラムの形

```
program 名前 [ ( 名前, ... ) ] ;
[ uses 名前, ... ; ]
宣言部
begin
  文 ; 文 ; ...
end.
```

```pascal
program GcdDemo;
function Gcd(a, b: Integer): Integer;
var t: Integer;
begin
  while b <> 0 do
  begin
    t := a mod b;
    a := b;
    b := t
  end;
  Gcd := a
end;

begin
  WriteLn(Gcd(1071, 462))
end.
```

- `program` の後の `(input, output)` のような並びは、読みますが意味を持ちません。
- `uses` 節は使うユニットを並べます（§11）。
- 宣言部には `const`・`type`・`var` の節と手続き・関数を、何度でも、どの順にでも並べられます。
  名前は宣言より後でしか使えません（`^名前` だけは例外。§3）。
- `end.` の後ろには空白と注釈しか書けません（`end of file expected but 'x' found`）。

---

## 2. 字句

| | |
|---|---|
| 注釈 | `{ ... }` と `(* ... *)`。**入れ子にはなりません**（最初の閉じ記号で終わります） |
| 指令 | `{$R+}`、`{$R-}`、`(*$R+*)`。`R` 以外は無視します。`{$R+,I-}` のように並べられます。前後の空白（空白、タブ、改行、改ページ）は読み飛ばします |
| 識別子 | 英字か `_` で始まり、英数字と `_` が続く（英字と数字は ASCII のものだけ）。**大文字小文字を区別しません** |
| 整数 | `42`、`$FF`（16 進）。0..2⁶³−1。負の数は単項の `-` |
| 実数 | `1.5`、`2e10`、`1.0E-3`。小数点の後には数字が要ります（`1.` は書けません）。最も近い double に丸め、double の最大を超えると誤り（`real constant out of range`） |
| 文字列 | `'abc'`。`''` が `'` 1 文字。行をまたげません。255 文字まで。文字は U+0000..U+00FF（コード 0..255）だけ |
| 文字コード | `#65`、`#$41`。0..255。文字列と隙間なく並べて 1 つの文字列になります（`'it''s'#13#10`） |

1 文字の文字列（`'a'`、`#65`）は `Char` 型です。

ソースは UTF-8 のテキストです（そうでなければ `sable: cannot read X: not a UTF-8 text file`）。
行の終わりは LF、CR LF、CR のどれでもよく、どれも 1 つの改行です。文字列の中の `é` のような文字は
そのコード（233）の 1 バイトになります。256 文字の文字列や `'€'` は誤りです
（`string constant longer than 255 characters`、`character U+20AC cannot be in a string (codes 0..255 only)`）。

**予約語**（41 語）

```
and array begin case const div do downto else end for forward function if
implementation in interface mod nil not of or packed procedure program record
repeat set shl shr string then to type unit until uses var while with xor
```

`True`・`False`・`MaxInt`・`Integer`・`WriteLn` などは予約語ではなく、あらかじめ宣言された名前です。
同じ名前を宣言すれば隠れます。`goto` と `label` はありません。

---

## 3. 型

| 型 | 値 | 大きさ |
|---|---|---|
| `Integer`、`LongInt` | 64 ビットの符号付き整数。どちらも同じ型 | 8 |
| `Real` | IEEE 754 の binary64（C の `double`）。±0、±∞、NaN もある | 8 |
| `Byte` | `0..255` | 1 |
| `Boolean` | `False`、`True` | 1 |
| `Char` | 0..255 の文字 | 1 |
| `(Red, Green, Blue)` | 列挙型。値は 0, 1, 2, … | 1（256 個まで） |
| `lo..hi` | 部分範囲型。`lo`、`hi` は順序型の定数式 | 0..255 に収まれば 1、他は 8 |
| `array[I] of T` | 添字の型 `I` は**上下限のある**順序型（`Integer` そのものは不可） | 要素数 × `T` |
| `array[I, J] of T` | `array[I] of array[J] of T` と同じ | |
| `record f, g: T; h: U end` | レコード。フィールドは大きさに応じて揃えて配置 | |
| `set of T` | `T` の値は 0..255。**0..63 に収まれば 1 語**、他は 32 バイト | 8 か 32 |
| `^T` | `T` へのポインタ。`T` は型の名前か `string` で、後で宣言してもよい | 8 |
| `String`、`String[n]` | ShortString。先頭 1 バイトが長さ。`String` は `String[255]`。n は 1..255 | n + 1 |

- `packed` は書けますが、意味を持ちません。
- 大きさ 1 の変数は、範囲検査を切った（`{$R-}`）ときに範囲外の値を代入すると、下位 8 ビットだけが残ります
  （`Byte` の 250 に 10 を足すと 4）。変数がメモリにあってもレジスタにあっても同じです。
- 配列とレコードは 1 つあたり 64 MiB まで（`array is too large`、`record is too large`）。可変部（`case`）のあるレコードはありません。
- **型は名前で区別します**（名前による同値）。別々に書いた 2 つの `array[1..3] of Integer` は別の型
  です。順序型だけは、土台の型が同じなら互換です（`1..10` と `5..20` は代入し合えます）。
- `Real` は順序型ではありません。添字、`case`、`for` の制御変数、部分範囲、集合の要素、`Succ`・`Pred`・
  `Inc`・`Dec`・`Ord` には使えません。
- **整数は黙って実数になります**：混じった算術、実数の変数への代入、値引数と `const` 引数、関数の結果。
  **実数は黙って整数になりません**：`Trunc` か `Round` を使います（`cannot assign Real to Integer: use
  Trunc or Round`）。`var` 引数は型がちょうど同じでなければなりません。
- 順序型は型の名前で変換できます：`Char(66)`、`Integer('A')`、`Color(2)`。大きさ 1 の型（`Byte`、
  `Char`、`Boolean`、列挙型）へ広い値を変換すると、`Chr` と同じく下位 8 ビットが残ります（`Byte(300)` と
  `Chr(321)` は 44 と `'A'`）。定数式でも実行時でも同じです。

```pascal
type PNode = ^Node;                 { Node はまだ宣言していなくてよい }
     Node = record
       value: Integer;
       next: PNode
     end;
     Day = (Mon, Tue, Wed, Thu, Fri, Sat, Sun);
     Weekday = Mon..Fri;
     Grid = array[0..9, 0..9] of Integer;
```

---

## 4. 宣言

**定数**

```pascal
const N = 10;                                  { 定数式。型は式から決まる }
      Msg = 'ab' + 'cd';
      Letters = ['a'..'z', 'A'..'Z'];          { 集合の定数 }
      Consonants = Letters - ['a', 'e', 'i', 'o', 'u', 'A', 'E', 'I', 'O', 'U'];
      Primes: array[1..4] of Integer = (2, 3, 5, 7);   { 型付き定数 }
      M: array[1..2, 1..3] of Integer = ((1, 2, 3), (4, 5, 6));
      Calls: Integer = 0;
```

定数式には、リテラル、定数の名前、算術・比較・論理の演算、`Ord`・`Chr`・`Succ`・`Pred`・`Abs`・`Sqr`・
`Odd`・`UpCase`・`Length`・`SizeOf`・`Low`・`High`、型による変換が使えます。集合の定数式は、要素が定数の
構築子と集合の定数を `+`・`-`・`*` でつないだもので、コンパイル時に計算します。

**型付き定数**は、初期値を持つ静的な変数です（Turbo Pascal と同じ）。順序型なら、値は型の範囲に
入っていなければなりません（`const b: Byte = 300` は `constant out of range`）。書き換えられ、手続きの中で宣言
しても値は呼び出しをまたいで残ります。集合の型付き定数の値は集合の定数式（`const v: set of Char = ['a', 'e'];`）、
ポインタの型付き定数の値は `nil` だけです。配列の値は `( , )` で並べます。**要素が 1 つの配列は並びで初期化
できません**（`(7)` は括弧付きの式 7 になるため。[1 章 §6](01-syntax.md#6-3-つめの衝突--lean-が見つけたもの)）。

**変数**

```pascal
var i, j: Integer;
    a, b: array[1..3] of Integer;      { a と b は同じ型 }
```

**局所変数はゼロで始まります**（数は 0、文字列は空、ポインタは `nil`、集合は空）。主プログラムの
変数も同じです。

**手続きと関数**

```pascal
procedure Swap(var x, y: Integer);
var t: Integer;
begin
  t := x; x := y; y := t
end;

function Max(a, b: Integer): Integer;
begin
  if a > b then Max := a else Max := b
end;
```

| 引数の書き方 | 意味 |
|---|---|
| `x: T` | 値渡し。集成体（配列・レコード・文字列・大きい集合）は呼ばれた側が写しを持つ |
| `var x: T` | 参照渡し。実引数は変数で、型は仮引数と同じでなければならない（文字列は、実引数の最大長が仮引数の最大長以上なら長さが違ってよい。`var s: string` に `string[3]` は渡せない） |
| `const x: T` | 値渡しと同じ意味だが、集成体を写さずに番地で渡す（文字列は、実引数の最大長が仮引数と違えば、仮引数の最大長で切り、`High(s)` まで 0 で埋めた写しを渡す。`var` の文字列引数も写す） |

- 引数の型は**名前**（か `string`）で書きます。`array[...] of T` をその場で書くことはできません。
- 引数の数に制限はありません。8 個目まではレジスタ（RISC-V なら `a0`〜`a7`）で、9 個目からはスタックで
  渡します（[7章 §5](07-select.md)）。
- 関数の結果は**関数の名前に代入**して決めます。入れ子の手続きの中からも代入できます。結果も
  局所変数と同じく 0（文字列なら空）で始まります。
- 関数が返せるのは、スカラー（順序型、小さい集合）・ポインタ・文字列です。
- 関数を文として呼んで、値を捨てることもできます。
- 手続きは**入れ子にでき**、内側から外側の変数と引数を読み書きできます。再帰も相互再帰もできます。
- `forward` 宣言（`procedure P(n: Integer); forward;`）で、本体より先に名前と引数だけを宣言できます。
  後で同じ名前の本体を書きます。相互再帰で、先に呼ぶ側を前に置きたいときに使います。本体では
  Turbo Pascal と同じく引数の並びと関数の結果の型を省けます（`function F; begin ... end;`。省いた本体が
  `forward` 宣言のない関数なら `the function 'F' needs a result type`）。書くなら `forward` 宣言と同じ名前・
  渡し方・型でなければなりません（`'P' does not match its forward declaration`）。同じ名前の本体を
  2 度書くと `'P' is already declared in this scope` です。`forward` 宣言を 2 度書いても同じです。
- 関数の中では関数の名前が結果を表すので、関数と同じ名前の引数や局所の宣言は書けません
  （`function f(f: Integer): Integer` は `'f' is already declared in this scope`）。同じ名前の引数を 2 つ
  書くのも同じ誤りです。
- `const` 引数には代入できません（`cannot assign to the const parameter 'c'`。フィールドや要素も、`with` で見せたフィールドも）。
  `var` 引数として渡すことも、`Read`・`Inc`・`Dec`・`New`・`Str` で書き換えることも、`for` の制御変数に
  することもできません（`cannot modify the const parameter 'c'`）。
- `const` の文字列引数は、実引数の最大長が仮引数とちょうど同じ変数なら番地渡しなので、呼ばれた側は
  別名（同じ変数を `var` 引数や大域変数として）を通した後からの書き込みを見ます。それ以外の実引数
  （長さの違う文字列、式、定数、`var` の文字列引数）では、呼んだときに仮引数の最大長で切った写しです。

---

## 5. 文

```
変数 := 式
手続き名 [ ( 引数, ... ) ]
begin 文 ; ... end
if 条件 then 文 [ else 文 ]
case 式 of ラベル, ... : 文 ; ... [ else 文 ; ... ] end
while 条件 do 文
repeat 文 ; ... until 条件
for 変数 := 式 to 式 do 文            （downto も）
with レコード, ... do 文
（空文）
```

- `else` は**最も内側の `if`** に付きます。`case` の腕の末尾の `if` に `;` なしで `else` を続けると、
  それは `case` の `else` ではありません。
- `case` のラベルは順序型の定数か `lo..hi` で、重なると誤りです。`lo > hi` の範囲も誤りです
  （`empty range in a case label`）。選択子の型に入らないラベル（`Byte` の選択子に `300`）も誤りです
  （`constant out of range`）。選択子の型は式の型なので、`b: Byte` の `case Succ(b) of 256:` も、
  `{$R-}` の下で `Succ(b)` が実際に 256 になるとしても誤りです（`Succ` の型は `b` と同じ `Byte`。
  256 と比べたいなら `case Ord(b) + 1 of`）。どの腕にも当たらず `else` もなければ、何も
  しません。
- `for` の制御変数は、順序型の単純な変数（`var` 引数や型付き定数でないもの）です。上限は
  最初に 1 回だけ評価します。ループの後の制御変数は、1 回以上回れば上限の値、1 回も回らなければ
  下限の値です（Turbo Pascal では未定義）。制御変数が大きさ 1 の型（`Byte`、`Char` など）で上限が
  `Integer` なら、上限は制御変数の型に変換します（下位 8 ビット。Turbo Pascal と同じ）。`b: Byte` で
  `for b := 0 to 259` は 0..3 の 4 回で、終わらないことはありません。
- `with` のレコードは文の初めに 1 回だけ求めます。`with p^ do` の本体で `p` を変えても、本体の
  フィールドは初めのレコードのものです。
- `Break`、`Continue` はループの中でだけ使えます。`Exit` は手続きから戻ります（主プログラムなら
  終了します）。
- 代入できるのは、変数・引数・フィールド・配列や文字列の要素・`p^`・関数の結果です。レコードや配列も
  まるごと代入できます（同じ型どうし）。文字列への代入は、入りきらない部分を切り捨てます。文字列の
  定数や関数の結果の要素（`Msg[1]`、`F[1]`）には代入できません（`cannot assign to this expression`）。

---

## 6. 式

**優先順位**（上ほど強く結び付く）

| | 演算子 | |
|---|---|---|
| 1 | `not`、`@` | 単項 |
| 2 | `*`、`div`、`mod`、`and`、`shl`、`shr` | 乗算の仲間 |
| 3 | `+`、`-`、`or`、`xor` | 加算の仲間。先頭の単項 `+` `-` もここ |
| 4 | `=`、`<>`、`<`、`<=`、`>`、`>=`、`in` | 関係。**連ねられません** |

同じ段の演算子は左から結び付きます。

**Pascal の優先順位で気を付けること**

- 関係演算子は `and` `or` より**弱い**ので、`x > 2 and x < 5` は誤りです。`(x > 2) and (x < 5)` と
  書きます。
- 単項の `-` は、式の**先頭にだけ**書けて、**最初の項全体**に掛かります。`-1 shr 60` は
  `-(1 shr 60)` = 0 です。`7 mod -2` や `a * -b` は書けないので、`7 mod (-2)` と括弧を付けます。

**整数の演算** は 64 ビットの 2 の補数で、桁あふれは黙って折り返します（`MaxInt + 1` は最小の整数）。

| | |
|---|---|
| `div` | 0 に向かって切り捨て：`-7 div 2` = −3 |
| `mod` | 符号は被除数に従う：`-7 mod 2` = −1、`7 mod (-2)` = 1 |
| `shl`、`shr` | シフト量は 64 で割った余り（`1 shl 64` = 1）。`shr` は論理シフト |
| `and`、`or`、`xor`、`not` | 整数ならビットごと |

**実数の演算**（[23 章](23-real.md)）

| | |
|---|---|
| `+`、`-`、`*` | 片方が実数なら、もう片方の整数を実数にしてから。IEEE 754 の最近接偶数への丸め |
| `/` | **いつも実数の割り算**：`7 / 2` = 3.5。0 で割ると ±∞ か NaN（エラーにはならない） |
| `div`、`mod` | 整数だけ（`'div' is integer division; '/' divides reals`） |
| 比較 | `=`、`<>`、`<`、`<=`、`>`、`>=`。整数と混ぜられる。NaN との比較は `<>` だけが真。`-0.0 = 0.0` は真 |

桁あふれは ∞、小さすぎる結果は 0 か非正規数になり、どれもエラーにはなりません。実数の定数式も
コンパイル時に計算します。結果が ∞ か NaN になる定数式は誤りです。

**論理演算** は、`Boolean` どうしなら短絡評価です（`and` は左が偽なら右を評価しません）。

**比較** は、順序型どうし（土台の型が同じもの）、文字列どうし（`Char` も混ぜられる。バイトの辞書順）、
ポインタどうし（`=`、`<>` だけ）、集合どうし（`=`、`<>`、`<=` は部分集合、`>=` は上位集合）でできます。

**集合**

```pascal
s := [1, 3, 5..9];            { 構築子。要素は定数でなくてもよい }
s := [i, j..k];               { 集合の範囲の外の値は何も加えない }
s := s + [0] - [5..8];        { 和、差。* は積 }
if c in ['a'..'z'] then ...
```

集合の範囲（小さい集合なら 0..63、他は 0..255）の外の要素は、何も加えません（Turbo Pascal と同じ）。
定数の要素が集合の型の範囲の外なら、コンパイル時の誤りです（`constant set element out of range`）。

**文字列**：`+` で連結します（結果は `String`、255 文字まで。定数どうしの連結が 255 文字を超えると
誤り）。`Char` どうしも連結です（`c + c` は 2 文字の文字列）。`s[i]` は `Char` で、`s[0]` は長さのバイトです。`i` が定数なら 0..最大長でなければなりません
（`constant index out of range`）。

**ポインタ**：`New(p)` で確保し、`p^` で指す先を読み書きします。`@x` は変数 `x` の番地です。`nil` は
どのポインタ型にも代入できます。

---

## 7. 組み込み手続きと関数

| 名前 | 形 | |
|---|---|---|
| `Write`、`WriteLn` | `WriteLn(式, 式:幅, 式:幅:桁, ...)` | 整数・実数・文字・真偽値（`TRUE`/`FALSE`）・文字列を書く。`:幅` で右詰め。`:桁` は実数だけ（§8）。列挙型は書けない |
| `Read`、`ReadLn` | `Read(変数, ...)` | 整数・文字・文字列を読む。`ReadLn` はその後、行の残りを捨てる |
| `Inc`、`Dec` | `Inc(x)`、`Inc(x, n)` | 順序型の変数を n（既定 1）増減 |
| `Ord`、`Chr` | | 順序の値、その値の文字 |
| `Succ`、`Pred` | | 次、前の値 |
| `Low`、`High` | `Low(型か変数)` | 順序型・配列の添字・文字列（`0` と最大長）の上下限 |
| `SizeOf` | `SizeOf(型か変数)` | バイト数。型は名前のほか `string`、`string[n]` とも書ける |
| `Abs`、`Sqr`、`Odd` | | 絶対値、2 乗、奇数か。`Abs`・`Sqr` は実数なら実数 |
| `Sqrt`、`Ln` | | 平方根、自然対数。負の数（`Ln` は 0 も）と NaN は実行時エラー 207 |
| `Sin`、`Cos`、`ArcTan`、`Exp` | | 引数はラジアン。どれも誤差 1 ulp 以内（23 章 §7） |
| `Trunc`、`Round` | | 実数を整数に。`Trunc` は 0 方向、`Round` は最も近い整数で、ちょうど半分は 0 から遠い方（`Round(2.5)` = 3、`Round(-2.5)` = −3）。整数の範囲の外と NaN は実行時エラー 207 |
| `Int`、`Frac` | | 整数部（実数のまま、0 方向）と小数部。`Int(-0.5)` は −0 |
| `Pi` | | π に最も近い double |
| `Length` | `Length(s)` | 文字列の長さ |
| `Copy` | `Copy(s, i, n)` | i 文字目からの n 文字。範囲外は切り詰める |
| `Pos` | `Pos(sub, s)` | `sub` が最初に現れる位置。なければ 0 |
| `Str` | `Str(n, s)`、`Str(x:幅:桁, s)` | 整数か実数を文字列にして文字列変数に入れる。書式は `Write` と同じ |
| `UpCase` | `UpCase(c)` | 英小文字を大文字に（`Char` だけ） |
| `New`、`Dispose` | `New(p)` | ゼロで埋めた領域を確保。`Dispose` は何もしない |
| `Halt` | `Halt`、`Halt(n)` | 終了コード n（既定 0）で終わる |
| `Break`、`Continue`、`Exit` | | ループを抜ける、次の周へ、手続きから戻る |

`Concat` はありません（`+` を使います）。`Inc`・`Dec`・`Succ`・`Pred` は範囲を検査しません。

```pascal
program Lang;
const T: Integer = 5;
var s: String[10]; n: Integer; c: Char; p: ^Integer;

function Twice(x: Integer): Integer;
begin
  Twice := 2 * x
end;

begin
  T := T + 1;
  WriteLn('T=', T);
  s := 'hello';
  WriteLn(Ord(s[0]), ' ', s[1], ' ', s < 'help', ' ', 'abc' = 'abc');
  n := MaxInt;
  n := n + 1;
  WriteLn(n);
  WriteLn(-7 div 2, ' ', -7 mod 2, ' ', 7 mod (-2));
  WriteLn(n:25, '|', 'ab':4, '|', True:6, '|');
  Twice(3);
  New(p); p^ := 42; WriteLn(p^); Dispose(p);
  c := 'z'; WriteLn(Succ(c), Pred('b'), UpCase('q'), Chr(Ord('A') + 2));
  WriteLn(Low(n), ' ', High(Byte));
  Halt(3);
  WriteLn('not here')
end.
```

```
$ python3 -m sable lang.pas --run; echo "exit=$?"
T=6
5 h TRUE TRUE
-9223372036854775808
-3 -1 1
     -9223372036854775808|  ab|  TRUE|
42
{aQC
-9223372036854775808 255
exit=3
```

---

## 8. 入出力

入出力は標準入力と標準出力だけです。ファイルはありません。

- `Read` で実数は読めません（`cannot read a Real`）。
- `Read(n)`（整数）：空白（空白・タブ・CR・LF）を読み飛ばし、`+` か `-` を 1 つ許し、数字の並びを
  読みます。数字がなければ実行時エラー 106 です。64 ビットの整数に入らない数（`-9223372036854775808`
  より小さいか `9223372036854775807` より大きい）も 106 です。`{$R+}` の下で部分範囲型の変数に読むと、
  代入と同じく範囲を検査します（201）。
- `Read(c)`（文字）：1 バイト読みます。入力が尽きていれば `#26` です。
- `Read(s)`（文字列）：改行の手前まで、ただし最大長まで読みます。改行は読みません。
- `ReadLn`：引数を読んだ後、次の改行までを捨てます。

```pascal
program ReadSum;
var n, x, i, s: Integer; name: string;
begin
  ReadLn(name);
  Read(n);
  s := 0;
  for i := 1 to n do begin Read(x); s := s + x end;
  WriteLn('hello ', name, ', sum = ', s)
end.
```

```
$ printf 'Sable\n4\n10 20 30 -5\n' | python3 -m sable examples/readsum.pas --run
hello Sable, sum = 55
```

**実数の書式**（Turbo Pascal と同じ形）

| 書き方 | 形 | 例（x = 1.5） |
|---|---|---|
| `x` | 幅 17 の指数表記。仮数は小数点の後 10 桁、指数は 2 桁以上 | ` 1.5000000000E+00` |
| `x:w` | 幅 w の指数表記。小数点の後は w − 7 桁（1〜16 桁） | `x:10` は ` 1.500E+00` |
| `x:w:d` | 小数点の後 d 桁の固定小数点（d = 0 なら小数点なし）。足りなければ左を空白で埋める | `x:8:3` は `   1.500` |

指数表記の先頭は、負なら `-`、そうでなければ空白です。値は**正確な 2 進の値を 10 進に直して、
最近接偶数で丸め**ます（C の `printf` と同じ）。`0.1 + 0.2` は ` 3.0000000000E-01`、`2.5:0:0` は `2`、
`3.5:0:0` は `4` です。∞ と NaN は `+Inf`、`-Inf`、`NaN` と書きます（幅で右詰め）。

```
$ python3 -m sable examples/realarith.pas --run | head -6
-7.5000000000E-01 3.7500000000E+00-3.3750000000E+00-6.6666666667E-01
 8.5000000000E+00 5.5000000000E+00-1.5750000000E+01 3.5000000000E+00 3.5000000000E+00
 3.3333333333E-01
 3.0000000000E-01FALSETRUE
 1.5E+00| 1.5E+00| 1.5E+00| 1.500E+00|        1.5000000000000000E+00
2|1.5|   1.500|  -2.250|1.50000|2|4
```

出力はランタイムの中で 4096 バイトずつまとめて書き出し、終了するときに残りを書き出します。

---

## 9. 実行時エラー

実行時エラーが起きると、標準出力に `Runtime error N` と書き、終了コード N で終わります。番号は
Turbo Pascal と同じです。

| N | 意味 | いつ検査するか |
|---|---|---|
| 200 | 0 による `div`・`mod` | 常に |
| 201 | 範囲外 | `{$R+}` のとき：配列と文字列の添字、部分範囲型・列挙型への代入・値引数・`Read` |
| 203 | ヒープが足りない | 常に（`New` が `brk` でメモリを広げられなかったとき） |
| 204 | `nil` の参照外し | `{$R+}` のとき：`p^` |
| 207 | 不正な浮動小数点の演算 | 常に：負の数（か NaN）の `Sqrt`、0 以下（か NaN）の `Ln`、整数の範囲の外か NaN の `Trunc`・`Round` |
| 106 | 数でない入力 | 常に（`Read` で整数を読むとき。64 ビットに入らない数も） |

```
$ python3 -m sable examples/divzero.pas --run; echo "exit=$?"
start
Runtime error 200
exit=200
$ python3 -m sable examples/errors.pas --run; echo "exit=$?"
before
Runtime error 201
exit=201
$ python3 -m sable nilp.pas --run; echo "exit=$?"
go
Runtime error 204
exit=204
$ printf 'abc\n' | python3 -m sable rd.pas --run; echo "exit=$?"
Runtime error 106
exit=106
```

（`nilp.pas` は `{$R+}` の下で `nil` のポインタ `p` の `p^` を書くもの、`rd.pas` は `Read(n)` で整数を
読むものです。）

範囲の検査は `{$R+}` から後ろ、`{$R-}` までに書いた式にだけ付きます。文字列の添字は、今の長さでは
なく**最大長**と比べます。`{$R+}` でも、`Inc`・`Dec`・`Succ`・`Pred` の結果は検査しません。

配列の添字が定数で範囲外なら、`{$R+}` がなくてもコンパイル時の誤りです。0 による割り算も、定数式なら
コンパイル時に見つかります。

---

## 10. Turbo Pascal との違い

**同じ書き方で、意味が違うもの**

| | Turbo Pascal | Sable |
|---|---|---|
| `Integer` | 16 ビット | **64 ビット**。`LongInt` も同じ型。`MaxInt` = `MaxLongInt` = 2⁶³ − 1 |
| 局所変数の初期値 | 不定 | **0**（空文字列、`nil`、空集合） |
| `for` の後の制御変数 | 不定 | 上限（回らなければ下限） |
| `Dispose` | 領域を返す | 何もしない（ヒープは積み上げるだけ） |

**ないもの**

- `Single`・`Double`・`Extended`・`Comp`（実数は `Real` だけ。Turbo Pascal の 6 バイトの `Real` ではなく
  8 バイトの double なので、末尾の桁は Turbo Pascal と違います）。実数の `Read`
- ファイルと `Text`（入出力は標準入出力だけ）
- ユニットの implementation の `uses` 節、`.tpu` のような中間ファイル（§11）
- `goto` と `label`、可変部のあるレコード、手続き型の変数と引数、開いた配列引数
- `Concat`（`+` を使う）。`Insert`・`Delete`・`Val`・`FillChar`・`Move`・`Random`・`Include`・`Exclude`
  なども、§7 の表にないものはありません
- 配列やレコードを返す関数
- 要素が 1 つの配列の型付き定数
- 256 段を超える式や文の入れ子（`too deeply nested`）、高さが 1000 を超える式の木
  （`expression too complex`）
- `{$R}` 以外のコンパイラ指令
- 入れ子の注釈（これは Turbo Pascal も同じです）

**誤りになる書き方の例**（実際のメッセージ）

```
m1.pas:2:8: 'single' is not a type
m1.pas:4:14: 'Concat' is not declared
m4.pas:4:3: cannot assign Real to Integer: use Trunc or Round
v3.pas:3:13: a function returns a scalar, a pointer or a string
v3.pas:5:8: string length must be a constant in 1..255
v3.pas:7:11: integer constant out of range
v1.pas:2:14: array index must be a bounded ordinal type
v1.pas:4:8: set elements must have ordinal values in 0..255
v1.pas:5:8: array is too large
v2.pas:2:17: 'end' expected but 'case' found
```

（順に、`var x: Single`、`Concat('a', 'b')`、整数の変数への `x := 7 / 2`、配列を返す関数、
`String[300]`、`9223372036854775808`、`array[Integer]`、`set of Integer`、`array[1..10000000] of Integer`、
可変部のあるレコード、を書いたものです。）

---

## 11. ユニット

プログラムを複数のファイルに分けられます。仕様は[付録 B](B-units-dynlink.md) の §1、実装は
[14 章](14-units.md)です。

```
unit 名前 ;
interface
[ uses 名前, ... ; ]
定数・型・変数の宣言と、手続き・関数の見出し（本体なし）
implementation
宣言部（手続き・関数の本体はここ）
[ begin 文 ; ... ] end.
```

```pascal
unit Stack;                       { stack.pas }

interface

const Max = 100;
type  Item = Integer;
var   Depth: Integer;
procedure Push(x: Item);
function  Pop: Item;

implementation

var store: array[1..Max] of Item; { 外からは見えない }

procedure Push(x: Item);          { interface の見出しを字句まで同じに繰り返す }
begin
  Depth := Depth + 1; store[Depth] := x
end;

function Pop: Item;
begin
  Pop := store[Depth]; Depth := Depth - 1
end;

begin                             { 初期化部（なくてもよい） }
  Depth := 0
end.
```

```pascal
program Main;
uses Stack;
begin
  Push(3); Push(4); WriteLn(Pop, ' ', Stack.Depth)
end.
```

```
$ python3 -m sable main.pas --run
4 1
```

- **ファイル**：ユニット `Stack` は `stack.pas`（名前を小文字にしたもの）に書きます。`uses` を書いた
  ソースと同じディレクトリ、次に `-I DIR` で与えたディレクトリの順に探します。
- **見えるもの**：`uses A, B` で、A と B の interface が宣言した名前が見えます。後に書いた B の名前が A の
  同じ名前を隠し、自分の宣言は両方を隠します。implementation の宣言と、A が `uses` しているユニットの
  名前は見えません。
- **修飾名**：`Stack.Depth`、`Stack.Push(3)`、`var s: Stack.Item` のように、ユニット名で修飾しても書け
  ます。ユニット名が局所変数などに隠されていれば、`Stack.x` はただのフィールド参照です。
- **見出し**：interface の手続き・関数は、implementation に、引数の名前・渡し方・型の名前まで同じ見出しで
  本体を書きます。本体がなければ誤りです。
- **変数**：ユニットの最上位の変数は、主プログラムの変数と同じく 0 で始まり、常にメモリにあります。
- **初期化**：主プログラムの本体の前に、使うユニットの初期化部が走ります。各ユニットは、自分の使う
  ユニットの後に、1 回だけ初期化されます（ダイヤモンド型に使われても 1 回）。
- **型**：同じユニットの型は、どのユニットから見ても同じ 1 つの型です。
- **コンパイル**：`python3 -m sable main.pas --run` は使うユニットを全てコンパイルし、ユニットごとの
  `.s` を書いてからリンクします。`python3 -m sable -c stack.pas` はユニット 1 つだけをコンパイルします。

**誤り**（実際のメッセージ）

```
stack.pas:3:11: 'Push' is declared in the interface but not implemented
b.pas:3:6: circular unit reference: A -> B -> A
q.pas:2:6: unit 'Queue' not found
q.pas:2:6: queue.pas declares unit 'Foo', not 'Queue'
r.pas:4:11: 'Stack.store' is not declared
```

（順に、interface の `Push` の本体がない、A と B が互いに `uses` している、`queue.pas` がない、
`queue.pas` が `unit Foo` と書いている、implementation の変数を外から読んだ、ものです。）

---

[← 23. 実数](23-real.md) ／ [目次](index.md) ／ [付録 B. ユニットと動的リンクの仕様 →](B-units-dynlink.md)
