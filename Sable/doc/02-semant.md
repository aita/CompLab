# 2. 意味解析

`semant.py` は構文木を 1 回なぞって、名前を引き、型を付け、定数を畳み、どの変数がメモリに住まなければ
ならないかを決めます。型そのものと、その大きさ・互換性の規則は `types.py` にあります。

この段は**構文木を書き換えません**。分かったことは全て、節点をキーにした表 `Info` に入れて、次の段
（`lower.py`、[3 章](03-quad.md)）に渡します。そして**誤りを 1 つ見つけても止まりません**。全部集めて
から、位置の順に並べて出します。

---

## 1. 出力は横に置いた表

構文木の節点は `ast.py` で `frozen=True, eq=False` の dataclass として定義されています。凍結されて
いるので後から欄を足せず、`eq=False` なので**同じオブジェクトだけが同じキー**になります。見た目が同じ
2 つの `i` も、別の場所に書かれていれば別のキーです。

意味解析の結果は `Info` という表の束です（`semant.py` の `Info`）。

| 欄 | キー → 値 | 中身 |
|---|---|---|
| `types` | 式 → 型 | 全ての式の型 |
| `refs` | 名前 → 記号 | その名前が指す変数・定数・型・手続き |
| `consts` | 式 → 値 | 値がコンパイル時に分かる式の値（整数か文字列） |
| `calls` | 式 → 手続き | 呼び出しの相手（組み込みなら `BuiltinSym`） |
| `set_ctx` | 集合の構築子 → 集合型 | `[...]` が作る集合の型（期待された型で決まる） |
| `with_types` | with 文 → レコード型の列 | |
| `for_vars` | for 文 → 変数 | 制御変数 |
| `routines`、`main`、`globals` | | 手続きの一覧、主プログラム、型付き定数 |

こうしておくと、構文木は構文解析の結果そのままで、どの段からも同じものが見えます。下降の段は
「この `a[i]` の型は？」を `info.types[e]` で引くだけです。

記号は 6 種類です。`VarSym`（変数・引数・関数の結果・型付き定数）、`RoutineSym`（手続きと関数）、
`ConstSym`、`TypeSym`、`BuiltinSym`（組み込み手続き）、`WithField`（`with` が見せるフィールド）。

---

## 2. 有効範囲

有効範囲 `Scope` は、名前から記号への辞書と、外側の有効範囲へのポインタの組です。`lookup` は内から外へ
辞書を順に引きます。有効範囲は 4 層に重なります。

1. **一番外**：`Checker.__init__` が作ります。型 `Integer`、`LongInt`、`Byte`、`Char`、`Boolean`、
   `Real`、`Double`、`string`、定数 `False`、`True`、`MaxInt`、`MaxLongInt`、そして組み込み手続き
   （`BUILTINS` の 27 個）。`string` は予約語なので、構文が `SizeOf(string)` や `^string` で名前
   `string` を作ったときだけ引かれます（[1 章](01-syntax.md)）。
2. **主プログラム**：`program` の宣言部。
3. **手続きごと**：引数と、その手続きの宣言部。入れ子の手続きは外側の上に重なります。
4. **`with` 文**：レコードのフィールド名を `WithField` として入れた、文 1 つぶんの有効範囲。

組み込みの名前も予約語ではなく一番外の層にあるだけなので、内側で同じ名前を宣言すれば隠れます。
`var WriteLn: Integer;` も `function Integer: Boolean;` も、Turbo Pascal と同じく通ります。

同じ層で同じ名前を 2 度宣言すると誤りです（`Checker.declare`）。名前は小文字に揃えてあるので、
大文字小文字だけが違う名前も同じ名前です。Turbo Pascal と同じく、関数の層では関数自身の名前が結果の
名前として埋まっているので、関数と同じ名前の引数（`function f(f: Integer): Integer`）や局所の宣言
（`var f: Integer`）も、同じ名前の 2 つの引数（`procedure q(a: Integer; var a: Char)`）も、同じ誤りです。
引数は `new_routine` が見出しを読むときに、局所は `declare` が調べます。手続きなら自分の名前の引数を
持てます（`procedure q(q: Integer)`）。`forward` の見出しを 2 度書くのも同じ誤りです（`routine_decl`）。
以前はどれも黙って通っていました（[16 章](16-props.md)のバグ 18）。

```
$ cat c2.pas
program C;
const K = 2;
type R = K + 1..9;
var r: R;
...
$ python3 -m sable c2.pas
c2.pas:4:5: 'r' is already declared in this scope
```

宣言は書いた順に処理するので、名前は宣言より後でしか使えません。例外はポインタ型の `^Node` で、
`Node` がまだ宣言されていなくても構いません。`PointerT(None)` を作って保留の一覧に入れ、型の宣言の
並びが終わったところ（次の手続きの前か、本体の前）でまとめて解決します（`resolve_pointers`）。連結
リストの `PNode = ^Node; Node = record ... next: PNode end` はこれで書けます（`examples/list.pas`）。

---

## 3. 型と、名前による同一性

型は `types.py` の 12 個のクラスです。

| クラス | 型 |
|---|---|
| `IntT`、`BoolT`、`CharT` | `Integer`、`Boolean`、`Char`（それぞれ 1 つだけの値 `INTEGER` などを使う） |
| `EnumT` | 列挙型 `(Red, Green, Blue)` |
| `SubrangeT` | 部分範囲型 `1..10`。土台の型 `base` と、下限・上限 |
| `ArrayT`、`RecordT`、`SetT`、`PointerT`、`StringT` | 配列、レコード、集合、ポインタ、文字列 |
| `NilT` | `nil` の型 |
| `ErrorT` | すでに誤りのあった式の型（§10） |

全てのクラスが `eq=False` です。つまり**型は同一性で比べます**。これが Turbo Pascal の**名前による
型の同値**です。別々に書いた 2 つの配列型は、形が同じでも別の型です。

```pascal
program NameEq;
type Vec = array[1..3] of Integer;
     Alias = Vec;
var a, b: array[1..3] of Integer;
    c: array[1..3] of Integer;
    v: Vec; w: Alias;
    s: 1..10; t: 5..20;
begin
  a := b;
  a := c;
  v := w;
  s := t;
  v := a
end.
```

```
$ python3 -m sable ne.pas
ne.pas:10:3: cannot assign array[1..3] of Integer to array[1..3] of Integer
ne.pas:13:3: cannot assign array[1..3] of Integer to Vec
```

- `a := b` は通ります。`a, b: ...` は 1 つの宣言なので、`type_expr` は型を 1 回だけ作り、2 つの変数が
  同じオブジェクトを持ちます。
- `a := c` は通りません。メッセージの両側は同じ綴りですが、別のオブジェクトです。
- `v := w` は通ります。`Alias = Vec` は新しい型を作らず、同じ型に別の名前を付けるだけです。

順序型（整数・真偽値・文字・列挙・部分範囲）は例外で、**土台の型が同じなら互換**です
（`types.py` の `same_ordinal_family`）。`s := t` は `1..10` と `5..20` の土台がどちらも `Integer` なので
通ります。範囲に収まるかは実行時の検査（`{$R+}`）の仕事です。列挙型は土台の型そのものの同一性を
比べるので、別々に宣言した 2 つの列挙型は混ざりません。

代入できるかは `assignable(dst, src)` が決めます。同じ型、土台の同じ順序型、文字列への文字列か文字、
ポインタへの `nil` か同じ先を指すポインタ、土台の同じ集合、のどれかです。

---

## 4. 順序型、部分範囲、集合

順序型は値を整数に写せる型で、`bounds` がその範囲を返します。`Integer` は 64 ビットの全範囲、
`Boolean` は 0..1、`Char` は 0..255、列挙型は 0..（個数 − 1）、部分範囲は書いた範囲です。`Byte` は
あらかじめ宣言された `0..255` です。`case` のラベルの値が選択子の型の `bounds` の外なら、Turbo Pascal と
同じく `constant out of range` です（`case_label`。`Byte` の選択子に `300` を書くと、以前は黙って
決して当たらない腕になっていました。[16 章](16-props.md)のバグ 18）。

**大きさ**（`size_of`）は、0..255 に収まる部分範囲と `Boolean`・`Char`・小さい列挙型が 1 バイト、
それ以外の順序型が 8 バイトです。メモリに置くときだけこの大きさを使い、temp の中ではどれも 64 ビット
です。

**集合**は 2 通りの表現を持ちます。`is_small_set` が、土台の値が全て 0..63 に収まる集合を「小さい
集合」と呼び、それは**1 語（64 ビット）のビット列**としてレジスタに住みます。それ以外は**32 バイト
（256 ビット）**のビット列としてメモリに住み、演算はランタイムの手続きを呼びます。集合の土台の値は
0..255 でなければなりません。

```pascal
program Sizes;
type Color = (Red, Green, Blue);
     Rec = record c: Char; n: Integer; b: Boolean end;
var s1: set of 0..63; s2: set of Char; s3: set of Color; s4: set of 1..64;
    st: String; st5: String[5]; r: Rec; d: 1..10; big: 0..1000; c: Color;
begin
  WriteLn(SizeOf(s1), ' ', SizeOf(s2), ' ', SizeOf(s3), ' ', SizeOf(s4));
  WriteLn(SizeOf(st), ' ', SizeOf(st5), ' ', SizeOf(r), ' ', SizeOf(d), ' ', SizeOf(big), ' ', SizeOf(c), ' ', SizeOf(Integer));
  st5 := 'abcdefgh';
  WriteLn(st5, ' ', Length(st5), ' ', High(st5))
end.
```

```
$ python3 -m sable sz.pas --run
8 32 8 32
256 6 24 1 8 1 8
abcde 5 5
```

`set of 1..64` は要素が 64 個しかありませんが、64 という値がビット 64 に要るので 32 バイトです。
`Rec` は `c` が 0、`n` が 8 の倍数に揃えて 8、`b` が 16 で、全体を 8 の倍数に切り上げて 24 バイトです
（`TRecord` の場合の `type_expr`）。

2 つの表現は、下降の段で全く違うコードになります。同じ `s := [x, ...]; if x in s then ...` を小さい
集合と大きい集合で書いてみます。

```pascal
procedure Small(x: Integer);
var s: set of 0..63;
begin
  s := [x, 10];
  if x in s then WriteLn('in')
end;
procedure Large(c: Char);
var s: set of Char;
begin
  s := [c, 'z'];
  if c in s then WriteLn('in')
end;
```

```
$ python3 -m sable sets.pas -O0 --dump=quad
...
function P.Small(%32)
B0:
    %33 = 0
    %34 = 1 shl %32
    %35 = 0 or %34
    %36 = 1 shl 10
    %37 = %35 or %36
    %33 = %37
    if %32 <u 64 goto B4 else B1
B1:
    ret
B2:
    %40 = addr S.0
    call __rt_write_str(%40, 0)
    call __rt_writeln()
    jump B1
B4:
    %38 = %33 shr %32
    %39 = %38 and 1
    if %39 != 0 goto B2 else B1

function P.Large(%32)
B0:
    %33 = frameaddr fp slot1
    call __rt_memzero(%33, 32)
    %34 = frameaddr fp slot2
    call __rt_memzero(%34, 32)
    call __rt_set_range(%34, %32, %32)
    call __rt_set_range(%34, 122, 122)
    %35 = frameaddr fp slot1
    call __rt_memcpy(%35, %34, 32)
    %36 = frameaddr fp slot1
    %37 = call __rt_set_in(%32, %36)
    if %37 != 0 goto B2 else B1
...
```

小さい集合 `s` は temp `%33` に住み、構築も `in` もシフトと論理演算だけで済みます。SSA にも乗ります。
大きい集合はフレームの 32 バイト（`slot1`）に住み、構築子は一時領域（`slot2`）に作ってから写し、
`in` はランタイムの `__rt_set_in` を呼びます。

集合の構築子 `[...]` の型は、それ自身からは決まりません（`[1, 3]` は `set of 0..63` かもしれないし
`set of Byte` かもしれません）。そこで `Checker.expr` に**期待する型** `want` を渡し、代入の左辺や
演算の相手が集合ならその型を使います。決まった型は `Info.set_ctx` に入ります。

---

## 5. 文字列

文字列は Turbo Pascal の **ShortString** です。`String[n]`（n は 1..255）は n + 1 バイトで、先頭の 1
バイトが長さ、続く n バイトが中身です。`String` は `String[255]` です。上の例のとおり、長い文字列を
`String[5]` に代入すると 5 文字に切り詰めます。`s[0]` は長さのバイトそのものです。

`Char` と文字列は互いに混ぜられます（`is_stringish`）。1 文字の文字列リテラル `'a'` は `Char` 型に
なり、文字列を期待する場所では 1 文字の文字列として扱われます。`+` は連結で、結果は `String`
（最大 255 文字）です。2 つの定数の連結はここで畳みます（`'ab' + 'cd'` は `'abcd'`）。`Char` どうしの
`+` も連結です（`c + c`、`Chr(66) + A`）。以前は片方が文字列の型かリテラルのときだけ連結にしていたので、
`c + c` が「operator '+' on Char and Char」になっていました（[16 章](16-props.md)のバグ 22）。

`SizeOf`・`Low`・`High` は、引数が型の名前ならその型を、`string[n]` ならその文字列型を使います
（`Checker.type_or_expr`。バグ 23）。`string[n]` は構文の上では名前 `string` への添字ですが、`string` と
綴る名前は宣言できないので、予約語の `string` だと分かります。

関数は文字列を返せます。その場合、呼ぶ側が 256 バイトの領域を用意し、その番地を**隠れた第 1 引数**と
して渡します（`RoutineSym.returns_string`）。

---

## 6. 引数の 3 つの渡し方

`paramGroup` の `var` と `const` で、引数の渡し方が 3 通りになります。どれが番地渡しになるかを
決めるのが `VarSym.is_ref` です。

| 書き方 | スカラー | 集成体（配列・レコード・大きい集合・文字列） |
|---|---|---|
| `x: T`（値） | 値を渡す | 番地を渡し、呼ばれた側が自分のフレームに**写す** |
| `var x: T` | 番地を渡す | 番地を渡す |
| `const x: T` | 値を渡す | 番地を渡す（写さない） |

`const` は「呼ばれた側は書き換えない」という約束で、それがあるので集成体を写さずに済みます。値渡しの
集成体は写しをフレームに持つので、`escapes` が立ちます（§8）。

この約束を守らせるのが `Checker.const_root` です。代入の左辺や、`var` 実引数・`Inc`・`Read`・`Str` で
書き換える指示子を、フィールドと添字をたどって根の名前まで下り、それが `const` 引数なら誤りにします
（ポインタの先 `cp^.f` は引数そのものではないので止まります）。`with r do a := 5` の `a` は `WithField`
なので、`with` 文の `r` へ続けてたどります。以前はここで止まっていたため、`with` を通すと `const` 引数を
書き換えられました（[16 章](16-props.md)のバグ 12）。誤りの位置は `with` の見出しではなく、書き換える
フィールドの名前の位置です。

`var` の実引数は変数でなければならず、型は仮引数と**同じ**でなければなりません（`same_for_var`）。
代入の互換より厳しいのは、呼ばれた側が仮引数の型で書き込むからです。ただし文字列は、実引数の最大長が
仮引数の最大長**以上**なら長さが違っても渡せます。呼ばれた側は仮引数の最大長まで書き込むので、短い
変数（`var s: string` に `string[3]`）は渡せません（`var argument of type string[3] for string`）。

`const` の文字列引数は値引数と同じ意味です。最大長が仮引数と同じ文字列の変数は番地で渡し、他は下降が
仮引数の大きさの、切って 0 で埋めた写しを渡します（[3 章](03-quad.md) §10、[16 章](16-props.md)のバグ 20）。
`var` の文字列引数は、上のとおり型より長い文字列を持ちうるので、型の最大長が同じでも写します。

引数の数に制限はありません。8 個目までは `a0`〜`a7` で、9 個目からはスタックで渡します（文字列を返す
関数の隠れた引数も 1 個に数えます）。どう渡すかは命令選択の仕事で（[7章 §5](07-select.md)）、意味解析は
何もしません。

関数の結果は、関数の名前への代入で決めます。結果は `result_var` という局所変数で、`Checker.lvalue`
は、今いる手続きがその関数の中（入れ子の内側も含む）なら、関数の名前への代入をこの変数への代入と
読みます。関数が返せるのはスカラー・ポインタ・文字列だけです。

---

## 7. 入れ子の手続きと静的リンク

手続きは入れ子にでき、内側の手続きは外側の変数を読み書きできます。そのために各手続きは**水準**
`level` を持ちます。主プログラムが 0、そこで宣言した手続きが 1、その中で宣言した手続きが 2、…です。

外側の変数に届くには、外側のフレームの場所が要ります。Sable はそれを**静的リンク**として渡します。
ただし必要なのは**水準 2 以上**の手続きだけです（`RoutineSym.has_link` は `level >= 2`）。主プログラムの
変数は、メモリに置くならフレームではなく静的領域（`.bss`）に置くので、水準 1 の手続きはリンクなしで
名前（`G.x`）で届くからです。

```pascal
program Nest;
var g: Integer;

procedure Outer(n: Integer);
var count, k: Integer;

  procedure Bump;
  begin
    count := count + n
  end;

begin
  count := 0;
  for k := 1 to 3 do Bump;
  g := count
end;

begin
  Outer(5);
  WriteLn(g)
end.
```

意味解析の結果（`info.routines` の各手続きの `level`、`has_link` と、変数の `escapes`）はこうです。

```
sable_main level 0 has_link False
    local g escapes
P.Outer level 1 has_link False
    param n escapes
    local count escapes
    local k temp
P.Outer.Bump level 2 has_link True
```

`Bump` が使う `count` と `n` は `Outer` のフレームに置かれ、`k` だけが temp に残ります。下降した
コードでは、`Bump` がリンク `%32` を受け取り、そこから `Outer` のフレームを引いています。

```
$ python3 -m sable nest.pas -O0 --dump=quad
...
function P.Outer(%32)
B0:
    %33 = frameaddr fp slot2
    store8 [%33 + 0] = %32
    %34 = frameaddr fp slot1
    store8 [%34 + 0] = 0
    ...
B2:
    %37 = frameaddr fp
    call P.Outer.Bump() link %37
    ...

function P.Outer.Bump() link %32
B0:
    %33 = frameaddr %32 slot1
    %34 = load8 [%33 + 0]
    %35 = frameaddr %32 slot2
    %36 = load8 [%35 + 0]
    %37 = %34 + %36
    %38 = frameaddr %32 slot1
    store8 [%38 + 0] = %37
    jump B1
B1:
    ret
```

```
$ python3 -m sable nest.pas --run
15
```

2 段以上外の変数には、各フレームの「リンク置き場」に保存したリンクを辿って届きます（`lower.py` の
`frame_of`）。手続きのラベル `P.Outer.Bump` は、入れ子の経路をそのまま名前にしたものです。

---

## 8. 脱出解析 — どの変数がメモリに住むか

変数は、できれば temp に置きたいものです。temp なら SSA の対象になり、レジスタに割り付けられます。
しかし次のどれかに当たる変数は**脱出する**（escape）と言い、メモリに置かなければなりません
（Appel の FindEscape と同じ考え方です）。

1. **宣言した手続き以外から使われる**。入れ子の手続きからはレジスタは見えません（`Checker.touch`）。
2. **番地を取られる**。`@x`、`var` 引数として渡す、`Read` や `Str` の引数、`with` の対象、`const` の
   集成体引数として渡す（`Checker.address_taken`）。
3. **集成体である**。配列・レコード・大きい集合・文字列は 1 つのレジスタに収まりません。
   `VarDecl` を処理するときに、`escapes=not T.is_scalar(t)` で最初から立てます。

この判定は、専用の走査をせず、構文木をなぞる途中で**その場で**行います。使用を見つけるたびに印を
付けるだけで、外したりはしないので、1 回の走査で足ります。全ての場合を並べた例です。

```pascal
program Esc;
type Arr = array[1..4] of Integer;

procedure Twice(var v: Integer);
begin
  v := v * 2
end;

procedure Demo(n: Integer; var out: Integer; const a: Arr; b: Arr);
var plain, passed, pointed, seen: Integer;
    p: ^Integer;
    buf: Arr;
    st: set of Char;

  procedure Inner;
  begin
    seen := seen + 1
  end;

begin
  plain := n + 1;
  passed := 2; Twice(passed);
  p := @pointed;
  Inner;
  buf[1] := a[1] + b[1];
  out := plain + passed + seen + buf[1]
end;

var r: Integer; x: Arr;
begin
  Demo(1, r, x, x);
  WriteLn(r)
end.
```

```
sable_main  level=0 has_link=False
    local       r        Integer                  escapes
    local       x        Arr                      escapes
P.Twice  level=1 has_link=False
    param var   v        Integer                  -        is_ref
P.Demo  level=1 has_link=False
    param val   n        Integer                  -
    param var   out      Integer                  -        is_ref
    param const a        Arr                      -        is_ref
    param val   b        Arr                      escapes
    local       plain    Integer                  -
    local       passed   Integer                  escapes
    local       pointed  Integer                  escapes
    local       seen     Integer                  escapes
    local       p        ^Integer                 -
    local       buf      Arr                      escapes
    local       st       set of Char              escapes
P.Demo.Inner  level=2 has_link=True
```

- `plain` と `p` はスカラーで、`Demo` の中でしか使われず、番地も取られないので temp です。ポインタ
  `p` そのものは temp で、指す先 `pointed` がメモリにあります。
- `passed` は `var` 引数として渡したので（2）、`pointed` は `@` を取ったので（2）、`seen` は `Inner`
  から使われるので（1）、メモリに住みます。
- `out`、`a`、`v` は番地を受け取る引数（`is_ref`）で、番地そのものは temp に入ります。値渡しの
  集成体 `b` は写しを持つので脱出します。
- 主プログラムの `r` は `var` 引数として渡したので、`.bss` に置かれます。

型付き定数（`const T: Integer = 5`）は、手続きの中で宣言しても、初期値付きの静的な変数として
`.data` に置かれます（`kind == "typedconst"`）。Turbo Pascal と同じく、書き換えられて、値は呼び出しを
またいで残ります。初期値のバイト列は `lower.encode_init` が作ります。集合の型付き定数は集合の定数式の
要素のビット（小さい集合は 8 バイト、メモリの集合は 32 バイト。その大きさの集合が持てない要素は代入と
同じく落とします）、ポインタの型付き定数は `nil` だけで、8 バイトの 0 です。以前はどちらも
「constant expression expected」でした（[16 章](16-props.md)のバグ 25）。

---

## 9. 定数の畳み込み

コンパイル時に値の分かる式には、その値を `Info.consts` に記録します。リテラル、定数の名前、そして
全ての被演算子が定数である演算です。`Checker.binary` と `builtin`（組み込みの種類ごとに `ordinal_function`・
`integer_function`・`string_function` などへ分かれます）が、演算や組み込み関数
（`Ord`、`Chr`、`Succ`、`Pred`、`Abs`、`Sqr`、`Odd`、`UpCase`、`Length`、`SizeOf`、`Low`、`High`）ごとに
値を計算します。値が要る場所は 3 つあります。

- **定数の宣言** `const K = ...` と、型の中の式（部分範囲の上下限、`String[n]` の n）、`case` のラベル。
  定数でなければ誤りです。

  集合の定数は値を `Info.consts` に入れず、構築子のまま `ConstSym.value` に持ちます（`c in K` を比較の
  連なりにするため。[3 章](03-quad.md)）。`const M = L - ['q']` のように集合の定数と構築子を `+`・`-`・`*`
  でつないだ式は、`set_value` が要素の集合を計算し、`Checker.set_constructor` がそれを `[lo..hi, ...]` の
  形の構築子に作り直して持ちます。以前は構築子しか書けませんでした（バグ 26）。

  ```
  cd.pas:3:13: constant expression expected        （const K = n + 1; で n が変数）
  ```

- **添字の検査**。定数の添字が範囲外なら、`{$R+}` がなくてもコンパイル時の誤りです。
- **下降**。`lower.py` の `value` は、値の分かっている式を命令にせず、即値にします。

整数の演算は、実行時と同じ **64 ビットの 2 の補数**で行います（`constfold.py` の `fold` と `wrap`）。
`div` は 0 に向かって切り捨て、`mod` の符号は被除数に従います。0 による割り算は、定数式なら
コンパイル時の誤りです。

```pascal
program Fold;
const N = 10;
      Big = MaxInt + 1;
      Msg = 'ab' + 'cd';
      First = Succ('a');
      Sq = N * N - Ord('A');
begin
  WriteLn(Big, ' ', Msg, ' ', First, ' ', Sq, ' ', SizeOf(Integer), ' ', High(Char) = Chr(255))
end.
```

```
$ python3 -m sable cf2.pas --dump=quad
==== quad ====
function sable_main()
B0:
    call __rt_write_int(-9223372036854775808, 0)
    call __rt_write_char(32, 0)
    %32 = addr S.0
    call __rt_write_str(%32, 0)
    call __rt_write_char(32, 0)
    call __rt_write_char(98, 0)
    call __rt_write_char(32, 0)
    call __rt_write_int(35, 0)
    call __rt_write_char(32, 0)
    call __rt_write_int(8, 0)
    call __rt_write_char(32, 0)
    call __rt_write_bool(1, 0)
    call __rt_writeln()
    jump B1
B1:
    ret
$ python3 -m sable cf2.pas --run
-9223372036854775808 abcd b 35 8 TRUE
```

`MaxInt + 1` は桁あふれして最小の整数になります。全てが定数になったので、本体はランタイムの呼び出しが
並ぶだけです。

ここで畳むのは**言語の意味で定数**の式だけです。`x := 3; y := x * 2` の `y` のように、変数を通る値の
伝播は SSA の上の SCCP の仕事です（[5 章](05-scalar.md)）。

```
cf.pas:8:10: division by zero in a constant expression      （x := 1 div 0）
cf.pas:9:7: constant index out of range                     （a[N + 1]、a は array[1..N]）
```

**実数の定数**（[23 章](23-real.md)）も畳みます。`+ - * /` は Python の `float` で計算します。IEEE 754 が
結果を 1 つに決めている演算なので、実行時の機械と同じビットです。`Abs`・`Sqr`・`Int`・`Frac`・`Trunc`・
`Round`・`Pi` も畳みますが、`Sin` や `Sqrt` は畳みません（`SysReal` の Pascal の実装と同じビットを出す
保証を、コンパイラの中にもう 1 つ持たないため）。結果が ∞ か NaN になる定数式は誤りです。

```
p.pas:1:28: real constant out of range                     （const A = 1e308 * 10）
p.pas:1:40: division by zero in a constant expression      （B = 1 / 0.0）
p.pas:1:44: integer constant out of range                  （Round(1e19)）
```

型の検査では、整数から実数への変換を、算術の片側、代入、値引数、関数の結果で黙って入れます
（下降が `i2f` にします）。逆向きは入れません。`trunc_hint` が、そのときのメッセージに
`: use Trunc or Round` を足します。

---

## 10. 誤りを集める — `ErrorT`

意味解析の誤りは、`Checker.err` が `self.errors` に足すだけで、処理は続けます。全部なぞり終えて
から、1 つでもあれば位置の順に並べて `CompileError` を投げます（`Checker.program`）。

続けると、1 つの誤りが次々に誤りを呼ぶおそれがあります。`n := undefinedName + 1` で
`undefinedName` が未宣言なら、`+` の左辺の型が分からず、`+` も、代入も、誤りに見えてしまいます。
そこで `err` は**`ErrorT` という型を返します**。`ErrorT` は何とでも互換で（`assignable` の最初の行）、
`ErrorT` を被演算子に持つ演算は黙って `ErrorT` を返します。誤りは見つけた場所で 1 回だけ報告され、
外へは広がりません。

```pascal
program Bad;
type A1 = array[1..3] of Integer;
     A2 = array[1..3] of Integer;
var x: A1; y: A2; c: Char; n: Integer;
begin
  x := y;
  n := c + 1;
  n := undefinedName + 1;
  if n then n := 0;
  WriteLn(q)
end.
```

```
$ python3 -m sable e1.pas
e1.pas:6:3: cannot assign A2 to A1
e1.pas:7:10: operator '+' on Char and Integer
e1.pas:8:8: 'undefinedName' is not declared
e1.pas:9:6: Boolean expected, Integer found
e1.pas:10:11: 'q' is not declared
```

5 行に 5 つの誤りがあり、ちょうど 5 つのメッセージが出ます。7 行目と 8 行目は、右辺が `ErrorT` に
なったので代入の誤りが重ねて出ることはなく、10 行目も「`<error>` は書けない」とは言いません。

構文の誤りはこれと違い、最初の 1 つで止まります（[1 章 §4](01-syntax.md#4-1-つの規則に-1-つの関数)）。
構文木ができないと、意味解析が始められないからです。

---

## 参考文献

- A. W. Appel, *Modern Compiler Implementation in ML*（または Java / C）, Cambridge University Press, 1998。
  5 章（記号表と型検査）、6.2 節（脱出する変数と FindEscape、静的リンク）。
- Borland, *Turbo Pascal Reference Guide*（7.0）。型の同値と互換、ShortString、型付き定数、`const` 引数。

## 実装の地図

| | |
|---|---|
| `semant.py` の `Info` | 意味解析の結果。節点をキーにした表 |
| `Scope`、`Checker.declare`、`resolve_pointers` | 有効範囲、二重宣言、`^Name` の後からの解決 |
| `Checker.block`、`const_decl`、`routine_decl` | 宣言。水準、引数の渡し方 |
| `Checker.type_expr` | 型の式から `PType` へ。レコードの配置もここ |
| `Checker.stmt`、`lvalue`、`condition` | 文。代入の左辺、for の制御変数、case のラベルの重複と範囲 |
| `Checker.expr`、`binary`、`call`、`check_args`、`builtin` | 式の型と定数の値、呼び出し、組み込み |
| `Checker.touch`、`address_taken` | 脱出解析 |
| `constfold.py` の `fold`、`wrap` | 64 ビットの定数演算 |
| `types.py` | 型のクラス、`bounds`、`size_of`、`align_of`、`is_small_set`、`assignable` |

---

[← 1. 字句解析と構文解析](01-syntax.md) ／ [目次](index.md) ／ [3. Quad IR と下降 →](03-quad.md)
